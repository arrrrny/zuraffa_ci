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
///   A source the exemption policy drops as a whole file is left out of the
///   bootstrap too: importing it would compile code no verdict grades, and the
///   web-only half of a conditional import (`dart:js_interop`) cannot compile on
///   the VM at all (zuraffa_ci#157).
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

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../cleanup.dart';
import '../model.dart';
import '../paths.dart';
import '../process.dart';
import '../progress.dart';
import '../sha256.dart';
import '../status.dart' show sampleProcessTreeCpu;
import '../workspace_command.dart' show ProcessStep, StreamingProcessStep;
import 'exemptions.dart';
import 'lcov.dart';

part 'args.dart';
part 'bootstrap.dart';
part 'floor.dart';
part 'hit_maps.dart';
part 'measurement.dart';
part 'reuse.dart';
part 'suite.dart';
part 'suite_output.dart';

/// Runs `coverage` and returns the process exit code.
///
/// Exit codes: 0 pass (or nothing to cover yet), 1 below `--min`, 2 usage,
/// 3 the suite itself failed.
class CoverageCommand {
  CoverageCommand({
    required this.root,
    ProcessStep? runProcess,
    StreamingProcessStep? streamProcess,
    this.clock,
    this.heartbeatInterval = const Duration(seconds: 30),
    Directory Function()? makeWorkdir,
    Directory Function()? makeCacheDir,
    void Function(String line)? report,
    void Function(String document)? emit,
    String? hostOs,
    String? offPlatformOs,
  }) : runProcess = runProcess ?? processRun,
       _makeWorkdir =
           makeWorkdir ??
           (() => Directory.systemTemp.createTempSync('zci_coverage_')),
       _makeCacheDir = makeCacheDir ?? defaultUserCacheDir,
       _report = report ?? stderr.writeln,
       _emit = emit ?? stdout.writeln,
       hostOs = normalizeOsName(hostOs ?? Platform.operatingSystem),
       offPlatformOs = _normalizeOffPlatform(offPlatformOs) {
    this.streamProcess =
        streamProcess ??
        (runProcess == null
            // The default runner can stream: keep its line sink.
            ? processRun
            // A substituted runner cannot; run it as given.
            : (executable, arguments, directory, {onLine}) =>
                  this.runProcess(executable, arguments, directory));
  }

  /// The package to measure.
  final String root;

  /// The OS this run is on, normalized (`linux`, `darwin`, `windows`). A
  /// per-OS floor is graded against this host's entry.
  final String hostOs;

  /// The OS the job's workflow was written for, when the job runs here anyway
  /// (`--run-off-platform`). Null on an on-platform run.
  final String? offPlatformOs;

  /// Normalizes an explicit off-platform target supplied by the outer CLI.
  /// Ambient environment is resolved at that boundary, never in nested users
  /// of this reusable command.
  static String? _normalizeOffPlatform(String? given) {
    if (given == null || given.trim().isEmpty) return null;
    return normalizeOsName(given);
  }

  /// How a command is executed; tests substitute a recorder.
  final ProcessStep runProcess;

  /// [runProcess] with a line sink, for the suite whose output is parsed.
  late final StreamingProcessStep streamProcess;

  /// Monotonic time source for progress; null uses a real stopwatch.
  final Duration Function()? clock;

  /// How long the suite may stay silent before a heartbeat proves it runs.
  final Duration heartbeatInterval;

  final Directory Function() _makeWorkdir;

  /// Where the user cache lives: the opt-in reuse cache and the run history.
  /// Tests point it at a temporary directory, so nothing writes into the
  /// measured checkout or the real cache.
  final Directory Function() _makeCacheDir;
  final void Function(String line) _report;
  final void Function(String document) _emit;

  /// Suffixes `format_coverage` reports but no policy measures: build
  /// artifacts, not hand-written sources.
  static const List<String> generatedSuffixes = <String>[
    '.g.dart',
    '.zorphy.dart',
  ];

  Future<int> run(List<String> arguments) async {
    final parser = _coverageParser();
    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      _report('coverage: ${error.message}\n\n${_coverageUsage(parser)}');
      return 2;
    }
    if (args['help'] as bool) {
      stdout.writeln(_coverageUsage(parser));
      return 0;
    }

    final request = _parseCoverageRequest(
      args,
      root: root,
      hostOs: hostOs,
      offPlatformOs: offPlatformOs,
      report: _report,
    );
    if (request == null) return 2;
    final failFast = request.failFast;
    final min = request.min;
    final floorChoice = request.floorChoice;
    final testTimeout = request.testTimeout;
    final concurrency = request.concurrency;
    final batchSize = request.batchSize;
    final tags = request.tags;
    final excludeTags = request.excludeTags;
    final lcovInputFile = request.lcovInputFile;
    final package = request.package;
    final usesFlutter = request.usesFlutter;
    final libRelative = request.libRelative;
    final libDir = request.libDir;
    final policy = request.policy;

    if (lcovInputFile != null) {
      try {
        final measurement = _measure(root, lcovInputFile, libRelative, policy);
        return _reportMeasurement(
          report: _report,
          emit: _emit,
          package: package,
          min: min,
          measurement: measurement,
          asJson: args['json'] as bool,
          hostOs: hostOs,
          offPlatformOs: offPlatformOs,
          floorSource: floorChoice?.source,
        );
      } on LcovFormatException catch (error) {
        _report('coverage: FAIL — $error');
        return 1;
      } on ExemptionException catch (error) {
        _report('coverage: FAIL — $error');
        return 1;
      }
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

    final stopwatch = Stopwatch()..start();
    final clock = this.clock ?? () => stopwatch.elapsed;
    final cacheDir = _makeCacheDir();
    final history = ProgressHistory(p.join(cacheDir.path, progressHistoryFile));
    final historyKey = progressHistoryKey('coverage', root);
    ProgressReporter? progress;
    final progressMode = args['progress'] as String;
    final snapshotPath = args['progress-file'] as String?;
    if (progressMode != 'none') {
      final sinks = <void Function(ProgressEvent)>[
        if (progressMode == 'json')
          (event) => _report(event.toJsonLine())
        else
          (event) => _report(renderPlain(event)),
        if (snapshotPath != null) SnapshotSink(snapshotPath).add,
      ];
      progress = ProgressReporter(
        operation: 'coverage',
        clock: clock,
        heartbeatInterval: heartbeatInterval,
        previousRun: history.durationFor(historyKey),
        emit: (event) {
          for (final sink in sinks) {
            sink(event);
          }
        },
      );
    }
    var ended = false;
    int finish(int code) {
      ended = true;
      progress?.end(exitCode: code);
      return code;
    }

    progress?.start();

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
      return finish(0);
    }

    final workdir = _makeWorkdir();
    final lcovArg = args['lcov'] as String?;
    final lcovPath = lcovArg == null
        ? p.join(workdir.path, 'lcov.info')
        : p.normalize(p.isAbsolute(lcovArg) ? lcovArg : p.join(root, lcovArg));
    var finalReportDelivered = false;
    final cleanup = CleanupRegistry.instance;
    // `flutter test --coverage` writes coverage/ into the checkout - even when
    // the suite goes red - so every exit path must restore the tree.
    final checkoutCoverage = Directory(p.join(root, 'coverage'));
    final checkoutReport = File(p.join(checkoutCoverage.path, 'lcov.info'));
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
        libRelative: libRelative,
        policy: policy,
      );
      final coverageDir = p.join(workdir.path, 'raw');
      // The measured tree is the only evidence of where this package's
      // sources live: a tree under lib/ keeps the standard lib/ package URI,
      // while a tree outside it (--lib pkg/lib) is resolved as its own package
      // root. A hardcoded lib/ would point every measured `package:` source at
      // a path that does not exist, and the formatter drops it silently.
      final packageUri =
          p.isWithin(p.join(root, 'lib'), p.join(root, libRelative))
          ? 'lib/'
          : '${p.toUri(p.relative(p.join(root, libRelative), from: root))}/';
      final packageConfig = File(p.join(workdir.path, 'package_config.json'));
      packageConfig.writeAsStringSync(
        jsonEncode(<String, Object?>{
          'configVersion': 2,
          'packages': <Object?>[
            <String, Object?>{
              'name': package,
              'rootUri': Directory(root).absolute.uri.toString(),
              'packageUri': packageUri,
            },
          ],
        }),
      );

      int measureAndReport(File lcov) {
        final measurement = _measure(root, lcov, libRelative, policy);
        return _reportMeasurement(
          report: _report,
          emit: _emit,
          package: package,
          min: min,
          measurement: measurement,
          asJson: asJson,
          hostOs: hostOs,
          offPlatformOs: offPlatformOs,
          floorSource: floorChoice?.source,
        );
      }

      final cacheEntry = (args['reuse-coverage'] as bool)
          ? Directory(
              p.join(
                cacheDir.path,
                'coverage-cache',
                _coverageReuseKey(
                  root: root,
                  libDir: libDir,
                  testDir: testDir,
                  usesFlutter: usesFlutter,
                  tags: tags,
                  excludeTags: excludeTags,
                  hostOs: hostOs,
                ),
              ),
            )
          : null;
      final cachedLcov = cacheEntry == null
          ? null
          : File(p.join(cacheEntry.path, 'lcov.info'));
      if (cachedLcov != null && cachedLcov.existsSync()) {
        _report(
          'coverage: reusing the previous measurement '
          '(${p.basename(cacheEntry!.path).substring(0, 12)})',
        );
        progress?.phase('measure');
        return finish(measureAndReport(cachedLcov));
      }

      // `flutter test` collects coverage only with --coverage; --coverage-path
      // merely names the lcov file it writes. It needs no
      // coverage:format_coverage step; `dart test` records raw VM JSON first.
      final suiteRun = _SuiteRun(
        command: this,
        root: root,
        libRelative: libRelative,
        package: package,
        workdir: workdir,
        coverageDir: coverageDir,
        packageConfig: packageConfig,
        checkoutReport: checkoutReport,
        checkoutCoverage: checkoutCoverage,
        coverageExisted: coverageExisted,
        usesFlutter: usesFlutter,
        failFast: failFast,
        testTimeout: testTimeout,
        tags: tags,
        excludeTags: excludeTags,
        concurrency: concurrency,
        progress: progress,
        heartbeatInterval: heartbeatInterval,
        asJson: asJson,
        min: min,
        lcovPath: lcovPath,
        bootstrap: bootstrap,
        relativeTest: relativeTest,
        batchSize: batchSize,
        testDir: testDir,
      );
      final suiteCode = await suiteRun.run();
      finalReportDelivered = suiteRun.delivered;
      if (suiteCode != null) return finish(suiteCode);

      final file = File(lcovPath);

      if (cacheEntry != null) {
        try {
          cacheEntry.createSync(recursive: true);
          File(lcovPath).copySync(p.join(cacheEntry.path, 'lcov.info'));
        } on FileSystemException {
          // A cache that cannot be written is not worth failing a verdict over.
        }
      }

      progress?.phase('measure');
      final measured = measureAndReport(file);
      // Only a run that did the whole planned work predicts the next one:
      // the history is the ETA fallback, so a red or aborted run must not
      // shorten it.
      if (measured == 0) history.record(historyKey, clock());
      return finish(measured);
    } on LcovFormatException catch (error) {
      _report('coverage: FAIL — $error');
      return finish(1);
    } on ExemptionException catch (error) {
      _report('coverage: FAIL — $error');
      return finish(1);
    } finally {
      if (!ended) {
        // An unexpected exception skips every finish() path, but the contract
        // still promises exactly one terminal event per run.
        progress?.end(exitCode: 4, outcome: 'interrupted');
      }
      if (usesFlutter && !coverageExisted && checkoutCoverage.existsSync()) {
        try {
          if (checkoutReport.existsSync() &&
              (!finalReportDelivered ||
                  !_samePath(checkoutReport.path, lcovPath))) {
            checkoutReport.deleteSync();
          }
          if (checkoutCoverage.listSync().isEmpty &&
              (!finalReportDelivered ||
                  !_samePath(
                    checkoutCoverage.path,
                    File(lcovPath).parent.path,
                  ))) {
            checkoutCoverage.deleteSync();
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
}
