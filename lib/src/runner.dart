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
import 'runner/job_budget.dart';
import 'runner/job_result.dart';
import 'runner/job_state.dart' as job_state;
import 'runner/step_process.dart';
import 'run_progress.dart';
import 'secrets.dart';
import 'workspace.dart';

export 'runner/job_result.dart' show JobResult;
export 'runner/step_process.dart' show StepResult;

part 'runner/job_executor.dart';
part 'runner/step_executor.dart';
part 'runner/step_executor/artifacts.dart';
part 'runner/step_executor/local_action.dart';
part 'runner/step_executor/run_step.dart';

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
    this.now = DateTime.now,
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

  /// The clock a job's `timeout-minutes` budget reads. Injectable so a test
  /// can watch a job overrun without waiting the real minute.
  final DateTime Function() now;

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
              // Record the skip so --json and the rendered results show the
              // job and why it was skipped, rather than dropping it silently.
              results.add(
                JobResult(
                  workflowFile: planned.workflowFile,
                  jobId: planned.job.id,
                  matrix: planned.matrix,
                  steps: const <StepResult>[],
                  notes: const <String>['skipped because a `needs` job failed'],
                  seconds: 0,
                ),
              );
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
          if (running.isEmpty) {
            // Nothing ran or finished this round and work is still pending:
            // every remaining job is blocked by a need that is itself still
            // pending, which is a `needs:` cycle. Name all stuck jobs instead
            // of returning a partial result that exits 0.
            if (pending.isNotEmpty && !stopping) {
              throw CiConfigError(
                'job dependency cycle: '
                '${pending.map((j) => j.label).join(', ')}',
              );
            }
            break;
          }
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
      baseBranch: baseBranch,
      headBranch: headBranch,
      commit: commit,
      eventName: eventName,
      eventBefore: eventBefore,
      workflowFile: planned.workflowFile,
      matrix: planned.matrix,
      env: <String, String>{...planned.workflowEnv, ...planned.job.env},
      inputs: planned.inputs,
      secrets: _secretsFor(planned),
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
  }) => _JobExecutor(
    this,
    planned,
    workspace,
    needsFailed: needsFailed,
    extraNotes: extraNotes,
  ).run();

  /// The maximum composite-action / reusable-workflow nesting depth.
  static const int maxActionDepth = 5;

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
