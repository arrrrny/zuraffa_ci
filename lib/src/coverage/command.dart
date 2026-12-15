/// The `zci coverage` subcommand: the 100% line-coverage gate, generalised for
/// any Dart package.
///
/// `zuraffa_core` implemented this as a ~120-line repository script
/// (`scripts/check_coverage.sh`). Every property that script earned the hard way
/// is kept here, and one is tightened:
///
/// * **only the package's own `lib/` is measured.** The lcov also carries every
///   pub-cache dependency and the test files themselves.
/// * **coverage completeness.** `dart test --coverage` records only the files
///   that were COMPILED, so a lib source no test imports is absent from the
///   report and would pass vacuously. A throwaway bootstrap test importing every
///   non-generated lib source is added to the same run, which compiles them all.
///   It lives in a temp directory — never in the checkout — so the tree is
///   byte-identical before and after, and `test/coverage_command_test.dart`
///   proves it.
/// * **a floor, a reported shortfall, and a red suite that is not a verdict.**
///   `--min` (default 100), every uncovered line named, and exit 3 when the
///   suite itself failed: coverage of a red suite cannot be trusted.
/// * **one narrow, loud exemption.** The body of a top-level declaration whose
///   name matches `--exempt-declaration` (default `^\$`, the fleet's zorphy
///   generator-input archetypes — zuraffa_core#94) is left out of the
///   measurement, every exempted line is printed, and `--exempt-file` drops a
///   whole path. Anything unreadable or unbounded is a hard error.
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../cleanup.dart';
import '../workspace_command.dart' show ProcessStep;
import 'exemptions.dart';
import 'lcov.dart';

/// Runs `coverage` and returns the process exit code.
///
/// Exit codes: 0 pass (or nothing to cover yet), 1 below `--min`, 2 usage,
/// 3 the suite itself failed.
class CoverageCommand {
  CoverageCommand({
    required this.root,
    ProcessStep? runProcess,
    Directory Function()? makeWorkdir,
    void Function(String line)? report,
    void Function(String document)? emit,
  })  : runProcess = runProcess ?? _run,
        _makeWorkdir = makeWorkdir ??
            (() => Directory.systemTemp.createTempSync('zci_coverage_')),
        _report = report ?? stderr.writeln,
        _emit = emit ?? stdout.writeln;

  /// The package to measure.
  final String root;

  /// How a command is executed; tests substitute a recorder.
  final ProcessStep runProcess;

  final Directory Function() _makeWorkdir;
  final void Function(String line) _report;
  final void Function(String document) _emit;

  /// Suffixes `format_coverage` reports but no policy measures: build
  /// artifacts, not hand-written sources.
  static const List<String> generatedSuffixes = <String>[
    '.g.dart',
    '.zorphy.dart'
  ];

  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption('min',
          defaultsTo: '100',
          help: 'Required line-coverage percentage of the package\'s own lib/.')
      ..addOption('lcov',
          help: 'Write the lcov report here. Default: the temp workdir, so '
              'nothing lands in the checkout.')
      ..addOption('lib',
          defaultsTo: 'lib',
          help: 'The tree whose lines are measured (relative to the package).')
      ..addOption('test-dir',
          defaultsTo: 'test',
          help: 'The suite to run with the bootstrap appended.')
      ..addOption('test-concurrency',
          defaultsTo: '2',
          help: 'The `dart test -j` / `flutter test -j` value (default 2).')
      ..addOption('sdk',
          allowed: <String>['auto', 'dart', 'flutter'],
          defaultsTo: 'auto',
          help: 'Which test runner to use. auto picks flutter when the '
              'package declares Flutter (default auto).')
      ..addMultiOption('exempt-file',
          valueHelp: 'glob',
          help: 'Leave a whole lib path out of the measurement (repeatable, '
              'e.g. "src/**/*.g.dart").')
      ..addMultiOption('exempt-declaration',
          valueHelp: 'regex',
          help:
              'Exempt the body of any top-level declaration whose simple name '
              'matches (repeatable). Default: ^\\\$ — the zorphy '
              'generator-input archetypes.')
      ..addFlag('no-exempt',
          negatable: false,
          help: 'Measure every line: no declaration or file exemption.')
      ..addFlag('json',
          negatable: false,
          help: 'Print the machine-readable report on stdout. The human report '
              'goes to stderr.')
      ..addFlag('help', abbr: 'h', negatable: false, help: 'Show this help.');

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      _report('coverage: ${error.message}\n\n${_usage(parser)}');
      return 2;
    }
    if (args['help'] as bool) {
      stdout.writeln(_usage(parser));
      return 0;
    }

    final min = double.tryParse(args['min'] as String);
    if (min == null || min < 0 || min > 100) {
      _report('coverage: --min needs a percentage between 0 and 100');
      return 2;
    }
    final concurrency = int.tryParse(args['test-concurrency'] as String);
    if (concurrency == null || concurrency < 1) {
      _report('coverage: --test-concurrency needs a number, 1 or more');
      return 2;
    }

    final package = _packageName();
    if (package == null) {
      _report('coverage: no package name — ${p.join(root, 'pubspec.yaml')} is '
          'missing, or carries no "name:"');
      return 2;
    }
    final sdk = args['sdk'] as String;
    final usesFlutter =
        sdk == 'flutter' || (sdk == 'auto' && _declaresFlutter(_pubspec()));

    final libRelative = args['lib'] as String;
    final libDir = Directory(p.join(root, libRelative));
    if (!_inside(root, libDir.path)) {
      _report('coverage: --lib must live inside the package ($root)');
      return 2;
    }
    if (!libDir.existsSync()) {
      _report('coverage: no $libRelative/ directory under $root');
      return 2;
    }
    final testRelative = args['test-dir'] as String;
    final testDir = Directory(p.join(root, testRelative));

    // The suite must be named RELATIVE to the package: `dart test
    // --coverage=DIR` writes a suite's coverage beside the suite file when the
    // path is absolute, which would drop `*.vm.json` files into the checkout
    // and leave the report empty. A test dir outside the package is refused for
    // the same reason — nothing this command runs may write into a tree it does
    // not own.
    final relativeTest = p.relative(testDir.absolute.path, from: root);
    if (p.isAbsolute(relativeTest) || relativeTest.startsWith('..')) {
      _report('coverage: --test-dir must live inside the package ($root)');
      return 2;
    }
    if (!testDir.existsSync()) {
      _report('coverage: no $testRelative/ directory under $root — there is no '
          'suite to measure');
      return 2;
    }

    final sources = _sources(libDir);
    final asJson = args['json'] as bool;
    if (sources.isEmpty) {
      // A scaffold whose lib/ holds no source is a VACUOUS pass: nothing to
      // cover yet, and the gate starts enforcing with the first file. Saying so
      // is the point — a silent green is what this replaces.
      _report('coverage: VACUOUS PASS — no .dart source under $libRelative/');
      _report(
          'coverage: nothing to cover yet; the $min% gate enforces from the '
          'first source');
      if (asJson) {
        _emit(_json(
          package: package,
          min: min,
          vacuous: true,
          files: const <FileCoverage>[],
          covered: 0,
          lines: 0,
          exemptedLines: 0,
          exemptedFiles: const <String>[],
          generated: const <String>[],
          suiteRed: false,
        ));
      }
      return 0;
    }

    final workdir = _makeWorkdir();
    final cleanup = CleanupRegistry.instance;
    void removeWorkdir() {
      try {
        if (workdir.existsSync()) workdir.deleteSync(recursive: true);
      } on FileSystemException {
        // A locked temp directory is not worth failing a verdict over.
      }
    }

    // A signal skips the finally below; the handler deletes the workdir.
    cleanup.register(removeWorkdir);
    try {
      final bootstrap =
          _writeBootstrap(workdir, package, sources, usesFlutter: usesFlutter);
      final coverageDir = p.join(workdir.path, 'raw');
      final lcovPath =
          (args['lcov'] as String?) ?? p.join(workdir.path, 'lcov.info');

      // `flutter test` writes lcov itself (--coverage-path), so it needs no
      // coverage:format_coverage step; `dart test` records raw VM JSON first.
      final suite = usesFlutter
          ? await runProcess(
              'flutter',
              <String>[
                'test',
                '-j',
                '$concurrency',
                '--coverage-path',
                lcovPath,
                _slashes(relativeTest),
                bootstrap,
              ],
              root,
            )
          : await runProcess(
              'dart',
              <String>[
                'test',
                '--coverage=$coverageDir',
                '-j',
                '$concurrency',
                _slashes(relativeTest),
                bootstrap,
              ],
              root,
            );
      if (suite.exitCode != 0) {
        // Coverage of a red suite is not a verdict: some lines did not run
        // because the suite stopped, not because they are untested.
        _report(
            'coverage: the suite failed — coverage of a red suite cannot be '
            'trusted (exit ${suite.exitCode})');
        for (final line in _tail('${suite.stdout}\n${suite.stderr}')) {
          _report('  $line');
        }
        if (asJson) {
          _emit(_json(
            package: package,
            min: min,
            vacuous: false,
            files: const <FileCoverage>[],
            covered: 0,
            lines: 0,
            exemptedLines: 0,
            exemptedFiles: const <String>[],
            generated: const <String>[],
            suiteRed: true,
          ));
        }
        return 3;
      }

      if (!usesFlutter) {
        _foldBootstrapCoverage(workdir, coverageDir);

        final formatted = await runProcess(
          'dart',
          <String>[
            'run',
            'coverage:format_coverage',
            '--lcov',
            '--in=$coverageDir',
            '--out=$lcovPath',
          ],
          root,
        );
        if (formatted.exitCode != 0) {
          _report('coverage: could not format the report ($lcovPath) — the '
              'coverage package must be resolvable from this package, which it is '
              'when `test` is a dev dependency');
          for (final line
              in _tail('${formatted.stdout}\n${formatted.stderr}')) {
            _report('  $line');
          }
          return 2;
        }
      }
      final file = File(lcovPath);
      if (!file.existsSync()) {
        _report('coverage: $lcovPath was not produced');
        return 2;
      }

      final policy = (args['no-exempt'] as bool)
          ? ExemptionPolicy(declarationPatterns: const <String>[])
          : ExemptionPolicy(
              declarationPatterns:
                  (args['exempt-declaration'] as List<String>).isEmpty
                      ? null
                      : args['exempt-declaration'] as List<String>,
              filePatterns: args['exempt-file'] as List<String>,
            );

      final measurement = _measure(file, libRelative, policy);
      return _reportMeasurement(
        package: package,
        min: min,
        measurement: measurement,
        asJson: asJson,
      );
    } on LcovFormatException catch (error) {
      _report('coverage: FAIL — $error');
      return 1;
    } on ExemptionException catch (error) {
      _report('coverage: FAIL — $error');
      return 1;
    } finally {
      cleanup.unregister(removeWorkdir);
      try {
        if (workdir.existsSync()) workdir.deleteSync(recursive: true);
      } on FileSystemException {
        // A locked temp directory is not worth failing a verdict over.
      }
    }
  }

  /// True when [candidate] is [root] itself or lives below it.
  static bool _inside(String root, String candidate) {
    final normalizedRoot = p.normalize(root);
    final normalizedCandidate = p.normalize(candidate);
    return normalizedCandidate == normalizedRoot ||
        p.isWithin(normalizedRoot, normalizedCandidate);
  }

  /// Writes the throwaway bootstrap into [workdir] and returns its path.
  ///
  /// It imports every lib source that is not a `part of` (a part belongs to
  /// another library and cannot be imported), so the suite's report carries a
  /// record for each one. It never touches the checkout.
  String _writeBootstrap(
    Directory workdir,
    String package,
    List<String> sources, {
    required bool usesFlutter,
  }) {
    final buffer = StringBuffer()
      ..writeln(
          '// GENERATED by `zci coverage` — imports every lib source so the')
      ..writeln(
          '// coverage report is complete. Written to a temp directory and')
      ..writeln('// deleted on exit; it never enters the checkout.')
      // A Flutter package's tests run under flutter_test; a pure Dart package's
      // resolve package:test.
      ..writeln(usesFlutter
          ? "import 'package:flutter_test/flutter_test.dart';"
          : "import 'package:test/test.dart';");
    for (final source in sources) {
      final file = File(p.join(root, source));
      final text = file.readAsStringSync();
      if (_isPartOf(text)) continue;
      buffer.writeln(
          "import 'package:$package/${p.posix.joinAll(p.split(source).skip(1))}';");
    }
    buffer
      ..writeln()
      ..writeln('void main() {')
      ..writeln("  test('coverage bootstrap', () { expect(true, isTrue); });")
      ..writeln('}');
    final path = p.join(workdir.path, '_zci_coverage_bootstrap_test.dart');
    File(path).writeAsStringSync(buffer.toString());
    return path;
  }

  /// The lib sources, relative to the package root (`lib/src/a.dart`), sorted so
  /// two runs read the same tree the same way.
  List<String> _sources(Directory libDir) {
    final sources = <String>[];
    for (final entity in libDir.listSync(recursive: true)) {
      if (entity is! File) continue;
      if (!entity.path.endsWith('.dart')) continue;
      final relative =
          p.posix.joinAll(p.split(p.relative(entity.path, from: root)));
      if (_isGenerated(relative)) continue;
      sources.add(relative);
    }
    sources.sort();
    return sources;
  }

  /// Moves the bootstrap's own coverage record into the report directory.
  ///
  /// The bootstrap has to be named absolutely (it lives in a temp dir, never in
  /// the checkout), and that is exactly the shape `dart test` writes beside
  /// instead of into `--coverage=`. Its record is the one that carries the lib
  /// sources no test imports — the whole point of the bootstrap — so losing it
  /// silently would put the vacuous pass back.
  void _foldBootstrapCoverage(Directory workdir, String coverageDir) {
    final destination = Directory(p.join(coverageDir, 'bootstrap'))
      ..createSync(recursive: true);
    for (final entity in workdir.listSync()) {
      if (entity is! File || !entity.path.endsWith('.vm.json')) continue;
      entity.copySync(p.join(destination.path, p.basename(entity.path)));
    }
  }

  bool _isPartOf(String source) =>
      RegExp(r'^\s*part\s+of\s', multiLine: true).hasMatch(source);

  bool _isGenerated(String relative) =>
      generatedSuffixes.any((suffix) => relative.endsWith(suffix));

  String? _packageName() {
    final name = _pubspec()?['name'];
    if (name is! String || name.trim().isEmpty) return null;
    return name.trim();
  }

  /// The package's parsed pubspec, or null when it is missing or unreadable.
  YamlMap? _pubspec() {
    final pubspec = File(p.join(root, 'pubspec.yaml'));
    if (!pubspec.existsSync()) return null;
    final yaml = loadYaml(pubspec.readAsStringSync());
    return yaml is YamlMap ? yaml : null;
  }

  /// Whether [doc] declares Flutter: a `flutter` SDK dependency, or
  /// `flutter_test` in dev_dependencies.
  static bool _declaresFlutter(YamlMap? doc) {
    if (doc == null) return false;
    for (final section in <String>['dependencies', 'dev_dependencies']) {
      final dependencies = doc[section];
      if (dependencies is YamlMap &&
          (dependencies.containsKey('flutter') ||
              dependencies.containsKey('flutter_test'))) {
        return true;
      }
    }
    return false;
  }

  /// Keeps the package's own lib records, applies the policy, and totals them.
  _Measurement _measure(File lcov, String libRelative, ExemptionPolicy policy) {
    final report = LcovReport.parse(lcov.readAsStringSync());
    final rootPath = _canonical(root);
    final libPath = '$rootPath/${_slashes(libRelative)}';
    final files = <FileCoverage>[];
    final generated = <String>[];
    final exemptedFiles = <String>[];
    final exempted = <String>[];
    var exemptedLines = 0;

    for (final record in report.under(libPath)) {
      final relative = _slashes(record.path.substring(libPath.length + 1));
      final measuredPath = '$libRelative/$relative';

      if (_isGenerated(relative)) {
        generated.add(measuredPath);
        continue;
      }
      if (policy.exemptsFile(relative)) {
        exemptedFiles.add(measuredPath);
        continue;
      }

      var effective = record;
      final ranges = policy.rangesForFile(record.path);
      final owners = <int, String>{};
      for (final range in ranges) {
        for (final line in record.lines) {
          if (range.contains(line.number)) {
            owners[line.number] = range.declaration;
          }
        }
      }
      for (final entry in (owners.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key)))) {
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

  int _reportMeasurement({
    required String package,
    required double min,
    required _Measurement measurement,
    required bool asJson,
  }) {
    final lines = measurement.lines;
    final covered = measurement.covered;
    final percent = lines == 0 ? 100.0 : (covered / lines) * 100;

    for (final line in measurement.exempted) {
      _report('exempt: $line');
    }
    if (measurement.exemptedLines > 0) {
      _report(
          'coverage: ${measurement.exemptedLines} exempted line(s) left out '
          'by policy — every one is named above');
    }
    if (measurement.exemptedFiles.isNotEmpty) {
      _report('coverage: ${measurement.exemptedFiles.length} file(s) not '
          'measured by policy: ${measurement.exemptedFiles.join(', ')}');
    }
    if (measurement.generated.isNotEmpty) {
      _report('coverage: ${measurement.generated.length} generated file(s) not '
          'measured (${generatedSuffixes.join(', ')})');
    }

    if (lines == 0) {
      _report(
          'coverage: VACUOUS PASS — 0 executable lines in the measured tree '
          'after exemptions');
      _report(
          'coverage: the $min% gate enforces from the first executable line');
      if (asJson) {
        _emit(_json(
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
        ));
      }
      return 0;
    }

    _report('coverage: $package $covered / $lines executable lines covered '
        '(${percent.toStringAsFixed(2)}%)');
    final passed = (percent * 100).floor() >= (min * 100).floor();
    final short = measurement.files
        .where((file) => file.lines > 0 && file.uncovered > 0)
        .toList();
    for (final file in short) {
      _report('  ${file.path}: ${file.covered}/${file.lines} covered '
          '(${file.uncovered} uncovered: ${file.uncoveredLines.join(', ')})');
    }
    if (!passed) {
      _report(
          'coverage: FAIL — ${percent.toStringAsFixed(2)}% < required $min%');
    } else {
      _report(
          'coverage: pass — ${percent.toStringAsFixed(2)}% >= required $min%');
    }

    if (asJson) {
      _emit(_json(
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
      ));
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

  String _usage(ArgParser parser) => '''
Usage: zci coverage [--min 100] [--lcov <path>] [--lib lib] [--test-dir test]
                    [--test-concurrency 2] [--sdk auto|dart|flutter]
                    [--exempt-file <glob>]
                    [--exempt-declaration <regex>] [--no-exempt] [--json]

Runs the suite with coverage, formats lcov, and holds the package's own lib/ to
a line-coverage floor.

  only lib/          the lcov also carries pub-cache dependencies and the test
                     files themselves; only this package's lib/ is measured
  completeness       `dart test --coverage` records only COMPILED files, so a
                     lib source no test imports would pass vacuously. A
                     throwaway bootstrap test imports every non-generated lib
                     source in the same run; it lives in a temp directory, never
                     in the checkout, and the tree is byte-identical afterwards
  flutter            --sdk auto (default) runs `flutter test -j N
                     --coverage-path` when the package declares Flutter, which
                     writes lcov directly; --sdk dart forces `dart test`
  exemptions         --exempt-declaration leaves out the body of a declaration
                     whose name matches (default ^\\\$, the zorphy
                     generator-input archetypes); --exempt-file leaves out a
                     whole path. Every exempted line is printed

Exit codes: 0 pass (or nothing to cover yet), 1 below --min, 2 usage, 3 the
suite itself failed — coverage of a red suite cannot be trusted.

${parser.usage}''';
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

Future<ProcessResult> _run(
  String executable,
  List<String> arguments,
  String directory,
) =>
    Process.run(executable, arguments, workingDirectory: directory);
