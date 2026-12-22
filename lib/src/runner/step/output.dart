/// The output half of a step: its verdict, the bounded line buffer, and
/// the failure scan they share.
part of '../step_process.dart';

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
