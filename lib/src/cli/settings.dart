part of '../cli.dart';

/// The largest whole minute a `Duration` can hold: it stores microseconds in a
/// signed 64-bit int, so a larger minute count wraps to a tiny window (or a
/// negative one, which disables the idle watchdog entirely).
const int _maxIdleMinutes =
    0x7FFFFFFFFFFFFFFF ~/ Duration.microsecondsPerMinute;

/// The execution controls the command line resolves before any job runs.
class RunControls {
  RunControls({
    required this.parallelism,
    required this.testConcurrency,
    required this.stepTimeout,
    required this.idleTimeout,
    required this.testTimeout,
  });

  /// How many jobs may run at once.
  final int parallelism;

  /// Cap applied to a bare `dart test` / `flutter test` in a step.
  final int? testConcurrency;

  /// Wall-clock bound for one step, in seconds.
  final int? stepTimeout;

  /// How long a step may go silent before the idle watchdog kills it.
  final int? idleTimeout;

  /// Per-test timeout applied to a bare `dart test` / `flutter test`, in
  /// seconds.
  final int? testTimeout;
}

/// Resolves `--parallel`/`--jobs`, `--test-concurrency`, `--timeout`/
/// `--step-timeout` and `--idle-timeout` in the order the CLI has always
/// validated them, so the first bad value named is the same one as before.
///
/// Throws [CiConfigError] for an invalid value; the caller's catch prints it as
/// `local_ci: <message>` and exits 2.
RunControls _resolveRunControls(ArgResults args) {
  final requested = int.tryParse(
    (args['jobs'] as String?) ?? (args['parallel'] as String? ?? '1'),
  );
  if (requested == null || requested < 1) {
    throw CiConfigError('--parallel/--jobs needs a positive integer');
  }
  final testConcurrencyArg =
      (args['test-concurrency'] as String?) ??
      Platform.environment['LOCAL_CI_TEST_CONCURRENCY'];
  final testConcurrency = testConcurrencyArg != null
      ? int.tryParse(testConcurrencyArg)
      : (args['optimal'] as bool ? 2 : null);
  if (testConcurrencyArg != null &&
      (testConcurrency == null || testConcurrency < 1)) {
    throw CiConfigError('--test-concurrency needs a positive integer');
  }
  var parallelism = requested;
  if (args['optimal'] as bool) {
    parallelism = optimalParallelism(testConcurrency: testConcurrency ?? 1);
    stderr.writeln(
      'local_ci: --optimal chose --parallel $parallelism '
      '(${Platform.numberOfProcessors} cores, '
      '${_describeMemory()}, '
      'test concurrency ${testConcurrency ?? 1})',
    );
  }
  final timeout =
      (args['step-timeout'] as String?) ?? args['timeout'] as String?;
  final stepTimeout = timeout == null ? null : parseDurationSeconds(timeout);
  if (timeout != null && (stepTimeout == null || stepTimeout < 1)) {
    throw CiConfigError('--timeout/--step-timeout needs a positive duration');
  }
  final idleArg = args['idle-timeout'] as String?;
  int? idleTimeout;
  if (idleArg != null) {
    idleTimeout = parseDurationSeconds(idleArg);
    if (idleTimeout == null || idleTimeout < 1) {
      throw CiConfigError('--idle-timeout needs a positive duration');
    }
  } else {
    final raw = Platform.environment['LOCAL_CI_STEP_IDLE_MINUTES'];
    final minutes = raw == null ? null : int.tryParse(raw.trim());
    if (minutes != null && minutes < 0) {
      throw CiConfigError(
        'LOCAL_CI_STEP_IDLE_MINUTES needs a non-negative integer',
      );
    }
    if (minutes != null && minutes > _maxIdleMinutes) {
      throw CiConfigError('LOCAL_CI_STEP_IDLE_MINUTES is too large');
    }
    if (minutes != null) {
      // 0 disables the idle watchdog; unset keeps the runner's 15m default.
      idleTimeout = Duration(minutes: minutes).inSeconds;
    }
  }
  return RunControls(
    parallelism: parallelism,
    testConcurrency: testConcurrency,
    stepTimeout: stepTimeout,
    idleTimeout: idleTimeout,
    testTimeout: _resolveTestTimeout(args),
  );
}

/// The per-test timeout from `--test-timeout` or `LOCAL_CI_TEST_TIMEOUT`.
int? _resolveTestTimeout(ArgResults args) {
  final raw =
      (args['test-timeout'] as String?) ??
      Platform.environment['LOCAL_CI_TEST_TIMEOUT'];
  if (raw == null || raw.trim().isEmpty) return null;
  final seconds = parseDurationSeconds(raw);
  if (seconds == null || seconds < 1) {
    throw CiConfigError('--test-timeout needs a positive duration');
  }
  return seconds;
}

/// The disk floor in MB, from `--min-free-mb` or the environment.
int _resolveMinFreeMb(ArgResults args) {
  final raw =
      (args['min-free-mb'] as String?) ??
      Platform.environment['LOCAL_CI_MIN_FREE_MB'] ??
      '256';
  final value = int.tryParse(raw);
  if (value == null || value < 0) {
    throw CiConfigError('--min-free-mb needs a non-negative integer');
  }
  return value;
}

/// Names the memory ceiling `--optimal` used, or says it could not read one.
String _describeMemory() {
  final bytes = totalMemoryBytes();
  if (bytes == null) return 'memory unknown, core count only';
  final gb = (bytes / (1024 * 1024 * 1024)).toStringAsFixed(0);
  return '${gb}GB RAM';
}
