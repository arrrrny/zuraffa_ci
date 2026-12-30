part of 'command.dart';

/// Keeps the package's own lib records, applies the policy, and totals them.
_Measurement _measure(
  String root,
  File lcov,
  String libRelative,
  ExemptionPolicy policy,
) {
  final report = LcovReport.parse(lcov.readAsStringSync());
  final rootPath = _canonical(root);
  final givenRoot = _slashes(Directory(root).absolute.path);
  final libPath = '$rootPath/${_slashes(libRelative)}';
  final files = <FileCoverage>[];
  final generated = <String>[];
  final exemptedFiles = <String>[];
  final exempted = <String>[];
  var exemptedLines = 0;

  // The lcov may spell the tree through the path as given while the
  // filesystem resolves it (`/var` -> `/private/var` on macOS): reconcile the
  // two spellings before matching, or a real record is silently dropped.
  String reconcile(String path) {
    final slashed = _slashes(path);
    if (!slashed.startsWith('$givenRoot/')) return slashed;
    return '$rootPath/${slashed.substring(givenRoot.length + 1)}';
  }

  for (final record in report.records) {
    // `flutter test --coverage` writes SF paths relative to the package root
    // (`lib/src/x.dart`) while `format_coverage` writes absolute ones: resolve
    // a relative record against the root before matching, or every Flutter
    // record is silently dropped and the gate passes vacuously.
    final given = _slashes(record.path);
    final absolute = p.isAbsolute(given)
        ? record.path
        : p.normalize(p.join(givenRoot, given));
    final recordPath = reconcile(absolute);
    if (!recordPath.startsWith('$libPath/')) continue;
    final relative = recordPath.substring(libPath.length + 1);
    final measuredPath = '$libRelative/$relative';
    // A relative record is read through its resolved path; an absolute one
    // keeps its own spelling (a Windows-shaped report names the file that way).
    final sourcePath = p.isAbsolute(given) ? record.path : recordPath;

    if (_isGenerated(relative)) {
      generated.add(measuredPath);
      continue;
    }
    if (policy.exemptsFile(relative)) {
      exemptedFiles.add(measuredPath);
      continue;
    }
    if (policy.markers.isNotEmpty &&
        policy.exemptsContent(_readMeasured(sourcePath))) {
      exemptedFiles.add(measuredPath);
      continue;
    }

    var effective = record;
    final ranges = policy.rangesForFile(sourcePath);
    final owners = <int, String>{};
    for (final range in ranges) {
      for (final line in record.lines) {
        if (range.contains(line.number)) {
          owners[line.number] = range.declaration;
        }
      }
    }
    for (final entry
        in (owners.entries.toList()..sort((a, b) => a.key.compareTo(b.key)))) {
      effective = effective.withoutLine(entry.key);
      exemptedLines += 1;
      exempted.add('$measuredPath:${entry.key} (${entry.value})');
    }
    files.add(FileCoverage(path: measuredPath, record: effective));
  }
  files.sort((a, b) => a.path.compareTo(b.path));

  return _Measurement(
    files: files,
    generated: generated,
    exemptedFiles: exemptedFiles,
    exempted: exempted,
    exemptedLines: exemptedLines,
  );
}

/// The measured source at [path], read for a content-based exemption.
///
/// Fail closed: the lcov names a file the tree does not have, so report and
/// tree disagree and the gate must not guess.
String _readMeasured(String path) {
  try {
    return File(path).readAsStringSync();
  } on FileSystemException {
    throw ExemptionException('measured source missing on disk: $path');
  }
}

/// Exact floor comparison in integer basis points: `covered / lines >= min`
/// without IEEE-754 rounding, whose double `.floor()` lets a ratio strictly
/// below the floor through when `min * 100` rounds down (9/11 covered against
/// an 81.82% floor passed while short by two lines' worth of basis points).
bool _meetsFloor(int covered, int lines, double min) {
  final minBps = (min * 100).round();
  return covered * 10000 >= minBps * lines;
}

int _reportMeasurement({
  required void Function(String) report,
  required void Function(String) emit,
  required String package,
  required double min,
  required _Measurement measurement,
  required bool asJson,
  String? hostOs,
  String? offPlatformOs,
  String? floorSource,
}) {
  final lines = measurement.lines;
  final covered = measurement.covered;
  final percent = lines == 0 ? 100.0 : (covered / lines) * 100;

  for (final line in measurement.exempted) {
    report('exempt: $line');
  }
  if (measurement.exemptedLines > 0) {
    report(
      'coverage: ${measurement.exemptedLines} exempted line(s) left out '
      'by policy — every one is named above',
    );
  }
  if (measurement.exemptedFiles.isNotEmpty) {
    report(
      'coverage: ${measurement.exemptedFiles.length} file(s) not '
      'measured by policy: ${measurement.exemptedFiles.join(', ')}',
    );
  }
  if (measurement.generated.isNotEmpty) {
    report(
      'coverage: ${measurement.generated.length} generated file(s) not '
      'measured (${CoverageCommand.generatedSuffixes.join(', ')})',
    );
  }

  if (lines == 0) {
    final hasPolicyExclusion =
        measurement.exemptedLines > 0 ||
        measurement.exemptedFiles.isNotEmpty ||
        measurement.generated.isNotEmpty;
    if (min > 0 && measurement.files.isEmpty && !hasPolicyExclusion) {
      // The instrument ran and measured nothing while the tree has sources
      // and no policy excused them: an empty report is a failure, never
      // coverage — a gate that passes it has measured no suite at all.
      report(
        'coverage: FAIL — 0 executable lines measured (empty LCOV) against '
        'the required $min% floor',
      );
      if (asJson) {
        emit(
          _json(
            package: package,
            min: min,
            vacuous: false,
            files: measurement.files,
            covered: covered,
            lines: lines,
            exemptedLines: measurement.exemptedLines,
            exemptedFiles: measurement.exemptedFiles,
            generated: measurement.generated,
            suiteRed: false,
          ),
        );
      }
      return 1;
    }
    report(
      'coverage: VACUOUS PASS — 0 executable lines in the measured tree '
      'after exemptions',
    );
    report('coverage: the $min% gate enforces from the first executable line');
    if (asJson) {
      emit(
        _json(
          package: package,
          min: min,
          vacuous: true,
          files: measurement.files,
          covered: covered,
          lines: lines,
          exemptedLines: measurement.exemptedLines,
          exemptedFiles: measurement.exemptedFiles,
          generated: measurement.generated,
          suiteRed: false,
        ),
      );
    }
    return 0;
  }

  report(
    'coverage: $package $covered / $lines executable lines covered '
    '(${percent.toStringAsFixed(2)}%)',
  );
  final passed = _meetsFloor(covered, lines, min);
  final short = measurement.files
      .where((file) => file.lines > 0 && file.uncovered > 0)
      .toList();
  for (final file in short) {
    report(
      '  ${file.path}: ${file.covered}/${file.lines} covered '
      '(${file.uncovered} uncovered: ${file.uncoveredLines.join(', ')})',
    );
  }
  if (!passed) {
    report('coverage: FAIL — ${percent.toStringAsFixed(2)}% < required $min%');
    if (offPlatformOs != null) {
      // The floor is a calibration for the CI platform, not a property of the
      // code: an off-platform shortfall is inconclusive, and the line says so
      // in a marker the runner reads (zuraffa_ci#68).
      final sourceNote = floorSource == null || floorSource == offPlatformOs
          ? ''
          : ', floor from $floorSource';
      report(
        'coverage: zci-off-platform-inconclusive: '
        '${percent.toStringAsFixed(2)}% < $min% floor; calibrated for '
        '$offPlatformOs, host ${hostOs ?? 'unknown'}$sourceNote',
      );
    }
  } else {
    report('coverage: pass — ${percent.toStringAsFixed(2)}% >= required $min%');
  }

  if (asJson) {
    emit(
      _json(
        package: package,
        min: min,
        vacuous: false,
        files: measurement.files,
        covered: covered,
        lines: lines,
        exemptedLines: measurement.exemptedLines,
        exemptedFiles: measurement.exemptedFiles,
        generated: measurement.generated,
        suiteRed: false,
      ),
    );
  }
  return passed ? 0 : 1;
}

String _json({
  required String package,
  required double min,
  required bool vacuous,
  required List<FileCoverage> files,
  required int covered,
  required int lines,
  required int exemptedLines,
  required List<String> exemptedFiles,
  required List<String> generated,
  required bool suiteRed,
}) {
  final percent = lines == 0
      ? (vacuous ? 100.0 : 0.0)
      : (covered / lines) * 100;
  final floorMet = lines == 0
      ? (vacuous || min <= 0)
      : _meetsFloor(covered, lines, min);
  final payload = <String, Object?>{
    'package': package,
    'covered': covered,
    'lines': lines,
    'percent': double.parse(percent.toStringAsFixed(2)),
    'min': min,
    'passed': !suiteRed && floorMet,
    'vacuous': vacuous,
    'suiteRed': suiteRed,
    'files': <Map<String, Object?>>[
      for (final file in files)
        <String, Object?>{
          'path': file.path,
          'covered': file.covered,
          'lines': file.lines,
          'percent': double.parse(file.percent.toStringAsFixed(2)),
          'uncovered': file.uncoveredLines,
        },
    ],
    'exempted': <String, Object?>{
      'lines': exemptedLines,
      'files': exemptedFiles,
    },
    'generated': generated,
  };
  return const JsonEncoder.withIndent('  ').convert(payload);
}

List<String> _tail(
  String output, {
  int count = 20,
  Set<String> exclude = const <String>{},
}) {
  final lines = output
      .split('\n')
      .map((line) => line.trimRight())
      .where(
        (line) => line.isNotEmpty && !exclude.contains(_plain(line).trim()),
      )
      .toList();
  return lines.length <= count ? lines : lines.sublist(lines.length - count);
}

/// The line without its color escapes, so the diagnostics and the tail
/// compare the same text.
String _plain(String line) => line.replaceAll(_colorEscape, '');

/// The most lines an uncaught exception's message may contribute to the
/// diagnostics block. A VM stack trace normally ends the block at its first
/// `#N` frame; a trace-less (or truncated) exception would otherwise swallow
/// every following line, so the block is capped.
const int _exceptionBlockMaxLines = 20;

final RegExp _colorEscape = RegExp(r'\x1B\[[0-9;]*m');
final RegExp _failedSuffix = RegExp(r' \(failed.*\)$');
final RegExp _stackFrame = RegExp(r'^#\d+');
final RegExp _expandedFailure = RegExp(r'^(.*?)\s*\[E\]$');
final RegExp _progressPrefix = RegExp(r'^\d+:\d+ [^:]*: ');
final RegExp _numberedFailure = RegExp(r'^-\d+: (.+)$');

/// The failure block of a red process's output: the lines [named] in the
/// report, plus every raw line the tail must [excluded] from its window.
class _Diagnostics {
  final List<String> named = <String>[];
  final Set<String> excluded = <String>{};

  /// Records one diagnostic: [line] as reported, [raw] as it appeared in the
  /// output (the same text when the line is not transformed).
  void add(String line, {String? raw}) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return;
    excluded.add((raw ?? line).trim());
    if (!named.contains(trimmed)) named.add(trimmed);
  }
}

/// The failure block of a red process's output, extracted by MARKER rather
/// than by position.
///
/// A reporter writes the failing tests ABOVE its final counters, so [_tail]
/// alone keeps the count and loses every name. This gathers the named block
/// from each reporter shape: the GitHub reporter's failure group (and its
/// per-failure `❌` group titles), the expanded reporter's `Failing tests:`
/// summary, and the `[E]` / `-N:` lines as a fallback. A failure's whole block
/// is gathered, not just its header: the assertion message and the exception
/// lines under it are what triages the red, and none of them matches a marker
/// of its own, so a tail window would drop them (zuraffa_ci#132). An uncaught
/// exception's message is gathered too — it prints before its stack trace,
/// which is what the tail keeps. That block ends at the first `#N` frame or
/// after [_exceptionBlockMaxLines] lines, so a trace-less exception cannot
/// swallow the rest of the output.
///
/// A named line may be a rewritten form of its source line (the `[E]` name,
/// the `-N:` group, the `❌` title), so the raw line is recorded beside it and
/// the tail excludes that too.
_Diagnostics _diagnostics(String output) {
  final lines = output
      .replaceAll(_colorEscape, '')
      .split('\n')
      .map((line) => line.trimRight())
      .toList();
  final found = _Diagnostics();
  void add(String line, {String? raw}) => found.add(line, raw: raw);

  var inFailedGroup = false;
  var inFailingTests = false;
  var inException = false;
  var exceptionLines = 0;
  // A failure block is everything between its header and the line the next
  // failure, the summary or the group boundary starts. Its error lines match
  // no marker, so only this state keeps them.
  var inFailureBlock = false;
  // A GitHub failure group ends at its `::endgroup::`; an `[E]` block ends at
  // the next progress record, which the group's own output never starts with.
  var blockFromGroup = false;
  for (final line in lines) {
    final trimmed = line.trim();
    if (trimmed.startsWith('::group::')) {
      final title = trimmed.substring('::group::'.length).trim();
      inFailedGroup = title.startsWith('Failed tests');
      blockFromGroup = title.startsWith('❌ ');
      inFailureBlock = blockFromGroup;
      if (blockFromGroup) {
        add(
          title.substring('❌ '.length).replaceFirst(_failedSuffix, ''),
          raw: trimmed,
        );
      }
      continue;
    }
    if (inFailureBlock) {
      if (trimmed.startsWith('::endgroup::')) {
        inFailureBlock = false;
        continue;
      }
      final expanded = _expandedFailure.firstMatch(trimmed);
      if (expanded != null) {
        add(expanded.group(1)!.replaceFirst(_progressPrefix, ''), raw: trimmed);
        blockFromGroup = false;
        continue;
      }
      if (!blockFromGroup && _progressPrefix.hasMatch(trimmed)) {
        inFailureBlock = false;
        // Fall through: a passing progress record is not part of the block.
      } else {
        add(trimmed);
        continue;
      }
    }
    if (inFailedGroup) {
      if (trimmed.startsWith('::endgroup::')) {
        inFailedGroup = false;
      } else {
        add(trimmed);
      }
      continue;
    }
    if (trimmed.startsWith('Failing tests:')) {
      inFailingTests = true;
      continue;
    }
    if (inFailingTests) {
      if (trimmed.isEmpty) {
        inFailingTests = false;
      } else {
        add(trimmed);
      }
      continue;
    }
    if (trimmed.startsWith('Unhandled exception:')) {
      inException = true;
      exceptionLines = 0;
      add(trimmed);
      continue;
    }
    if (inException) {
      if (_stackFrame.hasMatch(trimmed)) {
        inException = false;
        continue;
      }
      if (exceptionLines >= _exceptionBlockMaxLines) {
        inException = false;
      } else {
        exceptionLines++;
        add(trimmed);
        continue;
      }
    }
    final expanded = _expandedFailure.firstMatch(trimmed);
    if (expanded != null) {
      add(expanded.group(1)!.replaceFirst(_progressPrefix, ''), raw: trimmed);
      inFailureBlock = true;
      blockFromGroup = false;
      continue;
    }
    final numbered = _numberedFailure.firstMatch(trimmed);
    if (numbered != null) add(numbered.group(1)!, raw: trimmed);
  }
  return found;
}

String _slashes(String path) => path.replaceAll(r'\', '/');

/// The path with its symlinks resolved, so a lcov written by the VM
/// (`/private/tmp/...`) and a package given as `/tmp/...` still agree.
String _canonical(String path) {
  final directory = Directory(path);
  try {
    if (directory.existsSync()) {
      return _slashes(directory.resolveSymbolicLinksSync());
    }
  } on FileSystemException {
    // Fall through to the path as given.
  }
  return _slashes(directory.absolute.path);
}

class _Measurement {
  _Measurement({
    required this.files,
    required this.generated,
    required this.exemptedFiles,
    required this.exempted,
    required this.exemptedLines,
  });

  final List<FileCoverage> files;
  final List<String> generated;
  final List<String> exemptedFiles;
  final List<String> exempted;
  final int exemptedLines;

  int get lines => files.fold<int>(0, (sum, file) => sum + file.lines);
  int get covered => files.fold<int>(0, (sum, file) => sum + file.covered);
}
