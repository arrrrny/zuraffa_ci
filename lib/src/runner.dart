/// Executes a [WorkflowPlan] on the machine this is running on.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'actions.dart';
import 'artifacts.dart';
import 'cleanup.dart';
import 'expression.dart';
import 'model.dart';
import 'plan.dart';
import 'script_guard.dart';
import 'secrets.dart';
import 'workspace.dart';

/// The verdict for one step.
class StepResult {
  StepResult({
    required this.name,
    required this.seconds,
    required this.exitCode,
    this.output = const <String>[],
    this.skippedReason,
    this.timedOut = false,
    this.hung = false,
    this.advisory = false,
  });

  final String name;
  final double seconds;
  final int? exitCode;
  final List<String> output;
  final String? skippedReason;

  /// True when the step failed under `continue-on-error: true`: the failure is
  /// recorded honestly but does not fail the job.
  final bool advisory;

  /// True when the step was killed for exceeding the run's step timeout. The
  /// exit code is then non-zero, so the job fails — a timeout is not a pass.
  final bool timedOut;

  /// True when the step was killed by the idle watchdog: it stopped producing
  /// output for the idle window. The run is inconclusive (exit 4), because a
  /// silent process may be hung or may be waiting on something the local
  /// runner cannot supply.
  final bool hung;

  bool get ran => exitCode != null;
  bool get passed => exitCode == 0;
}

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

/// Mutable state of one job's execution, shared with its composite actions.
class _JobState {
  final List<StepResult> steps = <StepResult>[];
  final List<String> notes = <String>[];
  final List<String> gaps = <String>[];
  Map<String, String> jobEnv = <String, String>{};

  /// Directories a step published through `$GITHUB_PATH`, newest first.
  final List<String> jobPath = <String>[];

  /// Step outputs, scoped to the job the way GitHub scopes them.
  final Map<String, Map<String, String>> stepOutputs =
      <String, Map<String, String>>{};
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
    this.onEvent,
    this.hasExecutable = defaultHasExecutable,
    this.secrets = const <String, String>{},
    SecretMasker? masker,
    this.allowClean = false,
    this.testConcurrency,
  }) : masker = masker ?? SecretMasker(secrets.values);

  /// When true, a `flutter clean` / `pub cache clean` line runs as written.
  /// Off by default: the cache is the host's, and wiping it only slows the
  /// next run.
  final bool allowClean;

  /// Cap applied to a bare `dart test` / `flutter test` in a step. Null leaves
  /// the workflow's own command unchanged.
  final int? testConcurrency;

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

  final void Function(String line)? onEvent;

  final Map<String, Map<String, String>> _jobOutputs =
      <String, Map<String, String>>{};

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
    final remaining = <String, int>{};
    for (final planned in plan.jobs) {
      remaining[planned.job.id] = (remaining[planned.job.id] ?? 0) + 1;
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

    final failures = <(Object, StackTrace)>[];

    void start(PlannedJob planned) {
      late Future<void> tracked;
      tracked = _runInWorkspace(
        planned,
        worktrees,
        isolate,
        needsFailed:
            planned.job.needs.any((need) => _needsUnsatisfied(need, results)),
      ).then((result) {
        completed.add(result);
        running.remove(tracked);
      }, onError: (Object error, StackTrace stack) {
        failures.add((error, stack));
        running.remove(tracked);
      });
      running.add(tracked);
    }

    // A thrown job is kept until its siblings finish: the finally disposes the
    // worktrees, which still-running jobs are using.
    var stopping = false;
    try {
      while (pending.isNotEmpty || running.isNotEmpty) {
        // A free slot is filled by the next ready job, not by the next wave:
        // a fast branch never waits for a slow sibling it does not need.
        if (!stopping) {
          for (final planned in List<PlannedJob>.of(pending)) {
            if (running.length >= parallelism) break;
            final needsFailed = planned.job.needs
                .any((need) => _needsUnsatisfied(need, results));
            if (needsFailed && !_runsDespiteFailedNeeds(planned)) {
              _emit('  ${planned.label}: SKIP (a `needs` job failed)');
              _skipped.add(planned.job.id);
              pending.remove(planned);
              remaining[planned.job.id] = remaining[planned.job.id]! - 1;
              continue;
            }
            // `remaining` counts pending and running combinations alike, so a
            // need that was filtered out of this run (0) does not block.
            if (planned.job.needs.any((need) => (remaining[need] ?? 0) > 0)) {
              continue;
            }
            pending.remove(planned);
            start(planned);
          }
        }

        if (completed.isEmpty) {
          if (running.isEmpty) break;
          await Future.any(running);
        }
        while (completed.isNotEmpty) {
          final result = completed.removeAt(0);
          results.add(result);
          remaining[result.jobId] = remaining[result.jobId]! - 1;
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
  final Set<String> _skipped = <String>{};

  /// True when [need] did not finish in a state that lets a dependent run by
  /// default: a blocking failure, a job skipped by its own `if:`, or a job
  /// skipped because one of its own needs failed. GitHub skips every job that
  /// needs a skipped job unless the dependent has a conditional.
  bool _needsUnsatisfied(String need, List<JobResult> results) =>
      _skipped.contains(need) ||
      results.any(
        (result) =>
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
      needsOutputs: _jobOutputs,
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
    final key = JobWorktrees.slug(planned.label);
    final temp = Directory(p.join(runnerTemp.path, 'jobs', key))
      ..createSync(recursive: true);
    String root = repoRoot;
    Directory? worktree;
    if (isolate) {
      final checkout = worktrees.checkout(planned.label);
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
                  'natively on ${Platform.operatingSystem} (--run-off-platform)',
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
    final state = _JobState();
    state.notes.addAll(extraNotes);
    if (planned.job.container != null) {
      final note = 'container: ${planned.job.container} is not emulated; '
          'steps run on the host';
      state.notes.add(note);
      state.gaps.add(note);
    }
    if (planned.job.services.isNotEmpty) {
      final note = 'services: ${planned.job.services.keys.join(', ')} are not '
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
    required _JobState state,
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
    // later combination winning a duplicate name.
    _jobOutputs[planned.job.id] = <String, String>{
      ...?_jobOutputs[planned.job.id],
      ...resolved,
    };
  }

  /// The maximum composite-action / reusable-workflow nesting depth.
  static const int maxActionDepth = 5;

  /// Builds the expression context for one step, reading the job's live env and
  /// step outputs plus the composite action's inputs and path.
  ExpressionContext _context(
    PlannedJob planned,
    JobWorkspace workspace, {
    required _JobState state,
    required Map<String, String> declaredEnv,
    Map<String, String> inputs = const <String, String>{},
    String? actionPath,
  }) =>
      ExpressionContext(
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
        secrets: secrets,
        inputs: <String, String>{...planned.inputs, ...inputs},
        actionPath: actionPath,
        needsOutputs: _jobOutputs,
        stepsOutputs: state.stepOutputs,
      );

  /// Runs [steps], expanding local composite actions in place. Returns false
  /// when a non-advisory step failed, so the caller stops too.
  Future<bool> _executeSteps(
    List<CiStep> steps, {
    required PlannedJob planned,
    required JobWorkspace workspace,
    required _JobState state,
    required Map<String, String> declaredEnv,
    String? inheritedWorkingDirectory,
    Map<String, String> inputs = const <String, String>{},
    String? actionPath,
    int depth = 0,
    List<String> actionStack = const <String>[],
    bool inheritedAdvisory = false,
  }) async {
    for (final step in steps) {
      final context = _context(planned, workspace,
          state: state,
          declaredEnv: declaredEnv,
          inputs: inputs,
          actionPath: actionPath);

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
          : p.normalize(p.join(
              inheritedWorkingDirectory ?? workspace.root, workingDirectory));
      if (!_inside(workspace.root, cwd)) {
        throw CiConfigError(
            'working-directory escapes the workspace: $workingDirectory');
      }

      final result = await _runStep(
        name: step.name,
        script: script,
        cwd: cwd,
        shell: shell,
        advisory: inheritedAdvisory ||
            _resolveContinueOnError(step.continueOnError, context),
        timeout: stepTimeoutSeconds,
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
        },
      );
      state.steps.add(result);

      final stepOutput = _parseKeyValues(outputFile.readAsStringSync());
      final stepId = step.id;
      if (stepId != null) {
        state.stepOutputs[stepId] = <String, String>{
          ...?state.stepOutputs[stepId],
          ...stepOutput,
        };
      }
      state.jobEnv = <String, String>{
        ...state.jobEnv,
        ..._parseKeyValues(envFile.readAsStringSync()),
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
          '  ✗ ${step.name} (exit ${result.exitCode}, ${_duration(result.seconds)})',
        );
        if (result.advisory) {
          state.notes.add('${step.name}: failed with continue-on-error');
          continue;
        }
        return false;
      }
      workspace.emit('  ✓ ${step.name} (${_duration(result.seconds)})');
    }
    return true;
  }

  /// Expands one `uses: ./.github/actions/...` step.
  Future<bool> _runLocalAction(
    CiStep step, {
    required PlannedJob planned,
    required JobWorkspace workspace,
    required _JobState state,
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
          entry.key, () => _expandOrKeep(entry.value, callerContext));
    }

    final advisory = inheritedAdvisory ||
        _resolveContinueOnError(step.continueOnError, callerContext);
    final resolvedWorkingDirectory = step.workingDirectory == null
        ? callerWorkingDirectory
        : p.normalize(p.join(callerWorkingDirectory ?? workspace.root,
            _expandOrKeep(step.workingDirectory!, callerContext)));
    if (resolvedWorkingDirectory != null &&
        !_inside(workspace.root, resolvedWorkingDirectory)) {
      throw CiConfigError('working-directory escapes the workspace: '
          '${step.workingDirectory}');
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
    required String name,
    required String script,
    required String cwd,
    required Map<String, String> env,
    String? shell,
    bool advisory = false,
    int? timeout,
  }) async {
    final shellExecutable = shell == 'sh' ? 'sh' : 'bash';
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final scriptFile = File(p.join(runnerTemp.path, 'step_$stamp.sh'));
    final guard =
        interceptDestructiveCacheCommands(script, allowClean: allowClean);
    for (final command in guard.skipped) {
      _emit('[zuraffa_ci] SKIPPED-DESTRUCTIVE-CACHE-CMD: '
          '${masker.mask(command)}');
    }
    final effectiveScript = testConcurrency == null
        ? guard.script
        : applyTestConcurrency(guard.script, testConcurrency!);
    // GitHub's `sh` shell is `sh -e {0}`: POSIX sh does not define `pipefail`,
    // and a pipeline's status is its last command's there. Bash keeps
    // `-eo pipefail`, matching GitHub's bash shell.
    scriptFile.writeAsStringSync(
      shellExecutable == 'sh'
          ? 'set -e\n$effectiveScript\n'
          : 'set -eo pipefail\n$effectiveScript\n',
    );

    final shellArgs = shellExecutable == 'bash'
        ? <String>['--noprofile', '--norc', scriptFile.path]
        : <String>[scriptFile.path];

    // A step inherits the runner's environment, but never the variables that
    // carry secrets: a workflow reads a secret through `${{ secrets.X }}`,
    // not by finding LOCAL_CI_SECRET_X in its shell.
    final processEnvironment = <String, String>{
      ...withoutLocalCiSecrets(Platform.environment),
      ...env,
    };

    // Every step runs in its own process group, so a kill reaches the whole
    // tree (a hung `dart test` under bash, the mutant runner under that).
    // `setsid` is the direct way on Linux; elsewhere a tiny bash wrapper
    // enables job control and reports the group leader's pid.
    final pidFile = File(p.join(runnerTemp.path, 'step_pgid_$stamp'));
    final Process process;
    if (_hasSetsid) {
      process = await Process.start(
        'setsid',
        <String>[shellExecutable, ...shellArgs],
        workingDirectory: cwd,
        environment: processEnvironment,
        includeParentEnvironment: false,
        runInShell: false,
      );
    } else {
      final wrapper = File(p.join(runnerTemp.path, 'step_group_$stamp.sh'));
      wrapper.writeAsStringSync(
        '#!/bin/bash\n'
        'set -m\n'
        'pidfile="\$1"; shift\n'
        '"\$@" &\n'
        'child=\$!\n'
        'set +m\n'
        'echo "\$child" > "\$pidfile"\n'
        'wait "\$child"\n',
      );
      process = await Process.start(
        'bash',
        <String>[wrapper.path, pidFile.path, shellExecutable, ...shellArgs],
        workingDirectory: cwd,
        environment: processEnvironment,
        includeParentEnvironment: false,
        runInShell: false,
      );
    }

    final cleanup = CleanupRegistry.instance;
    // An abort must take the step's whole tree with it. The group is resolved
    // at abort time (the wrapper's pid file lands just after the spawn) and is
    // never signalled when it is the runner's own.
    void abortStep() {
      final own = processGroupId(pid);
      var group = _hasSetsid ? process.pid : null;
      if (!_hasSetsid) {
        // The wrapper writes the step's group-leader pid just after the spawn.
        // A SIGINT in that window would leave `group` null and signal only the
        // wrapper, whose `set -m` step sits in its own group and would be
        // orphaned. Wait for the pid file, bounded.
        for (var attempt = 0;
            attempt < 10 && !pidFile.existsSync();
            attempt++) {
          sleep(const Duration(milliseconds: 20));
        }
        if (pidFile.existsSync()) {
          group = int.tryParse(pidFile.readAsStringSync().trim()) ?? group;
        }
      }
      final target = group == null ? null : safeSignalGroup(group, own);
      if (target != null) {
        _signalGroup(target, 'TERM');
        _signalGroup(target, 'KILL');
      } else {
        process.kill(ProcessSignal.sigterm);
        process.kill(ProcessSignal.sigkill);
      }
    }

    cleanup.register(abortStep);
    try {
      final stopwatch = Stopwatch()..start();
      final activity = Stopwatch()..start();
      final lines = <String>[
        for (final command in guard.skipped)
          '[zuraffa_ci] SKIPPED-DESTRUCTIVE-CACHE-CMD: ${masker.mask(command)}',
      ];

      Future<void> pump(Stream<List<int>> stream) async {
        // Line-buffered so a secret split across two stream chunks is still
        // masked as one value, and so a partial line is not recorded twice.
        final buffer = StringBuffer();
        void record(String line) {
          final masked = masker.mask(line);
          lines.add(masked);
          if (verbose) _emit('    │ $masked');
        }

        await for (final chunk
            in stream.transform(const Utf8Decoder(allowMalformed: true))) {
          activity.reset();
          buffer.write(chunk);
          var text = buffer.toString();
          var newline = text.indexOf('\n');
          while (newline != -1) {
            record(text.substring(0, newline));
            text = text.substring(newline + 1);
            newline = text.indexOf('\n');
          }
          buffer
            ..clear()
            ..write(text);
        }
        final remainder = buffer.toString();
        if (remainder.isNotEmpty) record(remainder);
      }

      final drained = Future.wait(<Future<void>>[
        pump(process.stdout),
        pump(process.stderr),
      ]).then((_) => process.exitCode);
      final finished = Completer<void>();
      // The watchdog only needs to know the step ended. An error from the
      // pump is kept for the `drained` await below: attaching an error handler
      // here stops it from surfacing as an unhandled async error too.
      unawaited(drained.then(
        (_) => finished.complete(),
        onError: (Object _, StackTrace __) {
          if (!finished.isCompleted) finished.complete();
        },
      ));

      final idle = idleTimeoutSeconds ?? defaultIdleTimeoutSeconds;
      final hard = timeout ?? defaultStepTimeoutSeconds;
      final killed = Completer<String>();
      final watchdog =
          Timer.periodic(const Duration(milliseconds: 100), (timer) {
        if (finished.isCompleted) {
          timer.cancel();
          return;
        }
        final idleExpired =
            idle > 0 && activity.elapsed >= Duration(seconds: idle);
        final hardExpired = stopwatch.elapsed >= Duration(seconds: hard);
        if (idleExpired || hardExpired) {
          timer.cancel();
          if (!killed.isCompleted) {
            killed.complete(idleExpired ? 'idle' : 'hard');
          }
        }
      });

      // The watchdog is armed before the first await, so it can actually
      // preempt: awaiting the drained stream first would let a hung step run
      // forever and then be "checked" against a bound that had already expired.
      final Object outcome;
      try {
        outcome = await Future.any<Object>(<Future<Object>>[
          drained,
          killed.future,
        ]);
      } finally {
        // A pump error (a broken pipe, an undecodable chunk) throws out of the
        // await above; without the finally the 100ms watchdog timer would keep
        // firing for the rest of the run.
        watchdog.cancel();
      }

      int exitCode;
      var timedOut = false;
      var hung = false;
      if (outcome is String) {
        // The wrapper writes the group leader's pid just after the spawn; the
        // watchdog fires seconds later, but read with a short grace anyway.
        var pgid = process.pid;
        if (!_hasSetsid) {
          for (var attempt = 0; attempt < 100; attempt++) {
            if (pidFile.existsSync()) break;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          if (pidFile.existsSync()) {
            pgid = int.tryParse(pidFile.readAsStringSync().trim()) ?? pgid;
          }
        }
        if (outcome == 'idle') {
          hung = true;
          lines.add('idle for ${idle}s - killed the process group');
          _emit('    │ step was idle for ${idle}s - killing its process group');
        } else {
          timedOut = true;
          lines.add('timed out after ${hard}s');
          _emit('    │ step exceeded ${hard}s - killing its process group');
        }
        // Never signal a group that is this runner's own: the macOS wrapper
        // shares zci's process group, so a missing pid file would otherwise
        // make `kill -KILL -- -$pgid` kill zci and its parent shell.
        final target = safeSignalGroup(pgid, processGroupId(pid));
        void signal(String name) {
          if (target != null) {
            _signalGroup(target, name);
          } else if (name == 'KILL') {
            process.kill(ProcessSignal.sigkill);
          } else {
            process.kill(ProcessSignal.sigterm);
          }
        }

        signal('TERM');
        try {
          exitCode = await drained.timeout(const Duration(seconds: 5));
        } on TimeoutException {
          // Escalate after the grace period: a process that ignores SIGTERM
          // must not outlive the step.
          signal('KILL');
          try {
            exitCode = await drained.timeout(const Duration(seconds: 5));
          } on TimeoutException {
            exitCode = 124;
          }
        }
      } else {
        exitCode = outcome as int;
      }
      stopwatch.stop();

      return StepResult(
        name: name,
        seconds: stopwatch.elapsedMilliseconds / 1000,
        exitCode: exitCode,
        output: lines,
        timedOut: timedOut,
        hung: hung,
        advisory: advisory && exitCode != 0,
      );
    } finally {
      cleanup.unregister(abortStep);
    }
  }

  /// True when this host has `setsid`, which puts a step in its own session
  /// and process group in one call.
  static bool get _hasSetsid {
    _setsidAvailable ??= () {
      try {
        final probe = Platform.isWindows ? 'where' : 'which';
        return Process.runSync(probe, <String>['setsid']).exitCode == 0;
      } on ProcessException {
        return false;
      }
    }();
    return _setsidAvailable!;
  }

  static bool? _setsidAvailable;

  /// The process group of [processId], or null when `ps` cannot say.
  static int? processGroupId(int processId) {
    try {
      final result = Process.runSync(
        'ps',
        <String>['-o', 'pgid=', '-p', '$processId'],
      );
      if (result.exitCode != 0) return null;
      return int.tryParse(result.stdout.toString().trim());
    } on ProcessException {
      return null;
    }
  }

  /// [candidate] when it is safe to signal as a group, else null.
  ///
  /// A group id is only signalled when it is known and is not the runner's
  /// own: `kill -- -$pgid` on zci's group would kill zci and the shell that
  /// launched it. An unverifiable group (no `ps`) is refused for the same
  /// reason - the caller then signals the single child process instead.
  static int? safeSignalGroup(int candidate, int? ownGroup) {
    if (candidate <= 0) return null;
    if (ownGroup == null || candidate == ownGroup) return null;
    return candidate;
  }

  /// Signals a whole process group. The bash builtin is used because a
  /// negative pid is a group id and the builtin accepts `--` to end options.
  static void _signalGroup(int pgid, String signal) {
    try {
      Process.runSync(
        'bash',
        <String>['-c', 'kill -$signal -- -$pgid 2>/dev/null || true'],
      );
    } on ProcessException {
      // No bash: the step's own tree is already gone with the runner.
    }
  }

  /// Evaluates an `if:` expression: `always()`, `success()`, `failure()`,
  /// `cancelled()`, `contains()`, `startsWith()`, `endsWith()`, `&&`, `||`,
  /// `!`, `==`, `!=` and parentheses, with the same context expansion the
  /// steps use.
  ///
  /// Returns null when the condition is outside that subset or reads a context
  /// this run cannot supply, so the caller runs the step and records a gap
  /// rather than guessing a verdict.
  static bool? evaluateCondition(
    String raw,
    ExpressionContext context, {
    bool success = true,
    bool failure = false,
    bool cancelled = false,
  }) {
    var expression = raw.trim();
    final wrapped = RegExp(
      r'^\$\{\{(.*)\}\}$',
      dotAll: true,
    ).firstMatch(expression);
    if (wrapped != null) expression = wrapped.group(1)!.trim();

    try {
      final parser = _ConditionParser(
        _tokenizeCondition(expression),
        context,
        success: success,
        failure: failure,
        cancelled: cancelled,
      );
      final value = parser.parseOr();
      if (!parser.atEnd) return null;
      return _truthy(value);
    } on _UnknownCondition {
      return null;
    } on FormatException {
      return null;
    }
  }

  /// Resolves a `continue-on-error:` value against [context]: the YAML boolean,
  /// a quoted `'true'`, or an expression expanded per matrix combination. An
  /// unparseable or unknown value is not advisory, so a failure still blocks.
  static bool _resolveContinueOnError(
    String? raw,
    ExpressionContext context,
  ) {
    if (raw == null) return false;
    return evaluateCondition(raw, context) ?? false;
  }

  /// Reads the `KEY=VALUE` lines GitHub writes to `$GITHUB_OUTPUT` /
  /// `$GITHUB_ENV`. The heredoc form (`KEY<<DELIM`) is supported too.
  static Map<String, String> _parseKeyValues(String contents) {
    final values = <String, String>{};
    final lines = const LineSplitter().convert(contents);
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.isEmpty) continue;
      final heredoc =
          RegExp(r'^([A-Za-z_][A-Za-z0-9_]*?)<<(.+)$').firstMatch(line);
      if (heredoc != null) {
        final key = heredoc.group(1)!;
        final delimiter = heredoc.group(2)!;
        final buffer = <String>[];
        i += 1;
        while (i < lines.length && lines[i] != delimiter) {
          buffer.add(lines[i]);
          i += 1;
        }
        values[key] = buffer.join('\n');
        continue;
      }
      final eq = line.indexOf('=');
      if (eq > 0) values[line.substring(0, eq)] = line.substring(eq + 1);
    }
    return values;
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

  /// True when [candidate] is [root] itself or lives below it.
  static bool _inside(String root, String candidate) {
    final normalizedRoot = p.normalize(root);
    final normalizedCandidate = p.normalize(candidate);
    return normalizedCandidate == normalizedRoot ||
        p.isWithin(normalizedRoot, normalizedCandidate);
  }

  static String _duration(double seconds) {
    if (seconds < 60) return '${seconds.toStringAsFixed(1)}s';
    final minutes = seconds ~/ 60;
    final remainder = seconds - minutes * 60;
    return '${minutes}m${remainder.toStringAsFixed(0)}s';
  }
}

bool _truthy(Object? value) {
  if (value is bool) return value;
  if (value == null) return false;
  return value.toString().isNotEmpty;
}

/// A token of an `if:` expression.
class _ConditionToken {
  const _ConditionToken.identifier(this.value)
      : isString = false,
        isOperator = false;
  const _ConditionToken.string(this.value)
      : isString = true,
        isOperator = false;
  const _ConditionToken.operator(this.value)
      : isString = false,
        isOperator = true;

  final String value;
  final bool isString;
  final bool isOperator;
}

/// Raised when an `if:` reads a context this run cannot supply, or calls a
/// function outside the supported set. The caller reports "unknown" instead
/// of a guessed verdict.
class _UnknownCondition implements Exception {
  const _UnknownCondition();
}

/// Splits an `if:` expression into identifiers, quoted strings, operators and
/// parentheses.
List<_ConditionToken> _tokenizeCondition(String input) {
  final tokens = <_ConditionToken>[];
  var index = 0;
  while (index < input.length) {
    final char = input[index];
    if (char.trim().isEmpty) {
      index += 1;
      continue;
    }
    if (char == "'" || char == '"') {
      final quote = char;
      final buffer = StringBuffer();
      index += 1;
      while (index < input.length && input[index] != quote) {
        if (input[index] == r'\' && index + 1 < input.length) {
          index += 1;
        }
        buffer.write(input[index]);
        index += 1;
      }
      if (index >= input.length) {
        throw const FormatException('unterminated string');
      }
      index += 1;
      tokens.add(_ConditionToken.string(buffer.toString()));
      continue;
    }
    final pair =
        index + 1 < input.length ? input.substring(index, index + 2) : null;
    if (pair == '&&' || pair == '||' || pair == '==' || pair == '!=') {
      tokens.add(_ConditionToken.operator(pair!));
      index += 2;
      continue;
    }
    if (char == '!' || char == '(' || char == ')' || char == ',') {
      tokens.add(_ConditionToken.operator(char));
      index += 1;
      continue;
    }
    final start = index;
    while (index < input.length && !' \t\r\n(),!&|='.contains(input[index])) {
      index += 1;
    }
    if (index == start) {
      index += 1;
      continue;
    }
    tokens.add(_ConditionToken.identifier(input.substring(start, index)));
  }
  return tokens;
}

/// A recursive-descent parser for the `if:` subset, with GitHub's truthiness.
class _ConditionParser {
  _ConditionParser(
    this.tokens,
    this.context, {
    required this.success,
    required this.failure,
    required this.cancelled,
  });

  final List<_ConditionToken> tokens;
  final ExpressionContext context;
  final bool success;
  final bool failure;
  final bool cancelled;

  var _index = 0;

  bool get atEnd => _index >= tokens.length;

  _ConditionToken? get _peek => _index < tokens.length ? tokens[_index] : null;

  _ConditionToken _next() {
    if (_index >= tokens.length) {
      throw const FormatException('unexpected end of condition');
    }
    return tokens[_index++];
  }

  bool _matchOperator(String operator) {
    final token = _peek;
    if (token != null && token.isOperator && token.value == operator) {
      _index += 1;
      return true;
    }
    return false;
  }

  Object? parseOr() {
    var value = parseAnd();
    while (_matchOperator('||')) {
      final right = parseAnd();
      value = _truthy(value) || _truthy(right);
    }
    return value;
  }

  Object? parseAnd() {
    var value = parseNot();
    while (_matchOperator('&&')) {
      final right = parseNot();
      value = _truthy(value) && _truthy(right);
    }
    return value;
  }

  Object? parseNot() {
    if (_matchOperator('!')) return !_truthy(parseNot());
    return parsePrimary();
  }

  Object? parsePrimary() {
    if (_matchOperator('(')) {
      final value = parseOr();
      if (!_matchOperator(')')) {
        throw const FormatException('missing )');
      }
      return value;
    }
    final left = parseValue();
    final operator = _peek;
    if (operator != null &&
        operator.isOperator &&
        (operator.value == '==' || operator.value == '!=')) {
      _index += 1;
      final right = parseValue();
      final equal = _looseEquals(left, right);
      return operator.value == '==' ? equal : !equal;
    }
    return left;
  }

  Object? parseValue() {
    final token = _next();
    if (token.isString) return token.value;
    if (token.isOperator) {
      throw const FormatException('unexpected operator');
    }
    final identifier = token.value;
    if (identifier == 'true') return true;
    if (identifier == 'false') return false;
    if (identifier == 'null') return null;
    if (_peek != null && _peek!.isOperator && _peek!.value == '(') {
      _index += 1;
      final arguments = <Object?>[];
      if (!(_peek != null && _peek!.isOperator && _peek!.value == ')')) {
        arguments.add(parseOr());
        while (_matchOperator(',')) {
          arguments.add(parseOr());
        }
      }
      if (!_matchOperator(')')) {
        throw const FormatException('missing )');
      }
      return _call(identifier, arguments);
    }
    try {
      return context.expand('\${{ $identifier }}');
    } on UnsupportedExpression {
      throw const _UnknownCondition();
    }
  }

  Object? _call(String name, List<Object?> arguments) {
    String text(Object? value) => value?.toString() ?? '';
    switch (name) {
      case 'always':
        return true;
      case 'success':
        return success;
      case 'failure':
        return failure;
      case 'cancelled':
        return cancelled;
      case 'contains':
        if (arguments.length < 2) {
          throw const FormatException('contains needs two arguments');
        }
        return text(arguments[0]).contains(text(arguments[1]));
      case 'startsWith':
        if (arguments.length < 2) {
          throw const FormatException('startsWith needs two arguments');
        }
        return text(arguments[0]).startsWith(text(arguments[1]));
      case 'endsWith':
        if (arguments.length < 2) {
          throw const FormatException('endsWith needs two arguments');
        }
        return text(arguments[0]).endsWith(text(arguments[1]));
      case 'fromJSON':
        if (arguments.isEmpty) {
          throw const FormatException('fromJSON needs one argument');
        }
        return jsonDecode(text(arguments[0]));
      case 'toJSON':
        if (arguments.isEmpty) {
          throw const FormatException('toJSON needs one argument');
        }
        return jsonEncode(arguments[0]);
      case 'hashFiles':
        return context.hashFiles(arguments.map(text).toList());
    }
    throw const _UnknownCondition();
  }

  /// GitHub compares loosely: a boolean against its `'true'`/`'false'`
  /// spelling, null against the empty string, and strings case-insensitively
  /// (`'ABC' == 'abc'` is true there).
  static bool _looseEquals(Object? left, Object? right) {
    String text(Object? value) {
      if (value is bool) return value ? 'true' : 'false';
      return value?.toString() ?? '';
    }

    return text(left).toLowerCase() == text(right).toLowerCase();
  }
}
