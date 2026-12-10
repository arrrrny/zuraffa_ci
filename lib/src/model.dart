/// The parsed shape of a GitHub Actions workflow, reduced to what a local run
/// needs: which jobs a pull request triggers, what they need, and the shell
/// commands each one runs.
library;

/// One step of a job.
///
/// A `uses:` step is kept rather than dropped: the plan names what it cannot
/// reproduce, so a green local run never claims to have exercised something it
/// skipped.
class CiStep {
  CiStep({
    required this.name,
    this.run,
    this.uses,
    this.workingDirectory,
    this.env = const {},
    this.withInputs = const {},
    this.shell,
    this.id,
    this.ifCondition,
  });

  final String name;
  final String? run;
  final String? uses;
  final String? workingDirectory;
  final Map<String, String> env;

  /// The step's `with:` inputs, for the actions this runner emulates.
  final Map<String, String> withInputs;
  final String? shell;

  /// The step's `id:`, which `${{ steps.<id>.outputs.<name> }}` addresses.
  final String? id;

  /// The step's raw `if:`, evaluated by [LocalCiRunner.evaluateCondition].
  final String? ifCondition;

  /// A step this runner can execute.
  bool get isRunnable => run != null && run!.trim().isNotEmpty;

  /// A GitHub-provided action (checkout, setup-dart, artifacts). The local
  /// toolchain already satisfies the ones that matter, so these are no-ops.
  bool get isToolchainAction {
    final target = uses;
    if (target == null) return false;
    return target.startsWith('actions/checkout') ||
        target.startsWith('dart-lang/setup-dart');
  }

  /// Stages files for a later job — emulated by [LocalArtifactStore].
  bool get isUploadArtifact =>
      uses?.startsWith('actions/upload-artifact') ?? false;

  /// Restores files an earlier job staged.
  bool get isDownloadArtifact =>
      uses?.startsWith('actions/download-artifact') ?? false;

  /// An action with a side effect a local run cannot honour (caches,
  /// GitHub-only APIs).
  bool get isUnsupportedAction =>
      uses != null &&
      !isToolchainAction &&
      !isUploadArtifact &&
      !isDownloadArtifact;
}

/// One job of a workflow.
class CiJob {
  CiJob({
    required this.id,
    required this.name,
    required this.needs,
    required this.matrix,
    required this.steps,
    this.env = const <String, String>{},
    this.timeoutMinutes,
  });

  final String id;
  final String name;
  final List<String> needs;

  /// Matrix dimensions and their values. `include` / `exclude` are not
  /// expanded; a workflow that uses them reports the dimensions it does name.
  final Map<String, List<String>> matrix;
  final List<CiStep> steps;

  /// Job-level `env:`, which a step's `${{ env.X }}` can read.
  final Map<String, String> env;
  final int? timeoutMinutes;

  bool get isParameterised => matrix.isNotEmpty;

  /// The cartesian product of the matrix dimensions. A job with no matrix has
  /// exactly one (empty) combination.
  List<Map<String, String>> get matrixCombinations {
    var combinations = <Map<String, String>>[<String, String>{}];
    for (final entry in matrix.entries) {
      final next = <Map<String, String>>[];
      for (final combination in combinations) {
        for (final value in entry.value) {
          next.add(<String, String>{...combination, entry.key: value});
        }
      }
      combinations = next;
    }
    return combinations;
  }

  /// True when the job is one of the mutation sweeps, the only jobs that are
  /// measured in hours rather than minutes.
  ///
  /// The id spelling is not consistent across the fleet — `zuraffa_core` and
  /// `zorphy` use `mutation_gate_shards`, `zuraffa_codegen` uses
  /// `mutation-scope-shards` — so the test is on the two words, normalised,
  /// never on one spelling. Matching only the underscore form silently planned
  /// six sweeps as ordinary jobs.
  bool get isMutationSweep {
    final normalised = id.toLowerCase().replaceAll('_', '-');
    return normalised.contains('mutation') && normalised.contains('shard');
  }
}

/// One parsed workflow file.
class CiWorkflow {
  CiWorkflow({
    required this.file,
    required this.name,
    required this.triggers,
    required this.jobs,
    this.env = const <String, String>{},
  });

  final String file;
  final String? name;

  /// The event keys under `on:`, e.g. `pull_request`, `push`, `schedule`.
  final List<String> triggers;
  final Map<String, CiJob> jobs;

  /// Workflow-level `env:`, which every job inherits.
  final Map<String, String> env;

  bool get runsOnPullRequest => triggers.contains('pull_request');
}

/// Raised when a workflow value names context this runner cannot supply.
class UnsupportedExpression implements Exception {
  UnsupportedExpression(this.expression);

  final String expression;

  @override
  String toString() => 'unsupported expression: \${{ $expression }}';
}
