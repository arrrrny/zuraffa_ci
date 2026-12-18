/// The parsed shape of a GitHub Actions workflow, reduced to what a local run
/// needs: which jobs a pull request triggers, what they need, and the shell
/// commands each one runs.
library;

/// The OS vocabulary used when naming a platform in a verdict, normalized
/// from whatever a caller carries: `Platform.operatingSystem` (`macos`),
/// GitHub's `runs-on` name (`macos-latest`) or the kernel name an issue uses
/// (`darwin`).
String normalizeOsName(String name) {
  final value = name.trim().toLowerCase();
  if (value.startsWith('macos') || value == 'darwin' || value == 'osx') {
    return 'darwin';
  }
  if (value.startsWith('ubuntu') || value.startsWith('linux')) return 'linux';
  if (value.startsWith('windows') || value == 'win32' || value == 'win') {
    return 'windows';
  }
  return value;
}

/// Maps a `Platform.operatingSystem` value to GitHub's `runner.os` spelling.
String runnerOsName(String operatingSystem) {
  switch (operatingSystem) {
    case 'macos':
      return 'macOS';
    case 'windows':
      return 'Windows';
    default:
      return 'Linux';
  }
}

/// The OS a `runs-on:` target names, lower-case, or null when it names none.
///
/// A label list may name the OS beside other labels (`[self-hosted, linux]`),
/// and the OS may arrive through a matrix value (`${{ matrix.os }}`), so every
/// label is expanded against [matrix] before it is classified.
String? runsOnOs(List<String> runsOn, {Map<String, String> matrix = const {}}) {
  for (final label in runsOn) {
    final expanded = _expandMatrix(label, matrix).toLowerCase();
    if (expanded.contains('macos') || expanded == 'mac') return 'macos';
    if (expanded.contains('windows')) return 'windows';
    if (expanded.contains('ubuntu') || expanded.contains('linux')) {
      return 'linux';
    }
  }
  return null;
}

String _expandMatrix(String input, Map<String, String> matrix) =>
    expandMatrixValues(input, matrix);

/// Replaces every `${{ matrix.<key> }}` in [input] with its value.
///
/// Used where a matrix is expanded before an expression context exists: the
/// loader expands a reusable-workflow caller's `with:`/`env:` per combination.
String expandMatrixValues(String input, Map<String, String> matrix) {
  if (!input.contains(r'${{')) return input;
  return input.replaceAllMapped(
    RegExp(r'\$\{\{\s*matrix\.([A-Za-z0-9_-]+)\s*\}\}'),
    (match) => matrix[match.group(1)] ?? match.group(0)!,
  );
}

/// The combinations GitHub generates for a matrix declaration: the
/// cartesian product of the dimensions, then `exclude`, then `include`.
///
/// An `include` entry is merged into every combination it does not
/// overwrite; when it fits none of them it becomes a combination of its own.
List<Map<String, String>> expandMatrix({
  required Map<String, List<String>> matrix,
  List<Map<String, String>> include = const <Map<String, String>>[],
  List<Map<String, String>> exclude = const <Map<String, String>>[],
}) {
  // With no dimensions the product is a single empty combination - except
  // when `include` is present: GitHub's include-only shape yields one job
  // per include entry, so the base list starts empty and every entry that
  // fits no base combination becomes its own.
  var combinations = matrix.isEmpty && include.isNotEmpty
      ? <Map<String, String>>[]
      : <Map<String, String>>[<String, String>{}];
  for (final entry in matrix.entries) {
    final next = <Map<String, String>>[];
    for (final combination in combinations) {
      for (final value in entry.value) {
        next.add(<String, String>{...combination, entry.key: value});
      }
    }
    combinations = next;
  }

  if (exclude.isNotEmpty) {
    combinations = combinations.where((combination) {
      return !exclude.any(
        (excluded) => excluded.entries.every(
          (entry) => combination[entry.key] == entry.value,
        ),
      );
    }).toList();
  }

  // `include` merges into the base combinations only: a combination an
  // earlier include created is never a merge target, which is what makes
  // the include-only shape one job per entry instead of one merged job.
  final includedExtras = <Map<String, String>>[];
  for (final included in include) {
    var merged = false;
    for (var i = 0; i < combinations.length; i++) {
      final conflicts = included.entries.any(
        (entry) =>
            matrix.containsKey(entry.key) &&
            combinations[i][entry.key] != entry.value,
      );
      if (conflicts) continue;
      combinations[i] = <String, String>{...combinations[i], ...included};
      merged = true;
    }
    if (!merged) {
      includedExtras.add(Map<String, String>.of(included));
    }
  }
  return <Map<String, String>>[...combinations, ...includedExtras];
}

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
    this.continueOnError,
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

  /// The step's raw `if:`, evaluated by `evaluateCondition` (expression.dart).
  final String? ifCondition;

  /// The raw `continue-on-error:` value: `true`, `'true'`, or an expression
  /// the runner expands per matrix combination. Null when absent.
  final String? continueOnError;

  /// A step this runner can execute.
  bool get isRunnable => run != null && run!.trim().isNotEmpty;

  /// A repo-local action (`uses: ./…`), which the runner expands itself.
  bool get isLocalAction => uses?.startsWith('./') ?? false;

  /// The toolchain each setup action installs, keyed by action prefix. A null
  /// value is an action that installs nothing (checkout).
  static const Map<String, String?> _toolchainActions = <String, String?>{
    'actions/checkout': null,
    'dart-lang/setup-dart': 'dart',
    'subosito/flutter-action': 'flutter',
    'dtolnay/rust-toolchain': 'rustc',
    'actions/setup-node': 'node',
    'actions/setup-java': 'java',
    'ruby/setup-ruby': 'ruby',
  };

  /// Cache actions: a local run has nothing to restore, so they are clean
  /// documented no-ops rather than gaps.
  static const List<String> _cacheActions = <String>[
    'actions/cache',
    'Swatinem/rust-cache',
  ];

  /// A GitHub-provided action (checkout, an SDK setup, artifacts).
  bool get isToolchainAction {
    final target = uses;
    if (target == null) return false;
    return _toolchainActions.keys.any(target.startsWith);
  }

  /// The executable a toolchain action installs, or null when it installs
  /// nothing. The runner probes it on this host.
  String? get toolchainCommand {
    final target = uses;
    if (target == null) return null;
    for (final entry in _toolchainActions.entries) {
      if (target.startsWith(entry.key)) return entry.value;
    }
    return null;
  }

  /// A cache action, which a local run treats as a no-op.
  bool get isCacheAction {
    final target = uses;
    if (target == null) return false;
    return _cacheActions.any(target.startsWith);
  }

  /// Stages files for a later job — emulated by [LocalArtifactStore].
  bool get isUploadArtifact =>
      uses?.startsWith('actions/upload-artifact') ?? false;

  /// Restores files an earlier job staged.
  bool get isDownloadArtifact =>
      uses?.startsWith('actions/download-artifact') ?? false;

  /// An action with a side effect a local run cannot honour (GitHub-only
  /// APIs). Caches are excluded: they are documented no-ops.
  bool get isUnsupportedAction =>
      uses != null &&
      !isToolchainAction &&
      !isUploadArtifact &&
      !isDownloadArtifact &&
      !isCacheAction;
}

/// One job of a workflow.
class CiJob {
  CiJob({
    required this.id,
    required this.name,
    required this.needs,
    required this.matrix,
    required this.steps,
    this.matrixInclude = const <Map<String, String>>[],
    this.matrixExclude = const <Map<String, String>>[],
    this.runsOn = const <String>[],
    this.defaultWorkingDirectory,
    this.defaultShell,
    this.ifCondition,
    this.continueOnError,
    this.env = const <String, String>{},
    this.timeoutMinutes,
    this.inputs = const <String, String>{},
    this.outputs = const <String, String>{},
    this.container,
    this.services = const <String, String>{},
    this.concurrencyGroup,
    this.secrets,
    this.inheritsSecrets = false,
    this.unresolvedReusableWorkflow,
  });

  final String id;
  final String name;
  final List<String> needs;

  /// Matrix dimensions and their values.
  final Map<String, List<String>> matrix;

  /// `strategy.matrix.include` entries, applied after the cartesian product.
  final List<Map<String, String>> matrixInclude;

  /// `strategy.matrix.exclude` entries, removed before `include` is applied.
  final List<Map<String, String>> matrixExclude;

  /// The job's `runs-on:` labels, verbatim (they may hold expressions).
  final List<String> runsOn;

  /// The job's own `defaults.run.working-directory`, if it declares one.
  final String? defaultWorkingDirectory;

  /// The job's own `defaults.run.shell`, if it declares one.
  final String? defaultShell;

  /// The job-level `if:`, evaluated by `evaluateCondition` (expression.dart).
  final String? ifCondition;

  /// The raw `continue-on-error:` value, evaluated by the runner per matrix
  /// combination. Null when absent.
  final String? continueOnError;

  final List<CiStep> steps;

  /// Job-level `env:`, which a step's `${{ env.X }}` can read.
  final Map<String, String> env;
  final int? timeoutMinutes;

  /// `inputs.<name>` values a reusable workflow caller supplied.
  final Map<String, String> inputs;

  /// The job's `outputs:` map: output name -> the expression producing it.
  ///
  /// Only these are visible to a dependent as `needs.<job>.outputs.<name>`;
  /// a step's `$GITHUB_OUTPUT` is not a job output unless the job declares it,
  /// exactly as GitHub scopes them.
  final Map<String, String> outputs;

  /// The `container.image` the job asks to run in, if any.
  ///
  /// A local run does not emulate containers; the runner records this as a
  /// gap so a green verdict never claims to have run inside it.
  final String? container;

  /// `services:` name -> image. Also recorded as a gap, never started.
  final Map<String, String> services;

  /// The job's `concurrency.group`, verbatim (it may hold expressions). Two
  /// jobs of one run that expand to the same group never run at once.
  final String? concurrencyGroup;

  /// The secrets a reusable-workflow callee sees, as callee name -> caller
  /// expression. Null for an ordinary job, which sees the run's own secrets;
  /// an empty map is a caller that passed none.
  final Map<String, String>? secrets;

  /// True when the caller wrote `secrets: inherit`, so the callee sees the
  /// run's whole secret set.
  final bool inheritsSecrets;

  /// The job-level `uses:` of a remote reusable workflow whose source could
  /// not be fetched. The job carries no steps; the plan names it as skipped
  /// instead of dropping it silently.
  final String? unresolvedReusableWorkflow;

  bool get isParameterised => matrix.isNotEmpty || matrixInclude.isNotEmpty;

  /// The expanded matrix combinations, following GitHub's order: the
  /// cartesian product of the dimensions, then `exclude`, then `include`.
  ///
  /// An `include` entry is merged into every combination it does not
  /// overwrite; when it fits none of them it becomes a combination of its own.
  List<Map<String, String>> get matrixCombinations => expandMatrix(
    matrix: matrix,
    include: matrixInclude,
    exclude: matrixExclude,
  );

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
    if (!normalised.contains('mutation')) return false;
    if (normalised.contains('shard')) return true;
    // A matrix-sharded sweep may carry the shard in the matrix, not the id
    // (`zuraffa_ci`'s own ci.yml names the job `mutation` and shards it with
    // `matrix.shard`). Without this it plans as an ordinary job and the local
    // gate runs every shard, which is hours.
    return matrix.keys.any((key) => key.toLowerCase() == 'shard');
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
    this.defaultWorkingDirectory,
    this.defaultShell,
  });

  final String file;
  final String? name;

  /// The event keys under `on:`, e.g. `pull_request`, `push`, `schedule`.
  final List<String> triggers;
  final Map<String, CiJob> jobs;

  /// Workflow-level `env:`, which every job inherits.
  final Map<String, String> env;

  /// Workflow-level `defaults.run.working-directory`, inherited by every job
  /// that does not override it.
  final String? defaultWorkingDirectory;

  /// Workflow-level `defaults.run.shell`, inherited by every job that does
  /// not override it.
  final String? defaultShell;

  bool get runsOnPullRequest => triggers.contains('pull_request');
}

/// Raised when a workflow value names context this runner cannot supply.
class UnsupportedExpression implements Exception {
  UnsupportedExpression(this.expression);

  final String expression;

  @override
  String toString() => 'unsupported expression: \${{ $expression }}';
}

/// Raised when the workflow graph itself is invalid: a cycle, a nesting that
/// exceeds the cap, or a local action or workflow that cannot be read.
///
/// It is a configuration error (exit 2), not a failed job: nothing was run.
class CiConfigError implements Exception {
  CiConfigError(this.message);

  final String message;

  @override
  String toString() => message;
}
