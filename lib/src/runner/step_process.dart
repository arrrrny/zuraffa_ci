/// The OS-process half of one workflow step: spawn, pump, watchdog, kill.
///
/// Split out of `runner.dart`, which mixed wave scheduling with process-group
/// spawning and stream pumping. Everything here answers one question: how does
/// a step's process tree run and die on this host?
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../cleanup.dart';
import '../script_guard.dart';
import '../secrets.dart';
import '../status.dart' show parseCpuTime;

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

/// The compact/expanded reporter's failure header trailer: `… [E]`.
final RegExp _failureHeaderEnd = RegExp(r'\[E\]\s*$');

/// The GitHub reporter's failure group opener: `::group::❌ …`.
final RegExp _failureHeaderGroup = RegExp(r'^::group::❌ ');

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
    _failureHeaderEnd.hasMatch(line) || _failureHeaderGroup.hasMatch(line);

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
final RegExp _suiteSummaryLine = RegExp(
  r'^\d\d:\d\d \+\d+ -\d+: Some tests failed\.',
);

bool _isSuiteSummary(String line) => _suiteSummaryLine.hasMatch(line);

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

/// The process-wide counter that keeps step temp files unique.
///
/// `DateTime.now().microsecondsSinceEpoch` alone is not a name: under
/// `parallelism > 1` two steps can start in the same microsecond, and the
/// second write then overwrites the first's script, wrapper or pid file - so
/// one step runs the other's command, or kills its process group. The counter
/// never repeats inside the process.
int _stepSequence = 0;

/// A collision-free name for one step temp file.
///
/// [stamp] is the microsecond clock (unique across processes), the monotonic
/// sequence is unique inside this process, and together they name every
/// script, wrapper and pid file a step creates.
String stepTempName(String prefix, int stamp, String suffix) =>
    '${prefix}_${stamp}_${_stepSequence++}$suffix';

/// Deletes [file] if it is there, ignoring an already-gone or unremovable file:
/// a leftover temp file must never mask the step's own verdict.
void _deleteQuietly(File file) {
  try {
    if (file.existsSync()) file.deleteSync();
  } on FileSystemException {
    // Best effort: the run's temp tree is removed with the run anyway.
  }
}

/// A bounded buffer of a step's output lines.
///
/// A plain cap is unsafe here: [_testFailureScan] and the calibration check act
/// on lines that can appear anywhere in the stream - a failure header, the
/// timeout exception under it, a test file name in its stack, a group boundary,
/// the suite summary, the off-platform marker - and a dropped one changes their
/// verdict. So every line those readers can act on is kept in arrival order,
/// a failure's block is kept up to its own budget (its assertion message and
/// exception lines are what a human triages the red with, and they match no
/// pattern), and only filler is capped, with the head and the tail of the
/// stream kept for a human reading the report.
///
/// Evidence is bounded too, because a failing test can print without end: two
/// budgets keep a runaway block (or a stream of them) from growing the buffer
/// until the runner runs out of memory. The per-block budget drops a block's
/// unclassified detail lines first; the total budget drops the oldest detail
/// before it drops a line a verdict reads, so headers, timeout lines, the
/// suite summary and `_test.dart` paths survive longest.
class StepOutputBuffer {
  StepOutputBuffer({
    this.maxLines = defaultMaxLines,
    int? maxEvidenceLines,
    int? maxFailureBlockLines,
  }) : maxEvidenceLines = maxEvidenceLines ?? defaultMaxEvidenceLines,
       maxFailureBlockLines =
           maxFailureBlockLines ?? defaultMaxFailureBlockLines,
       _headBudget = maxLines ~/ 2,
       _tailBudget = maxLines - maxLines ~/ 2;

  /// The default cap: generous for a failing step a human reads, tiny next to
  /// the million-line logs a mutation sweep can print.
  static const int defaultMaxLines = 2000;

  /// The most evidence lines kept across every failure block: the hard bound
  /// on what a hostile or runaway log can pin in memory.
  static const int defaultMaxEvidenceLines = 2000;

  /// The most unclassified detail lines one failure block may keep. Headers,
  /// timeout lines, test file names and group boundaries are kept on top.
  static const int defaultMaxFailureBlockLines = 200;

  /// The most filler lines kept; evidence and failure-block lines are kept on
  /// top of this.
  final int maxLines;

  /// The cap on all evidence kept, across every block.
  final int maxEvidenceLines;

  /// The cap on unclassified detail lines kept per failure block.
  final int maxFailureBlockLines;

  final int _headBudget;
  final int _tailBudget;
  final List<String> _head = <String>[];

  /// Every line the failure scan or the calibration check can act on, in
  /// arrival order. A verdict reads these, so the total cap evicts them last.
  final Queue<_EvidenceLine> _pinned = Queue<_EvidenceLine>();

  /// Unclassified lines of a failure block, in arrival order: the assertion
  /// message, the exception dump, the stack. A human triages with them, but no
  /// verdict reads them, so they are the first to go under either budget.
  final Queue<_EvidenceLine> _detail = Queue<_EvidenceLine>();

  final Queue<String> _tail = Queue<String>();
  int _dropped = 0;
  int _droppedEvidence = 0;
  int _sequence = 0;

  /// Detail lines admitted for the block being read; reset by its header.
  int _blockLines = 0;

  /// True while the lines being read belong to a failure block: from its
  /// header to the line [_testFailureScan] ends that block at.
  bool _inFailureBlock = false;

  /// Adds [line], keeping every line the failure scan or a human may need.
  void add(String line) {
    final critical = _isEvidence(line);
    if (_inFailureBlock || critical) {
      _addEvidence(line, critical: critical);
    } else if (_head.length < _headBudget) {
      _head.add(line);
    } else {
      _tail.add(line);
      if (_tail.length > _tailBudget) {
        _tail.removeFirst();
        _dropped += 1;
      }
    }
    // Mirror [_testFailureScan]'s block boundaries: a failure header opens a
    // block, and the next failure, the suite summary, a group header or the
    // group end closes it.
    if (_isFailureHeader(line)) {
      _inFailureBlock = true;
      _blockLines = 0;
    } else if (_isSuiteSummary(line) ||
        _isGroupEnd(line) ||
        line.startsWith('::group::')) {
      _inFailureBlock = false;
    }
  }

  /// Keeps one evidence line under both budgets.
  ///
  /// A [critical] line is one a verdict reads: it bypasses the per-block
  /// budget. Ordinary block detail is admitted only while the block is under
  /// [maxFailureBlockLines]. The total budget is enforced after every kept
  /// line, evicting the oldest detail first and the oldest critical line only
  /// when no detail is left.
  void _addEvidence(String line, {required bool critical}) {
    if (!critical && _blockLines >= maxFailureBlockLines) {
      _droppedEvidence += 1;
      return;
    }
    final entry = _EvidenceLine(_sequence++, line);
    if (critical) {
      _pinned.add(entry);
    } else {
      _detail.add(entry);
      _blockLines += 1;
    }
    while (_pinned.length + _detail.length > maxEvidenceLines) {
      if (_detail.isNotEmpty) {
        _detail.removeFirst();
        _droppedEvidence += 1;
      } else {
        _pinned.removeFirst();
        _droppedEvidence += 1;
      }
    }
  }

  /// The kept lines, in an order the failure scan reads unchanged.
  List<String> toList() {
    final pinned = _pinned.toList();
    final detail = _detail.toList();
    final evidence = <String>[];
    var i = 0;
    var j = 0;
    while (i < pinned.length || j < detail.length) {
      if (j >= detail.length ||
          (i < pinned.length && pinned[i].sequence < detail[j].sequence)) {
        evidence.add(pinned[i++].line);
      } else {
        evidence.add(detail[j++].line);
      }
    }
    return <String>[
      ..._head,
      ...evidence,
      if (_dropped > 0) '$_truncationMarker: $_dropped line(s) dropped',
      if (_droppedEvidence > 0)
        '$_truncationMarker: $_droppedEvidence evidence line(s) dropped',
      ..._tail,
    ];
  }

  /// True when [_testFailureScan] or the calibration check reads [line].
  ///
  /// This mirrors their predicates exactly: both failure-header shapes, every
  /// line that ends a block, the timeout exception, a test file name and the
  /// off-platform marker. Everything else is filler to them.
  static bool _isEvidence(String line) =>
      _isFailureHeader(line) ||
      _isSuiteSummary(line) ||
      _isGroupEnd(line) ||
      line.startsWith('::group::') ||
      _isTimeoutLine(line) ||
      _testFilePattern.hasMatch(line) ||
      line.contains(_offPlatformMarker);
}

/// One kept evidence line and its arrival index, so the pinned and detail
/// queues merge back into stream order.
class _EvidenceLine {
  _EvidenceLine(this.sequence, this.line);

  final int sequence;
  final String line;
}

const String _truncationMarker = '[zuraffa_ci] output truncated';

/// How long an abort lets a step's process group run its SIGTERM handlers
/// before escalating to SIGKILL.
///
/// SIGTERM is a request: a child with a cleanup handler (a mutation gate
/// restoring mutated sources) needs a moment to honour it. The window is short
/// on purpose - an abort must not wait on a child that ignores the signal.
const Duration abortGracePeriod = Duration(milliseconds: 500);

/// Waits up to [grace] for [alive] to report false, polling every [poll].
///
/// Returns true when the target exited inside the window. This is the abort
/// path's whole compromise: let a SIGTERM handler run, but never hold the
/// abort open on a process that ignores it - the caller escalates to SIGKILL
/// once this returns false. The wait is asynchronous: an abort runs while
/// other steps, timers and heartbeats share the isolate, and a synchronous
/// sleep would freeze all of them.
Future<bool> waitUntilGone(
  bool Function() alive, {
  required Duration grace,
  Duration poll = const Duration(milliseconds: 25),
}) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < grace) {
    if (!alive()) return true;
    await Future<void>.delayed(poll);
  }
  return !alive();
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

/// One heartbeat of a silent step: how long it has been quiet, and what the
/// step's process group CPU did across the sample window.
class StepHeartbeat {
  StepHeartbeat({required this.silence, this.cpuBefore, this.cpuAfter});

  /// How long the step has been quiet: no output and no advancing CPU
  /// evidence. An advancing sample restarts the clock, so a long busy suite
  /// reads as at most one heartbeat interval, not true output silence.
  final Duration silence;

  /// CPU time of the step's process group before the sample window.
  final Duration? cpuBefore;

  /// CPU time after it.
  final Duration? cpuAfter;

  /// True when CPU advanced, false when it was flat, null when unreadable.
  /// Only a readable, unchanged sample is the shape of a hang.
  bool? get cpuAdvancing =>
      cpuBefore == null || cpuAfter == null ? null : cpuAfter! > cpuBefore!;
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
    this.onRecord,
    this.heartbeatInterval,
    this.onHeartbeat,
    this.cpuSample,
    this.heartbeatSampleWindow = const Duration(seconds: 1),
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

  /// How long a step may go without emitting a byte or advancing its process
  /// group's CPU before the watchdog kills it. `0` disables the idle watchdog.
  final int? idleTimeoutSeconds;

  /// Receives every output record as it arrives, a record ending at `\r` or
  /// `\n`: test runners write their counters `\r`-ended, so a `\n`-only split
  /// would show nothing until the suite exits.
  final void Function(String record)? onRecord;

  /// How often a silent step proves it is alive. Null disables the heartbeat.
  final Duration? heartbeatInterval;

  /// Receives each heartbeat with the CPU evidence for its verdict.
  final void Function(StepHeartbeat beat)? onHeartbeat;

  /// Reads the CPU time of a process group. Injectable so a test can decide
  /// what the heartbeat sees without a real CPU burner.
  final Future<Duration?> Function(int groupId)? cpuSample;

  /// How long the CPU is sampled for before deciding "advancing".
  final Duration heartbeatSampleWindow;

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
    final scriptFile = File(
      p.join(runnerTemp.path, stepTempName('step', stamp, '.sh')),
    );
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
    final pidFile = File(
      p.join(runnerTemp.path, stepTempName('step_pgid', stamp, '')),
    );
    File? wrapperFile;
    // The per-step scratch files never outlive the step. The same cleanup
    // covers a spawn that throws before there is a process to own them.
    void deleteScratch() {
      _deleteQuietly(scriptFile);
      if (wrapperFile != null) _deleteQuietly(wrapperFile);
    }

    final Process process;
    try {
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
        final wrapper = File(
          p.join(runnerTemp.path, stepTempName('step_group', stamp, '.sh')),
        );
        wrapperFile = wrapper;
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
    } on ProcessException {
      deleteScratch();
      rethrow;
    }

    final cleanup = CleanupRegistry.instance;
    // An abort must take the step's whole tree with it. The group is resolved
    // at abort time (the wrapper's pid file lands just after the spawn) and is
    // never signalled when it is the runner's own.
    Future<void> abortStep() async {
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
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        if (pidFile.existsSync()) {
          group = int.tryParse(pidFile.readAsStringSync().trim()) ?? group;
        }
      }
      final target = group == null ? null : safeSignalTarget(group, own);
      if (target != null) {
        _signalGroup(target, 'TERM');
        // Give a cleanup handler a bounded moment before the uncatchable kill.
        if (!await waitUntilGone(
          () => _groupAlive(target),
          grace: abortGracePeriod,
        )) {
          _signalGroup(target, 'KILL');
        }
      } else {
        process.kill(ProcessSignal.sigterm);
        if (!await waitUntilGone(
          () => _processAlive(process.pid),
          grace: abortGracePeriod,
        )) {
          process.kill(ProcessSignal.sigkill);
        }
      }
    }

    cleanup.register(abortStep);
    try {
      final stopwatch = Stopwatch()..start();
      final activity = Stopwatch()..start();
      final lines = StepOutputBuffer();
      for (final command in guard.skipped) {
        lines.add(
          '[zuraffa_ci] SKIPPED-DESTRUCTIVE-CACHE-CMD: ${masker.mask(command)}',
        );
      }

      Future<void> pump(Stream<List<int>> stream) async {
        // Line-buffered so a secret split across two stream chunks is still
        // masked as one value, and so a partial line is not recorded twice.
        final buffer = StringBuffer();
        // The progress records are split independently of the recorded lines:
        // a `\r` ends a record but must not change what the output keeps.
        final records = StringBuffer();
        void record(String line) {
          final masked = masker.mask(line);
          lines.add(masked);
          if (verbose) emit('    │ $masked');
        }

        void recordEvents(String text) {
          if (onRecord == null) return;
          records.write(text);
          var pending = records.toString();
          var end = recordEnd(pending);
          while (end != -1) {
            final event = pending.substring(0, end);
            if (event.isNotEmpty) onRecord!(event);
            pending = pending.substring(end + 1);
            end = recordEnd(pending);
          }
          records
            ..clear()
            ..write(pending);
        }

        await for (final chunk in stream.transform(
          const Utf8Decoder(allowMalformed: true),
        )) {
          activity.reset();
          recordEvents(chunk);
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
        final trailing = records.toString();
        if (trailing.isNotEmpty) onRecord?.call(trailing);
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

      // A silent compile or a long suite emits nothing for minutes: the
      // heartbeat samples the step's process group CPU so a reader can tell
      // alive-quiet (CPU advancing) from a suspected hang (CPU flat) before
      // the idle watchdog fires, and an advancing sample restarts the idle
      // window so the watchdog never kills a working step. The evidence
      // protects the watchdog, not the display, so the timer is armed by the
      // interval alone and [onHeartbeat] is an optional consumer. The sample
      // is awaited between ticks, and a tick that lands while one is still
      // sampling is dropped.
      final heartbeatWindow = heartbeatInterval;
      Timer? heartbeat;
      var sampling = false;
      if (heartbeatWindow != null) {
        heartbeat = Timer.periodic(heartbeatWindow, (_) async {
          if (finished.isCompleted || sampling) return;
          final silence = activity.elapsed;
          if (silence < heartbeatWindow) return;
          sampling = true;
          try {
            final group = stepGroupPid(leader: process.pid, pidFile: pidFile);
            final sample = cpuSample ?? processGroupCpuTime;
            final before = await sample(group);
            await Future<void>.delayed(heartbeatSampleWindow);
            final after = await sample(group);
            if (finished.isCompleted) return;
            final beat = StepHeartbeat(
              silence: silence,
              cpuBefore: before,
              cpuAfter: after,
            );
            // A silent step that still burns CPU is working, not hung: CPU
            // evidence restarts the idle window exactly like a byte of output
            // does, so a long suite is not killed mid-run. A flat or
            // unreadable sample proves nothing and leaves the clock alone.
            if (beat.cpuAdvancing ?? false) activity.reset();
            onHeartbeat?.call(beat);
          } catch (_) {
            // An unreadable sample proves nothing; a heartbeat is evidence,
            // never a verdict, so it must not decide the run either.
          } finally {
            sampling = false;
          }
        });
      }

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
        heartbeat?.cancel();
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
        output: lines.toList(),
        timedOut: timedOut,
        hung: hung,
        advisory: advisory && exitCode != 0,
      );
    } finally {
      cleanup.unregister(abortStep);
      // The script/wrapper/pid files are per-step scratch: a shared
      // runnerTemp would otherwise accumulate one set per step forever.
      deleteScratch();
      _deleteQuietly(pidFile);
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

/// True while any process in [groupId] still exists.
bool _groupAlive(int groupId) => _alive('-$groupId');

/// True while [processId] still exists.
bool _processAlive(int processId) => _alive('$processId');

/// Whether `kill -0` finds [target] (a pid, or a negative process-group id).
///
/// A missing bash answers alive: the grace window then runs its full length,
/// which is the safe side - the escalation still happens.
bool _alive(String target) {
  try {
    return Process.runSync('bash', <String>[
          '-c',
          'kill -0 -- $target 2>/dev/null',
        ]).exitCode ==
        0;
  } on ProcessException {
    return true;
  }
}

/// The index ending the first record in [text], or -1 when none ended yet.
///
/// Both `\r` and `\n` end a record: the expanded test reporters separate their
/// counters with `\r`, so a `\n`-only split reports nothing until the suite
/// exits.
int recordEnd(String text) {
  final newline = text.indexOf('\n');
  final carriage = text.indexOf('\r');
  if (newline == -1) return carriage;
  if (carriage == -1) return newline;
  return carriage < newline ? carriage : newline;
}

/// The process group a step's CPU is sampled from.
///
/// Under `setsid` the spawned process is its own group leader. Elsewhere (the
/// macOS wrapper) the group leader is the child the wrapper recorded in
/// [pidFile]; a missing or unreadable file falls back to [leader] rather than
/// sampling nothing.
int stepGroupPid({required int leader, required File pidFile}) {
  if (pidFile.existsSync()) {
    final recorded = int.tryParse(pidFile.readAsStringSync().trim());
    if (recorded != null) return recorded;
  }
  return leader;
}

/// Sums the CPU time of every `ps -o pgid=,time=` row belonging to [groupId].
///
/// Null when no row matched: an absent group proves nothing, and the caller
/// must not read it as "no CPU burned". A row whose time column does not parse
/// is skipped, never summed as zero.
Duration? parseGroupCpuTime(String table, int groupId) {
  Duration? total;
  for (final line in table.split('\n')) {
    final fields = line.trim().split(RegExp(r'\s+'));
    if (fields.length < 2) continue;
    if (int.tryParse(fields.first) != groupId) continue;
    final cpu = parseCpuTime(fields.skip(1).join(' '));
    if (cpu == null) continue;
    total = (total ?? Duration.zero) + cpu;
  }
  return total;
}

/// The live CPU time of [groupId]'s processes, read from `ps`.
///
/// [run] is injectable so a test can decide what `ps` answers; the default is
/// the real process table.
Future<Duration?> processGroupCpuTime(
  int groupId, {
  Future<ProcessResult> Function(List<String> arguments)? run,
}) async {
  final result = await (run ?? (arguments) => Process.run('ps', arguments))(
    <String>['-eo', 'pgid=,time='],
  );
  if (result.exitCode != 0) return null;
  return parseGroupCpuTime('${result.stdout}', groupId);
}
