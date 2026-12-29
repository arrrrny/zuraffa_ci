part of '../../runner.dart';

/// Stages an `actions/upload-artifact` step. Returns false only when the
/// step's `if-no-files-found` policy is `error` (or unrecognized) and nothing
/// was staged — the failure GitHub reports. `ignore` and `warn` (GitHub's
/// default) succeed with a note only, so a correctly-skipped upload does not
/// read red locally while real CI is green.
bool _stageArtifact(
  _StepExecutor executor,
  CiStep step,
  ExpressionContext context,
  List<String> notes,
  List<String> gaps, {
  required String root,
}) {
  final runner = executor.runner;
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
    final note = '${step.name}: nothing to upload for "$name"';
    final policy = (step.withInputs['if-no-files-found'] ?? 'warn')
        .toLowerCase();
    switch (policy) {
      case 'ignore':
        // GitHub: ignore = no warning, no failure; the step still succeeds.
        notes.add(note);
        return true;
      case 'warn':
        // GitHub's default: the step succeeds with a warning, not a gap —
        // a gap would make the job PARTIAL, misreporting a step that CI
        // passes.
        notes.add('WARNING: $note');
        return true;
      case 'error':
      default:
        // GitHub's failure mode; an unrecognized policy also fails loudly
        // rather than read green.
        notes.add(note);
        gaps.add(note);
        return false;
    }
  }
  notes.add('${step.name}: staged ${staged.length} file(s) as "$name"');
  return true;
}

/// Restores an `actions/download-artifact` step into its `path:`.
bool _restoreArtifact(
  _StepExecutor executor,
  CiStep step,
  ExpressionContext context,
  List<String> notes,
  List<String> gaps, {
  required String cwd,
}) {
  final runner = executor.runner;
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
