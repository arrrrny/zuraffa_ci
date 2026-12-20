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
  }) async {
    final failedBefore = state.failed;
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
        await _runLocalAction(
          step,
          declaredEnv: declaredEnv,
          callerContext: context,
          callerWorkingDirectory: inheritedWorkingDirectory,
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

  /// Expands one `uses: ./.github/actions/...` step.
  Future<bool> _runLocalAction(
    CiStep step, {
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
    if (depth >= LocalCiRunner.maxActionDepth) {
      throw CiConfigError(
        'composite action nesting exceeds ${LocalCiRunner.maxActionDepth}: '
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
          : runner._expandOrKeep(supplied, callerContext);
    }
    for (final entry in step.withInputs.entries) {
      merged.putIfAbsent(
        entry.key,
        () => runner._expandOrKeep(entry.value, callerContext),
      );
    }

    final advisory =
        inheritedAdvisory ||
        LocalCiRunner._resolveContinueOnError(
          step.continueOnError,
          callerContext,
        );
    final resolvedWorkingDirectory = step.workingDirectory == null
        ? callerWorkingDirectory
        : p.normalize(
            p.join(
              callerWorkingDirectory ?? workspace.root,
              runner._expandOrKeep(step.workingDirectory!, callerContext),
            ),
          );
    if (resolvedWorkingDirectory != null &&
        !inside(workspace.root, resolvedWorkingDirectory)) {
      throw CiConfigError(
        'working-directory escapes the workspace: '
        '${step.workingDirectory}',
      );
    }

    final ok = await execute(
      action.steps,
      declaredEnv: declaredEnv,
      inheritedWorkingDirectory: resolvedWorkingDirectory,
      inputs: merged,
      actionPath: action.directory,
      depth: depth + 1,
      actionStack: <String>[...actionStack, action.directory],
      inheritedAdvisory: advisory,
    );

    if (action.outputs.isNotEmpty) {
      final outputContext = job._context(
        state: state,
        declaredEnv: declaredEnv,
        inputs: merged,
        actionPath: action.directory,
      );
      final resolved = <String, String>{
        for (final entry in action.outputs.entries)
          entry.key: runner._expandOrKeep(entry.value, outputContext),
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
    required String jobLabel,
    required String name,
    required String script,
    required String cwd,
    required Map<String, String> env,
    String? shell,
    bool advisory = false,
    int? timeout,
    int? testTimeout,
  }) async {
    final progress = runner.progress;
    progress?.stepStarted(jobLabel, name);
    // The CPU-activity feed protects the idle watchdog, not the progress
    // display: arm it whenever the watchdog is (0 disables it), so a run with
    // `--progress none` still survives a silent CPU-busy step (#131).
    final heartbeatInterval = runner.idleTimeoutSeconds == 0
        ? progress?.heartbeatInterval
        : progress?.heartbeatInterval ?? const Duration(seconds: 30);
    final result =
        await StepProcess(
          runnerTemp: runner.runnerTemp,
          masker: runner.masker,
          emit: runner._emit,
          verbose: runner.verbose,
          allowClean: runner.allowClean,
          testConcurrency: runner.testConcurrency,
          testTimeout: testTimeout == null ? null : '${testTimeout}s',
          idleTimeoutSeconds: runner.idleTimeoutSeconds,
          // Progress reads the same stream the recorded output does, but splits
          // its records on `\r` too: a test runner's counters arrive that way.
          onRecord: progress?.record,
          heartbeatInterval: heartbeatInterval,
          heartbeatSampleWindow:
              progress?.heartbeatSampleWindow ?? const Duration(seconds: 1),
          onHeartbeat: progress == null
              ? null
              : (beat) => progress.heartbeat(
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
    progress?.stepFinished(jobLabel, name, passed: result.passed);
    return result;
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
    final name = runner._expandOrKeep(
      step.withInputs['name'] ?? 'artifact',
      context,
    );
    final path = runner._expandOrKeep(step.withInputs['path'] ?? '', context);
    final staged = runner.artifacts.upload(
      name: name,
      paths: path.split('\n'),
      repoRoot: root,
      // `${{ runner.temp }}` is the job temp dir, a sibling of the workspace
      // (inside it under `--merge-with`), so it is an allowed artifact root.
      allowedRoots: <String>[context.runnerTemp.path],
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
    final destination = runner._expandOrKeep(
      step.withInputs['path'] ?? '.',
      context,
    );
    final restored = runner.artifacts.download(
      repoRoot: cwd,
      destination: destination,
      name: name == null ? null : runner._expandOrKeep(name, context),
      pattern: pattern == null ? null : runner._expandOrKeep(pattern, context),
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
}
