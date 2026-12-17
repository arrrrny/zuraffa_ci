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
///   measurement, every exempted line is printed, `--exempt-file` drops a
///   whole path, and `--exempt-marker` drops a whole file carrying generator
///   output's header text. Anything unreadable or unbounded is a hard error.
/// * **the runner follows the package.** `--runner auto` (the default) runs
///   `flutter test --coverage` when the pubspec declares Flutter, else
///   `dart test --coverage`; the bootstrap stays outside the checkout in both
///   cases, and the lcov `flutter test` writes into the checkout is moved to
///   the workdir and its directory removed.
library;

import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../cleanup.dart';
import '../paths.dart';
import '../process.dart';
import '../workspace_command.dart' show ProcessStep;
import 'exemptions.dart';
import 'lcov.dart';

part 'bootstrap.dart';
part 'measurement.dart';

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
  }) : runProcess = runProcess ?? processRun,
       _makeWorkdir =
           makeWorkdir ??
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
    '.zorphy.dart',
  ];

  Future<int> run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption(
        'min',
        defaultsTo: '100',
        help: 'Required line-coverage percentage of the package\'s own lib/.',
      )
      ..addOption(
        'lcov',
        help:
            'Write the lcov report here. Default: the temp workdir, so '
            'nothing lands in the checkout.',
      )
      ..addOption(
        'lib',
        defaultsTo: 'lib',
        help: 'The tree whose lines are measured (relative to the package).',
      )
      ..addOption(
        'test-dir',
        defaultsTo: 'test',
        help: 'The suite to run with the bootstrap appended.',
      )
      ..addOption(
        'test-concurrency',
        defaultsTo: '2',
        help: 'The `dart test -j` / `flutter test -j` value (default 2).',
      )
      ..addOption(
        'sdk',
        allowed: <String>['auto', 'dart', 'flutter'],
        defaultsTo: 'auto',
        help:
            'Which test runner to use. auto picks flutter when the package '
            'declares Flutter (default auto).',
      )
      ..addOption(
        'runner',
        allowed: const <String>['auto', 'dart', 'flutter'],
        defaultsTo: 'auto',
        help:
            'The suite runner. auto (default) picks flutter when the package '
            'declares it, else dart; dart / flutter force one.',
      )
      ..addMultiOption(
        'exempt-file',
        valueHelp: 'glob',
        help:
            'Leave a whole lib path out of the measurement (repeatable, '
            'e.g. "src/**/*.g.dart").',
      )
      ..addMultiOption(
        'exempt-marker',
        valueHelp: 'text',
        help:
            'Leave a whole lib file out when its source contains this text '
            '(repeatable, e.g. "// GENERATED BY zuraffa_codegen").',
      )
      ..addMultiOption(
        'exempt-declaration',
        valueHelp: 'regex',
        help:
            'Exempt the body of any top-level declaration whose simple name '
            'matches (repeatable). Default: ^\\\$ — the zorphy '
            'generator-input archetypes.',
      )
      ..addFlag(
        'no-exempt',
        negatable: false,
        help: 'Measure every line: no declaration or file exemption.',
      )
      ..addFlag(
        'json',
        negatable: false,
        help:
            'Print the machine-readable report on stdout. The human report '
            'goes to stderr.',
      )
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

    final package = _packageName(root);
    if (package == null) {
      _report(
        'coverage: no package name — ${p.join(root, 'pubspec.yaml')} is '
        'missing, or carries no "name:"',
      );
      return 2;
    }
    final sdk = args['sdk'] as String;
    final runner = args['runner'] as String;
    // --sdk and --runner are two spellings of the same choice (each landed
    // independently); an explicit value from either wins over auto-detection,
    // --sdk first when both are explicit.
    final bool? sdkForced = sdk == 'auto' ? null : sdk == 'flutter';
    final bool? runnerForced = runner == 'auto' ? null : runner == 'flutter';
    final usesFlutter = sdkForced ?? runnerForced ?? _usesFlutter(root);

    final libRelative = args['lib'] as String;
    final libDir = Directory(p.join(root, libRelative));
    if (!inside(root, libDir.path)) {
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
      _report(
        'coverage: no $testRelative/ directory under $root — there is no '
        'suite to measure',
      );
      return 2;
    }

    final sources = _sources(root, libDir);
    final asJson = args['json'] as bool;
    if (sources.isEmpty) {
      // A scaffold whose lib/ holds no source is a VACUOUS pass: nothing to
      // cover yet, and the gate starts enforcing with the first file. Saying so
      // is the point — a silent green is what this replaces.
      _report('coverage: VACUOUS PASS — no .dart source under $libRelative/');
      _report(
        'coverage: nothing to cover yet; the $min% gate enforces from the '
        'first source',
      );
      if (asJson) {
        _emit(
          _json(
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
          ),
        );
      }
      return 0;
    }

    final workdir = _makeWorkdir();
    final cleanup = CleanupRegistry.instance;
    // `flutter test --coverage` writes coverage/ into the checkout - even when
    // the suite goes red - so every exit path must restore the tree.
    final checkoutCoverage = Directory(p.join(root, 'coverage'));
    final coverageExisted = checkoutCoverage.existsSync();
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
      final bootstrap = _writeBootstrap(
        root,
        workdir,
        package,
        sources,
        usesFlutter: usesFlutter,
      );
      final coverageDir = p.join(workdir.path, 'raw');
      final lcovPath =
          (args['lcov'] as String?) ?? p.join(workdir.path, 'lcov.info');

      // `flutter test` collects coverage only with --coverage; --coverage-path
      // merely names the lcov file it writes. It needs no
      // coverage:format_coverage step; `dart test` records raw VM JSON first.
      final suite = usesFlutter
          ? await runProcess('flutter', <String>[
              'test',
              '--coverage',
              '--concurrency',
              '$concurrency',
              '-j',
              '$concurrency',
              '--coverage-path',
              lcovPath,
              _slashes(relativeTest),
              bootstrap,
            ], root)
          : await runProcess('dart', <String>[
              'test',
              '--coverage=$coverageDir',
              '-j',
              '$concurrency',
              _slashes(relativeTest),
              bootstrap,
            ], root);
      if (suite.exitCode != 0) {
        // Coverage of a red suite is not a verdict: some lines did not run
        // because the suite stopped, not because they are untested.
        _report(
          'coverage: the suite failed — coverage of a red suite cannot be '
          'trusted (exit ${suite.exitCode})',
        );
        final suiteOutput = '${suite.stdout}\n${suite.stderr}';
        final diagnostics = _diagnostics(suiteOutput);
        if (diagnostics.isNotEmpty) {
          _report('coverage: failing tests:');
          for (final line in diagnostics) {
            _report('  $line');
          }
        }
        for (final line in _tail(suiteOutput)) {
          _report('  $line');
        }
        if (asJson) {
          _emit(
            _json(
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
            ),
          );
        }
        return 3;
      }

      if (usesFlutter) {
        // `flutter test --coverage` writes lcov into the checkout (or to the
        // --coverage-path when the SDK honours it). Move it into the workdir;
        // the finally removes the directory this run created, so the tree
        // stays as it was.
        final produced = File(p.join(checkoutCoverage.path, 'lcov.info'));
        if (produced.existsSync()) {
          produced.copySync(lcovPath);
          if (coverageExisted) {
            _report(
              'coverage: left the pre-existing ${checkoutCoverage.path} in '
              'place (flutter test overwrote its lcov.info)',
            );
          }
        } else if (!File(lcovPath).existsSync()) {
          _report('coverage: flutter test wrote no coverage/lcov.info');
          return 2;
        }
      } else {
        _foldBootstrapCoverage(workdir, coverageDir);

        final formatted = await runProcess('dart', <String>[
          'run',
          'coverage:format_coverage',
          '--lcov',
          '--in=$coverageDir',
          '--out=$lcovPath',
        ], root);
        if (formatted.exitCode != 0) {
          _report(
            'coverage: could not format the report ($lcovPath) — the '
            'coverage package must be resolvable from this package, which it is '
            'when `test` is a dev dependency',
          );
          final formatOutput = '${formatted.stdout}\n${formatted.stderr}';
          final diagnostics = _diagnostics(formatOutput);
          if (diagnostics.isNotEmpty) {
            _report('coverage: formatter diagnostics:');
            for (final line in diagnostics) {
              _report('  $line');
            }
          }
          for (final line in _tail(formatOutput)) {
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
              markers: args['exempt-marker'] as List<String>,
            );

      final measurement = _measure(root, file, libRelative, policy);
      return _reportMeasurement(
        report: _report,
        emit: _emit,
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
      if (usesFlutter && !coverageExisted) {
        try {
          if (checkoutCoverage.existsSync()) {
            checkoutCoverage.deleteSync(recursive: true);
          }
        } on FileSystemException {
          // A locked coverage directory is not worth failing a verdict over.
        }
      }
      cleanup.unregister(removeWorkdir);
      try {
        if (workdir.existsSync()) workdir.deleteSync(recursive: true);
      } on FileSystemException {
        // A locked temp directory is not worth failing a verdict over.
      }
    }
  }

  String _usage(ArgParser parser) => '''
Usage: zci coverage [--min 100] [--lcov <path>] [--lib lib] [--test-dir test]
                    [--test-concurrency 2] [--sdk auto|dart|flutter]
                    [--runner auto|dart|flutter] [--exempt-file <glob>]
                    [--exempt-marker <text>]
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
  sdk                --sdk auto (default) runs `flutter test` when the package
                     declares Flutter, else `dart test`; --sdk dart|flutter
                     forces one
  runner             --runner auto (default) runs `flutter test` when the
                     package declares Flutter, else `dart test`; --runner
                     dart|flutter forces one
  exemptions         --exempt-declaration leaves out the body of a declaration
                     whose name matches (default ^\\\$, the zorphy
                     generator-input archetypes); --exempt-file leaves out a
                     whole path; --exempt-marker leaves out a whole file whose
                     source contains the text (e.g. // GENERATED BY
                     zuraffa_codegen). Every exempted line is printed

Exit codes: 0 pass (or nothing to cover yet), 1 below --min, 2 usage, 3 the
suite itself failed — coverage of a red suite cannot be trusted.

${parser.usage}''';
}
