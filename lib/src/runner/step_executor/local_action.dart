part of '../../runner.dart';

/// Expands one `uses: ./.github/actions/...` step.
Future<bool> _runLocalAction(
  _StepExecutor executor,
  CiStep step, {
  required Map<String, String> declaredEnv,
  required ExpressionContext callerContext,
  required Map<String, String> inputs,
  required int depth,
  required List<String> actionStack,
  required bool inheritedAdvisory,
  required Map<String, Map<String, String>> callerStepOutputs,
  Map<String, String> stepEnv = const <String, String>{},
  String? callerWorkingDirectory,
}) async {
  final workspace = executor.workspace;
  final runner = executor.runner;
  final job = executor.job;
  final state = executor.state;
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
      !insideResolved(workspace.root, resolvedWorkingDirectory)) {
    throw CiConfigError(
      'working-directory escapes the workspace: '
      '${step.workingDirectory}',
    );
  }

  // The caller step's env is visible inside the composite (issue #306), and
  // the composite's internal step ids are scoped to a fresh map so they cannot
  // collide with the caller's steps; only the declared action.outputs are
  // exposed back, under the caller step id.
  final compositeDeclaredEnv = <String, String>{...declaredEnv, ...stepEnv};
  final actionStepOutputs = <String, Map<String, String>>{};
  final ok = await executor.execute(
    action.steps,
    declaredEnv: compositeDeclaredEnv,
    inheritedWorkingDirectory: resolvedWorkingDirectory,
    inputs: merged,
    actionPath: action.directory,
    depth: depth + 1,
    actionStack: <String>[...actionStack, action.directory],
    inheritedAdvisory: advisory,
    stepOutputs: actionStepOutputs,
  );

  if (action.outputs.isNotEmpty) {
    final outputContext = job._context(
      state: state,
      declaredEnv: compositeDeclaredEnv,
      inputs: merged,
      actionPath: action.directory,
      stepOutputs: actionStepOutputs,
    );
    final resolved = <String, String>{
      for (final entry in action.outputs.entries)
        entry.key: runner._expandOrKeep(entry.value, outputContext),
    };
    if (step.id != null) {
      callerStepOutputs[step.id!] = <String, String>{
        ...?callerStepOutputs[step.id!],
        ...resolved,
      };
    }
  }

  return ok || advisory;
}
