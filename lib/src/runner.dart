/// Executes a [WorkflowPlan] on the machine this is running on.
library;

import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'actions.dart';
import 'artifacts.dart';
import 'cleanup.dart';
import 'expression.dart';
import 'model.dart';
import 'paths.dart';
import 'plan.dart';
import 'runner/job_state.dart' as job_state;
import 'runner/step_process.dart';
import 'run_progress.dart';
import 'secrets.dart';
import 'workspace.dart';

export 'runner/step_process.dart' show StepResult;

/// The verdict for one job (one matrix combination).
class JobResult {
  JobResult({
    required this.workflowFile,
    required this.jobId,
    required this.matrix,
    required this.steps,
    required this.notes,
    required this.seconds,
    this.gaps = const <String>[],
    this.offPlatform = false,
    this.foreignOs,
    this.continueOnError = false,
  });

  final String workflowFile;
  final String jobId;
  final Map<String, String> matrix;
  final List<StepResult> steps;
  final List<String> notes;

  /// True when the job targets an OS this host is not: it was skipped without
  /// a pass or a fail verdict.
  final bool offPlatform;

  /// The OS the job's workflow was written for, when it ran here anyway
  /// (`--run-off-platform`). Null on an ordinary or a skipped run.
  final String? foreignOs;

  /// The job's `continue-on-error: true`: its failure is advisory.
  final bool continueOnError;

  /// The subset of [notes] that means "this run could not reproduce something".
  /// An informational note (a sweep's report staged, an artifact restored) is
  /// not a gap and must not colour the verdict.
  final List<String> gaps;
  final double seconds;

  bool get failed =>
      steps.any((step) => step.ran && !step.passed && !step.advisory);

  /// True when the job's failure must stop the workflow. A job marked
  /// `continue-on-error` fails without blocking.
  bool get blocking => failed && !continueOnError;

  /// The calibration reasons behind every failure of this job.
  List<String> get calibrations => <String>[
    for (final step in steps)
      if (step.ran && !step.passed && !step.advisory) ...step.calibrations,
  ];

  /// True when the job ran off-platform and every one of its failures is
  /// explained by that: a coverage floor calibrated for another OS, or a
  /// per-test timeout. The verdict is then inconclusive, not red
  /// (zuraffa_ci#68).
  bool get calibrationOnly {
    if (foreignOs == null || offPlatform || hung) return false;
    final failures = steps.where(
      (step) => step.ran && !step.passed && !step.advisory,
    );
    return failures.isNotEmpty &&
        failures.every((step) => step.calibrations.isNotEmpty);
  }

  /// True when the job finished but a step could not be reproduced locally.
  bool get partial => !failed && gaps.isNotEmpty;

  /// True when a step was killed by the idle watchdog, so the verdict is
  /// inconclusive rather than red.
  bool get hung => steps.any((step) => step.hung);

  /// A job that produced a verdict at all.
  bool get passed => !failed;

  /// True when at least one step actually executed.
  ///
  /// A job whose every step was skipped — an `if:` that evaluated to false, or
  /// a body of checkout/setup steps only — has a verdict of nothing. Reporting
  /// it as `PASS` made a skipped mutation sweep indistinguishable from a clean
  /// one: zorphy's `mutation_gate_shards` all read `PASS 1.2s` on a tree whose
  /// diff "changes nothing the sweep judges", so the report claimed a green
  /// mutation gate that never graded a mutant.
  bool get executed => steps.any((step) => step.ran);

  String get status {
    if (offPlatform) return 'INCONCLUSIVE-OFF-PLATFORM';
    if (hung) return 'INCONCLUSIVE-HUNG';
    if (calibrationOnly) return 'INCONCLUSIVE-OFF-PLATFORM';
    if (failed) return 'FAIL';
    if (partial) return 'PARTIAL';
    if (!executed) return 'SKIPPED';
    return 'PASS';
  }

  String get label {
    if (matrix.isEmpty) return jobId;
    return '$jobId [${matrix.entries.map((e) => '${e.key}=${e.value}').join(',')}]';
  }
}

/// Runs jobs in dependency order, carrying `needs` outputs between them.
class LocalCiRunner {
  LocalCiRunner({
    required this.repoRoot,
    required this.runnerTemp,
    this.baseBranch,
    this.headBranch,
    this.commit,
    this.eventName,
    this.eventBefore,
    this.verbose = true,
    this.keepGoing = false,
    this.parallelism = 1,
    this.stepTimeoutSeconds,
    this.idleTimeoutSeconds,
    this.testTimeoutSeconds,
    this.onEvent,
    this.hasExecutable = defaultHasExecutable,
    this.secrets = const <String, String>{},
    SecretMasker? masker,
    this.allowClean = false,
    this.testConcurrency,
    this.progress,
  }) : masker = masker ?? SecretMasker(secrets.values);

  /// Receives job and step progress, when the caller asked for it. Null keeps
  /// the run byte-identical to a run without progress.
  final RunProgress? progress;

  /// When true, a `flutter clean` / `pub cache clean` line runs as written.
  /// Off by default: the cache is the host's, and wiping it only slows the
  /// next run.
  final bool allowClean;

  /// Cap applied to a bare `dart test` / `flutter test` in a step. Null leaves
  /// the workflow's own command unchanged.
  final int? testConcurrency;

  /// Per-test timeout, in seconds, applied to a bare `dart test` /
  /// `flutter test` in a step. Null leaves the runner's own default, except in
  /// an off-platform job where [defaultOffPlatformTestTimeoutSeconds] applies:
  /// the 30s default is calibrated for one Linux runner, and a subprocess test
  /// on a slower host trips it without any code being wrong.
  final int? testTimeoutSeconds;

  /// The per-test timeout an off-platform job gets when none is declared.
  static const int defaultOffPlatformTestTimeoutSeconds = 90;

  /// The secrets this run holds, resolved from the environment by the CLI.
  final Map<String, String> secrets;

  /// Redacts every active secret from recorded and printed step output.
  final SecretMasker masker;

  /// Whether [command] is installed on this host. Injectable so a test can
  /// pin a toolchain probe without depending on the machine's SDKs.
  final bool Function(String command) hasExecutable;

  /// The default probe: an executable is present when the PATH search finds
  /// it. Windows has no `which`; its equivalent is `where`.
  static bool defaultHasExecutable(String command) {
    try {
      final probe = Platform.isWindows ? 'where' : 'which';
      final result = Process.runSync(probe, <String>[command]);
      return result.exitCode == 0;
    } on ProcessException {
      return false;
    }
  }

  final String repoRoot;
  final Directory runnerTemp;
  final String? baseBranch;
  final String? headBranch;
  final String? commit;

  /// The event being simulated, for `${{ github.event_name }}`.
  final String? eventName;

  /// The commit a simulated push started from, for
  /// `${{ github.event.before }}`.
  final String? eventBefore;
  final bool verbose;

  /// When true a failing job does not end the plan; its dependents are still
  /// skipped, but unrelated jobs keep their verdict.
  final bool keepGoing;

  /// How many jobs may run at once. Above 1 each job gets its own worktree, so
  /// two jobs cannot write the same working files.
  final int parallelism;

  /// Wall-clock bound for one step, in seconds. A step that exceeds it is
  /// killed and graded as a failure naming the timeout - the local equivalent of
  /// GitHub's per-step ceiling, and the reason a hung sweep cannot wedge a
  /// batch of parallel jobs.
  final int? stepTimeoutSeconds;

  /// How long a step may go without emitting a byte before the watchdog kills
  /// its process group. Defaults to [defaultIdleTimeoutSeconds]; `0` disables
  /// the idle watchdog (the hard ceiling still applies).
  final int? idleTimeoutSeconds;

  /// The idle window when the caller does not choose one.
  static const int defaultIdleTimeoutSeconds = 15 * 60;

  /// The hard ceiling when the caller does not choose one.
  static const int defaultStepTimeoutSeconds = 45 * 60;

  /// The per-test timeout for [planned]'s suite: the declared value, the
  /// off-platform default, or none (the runner's own).
  int? _testTimeoutFor(PlannedJob planned) =>
      testTimeoutSeconds ??
      (planned.foreignOs == null ? null : defaultOffPlatformTestTimeoutSeconds);

  final void Function(String line)? onEvent;

  /// Declared job outputs, keyed by `(workflow file, job id)`.
  ///
  /// The CLI runs every workflow's plan on this one runner (cli.dart loops
  /// `runPlan`), so keying by the bare job id merges a `prepare` in one
  /// workflow with a `prepare` in another: outputs leak into the wrong
  /// `needs.<id>`.
  final Map<(String, String), Map<String, String>> _jobOutputs =
      <(String, String), Map<String, String>>{};

  /// The `needs.<id>.outputs` view one job may read: only jobs of its own
  /// workflow are visible.
  Map<String, Map<String, String>> _needsOutputsFor(PlannedJob planned) => {
    for (final entry in _jobOutputs.entries)
      if (entry.key.$1 == planned.workflowFile) entry.key.$2: entry.value,
  };

  /// Artifacts staged by this run, so an upload in one job is visible to the
  /// download in the next — the seam the sweeps use to reach their grader.
  LocalArtifactStore get artifacts => _artifacts ??= LocalArtifactStore(
    Directory(p.join(runnerTemp.path, 'artifacts'))
      ..createSync(recursive: true),
  );
  LocalArtifactStore? _artifacts;

  /// Runs every job in [plan] in dependency order, at most [parallelism] at a
  /// time, and stops at the first failing job unless [keepGoing].
  ///
  /// Jobs are taken in waves: everything whose `needs` are settled goes out
  /// together, the wave is awaited, the next is chosen. A wave is the unit
  /// GitHub's own matrix gives you, and it is enough because the plan's order
  /// already puts the independent slices together.
  Future<List<JobResult>> runPlan(WorkflowPlan plan) async {
    final results = <JobResult>[];
    // How many planned entries (matrix combinations included) of each job id
    // are still unsettled. A job is settled - and its `needs` consumers may
    // start - only when every combination has finished, exactly as GitHub
    // waits for the whole matrix, not its first cell.
    final remaining = <(String, String), int>{};
    for (final planned in plan.jobs) {
      final key = (planned.workflowFile, planned.job.id);
      remaining[key] = (remaining[key] ?? 0) + 1;
    }
    final pending = <PlannedJob>[...plan.jobs];
    final completed = <JobResult>[];
    final running = <Future<void>>{};
    final worktrees = JobWorktrees(repoRoot: repoRoot, runnerTemp: runnerTemp);
    final isolate = parallelism > 1;
    final cleanup = CleanupRegistry.instance;
    void disposeWorktrees() => worktrees.dispose(keep: keepWorktrees);
    // A signal skips the finally below; the handler must still remove the
    // per-job worktrees before the temp directory that holds them goes.
    cleanup.register(disposeWorktrees);

    // A thrown job is kept until its siblings finish: the finally disposes the
    // worktrees, which still-running jobs are using.
    final failures = <(Object, StackTrace)>[];

    // Job-level `concurrency:` groups: a group runs one job at a time within
    // this run, exactly as GitHub queues a second job of the same group.
    final runningGroups = <String, int>{};

    void start(PlannedJob planned, String? group) {
      progress?.jobStarted(planned.label, steps: planned.job.steps.length);
      if (group != null) {
        runningGroups[group] = (runningGroups[group] ?? 0) + 1;
      }
      late Future<void> tracked;
      void release() {
        running.remove(tracked);
        if (group != null) {
          final left = (runningGroups[group] ?? 1) - 1;
          if (left <= 0) {
            runningGroups.remove(group);
          } else {
            runningGroups[group] = left;
          }
        }
      }

      tracked =
          _runInWorkspace(
            planned,
            worktrees,
            isolate,
            needsFailed: planned.job.needs.any(
              (need) => _needsUnsatisfied(planned, need, results),
            ),
          ).then(
            (result) {
              completed.add(result);
              progress?.jobSettled(
                outcome: result.status == 'SKIPPED'
                    ? 'skipped'
                    : result.failed
                    ? 'failed'
                    : 'done',
              );
              release();
            },
            onError: (Object error, StackTrace stack) {
              failures.add((error, stack));
              progress?.jobSettled(outcome: 'failed');
              release();
            },
          );
      running.add(tracked);
    }

    var stopping = false;
    try {
      while (pending.isNotEmpty || running.isNotEmpty) {
        // A free slot is filled by the next ready job, not by the next wave:
        // a fast branch never waits for a slow sibling it does not need.
        if (!stopping) {
          for (final planned in List<PlannedJob>.of(pending)) {
            if (running.length >= parallelism) break;
            final needsFailed = planned.job.needs.any(
              (need) => _needsUnsatisfied(planned, need, results),
            );
            if (needsFailed && !_runsDespiteFailedNeeds(planned)) {
              _emit('  ${planned.label}: SKIP (a `needs` job failed)');
              _skipped.add((planned.workflowFile, planned.job.id));
              progress?.jobSettled(outcome: 'skipped');
              pending.remove(planned);
              final key = (planned.workflowFile, planned.job.id);
              remaining[key] = remaining[key]! - 1;
              continue;
            }
            // `remaining` counts pending and running combinations alike, so a
            // need that was filtered out of this run (0) does not block.
            if (planned.job.needs.any(
              (need) => (remaining[(planned.workflowFile, need)] ?? 0) > 0,
            )) {
              continue;
            }
            final group = _concurrencyGroup(planned);
            if (group != null && (runningGroups[group] ?? 0) > 0) {
              // Another job of this group is in flight; GitHub keeps this one
              // pending until the group is free.
              continue;
            }
            pending.remove(planned);
            start(planned, group);
          }
        }

        if (completed.isEmpty) {
          if (running.isEmpty) break;
          await Future.any(running);
        }
        while (completed.isNotEmpty) {
          final result = completed.removeAt(0);
          results.add(result);
          final key = (result.workflowFile, result.jobId);
          remaining[key] = remaining[key]! - 1;
          if (result.blocking && !keepGoing) stopping = true;
        }
        if (failures.isNotEmpty) {
          if (running.isNotEmpty) {
            await Future.wait(List<Future<void>>.of(running));
          }
          final failure = failures.first;
          Error.throwWithStackTrace(failure.$1, failure.$2);
        }
        if (stopping && running.isEmpty) break;
      }
    } finally {
      cleanup.unregister(disposeWorktrees);
      worktrees.dispose(keep: keepWorktrees);
    }
    return results;
  }

  /// Jobs skipped because a `needs` job failed, so their dependents skip too.
  /// Keyed like [_jobOutputs]: a skip in one workflow says nothing about a
  /// same-named job in another.
  final Set<(String, String)> _skipped = <(String, String)>{};

  /// True when [need] did not finish in a state that lets a dependent run by
  /// default: a blocking failure, a job skipped by its own `if:`, or a job
  /// skipped because one of its own needs failed. GitHub skips every job that
  /// needs a skipped job unless the dependent has a conditional.
  bool _needsUnsatisfied(
    PlannedJob planned,
    String need,
    List<JobResult> results,
  ) =>
      _skipped.contains((planned.workflowFile, need)) ||
      results.any(
        (result) =>
            result.workflowFile == planned.workflowFile &&
            result.jobId == need &&
            (result.blocking || result.status == 'SKIPPED'),
      );

  /// True when a job whose `needs` failed still runs because its own `if:`
  /// asks for it (`if: always()` / `if: failure()`).
  bool _runsDespiteFailedNeeds(PlannedJob planned) {
    final condition = planned.job.ifCondition;
    if (condition == null) return false;
    final context = ExpressionContext(
      repoRoot: repoRoot,
      runnerTemp: runnerTemp,
      matrix: planned.matrix,
      env: <String, String>{...planned.workflowEnv, ...planned.job.env},
      secrets: secrets,
      needsOutputs: _needsOutputsFor(planned),
    );
    return evaluateCondition(
          condition,
          context,
          success: false,
          failure: true,
        ) ==
        true;
  }

  /// Whether the per-job worktrees survive the run.
  bool keepWorktrees = false;

  /// Runs [planned] in its own workspace when the run is parallel, and in the
  /// run root when it is not - a serial run cannot collide with itself, and a
  /// worktree per job would only add `pub get` work.
  Future<JobResult> _runInWorkspace(
    PlannedJob planned,
    JobWorktrees worktrees,
    bool isolate, {
    bool needsFailed = false,
  }) async {
    if (planned.offPlatform) {
      return JobResult(
        workflowFile: planned.workflowFile,
        jobId: planned.job.id,
        matrix: planned.matrix,
        steps: <StepResult>[],
        notes: <String>[
          'runs-on ${planned.job.runsOn.join(', ')} targets another OS',
        ],
        offPlatform: true,
        seconds: 0,
      );
    }
    final key = JobWorktrees.jobKey(planned.workflowFile, planned.label);
    final temp = Directory(p.join(runnerTemp.path, 'jobs', key))
      ..createSync(recursive: true);
    String root = repoRoot;
    Directory? worktree;
    if (isolate) {
      final checkout = worktrees.checkout(
        planned.label,
        workflowFile: planned.workflowFile,
      );
      if (checkout == null) {
        return JobResult(
          workflowFile: planned.workflowFile,
          jobId: planned.job.id,
          matrix: planned.matrix,
          steps: <StepResult>[],
          notes: <String>['could not create a worktree for this job'],
          gaps: <String>['could not create a worktree for this job'],
          seconds: 0,
        );
      }
      root = checkout;
      worktree = Directory(checkout);
    }
    final prefix = isolate ? '[${planned.label}] ' : '';
    final foreignOs = planned.foreignOs;
    return runJob(
      planned,
      JobWorkspace(
        root: root,
        temp: temp,
        worktree: worktree,
        emit: (line) => _emit('$prefix${masker.mask(line)}'),
      ),
      needsFailed: needsFailed,
      extraNotes: foreignOs == null
          ? const <String>[]
          : <String>[
              'runs-on ${planned.job.runsOn.join(', ')} ($foreignOs) ran '
                  'natively on ${Platform.operatingSystem} (off-platform)',
            ],
    );
  }

  /// Runs one job's steps in [workspace].
  Future<JobResult> runJob(
    PlannedJob planned,
    JobWorkspace workspace, {
    bool needsFailed = false,
    List<String> extraNotes = const <String>[],
  }) async {
    final stopwatch = Stopwatch()..start();
    final state = job_state.JobState();
    state.notes.addAll(extraNotes);
    if (planned.job.container != null) {
      final note =
          'container: ${planned.job.container} is not emulated; '
          'steps run on the host';
      state.notes.add(note);
      state.gaps.add(note);
    }
    if (planned.job.services.isNotEmpty) {
      final note =
          'services: ${planned.job.services.keys.join(', ')} are not '
          'emulated; steps run on the host';
      state.notes.add(note);
      state.gaps.add(note);
    }

    // `env:` declared on the workflow, then on the job: both are visible to a
    // step's `${{ env.X }}` and exported to its process.
    final declaredEnv = <String, String>{};
    for (final entry in <MapEntry<String, String>>[
      ...planned.workflowEnv.entries,
      ...planned.job.env.entries,
    ]) {
      declaredEnv[entry.key] = _expandOrKeep(
        entry.value,
        _context(planned, workspace, state: state, declaredEnv: declaredEnv),
      );
    }

    workspace.emit('');
    workspace.emit('▶ ${planned.workflowFile} :: ${planned.label}');

    final jobAdvisory = _resolveContinueOnError(
      planned.job.continueOnError,
      _context(planned, workspace, state: state, declaredEnv: declaredEnv),
    );

    if (planned.job.ifCondition != null) {
      final run = evaluateCondition(
        planned.job.ifCondition!,
        _context(planned, workspace, state: state, declaredEnv: declaredEnv),
        success: !needsFailed,
        failure: needsFailed,
      );
      if (run == false) {
        workspace.emit('  skipped: if ${planned.job.ifCondition!.trim()}');
        stopwatch.stop();
        return JobResult(
          workflowFile: planned.workflowFile,
          jobId: planned.job.id,
          matrix: planned.matrix,
          steps: const <StepResult>[],
          notes: <String>['if: ${planned.job.ifCondition!.trim()} is false'],
          continueOnError: jobAdvisory,
          foreignOs: planned.foreignOs,
          seconds: stopwatch.elapsedMilliseconds / 1000,
        );
      }
      if (run == null) {
        final note = 'if: not evaluated (${planned.job.ifCondition!.trim()})';
        state.notes.add(note);
        state.gaps.add(note);
      }
    }

    await _executeSteps(
      planned.job.steps,
      planned: planned,
      workspace: workspace,
      state: state,
      declaredEnv: declaredEnv,
    );

    _recordJobOutputs(
      planned,
      workspace,
      state: state,
      declaredEnv: declaredEnv,
    );

    stopwatch.stop();
    return JobResult(
      workflowFile: planned.workflowFile,
      jobId: planned.job.id,
      matrix: planned.matrix,
      steps: state.steps,
      notes: state.notes,
      gaps: state.gaps,
      continueOnError: jobAdvisory,
      foreignOs: planned.foreignOs,
      seconds: stopwatch.elapsedMilliseconds / 1000,
    );
  }

  /// Resolves the job's declared `outputs:` and records them for its
  /// dependents.
  ///
  /// Only declared outputs travel: a step's `$GITHUB_OUTPUT` is a step
  /// output, and a job that never names it exposes nothing - the leak that
  /// made every step output look like a job output.
  void _recordJobOutputs(
    PlannedJob planned,
    JobWorkspace workspace, {
    required job_state.JobState state,
    required Map<String, String> declaredEnv,
  }) {
    if (planned.job.outputs.isEmpty) return;
    final context = _context(
      planned,
      workspace,
      state: state,
      declaredEnv: declaredEnv,
    );
    final resolved = <String, String>{};
    for (final entry in planned.job.outputs.entries) {
      try {
        resolved[entry.key] = context.expand(entry.value);
      } on UnsupportedExpression catch (error) {
        final note =
            '${planned.label}: job output ${entry.key} not resolved ($error)';
        state.notes.add(note);
        state.gaps.add(note);
      }
    }
    if (resolved.isEmpty) return;
    // Matrix combinations share one job id; GitHub merges their outputs, a
    // later combination winning a duplicate name. Workflows do not merge:
    // the key carries the workflow file.
    final key = (planned.workflowFile, planned.job.id);
    _jobOutputs[key] = <String, String>{...?_jobOutputs[key], ...resolved};
  }

  /// The maximum composite-action / reusable-workflow nesting depth.
  static const int maxActionDepth = 5;

  /// Builds the expression context for one step, reading the job's live env and
  /// step outputs plus the composite action's inputs and path.
  ExpressionContext _context(
    PlannedJob planned,
    JobWorkspace workspace, {
    required job_state.JobState state,
    required Map<String, String> declaredEnv,
    Map<String, String> inputs = const <String, String>{},
    String? actionPath,
  }) => ExpressionContext(
    repoRoot: workspace.root,
    runnerTemp: workspace.temp,
    baseBranch: baseBranch,
    headBranch: headBranch,
    commit: commit,
    eventName: eventName,
    eventBefore: eventBefore,
    workflowFile: planned.workflowFile,
    matrix: planned.matrix,
    env: <String, String>{...declaredEnv, ...state.jobEnv},
    secrets: _secretsFor(planned),
    inputs: <String, String>{...planned.inputs, ...inputs},
    actionPath: actionPath,
    needsOutputs: _needsOutputsFor(planned),
    stepsOutputs: state.stepOutputs,
  );

  /// The secrets [planned] may read: the run's own set for an ordinary job,
  /// all of it for `secrets: inherit`, and exactly the caller's mapping for a
  /// reusable-workflow callee (an empty map when the caller passed none).
  Map<String, String> _secretsFor(PlannedJob planned) {
    if (planned.job.inheritsSecrets) return secrets;
    final mapping = planned.job.secrets;
    if (mapping == null) return secrets;
    if (mapping.isEmpty) return const <String, String>{};
    final caller = ExpressionContext(
      repoRoot: repoRoot,
      runnerTemp: runnerTemp,
      baseBranch: baseBranch,
      headBranch: headBranch,
      commit: commit,
      eventName: eventName,
      eventBefore: eventBefore,
      workflowFile: planned.workflowFile,
      matrix: planned.matrix,
      env: <String, String>{...planned.workflowEnv, ...planned.job.env},
      secrets: secrets,
      inputs: planned.inputs,
      needsOutputs: _needsOutputsFor(planned),
    );
    return <String, String>{
      for (final entry in mapping.entries)
        entry.key: _expandOrKeep(entry.value, caller),
    };
  }

  /// The expanded `concurrency.group` of [planned], or null when it declares
  /// none. Two in-flight jobs with the same group would run one at a time.
  String? _concurrencyGroup(PlannedJob planned) {
    final raw = planned.job.concurrencyGroup;
    if (raw == null) return null;
    return _expandOrKeep(
      raw,
      ExpressionContext(
        repoRoot: repoRoot,
        runnerTemp: runnerTemp,
        baseBranch: baseBranch,
        headBranch: headBranch,
        commit: commit,
        eventName: eventName,
        eventBefore: eventBefore,
        workflowFile: planned.workflowFile,
        matrix: planned.matrix,
        env: <String, String>{...planned.workflowEnv, ...planned.job.env},
        secrets: _secretsFor(planned),
        inputs: planned.inputs,
        needsOutputs: _needsOutputsFor(planned),
      ),
    );
  }

  /// Runs [steps], expanding local composite actions in place. Returns false
  /// when a non-advisory step failed, so the caller stops too.
  Future<bool> _executeSteps(
    List<CiStep> steps, {
    required PlannedJob planned,
    required JobWorkspace workspace,
    required job_state.JobState state,
    required Map<String, String> declaredEnv,
    String? inheritedWorkingDirectory,
    Map<String, String> inputs = const <String, String>{},
    String? actionPath,
    int depth = 0,
    List<String> actionStack = const <String>[],
    bool inheritedAdvisory = false,
  }) async {
    for (final step in steps) {
      final context = _context(
        planned,
        workspace,
        state: state,
        declaredEnv: declaredEnv,
        inputs: inputs,
        actionPath: actionPath,
      );

      if (step.ifCondition != null) {
        context.unsetSecretsRead.clear();
        final run = evaluateCondition(step.ifCondition!, context);
        if (run == false) {
          // A condition that is false only because a referenced secret is
          // unset is a neutral skip, not a gap: the workflow is correct, this
          // machine just holds no value for it.
          final unset = context.unsetSecretsRead.toList()..sort();
          var secretOnly = false;
          if (unset.isNotEmpty) {
            context.treatUnsetSecretsAsSet = true;
            secretOnly = evaluateCondition(step.ifCondition!, context) == true;
            context.treatUnsetSecretsAsSet = false;
          }
          if (secretOnly) {
            final reason =
                'SKIPPED-SECRET-UNSET: ${unset.map((name) => 'secrets.$name').join(', ')}';
            workspace.emit('  - ${step.name} ($reason)');
            state.steps.add(
              StepResult(
                name: step.name,
                seconds: 0,
                exitCode: null,
                skippedReason: reason,
              ),
            );
            continue;
          }
          workspace.emit(
            '  - ${step.name} (skipped: ${step.ifCondition!.trim()})',
          );
          continue;
        }
        if (run == null) {
          final note =
              '${step.name}: `if:` not evaluated (${step.ifCondition!.trim()})';
          state.notes.add(note);
          state.gaps.add(note);
        }
      }

      if (step.uses != null && step.uses!.startsWith('./')) {
        final ok = await _runLocalAction(
          step,
          planned: planned,
          workspace: workspace,
          state: state,
          declaredEnv: declaredEnv,
          callerContext: context,
          callerWorkingDirectory: inheritedWorkingDirectory,
          inputs: inputs,
          depth: depth,
          actionStack: actionStack,
          inheritedAdvisory: inheritedAdvisory,
        );
        if (!ok) return false;
        continue;
      }

      if (step.isToolchainAction) {
        final command = step.toolchainCommand;
        if (command == null) continue;
        if (!hasExecutable(command)) {
          final note =
              '${step.name}: required toolchain `$command` is not installed on this host';
          state.notes.add(note);
          workspace.emit('  ✗ $note');
          state.steps.add(
            StepResult(name: step.name, seconds: 0, exitCode: 127),
          );
          return false;
        }
        // The tool is present, so the action is satisfied cleanly.
        continue;
      }
      if (step.isCacheAction) {
        // A local run has no cache to restore; this is a documented no-op,
        // not a gap that would colour the job PARTIAL.
        state.notes.add('${step.name}: `${step.uses}` is a no-op locally');
        continue;
      }
      if (step.isUploadArtifact) {
        final staged = _stageArtifact(
          step,
          context,
          state.notes,
          state.gaps,
          root: workspace.root,
        );
        state.steps.add(
          StepResult(name: step.name, seconds: 0, exitCode: staged ? 0 : 1),
        );
        if (!staged) return false;
        continue;
      }
      if (step.isDownloadArtifact) {
        final restored = _restoreArtifact(
          step,
          context,
          state.notes,
          state.gaps,
          cwd: workspace.root,
        );
        state.steps.add(
          StepResult(name: step.name, seconds: 0, exitCode: restored ? 0 : 1),
        );
        if (!restored) return false;
        continue;
      }
      if (step.isUnsupportedAction) {
        state.notes.add('${step.name}: `${step.uses}` cannot run locally');
        state.gaps.add('${step.name}: `${step.uses}` cannot run locally');
        continue;
      }
      if (!step.isRunnable) continue;

      String script;
      String? workingDirectory;
      Map<String, String> stepEnv;
      try {
        script = context.expand(step.run!);
        workingDirectory = step.workingDirectory == null
            ? null
            : context.expand(step.workingDirectory!);
        stepEnv = context.expandAll(step.env);
      } on UnsupportedExpression catch (error) {
        state.notes.add('${step.name}: skipped ($error)');
        state.gaps.add('${step.name}: skipped ($error)');
        state.steps.add(
          StepResult(
            name: step.name,
            seconds: 0,
            exitCode: null,
            skippedReason: error.toString(),
          ),
        );
        continue;
      }

      final shell = step.shell;
      if (shell != null && shell != 'bash' && shell != 'sh') {
        final note = '${step.name}: shell `$shell` cannot run locally';
        state.notes.add(note);
        state.gaps.add(note);
        state.steps.add(
          StepResult(
            name: step.name,
            seconds: 0,
            exitCode: null,
            skippedReason: note,
          ),
        );
        continue;
      }

      final outputFile = File(p.join(workspace.temp.path, 'github_output'));
      final envFile = File(p.join(workspace.temp.path, 'github_env'));
      final pathFile = File(p.join(workspace.temp.path, 'github_path'));
      outputFile.writeAsStringSync('');
      envFile.writeAsStringSync('');
      pathFile.writeAsStringSync('');

      final cwd = workingDirectory == null
          ? (inheritedWorkingDirectory ?? workspace.root)
          : p.normalize(
              p.join(
                inheritedWorkingDirectory ?? workspace.root,
                workingDirectory,
              ),
            );
      if (!inside(workspace.root, cwd)) {
        throw CiConfigError(
          'working-directory escapes the workspace: $workingDirectory',
        );
      }

      final result = await _runStep(
        job: planned.label,
        name: step.name,
        script: script,
        cwd: cwd,
        shell: shell,
        advisory:
            inheritedAdvisory ||
            _resolveContinueOnError(step.continueOnError, context),
        timeout: stepTimeoutSeconds,
        testTimeout: _testTimeoutFor(planned),
        env: <String, String>{
          ...declaredEnv,
          ...state.jobEnv,
          ...stepEnv,
          // Composite action inputs reach the process as INPUT_<NAME>, the
          // way a JavaScript or composite action reads them.
          if (actionPath != null)
            for (final entry in inputs.entries)
              'INPUT_${entry.key.toUpperCase().replaceAll('-', '_')}':
                  entry.value,
          'GITHUB_OUTPUT': outputFile.path,
          'GITHUB_ENV': envFile.path,
          'GITHUB_PATH': pathFile.path,
          // Steps that publish a directory keep it for the rest of the job, the
          // way GitHub applies the appended lines before the next step.
          if (state.jobPath.isNotEmpty)
            'PATH': <String>[
              ...state.jobPath,
              Platform.environment['PATH'] ?? '/usr/bin:/bin',
            ].join(':'),
          'RUNNER_TEMP': workspace.temp.path,
          'GITHUB_ACTIONS': 'true',
          'CI': 'true',
          // The job's workflow was written for another OS and runs here
          // anyway: a tool that knows it (zci coverage) can grade honestly
          // instead of reporting a calibration mismatch as a regression.
          if (planned.foreignOs != null) 'ZCI_OFF_PLATFORM': planned.foreignOs!,
        },
      );
      state.steps.add(result);

      final stepOutput = job_state.parseKeyValues(
        outputFile.readAsStringSync(),
      );
      final stepId = step.id;
      if (stepId != null) {
        state.stepOutputs[stepId] = <String, String>{
          ...?state.stepOutputs[stepId],
          ...stepOutput,
        };
      }
      state.jobEnv = <String, String>{
        ...state.jobEnv,
        ...job_state.parseKeyValues(envFile.readAsStringSync()),
      };
      // `$GITHUB_PATH` is how a workflow makes a tool reachable — the shape
      // `dart pub global activate zorphy` followed by `echo "$HOME/.pub-cache/bin"
      // >> "$GITHUB_PATH"` then `zorphy build` appears in every repo's golden
      // job. Without the file, that append targets an empty path and the step
      // dies with `: No such file or directory`, a failure that exists only in
      // this simulator (zuraffa_core's `golden` job).
      for (final line in pathFile.readAsStringSync().split('\n')) {
        final directory = line.trim();
        if (directory.isEmpty) continue;
        state.jobPath.insert(0, directory);
      }

      if (!result.passed) {
        workspace.emit(
          '  ✗ ${step.name} (exit ${result.exitCode}, ${job_state.formatStepDuration(result.seconds)})',
        );
        if (result.timedOutTests > 0) {
          state.notes.add(
            '${result.timedOutTests} test(s) hit the per-test timeout, '
            'not an assertion failure',
          );
        }
        if (planned.foreignOs != null && result.calibrations.isNotEmpty) {
          state.notes.add(
            'off-platform (calibrated for '
            '${normalizeOsName(planned.foreignOs!)}): '
            '${result.calibrations.join('; ')}',
          );
        }
        if (result.advisory) {
          state.notes.add('${step.name}: failed with continue-on-error');
          continue;
        }
        return false;
      }
      workspace.emit(
        '  ✓ ${step.name} (${job_state.formatStepDuration(result.seconds)})',
      );
    }
    return true;
  }

  /// Expands one `uses: ./.github/actions/...` step.
  Future<bool> _runLocalAction(
    CiStep step, {
    required PlannedJob planned,
    required JobWorkspace workspace,
    required job_state.JobState state,
    required Map<String, String> declaredEnv,
    required ExpressionContext callerContext,
    required Map<String, String> inputs,
    required int depth,
    required List<String> actionStack,
    required bool inheritedAdvisory,
    String? callerWorkingDirectory,
  }) async {
    final uses = step.uses!;
    final action = loadCompositeAction(workspace.root, uses);
    if (action == null) {
      final note =
          '${step.name}: `$uses` is a local non-composite action, cannot run locally';
      state.notes.add(note);
      state.gaps.add(note);
      return true;
    }
    if (depth >= maxActionDepth) {
      throw CiConfigError(
        'composite action nesting exceeds $maxActionDepth: '
        '${<String>[...actionStack, action.directory].join(' -> ')}',
      );
    }
    if (actionStack.contains(action.directory)) {
      throw CiConfigError(
        'composite action cycle: '
        '${<String>[...actionStack, action.directory].join(' -> ')}',
      );
    }

    final merged = <String, String>{};
    for (final entry in action.inputs.entries) {
      final supplied = step.withInputs[entry.key];
      merged[entry.key] = supplied == null
          ? entry.value
          : _expandOrKeep(supplied, callerContext);
    }
    for (final entry in step.withInputs.entries) {
      merged.putIfAbsent(
        entry.key,
        () => _expandOrKeep(entry.value, callerContext),
      );
    }

    final advisory =
        inheritedAdvisory ||
        _resolveContinueOnError(step.continueOnError, callerContext);
    final resolvedWorkingDirectory = step.workingDirectory == null
        ? callerWorkingDirectory
        : p.normalize(
            p.join(
              callerWorkingDirectory ?? workspace.root,
              _expandOrKeep(step.workingDirectory!, callerContext),
            ),
          );
    if (resolvedWorkingDirectory != null &&
        !inside(workspace.root, resolvedWorkingDirectory)) {
      throw CiConfigError(
        'working-directory escapes the workspace: '
        '${step.workingDirectory}',
      );
    }

    final ok = await _executeSteps(
      action.steps,
      planned: planned,
      workspace: workspace,
      state: state,
      declaredEnv: declaredEnv,
      inheritedWorkingDirectory: resolvedWorkingDirectory,
      inputs: merged,
      actionPath: action.directory,
      depth: depth + 1,
      actionStack: <String>[...actionStack, action.directory],
      inheritedAdvisory: advisory,
    );

    if (action.outputs.isNotEmpty) {
      final outputContext = _context(
        planned,
        workspace,
        state: state,
        declaredEnv: declaredEnv,
        inputs: merged,
        actionPath: action.directory,
      );
      final resolved = <String, String>{
        for (final entry in action.outputs.entries)
          entry.key: _expandOrKeep(entry.value, outputContext),
      };
      if (step.id != null) {
        state.stepOutputs[step.id!] = <String, String>{
          ...?state.stepOutputs[step.id!],
          ...resolved,
        };
      }
    }

    return ok || advisory;
  }

  Future<StepResult> _runStep({
    required String job,
    required String name,
    required String script,
    required String cwd,
    required Map<String, String> env,
    String? shell,
    bool advisory = false,
    int? timeout,
    int? testTimeout,
  }) async {
    progress?.stepStarted(job, name);
    final result =
        await StepProcess(
          runnerTemp: runnerTemp,
          masker: masker,
          emit: _emit,
          verbose: verbose,
          allowClean: allowClean,
          testConcurrency: testConcurrency,
          testTimeout: testTimeout == null ? null : '${testTimeout}s',
          idleTimeoutSeconds: idleTimeoutSeconds,
          // Progress reads the same stream the recorded output does, but splits
          // its records on `\r` too: a test runner's counters arrive that way.
          onRecord: progress?.record,
          heartbeatInterval: progress?.heartbeatInterval,
          heartbeatSampleWindow:
              progress?.heartbeatSampleWindow ?? const Duration(seconds: 1),
          onHeartbeat: progress == null
              ? null
              : (beat) => progress!.heartbeat(
                  silence: beat.silence,
                  cpuBefore: beat.cpuBefore,
                  cpuAfter: beat.cpuAfter,
                ),
        ).run(
          name: name,
          script: script,
          cwd: cwd,
          env: env,
          shell: shell,
          advisory: advisory,
          timeout: timeout,
        );
    progress?.stepFinished(job, name, passed: result.passed);
    return result;
  }

  /// The process group of [processId], or null when `ps` cannot say.
  static int? processGroupId(int processId) => processGroupOf(processId);

  /// [candidate] when it is safe to signal as a group, else null.
  static int? safeSignalGroup(int candidate, int? ownGroup) =>
      safeSignalTarget(candidate, ownGroup);

  /// Resolves a `continue-on-error:` value against [context]: the YAML boolean,
  /// a quoted `'true'`, or an expression expanded per matrix combination. An
  /// unparseable or unknown value is not advisory, so a failure still blocks.
  static bool _resolveContinueOnError(String? raw, ExpressionContext context) {
    if (raw == null) return false;
    return evaluateCondition(raw, context) ?? false;
  }

  /// Stages an `actions/upload-artifact` step. Returns false only when the step
  /// names files and none exist, which is the failure GitHub reports too.
  bool _stageArtifact(
    CiStep step,
    ExpressionContext context,
    List<String> notes,
    List<String> gaps, {
    required String root,
  }) {
    final name = _expandOrKeep(step.withInputs['name'] ?? 'artifact', context);
    final path = _expandOrKeep(step.withInputs['path'] ?? '', context);
    final staged = artifacts.upload(
      name: name,
      paths: path.split('\n'),
      repoRoot: root,
    );
    if (staged.isEmpty) {
      notes.add('${step.name}: nothing to upload for "$name"');
      gaps.add('${step.name}: nothing to upload for "$name"');
      return false;
    }
    notes.add('${step.name}: staged ${staged.length} file(s) as "$name"');
    return true;
  }

  /// Restores an `actions/download-artifact` step into its `path:`.
  bool _restoreArtifact(
    CiStep step,
    ExpressionContext context,
    List<String> notes,
    List<String> gaps, {
    required String cwd,
  }) {
    final name = step.withInputs['name'];
    final pattern = step.withInputs['pattern'];
    final destination = _expandOrKeep(step.withInputs['path'] ?? '.', context);
    final restored = artifacts.download(
      repoRoot: cwd,
      destination: destination,
      name: name == null ? null : _expandOrKeep(name, context),
      pattern: pattern == null ? null : _expandOrKeep(pattern, context),
    );
    if (restored.isEmpty) {
      notes.add('${step.name}: no artifact matched');
      gaps.add('${step.name}: no artifact matched');
      return false;
    }
    notes.add(
      '${step.name}: restored ${restored.length} artifact(s) into $destination',
    );
    return true;
  }

  /// Expands [value], keeping it verbatim when it names a context this run
  /// cannot supply: an `env:` entry is not the place to fail a whole job.
  String _expandOrKeep(String value, ExpressionContext context) {
    try {
      return context.expand(value);
    } on UnsupportedExpression {
      return value;
    }
  }

  void _emit(String line) => onEvent?.call(line);

  static String formatStepDuration(double seconds) =>
      job_state.formatStepDuration(seconds);
}
