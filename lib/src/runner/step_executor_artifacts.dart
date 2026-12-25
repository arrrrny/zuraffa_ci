part of '../runner.dart';

/// Artifact staging/restoration for `upload-artifact` / `download-artifact`
/// steps, bound to the runner that resolves expressions and artifacts.
class _StepArtifactIO {
  final LocalCiRunner runner;

  _StepArtifactIO(this.runner);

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
