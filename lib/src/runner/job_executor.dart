part of '../runner.dart';

/// Runs one planned job: its step list, its declared outputs and the
/// expression context they share.
///
/// A part of `runner.dart` so it reaches the runner's private state without
/// widening the public API.
class _JobExecutor {
  _JobExecutor(
    this.runner,
    this.planned,
    this.workspace, {
    required this.needsFailed,
    required this.extraNotes,
  });

  final LocalCiRunner runner;
  final PlannedJob planned;
  final JobWorkspace workspace;

  /// The job's `needs:` did not finish in a runnable state.
  final bool needsFailed;

  /// Notes prepended to the job's report (off-platform, foreign OS, ...).
  final List<String> extraNotes;

  Future<JobResult> run() async {
    final stopwatch = Stopwatch()..start();
    final state = job_state.JobState();
    final timeoutMinutes = planned.job.timeoutMinutes;
    final budget = timeoutMinutes == null
        ? null
        : JobBudget(timeoutMinutes, startedAt: runner.now(), now: runner.now);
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
      declaredEnv[entry.key] = runner._expandOrKeep(
        entry.value,
        _context(state: state, declaredEnv: declaredEnv),
      );
    }

    workspace.emit('');
    workspace.emit('▶ ${planned.workflowFile} :: ${planned.label}');

    final jobAdvisory = LocalCiRunner._resolveContinueOnError(
      planned.job.continueOnError,
      _context(state: state, declaredEnv: declaredEnv),
    );

    if (planned.job.ifCondition != null) {
      final run = evaluateCondition(
        planned.job.ifCondition!,
        _context(state: state, declaredEnv: declaredEnv),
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

    await _StepExecutor(
      this,
      state,
      budget: budget,
    ).execute(planned.job.steps, declaredEnv: declaredEnv);

    _recordJobOutputs(state: state, declaredEnv: declaredEnv);

    stopwatch.stop();
    return JobResult(
      workflowFile: planned.workflowFile,
      jobId: planned.job.id,
      matrix: planned.matrix,
      steps: state.steps,
      notes: state.notes,
      gaps: state.gaps,
      summary: state.stepSummaries.join('\n\n'),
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
  void _recordJobOutputs({
    required job_state.JobState state,
    required Map<String, String> declaredEnv,
  }) {
    if (planned.job.outputs.isEmpty) return;
    final context = _context(state: state, declaredEnv: declaredEnv);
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
    runner._jobOutputs[key] = <String, String>{
      ...?runner._jobOutputs[key],
      ...resolved,
    };
  }

  /// Builds the expression context for one step, reading the job's live env and
  /// step outputs plus the composite action's inputs and path.
  ExpressionContext _context({
    required job_state.JobState state,
    required Map<String, String> declaredEnv,
    Map<String, String> inputs = const <String, String>{},
    String? actionPath,
    Map<String, Map<String, String>>? stepOutputs,
  }) => ExpressionContext(
    repoRoot: workspace.root,
    runnerTemp: workspace.temp,
    baseBranch: runner.baseBranch,
    headBranch: runner.headBranch,
    commit: runner.commit,
    eventName: runner.eventName,
    eventBefore: runner.eventBefore,
    workflowFile: planned.workflowFile,
    jobId: planned.job.id,
    matrix: planned.matrix,
    env: <String, String>{...declaredEnv, ...state.jobEnv},
    secrets: runner._secretsFor(planned),
    inputs: <String, String>{...planned.inputs, ...inputs},
    actionPath: actionPath,
    needsOutputs: runner._needsOutputsFor(planned),
    stepsOutputs: stepOutputs ?? state.stepOutputs,
  );
}
