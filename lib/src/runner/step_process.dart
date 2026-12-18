/// The OS-process half of one workflow step: spawn, pump, watchdog, kill.
///
/// Split out of `runner.dart`, which mixed wave scheduling with process-group
/// spawning and stream pumping. Everything here answers one question: how does
/// a step's process tree run and die on this host?
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../cleanup.dart';
import '../script_guard.dart';
import '../secrets.dart';

/// The verdict for one step.
class StepResult {
  StepResult({
    required this.name,
    required this.seconds,
    required this.exitCode,
    this.output = const <String>[],
    this.skippedReason,
    this.timedOut = false,
    this.hung = false,
    this.advisory = false,
  });

  final String name;
  final double seconds;
  final int? exitCode;
  final List<String> output;
  final String? skippedReason;

  /// True when the step failed under `continue-on-error: true`: the failure is
  /// recorded honestly but does not fail the job.
  final bool advisory;

  /// True when the step was killed for exceeding the run's step timeout. The
  /// exit code is then non-zero, so the job fails — a timeout is not a pass.
  final bool timedOut;

  /// True when the step was killed by the idle watchdog: it stopped producing
  /// output for the idle window. The run is inconclusive (exit 4), because a
  /// silent process may be hung or may be waiting on something the local
  /// runner cannot supply.
  final bool hung;

  bool get ran => exitCode != null;
  bool get passed => exitCode == 0;

  /// The reasons this step's failure is explained by platform calibration,
  /// read from its output: the coverage gate's off-platform marker, or a test
  /// runner timeout that no assertion failure accompanies. Empty when the
  /// output shows no such evidence.
  List<String> get calibrations => _calibrationReasons(output);

  /// How many tests the output shows hit their per-test timeout.
  int get timedOutTests => _testFailureScan(output).timeouts;

  /// The `_test.dart` paths named inside timed-out test blocks, sorted and
  /// deduplicated: the files a retry at a longer timeout should target.
  List<String> get timedOutTestFiles =>
      _testFailureScan(output).timedOutTestFiles;
}

/// The marker `zci coverage` prints when a shortfall is a calibration
/// mismatch rather than a code regression (zuraffa_ci#68).
const String _offPlatformMarker = 'zci-off-platform-inconclusive';

/// The failing tests and how many of them timed out, read from a runner log.
class _TestFailureScan {
  _TestFailureScan(this.failures, this.timeouts, this.timedOutTestFiles);

  final int failures;
  final int timeouts;
  final List<String> timedOutTestFiles;
}

/// A `_test.dart` path as a test runner prints it in a failure block.
final RegExp _testFilePattern = RegExp(r'[A-Za-z0-9_./-]+_test\.dart');

/// A `package:test` failure header.
///
/// The compact/expanded reporter writes `00:01 +0 -1: test/x_test.dart: name
/// [E]`; the GitHub reporter, which package:test selects when the step runs
/// with `GITHUB_ACTIONS=true` (every workflow step does), writes
/// `::group::❌ test/x_test.dart: name (failed)` instead. Its failing titles
/// also carry `(failed after <n> attempts)` and `(failed after test
/// completion)`, so the `::group::❌ ` prefix is the stable marker (`✅`,
/// `⏭️` and `⚠️` are the reporter's non-failure groups). Both shapes are
/// failure headers, and a timeout is only ever counted inside its own block.
bool _isFailureHeader(String line) =>
    RegExp(r'\[E\]\s*$').hasMatch(line) ||
    RegExp(r'^::group::❌ ').hasMatch(line);

/// The line that closes a GitHub reporter group, failure or not.
bool _isGroupEnd(String line) => line.trim() == '::endgroup::';

/// A test runner progress line: `00:03 +5 -2: test/x_test.dart: name`.
///
/// Inside a failure block these are tests that printed after it, each naming
/// its own file, so only the block's own header is read for paths.
final RegExp _progressLine = RegExp(r'^\d\d:\d\d \+\d+');

/// The exception `package:test` prints for a test that outlived its timeout.
bool _isTimeoutLine(String line) =>
    line.contains('TimeoutException after') ||
    line.contains('Test timed out after');

/// The verdict summary that ends a suite's output.
bool _isSuiteSummary(String line) =>
    RegExp(r'^\d\d:\d\d \+\d+ -\d+: Some tests failed\.').hasMatch(line);

/// Counts the failing tests in [lines] and how many of them are timeouts.
///
/// A block is a `[E]` header and the lines under it; it is a timeout only when
/// its own block carries the timeout exception. A compile error or a thrown
/// assertion has no such line, so it is never mistaken for one.
_TestFailureScan _testFailureScan(List<String> lines) {
  var failures = 0;
  var timeouts = 0;
  final timedOutFiles = <String>{};
  var index = 0;
  while (index < lines.length) {
    if (!_isFailureHeader(lines[index])) {
      index += 1;
      continue;
    }
    failures += 1;
    var timeout = false;
    // The header names the test file too, so the block starts with it.
    final block = <String>[lines[index]];
    index += 1;
    while (index < lines.length) {
      final line = lines[index];
      // A block ends at the next failure, at the suite summary, at any
      // GitHub reporter group header (a passing group starts one too, and
      // without this its lines would join the timeout block above), or at
      // the group end: without the last one an assertion group would
      // swallow the timeout of the group that follows it.
      if (_isFailureHeader(line) ||
          _isSuiteSummary(line) ||
          _isGroupEnd(line) ||
          line.startsWith('::group::')) {
        break;
      }
      block.add(line);
      if (_isTimeoutLine(line)) timeout = true;
      index += 1;
    }
    if (timeout) {
      timeouts += 1;
      for (var i = 0; i < block.length; i++) {
        final line = block[i];
        // The header is itself a progress line; every later one is a test
        // that ran after the block started, not a file that timed out.
        if (i > 0 && _progressLine.hasMatch(line)) continue;
        timedOutFiles.addAll(
          _testFilePattern.allMatches(line).map((match) => match.group(0)!),
        );
      }
    }
  }
  return _TestFailureScan(failures, timeouts, timedOutFiles.toList()..sort());
}

/// The calibration explanations [output] carries, in a stable order.
List<String> _calibrationReasons(List<String> output) {
  final reasons = <String>[];
  if (output.any((line) => line.contains(_offPlatformMarker))) {
    reasons.add('coverage floor shortfall');
  }
  final scan = _testFailureScan(output);
  if (scan.failures > 0 && scan.timeouts == scan.failures) {
    reasons.add('${scan.timeouts} test(s) hit the per-test timeout');
  }
  return reasons;
}

/// Runs one step's script and returns its verdict.
///
/// Every step runs in its own process group, so a kill reaches the whole tree
/// (a hung `dart test` under bash, the mutant runner under that). The idle
/// watchdog and the hard ceiling are armed before the first await, so they can
/// actually preempt.
class StepProcess {
  StepProcess({
    required this.runnerTemp,
    required this.masker,
    required this.emit,
    required this.verbose,
    required this.allowClean,
    required this.testConcurrency,
    this.testTimeout,
    this.idleTimeoutSeconds,
  });

  final Directory runnerTemp;

  /// Redacts every active secret from recorded and printed step output.
  final SecretMasker masker;

  /// Receives every line of runner-level narration.
  final void Function(String line) emit;

  /// When true, each line of step output is echoed as it arrives.
  final bool verbose;

  /// When true, a `flutter clean` / `pub cache clean` line runs as written.
  final bool allowClean;

  /// Cap applied to a bare `dart test` / `flutter test` in a step.
  final int? testConcurrency;

  /// Per-test timeout applied to a bare `dart test` / `flutter test` in a step
  /// (e.g. `90s`). Null leaves the runner's own default.
  final String? testTimeout;

  /// How long a step may go without emitting a byte before the watchdog kills
  /// its process group. `0` disables the idle watchdog.
  final int? idleTimeoutSeconds;

  /// The idle window when the caller does not choose one.
  static const int defaultIdleTimeoutSeconds = 15 * 60;

  /// The hard ceiling when the caller does not choose one.
  static const int defaultStepTimeoutSeconds = 45 * 60;

  Future<StepResult> run({
    required String name,
    required String script,
    required String cwd,
    required Map<String, String> env,
    String? shell,
    bool advisory = false,
    int? timeout,
  }) async {
    final shellExecutable = shell == 'sh' ? 'sh' : 'bash';
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final scriptFile = File(p.join(runnerTemp.path, 'step_$stamp.sh'));
    final guard = interceptDestructiveCacheCommands(
      script,
      allowClean: allowClean,
    );
    for (final command in guard.skipped) {
      emit(
        '[zuraffa_ci] SKIPPED-DESTRUCTIVE-CACHE-CMD: '
        '${masker.mask(command)}',
      );
    }
    final withTimeout = testTimeout == null
        ? guard.script
        : applyTestTimeout(guard.script, testTimeout!);
    final effectiveScript = testConcurrency == null
        ? withTimeout
        : applyTestConcurrency(withTimeout, testConcurrency!);
    // GitHub's `sh` shell is `sh -e {0}`: POSIX sh does not define `pipefail`,
    // and a pipeline's status is its last command's there. Bash keeps
    // `-eo pipefail`, matching GitHub's bash shell.
    scriptFile.writeAsStringSync(
      shellExecutable == 'sh'
          ? 'set -e\n$effectiveScript\n'
          : 'set -eo pipefail\n$effectiveScript\n',
    );

    final shellArgs = shellExecutable == 'bash'
        ? <String>['--noprofile', '--norc', scriptFile.path]
        : <String>[scriptFile.path];

    // A step inherits the runner's environment, but never the variables that
    // carry secrets: a workflow reads a secret through `${{ secrets.X }}`,
    // not by finding LOCAL_CI_SECRET_X in its shell.
    final processEnvironment = <String, String>{
      ...withoutLocalCiSecrets(Platform.environment),
      ...env,
    };

    // `setsid` is the direct way on Linux; elsewhere a tiny bash wrapper
    // enables job control and reports the group leader's pid.
    final pidFile = File(p.join(runnerTemp.path, 'step_pgid_$stamp'));
    final Process process;
    if (_hasSetsid) {
      process = await Process.start(
        'setsid',
        <String>[shellExecutable, ...shellArgs],
        workingDirectory: cwd,
        environment: processEnvironment,
        includeParentEnvironment: false,
        runInShell: false,
      );
    } else {
      final wrapper = File(p.join(runnerTemp.path, 'step_group_$stamp.sh'));
      wrapper.writeAsStringSync(
        '#!/bin/bash\n'
        'set -m\n'
        'pidfile="\$1"; shift\n'
        '"\$@" &\n'
        'child=\$!\n'
        'set +m\n'
        'echo "\$child" > "\$pidfile"\n'
        'wait "\$child"\n',
      );
      process = await Process.start(
        'bash',
        <String>[wrapper.path, pidFile.path, shellExecutable, ...shellArgs],
        workingDirectory: cwd,
        environment: processEnvironment,
        includeParentEnvironment: false,
        runInShell: false,
      );
    }

    final cleanup = CleanupRegistry.instance;
    // An abort must take the step's whole tree with it. The group is resolved
    // at abort time (the wrapper's pid file lands just after the spawn) and is
    // never signalled when it is the runner's own.
    void abortStep() {
      final own = processGroupOf(pid);
      var group = _hasSetsid ? process.pid : null;
      if (!_hasSetsid) {
        // The wrapper writes the step's group-leader pid just after the spawn.
        // A SIGINT in that window would leave `group` null and signal only the
        // wrapper, whose `set -m` step sits in its own group and would be
        // orphaned. Wait for the pid file, bounded.
        for (
          var attempt = 0;
          attempt < 10 && !pidFile.existsSync();
          attempt++
        ) {
          sleep(const Duration(milliseconds: 20));
        }
        if (pidFile.existsSync()) {
          group = int.tryParse(pidFile.readAsStringSync().trim()) ?? group;
        }
      }
      final target = group == null ? null : safeSignalTarget(group, own);
      if (target != null) {
        _signalGroup(target, 'TERM');
        _signalGroup(target, 'KILL');
      } else {
        process.kill(ProcessSignal.sigterm);
        process.kill(ProcessSignal.sigkill);
      }
    }

    cleanup.register(abortStep);
    try {
      final stopwatch = Stopwatch()..start();
      final activity = Stopwatch()..start();
      final lines = <String>[
        for (final command in guard.skipped)
          '[zuraffa_ci] SKIPPED-DESTRUCTIVE-CACHE-CMD: ${masker.mask(command)}',
      ];

      Future<void> pump(Stream<List<int>> stream) async {
        // Line-buffered so a secret split across two stream chunks is still
        // masked as one value, and so a partial line is not recorded twice.
        final buffer = StringBuffer();
        void record(String line) {
          final masked = masker.mask(line);
          lines.add(masked);
          if (verbose) emit('    │ $masked');
        }

        await for (final chunk in stream.transform(
          const Utf8Decoder(allowMalformed: true),
        )) {
          activity.reset();
          buffer.write(chunk);
          var text = buffer.toString();
          var newline = text.indexOf('\n');
          while (newline != -1) {
            record(text.substring(0, newline));
            text = text.substring(newline + 1);
            newline = text.indexOf('\n');
          }
          buffer
            ..clear()
            ..write(text);
        }
        final remainder = buffer.toString();
        if (remainder.isNotEmpty) record(remainder);
      }

      final drained = Future.wait(<Future<void>>[
        pump(process.stdout),
        pump(process.stderr),
      ]).then((_) => process.exitCode);
      final finished = Completer<void>();
      // The watchdog only needs to know the step ended. An error from the
      // pump is kept for the `drained` await below: attaching an error handler
      // here stops it from surfacing as an unhandled async error too.
      unawaited(
        drained.then(
          (_) => finished.complete(),
          onError: (Object _, StackTrace _) {
            if (!finished.isCompleted) finished.complete();
          },
        ),
      );

      final idle = idleTimeoutSeconds ?? defaultIdleTimeoutSeconds;
      final hard = timeout ?? defaultStepTimeoutSeconds;
      final killed = Completer<String>();
      final watchdog = Timer.periodic(const Duration(milliseconds: 100), (
        timer,
      ) {
        if (finished.isCompleted) {
          timer.cancel();
          return;
        }
        final idleExpired = idleWindowExpired(activity.elapsed, idle);
        final hardExpired = hardCeilingExpired(stopwatch.elapsed, hard);
        if (idleExpired || hardExpired) {
          timer.cancel();
          if (!killed.isCompleted) {
            killed.complete(idleExpired ? 'idle' : 'hard');
          }
        }
      });

      // The watchdog is armed before the first await, so it can actually
      // preempt: awaiting the drained stream first would let a hung step run
      // forever and then be "checked" against a bound that had already expired.
      final Object outcome;
      try {
        outcome = await Future.any<Object>(<Future<Object>>[
          drained,
          killed.future,
        ]);
      } finally {
        // A pump error (a broken pipe, an undecodable chunk) throws out of the
        // await above; without the finally the 100ms watchdog timer would keep
        // firing for the rest of the run.
        watchdog.cancel();
      }

      int exitCode;
      var timedOut = false;
      var hung = false;
      if (outcome is String) {
        // The wrapper writes the group leader's pid just after the spawn; the
        // watchdog fires seconds later, but read with a short grace anyway.
        var pgid = process.pid;
        if (!_hasSetsid) {
          for (var attempt = 0; attempt < 100; attempt++) {
            if (pidFile.existsSync()) break;
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          if (pidFile.existsSync()) {
            pgid = int.tryParse(pidFile.readAsStringSync().trim()) ?? pgid;
          }
        }
        if (outcome == 'idle') {
          hung = true;
          lines.add('idle for ${idle}s - killed the process group');
          emit('    │ step was idle for ${idle}s - killing its process group');
        } else {
          timedOut = true;
          lines.add('timed out after ${hard}s');
          emit('    │ step exceeded ${hard}s - killing its process group');
        }
        // Never signal a group that is this runner's own: the macOS wrapper
        // shares zci's process group, so a missing pid file would otherwise
        // make `kill -KILL -- -$pgid` kill zci and its parent shell.
        final target = safeSignalTarget(pgid, processGroupOf(pid));
        void signal(String name) {
          if (target != null) {
            _signalGroup(target, name);
          } else if (name == 'KILL') {
            process.kill(ProcessSignal.sigkill);
          } else {
            process.kill(ProcessSignal.sigterm);
          }
        }

        signal('TERM');
        try {
          exitCode = await drained.timeout(const Duration(seconds: 5));
        } on TimeoutException {
          // Escalate after the grace period: a process that ignores SIGTERM
          // must not outlive the step.
          signal('KILL');
          try {
            exitCode = await drained.timeout(const Duration(seconds: 5));
          } on TimeoutException {
            exitCode = 124;
          }
        }
      } else {
        exitCode = outcome as int;
      }
      stopwatch.stop();

      return StepResult(
        name: name,
        seconds: stopwatch.elapsedMilliseconds / 1000,
        exitCode: exitCode,
        output: lines,
        timedOut: timedOut,
        hung: hung,
        advisory: advisory && exitCode != 0,
      );
    } finally {
      cleanup.unregister(abortStep);
    }
  }

  /// True when this host has `setsid`, which puts a step in its own session
  /// and process group in one call.
  static bool get _hasSetsid {
    _setsidAvailable ??= () {
      try {
        final probe = Platform.isWindows ? 'where' : 'which';
        return Process.runSync(probe, <String>['setsid']).exitCode == 0;
      } on ProcessException {
        return false;
      }
    }();
    return _setsidAvailable!;
  }

  static bool? _setsidAvailable;
}

/// True when the idle window is enabled and [elapsed] has reached it.
///
/// The boundary is inclusive: exactly [seconds] of silence is already idle,
/// and `0` disables the window. Split out of the watchdog so both edges are
/// pinned without racing a real stopwatch.
bool idleWindowExpired(Duration elapsed, int seconds) =>
    seconds > 0 && elapsed >= Duration(seconds: seconds);

/// True when [elapsed] has reached the hard ceiling.
///
/// The boundary is inclusive, like [idleWindowExpired]: exactly [seconds] is
/// already past the ceiling.
bool hardCeilingExpired(Duration elapsed, int seconds) =>
    elapsed >= Duration(seconds: seconds);

/// The process group of [processId], or null when `ps` cannot say.
int? processGroupOf(int processId) {
  try {
    final result = Process.runSync('ps', <String>[
      '-o',
      'pgid=',
      '-p',
      '$processId',
    ]);
    if (result.exitCode != 0) return null;
    return int.tryParse(result.stdout.toString().trim());
  } on ProcessException {
    return null;
  }
}

/// [candidate] when it is safe to signal as a group, else null.
///
/// A group id is only signalled when it is known and is not the runner's
/// own: `kill -- -$pgid` on zci's group would kill zci and the shell that
/// launched it. An unverifiable group (no `ps`) is refused for the same
/// reason - the caller then signals the single child process instead.
int? safeSignalTarget(int candidate, int? ownGroup) {
  if (candidate <= 0) return null;
  if (ownGroup == null || candidate == ownGroup) return null;
  return candidate;
}

/// Signals a whole process group. The bash builtin is used because a
/// negative pid is a group id and the builtin accepts `--` to end options.
void _signalGroup(int pgid, String signal) {
  try {
    Process.runSync('bash', <String>[
      '-c',
      'kill -$signal -- -$pgid 2>/dev/null || true',
    ]);
  } on ProcessException {
    // No bash: the step's own tree is already gone with the runner.
  }
}
