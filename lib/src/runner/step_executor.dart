part of '../runner.dart';

/// Runs one job's step list, expanding local composite actions in place.
///
/// A part of `runner.dart` so it reaches the runner's private state without
/// widening the public API.
class _StepExecutor {
  _StepExecutor(this.job, this.state, {this.budget});

  final _JobExecutor job;

  /// The one job status every step of the job (composite actions included)
  /// reads and writes.
  final job_state.JobState state;

  /// The job's `timeout-minutes` budget, when it declares one.
  final JobBudget? budget;

  LocalCiRunner get runner => job.runner;
  PlannedJob get planned => job.planned;
  JobWorkspace get workspace => job.workspace;

  /// Runs [steps], expanding local composite actions in place.
  ///
  /// Returns whether this step list added no failure. A failing step marks
  /// the job failed in [state] instead of unwinding the loop, so later steps
  /// gated on `if: always()` / `if: failure()` still run; [state.failed] is
  /// the job's verdict.
  Future<bool> execute(
    List<CiStep> steps, {
    required Map<String, String> declaredEnv,
    String? inheritedWorkingDirectory,
    Map<String, String> inputs = const <String, String>{},
    String? actionPath,
    int depth = 0,
    List<String> actionStack = const <String>[],
    bool inheritedAdvisory = false,
    Map<String, Map<String, String>>? stepOutputs,
  }) async {
    final failedBefore = state.failed;
    // The scope this step list writes its step outputs into. A composite
    // invocation passes a fresh map so its internal step ids cannot collide
    // with the caller's; the default is the job's own scope (issue #306).
    final scopedOutputs = stepOutputs ?? state.stepOutputs;
    // The field is final, so promotion needs a local: one read per step
    // boundary, shared by the budget check and the step's own timeout.
    final budget = this.budget;
    for (final step in steps) {
      if (budget != null && budget.remainingSeconds == 0) {
        // The job's wall clock is spent: no further step starts, exactly as
        // GitHub cancels the job at its timeout-minutes.
        final note = budget.exceededNote;
        state.notes.add(note);
        workspace.emit('  ✗ $note');
        state.steps.add(
          StepResult(
            name: 'job timeout-minutes',
            seconds: 0,
            exitCode: 124,
            timedOut: true,
          ),
        );
        state.failed = true;
        return false;
      }
      final context = job._context(
        state: state,
        declaredEnv: declaredEnv,
        inputs: inputs,
        actionPath: actionPath,
        stepOutputs: scopedOutputs,
      );

      if (step.ifCondition != null) {
        context.unsetSecretsRead.clear();
        final run = evaluateCondition(
          step.ifCondition!,
          context,
          success: !state.failed,
          failure: state.failed,
        );
        if (run == false) {
          // A condition that is false only because a referenced secret is
          // unset is a neutral skip, not a gap: the workflow is correct, this
          // machine just holds no value for it.
          final unset = context.unsetSecretsRead.toList()..sort();
          var secretOnly = false;
          if (unset.isNotEmpty) {
            context.treatUnsetSecretsAsSet = true;
            secretOnly =
                evaluateCondition(
                  step.ifCondition!,
                  context,
                  success: !state.failed,
                  failure: state.failed,
                ) ==
                true;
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
          // The condition reads a context this run cannot supply: running the
          // step would execute a command nobody gated, so it is skipped and
          // the gap keeps the job PARTIAL (zuraffa_ci#170).
          final note =
              '${step.name}: `if:` not evaluated (${step.ifCondition!.trim()})';
          state.notes.add(note);
          state.gaps.add(note);
          workspace.emit('  - ${step.name} (skipped: `if:` not evaluated)');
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
      } else if (state.failed) {
        // No `if:` is GitHub's implicit `if: success()`.
        workspace.emit('  - ${step.name} (skipped: a previous step failed)');
        continue;
      }

      if (step.uses != null && step.uses!.startsWith('./')) {
        // A failing composite step records itself in [state]; the loop keeps
        // going so `if: always()` / `if: failure()` steps after it still run.
        // The step's own env is visible inside the composite, and the
        // composite's declared outputs land in this step's scope, not the job's
        // raw namespace (issue #306).
        Map<String, String> compositeStepEnv;
        try {
          compositeStepEnv = context.expandAll(step.env);
        } on UnsupportedExpression catch (error) {
          final note = '${step.name}: skipped ($error)';
          state.notes.add(note);
          state.gaps.add(note);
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
        await _runLocalAction(
          this,
          step,
          declaredEnv: declaredEnv,
          callerContext: context,
          callerWorkingDirectory: inheritedWorkingDirectory,
          callerStepOutputs: scopedOutputs,
          stepEnv: compositeStepEnv,
          inputs: inputs,
          depth: depth,
          actionStack: actionStack,
          inheritedAdvisory: inheritedAdvisory,
        );
        continue;
      }

      if (step.isToolchainAction) {
        final command = step.toolchainCommand;
        if (command == null) continue;
        if (!runner.hasExecutable(command)) {
          final note =
              '${step.name}: required toolchain `$command` is not installed on this host';
          state.notes.add(note);
          workspace.emit('  ✗ $note');
          state.steps.add(
            StepResult(name: step.name, seconds: 0, exitCode: 127),
          );
          state.failed = true;
          continue;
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
          this,
          step,
          context,
          state.notes,
          state.gaps,
          root: workspace.root,
        );
        state.steps.add(
          StepResult(name: step.name, seconds: 0, exitCode: staged ? 0 : 1),
        );
        if (!staged) state.failed = true;
        continue;
      }
      if (step.isDownloadArtifact) {
        final restored = _restoreArtifact(
          this,
          step,
          context,
          state.notes,
          state.gaps,
          cwd: workspace.root,
        );
        state.steps.add(
          StepResult(name: step.name, seconds: 0, exitCode: restored ? 0 : 1),
        );
        if (!restored) state.failed = true;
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
        // `step.env` is part of the step's expansion context, so `${{ env.X }}`
        // in `run` and `working-directory` resolves it (issue #306).
        stepEnv = context.expandAll(step.env);
        final runContext = job._context(
          state: state,
          declaredEnv: <String, String>{...declaredEnv, ...stepEnv},
          inputs: inputs,
          actionPath: actionPath,
          stepOutputs: scopedOutputs,
        );
        script = runContext.expand(step.run!);
        workingDirectory = step.workingDirectory == null
            ? null
            : runContext.expand(step.workingDirectory!);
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
      final summaryFile = File(
        p.join(workspace.temp.path, 'github_step_summary'),
      )..writeAsStringSync('');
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
      if (!insideResolved(workspace.root, cwd)) {
        throw CiConfigError(
          'working-directory escapes the workspace: $workingDirectory',
        );
      }

      final result = await _runStep(
        this,
        jobLabel: planned.label,
        name: step.name,
        script: script,
        cwd: cwd,
        shell: shell,
        advisory:
            inheritedAdvisory ||
            LocalCiRunner._resolveContinueOnError(
              step.continueOnError,
              context,
            ),
        timeout: budget == null
            ? runner.stepTimeoutSeconds
            : budget.boundStepTimeout(runner.stepTimeoutSeconds),
        testTimeout: runner._testTimeoutFor(planned),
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
          'GITHUB_STEP_SUMMARY': summaryFile.path,
          // Steps that publish a directory keep it for the rest of the job, the
          // way GitHub applies the appended lines before the next step. The
          // pub cache bin directory follows them: `dart pub global activate`
          // installs its executables there, and a lane shell carries no rc to
          // add it (zuraffa_ci#170). The base PATH is the one the step would
          // inherit from the environment chain, never the ambient one alone:
          // a PATH an earlier step wrote to `$GITHUB_ENV`, or a job/step
          // `env:`, stays in front of it.
          'PATH': <String>[
            ...state.jobPath,
            pubCacheBin(<String, String>{
              ...Platform.environment,
              ...declaredEnv,
              ...state.jobEnv,
              ...stepEnv,
            }),
            stepEnv['PATH'] ??
                state.jobEnv['PATH'] ??
                declaredEnv['PATH'] ??
                Platform.environment['PATH'] ??
                '/usr/bin:/bin',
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

      // Aggregate this step's `$GITHUB_STEP_SUMMARY` into the job instead of
      // letting it be discarded with the step (the gap PR #356's review
      // found). The file exists for every run step; a skipped step never
      // reaches this point.
      final summary = summaryFile.readAsStringSync();
      if (summary.trim().isNotEmpty) {
        state.stepSummaries.add('### ${step.name}\n${summary.trimRight()}');
      }

      final stepOutput = job_state.parseKeyValues(
        outputFile.readAsStringSync(),
      );
      final stepId = step.id;
      if (stepId != null) {
        scopedOutputs[stepId] = <String, String>{
          ...?scopedOutputs[stepId],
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
        if (result.timedOut && budget != null && budget.remainingSeconds == 0) {
          // The kill was the job's budget, not just the step's ceiling. The
          // budget is spent by definition, so record the overrun once and
          // stop: the next iteration would otherwise add the same note again
          // plus a second synthetic `job timeout-minutes` step.
          state.notes.add(budget.exceededNote);
          state.failed = true;
          return false;
        }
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
        state.failed = true;
        continue;
      }
      workspace.emit(
        '  ✓ ${step.name} (${job_state.formatStepDuration(result.seconds)})',
      );
    }
    return !state.failed || failedBefore;
  }
}
