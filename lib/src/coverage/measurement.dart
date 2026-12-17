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
  final passed = (percent * 100).floor() >= (min * 100).floor();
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
  final percent = lines == 0 ? 100.0 : (covered / lines) * 100;
  final payload = <String, Object?>{
    'package': package,
    'covered': covered,
    'lines': lines,
    'percent': double.parse(percent.toStringAsFixed(2)),
    'min': min,
    'passed': !suiteRed && (percent * 100).floor() >= (min * 100).floor(),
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

List<String> _tail(String output, {int count = 20}) {
  final lines = output
      .split('\n')
      .map((line) => line.trimRight())
      .where((line) => line.isNotEmpty)
      .toList();
  return lines.length <= count ? lines : lines.sublist(lines.length - count);
}

/// [_tail], minus the lines [diagnostics] already named.
///
/// The named block and the tail are two windows over the same output: on a
/// short output they overlap, and an unfiltered tail would print the same line
/// twice.
List<String> _unnamedTail(String output, List<String> diagnostics) {
  final tail = _tail(output);
  return tail.where((line) => !diagnostics.contains(line.trim())).toList();
}

/// How many lines an uncaught-exception block may gather before it ends.
///
/// The block normally ends at the first `#N` stack frame, but a message
/// printed without a trace (or a trace truncated mid-way) would otherwise
/// classify every following line as a diagnostic and swallow the output.
const int _maxExceptionLines = 20;

final RegExp _colorEscape = RegExp(r'\x1B\[[0-9;]*m');
final RegExp _failedSuffix = RegExp(r' \(failed.*\)$');
final RegExp _stackFrame = RegExp(r'^#\d+');
final RegExp _expandedFailure = RegExp(r'^(.*?)\s*\[E\]$');
final RegExp _progressPrefix = RegExp(r'^\d+:\d+ [^:]*: ');
final RegExp _numberedFailure = RegExp(r'^-\d+: (.+)$');

/// The failure block of a red process's output, extracted by MARKER rather
/// than by position.
///
/// A reporter writes the failing tests ABOVE its final counters, so [_tail]
/// alone keeps the count and loses every name. This gathers the named block
/// from each reporter shape: the GitHub reporter's failure group (and its
/// per-failure `❌` group titles), the expanded reporter's `Failing tests:`
/// summary, and the `[E]` / `-N:` lines as a fallback. An uncaught exception's
/// message is gathered too — it prints before its stack trace, which is what
/// the tail keeps.
List<String> _diagnostics(String output) {
  final lines = output
      .replaceAll(_colorEscape, '')
      .split('\n')
      .map((line) => line.trimRight())
      .toList();
  final found = <String>[];
  void add(String line) {
    final trimmed = line.trim();
    if (trimmed.isNotEmpty && !found.contains(trimmed)) found.add(trimmed);
  }

  var inFailedGroup = false;
  var inFailingTests = false;
  var inException = false;
  var exceptionLines = 0;
  for (final line in lines) {
    final trimmed = line.trim();
    if (trimmed.startsWith('::group::')) {
      final title = trimmed.substring('::group::'.length).trim();
      inFailedGroup = title.startsWith('Failed tests');
      if (title.startsWith('❌ ')) {
        add(title.substring('❌ '.length).replaceFirst(_failedSuffix, ''));
      }
      continue;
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
      exceptionLines = 1;
      add(trimmed);
      continue;
    }
    if (inException) {
      if (_stackFrame.hasMatch(trimmed) ||
          exceptionLines >= _maxExceptionLines) {
        inException = false;
      } else {
        add(trimmed);
        exceptionLines++;
        continue;
      }
    }
    final expanded = _expandedFailure.firstMatch(trimmed);
    if (expanded != null) {
      add(expanded.group(1)!.replaceFirst(_progressPrefix, ''));
      continue;
    }
    final numbered = _numberedFailure.firstMatch(trimmed);
    if (numbered != null) add(numbered.group(1)!);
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
