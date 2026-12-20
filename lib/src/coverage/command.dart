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
import '../workspace_command.dart' show ProcessStep, StreamingProcessStep;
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
    final parser = ArgParser()
      ..addOption(
        'min',
        defaultsTo: '100',
        help: 'Required line-coverage percentage of the package\'s own lib/.',
      )
      ..addOption(
        'floor-file',
        valueHelp: 'path',
        help:
            'Read the floor from this file instead of --min: a bare number '
            'is the calibrated default, "<os> <number>" lines override it '
            'per OS, and the host\'s entry is the one graded.',
      )
      ..addOption(
        'test-timeout',
        valueHelp: 'duration',
        help:
            'Per-test timeout passed to the suite runner (e.g. 90s). Default: '
            '90s under --run-off-platform (ZCI_OFF_PLATFORM set), else the '
            'runner\'s own.',
      )
      ..addOption(
        'lcov',
        help:
            'Write the lcov report here. A relative path resolves against '
            'the package root. Default: the temp workdir, so nothing lands '
            'in the checkout.',
      )
      ..addOption(
        'lcov-input',
        valueHelp: 'path',
        help:
            'Grade an existing lcov report instead of running the suite and '
            'formatter (mutually exclusive with --batch-size).',
      )
      ..addOption(
        'batch-size',
        valueHelp: 'N',
        help:
            'Run test files in batches of N, format and delete raw VM JSON '
            'after each batch, run the bootstrap in its own final batch, and '
            'merge the resulting lcov reports.',
      )
      ..addMultiOption(
        'tags',
        valueHelp: 'tag',
        help:
            'Run only tests with ALL of these tags (repeatable; '
            'boolean selectors such as "a || b" are supported).',
      )
      ..addMultiOption(
        'exclude-tags',
        valueHelp: 'tag',
        help:
            'Exclude tests matching these tags from the coverage run '
            '(repeatable or comma-separated).',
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
      ..addOption(
        'progress',
        allowed: const <String>['auto', 'plain', 'json', 'none'],
        defaultsTo: 'auto',
        help:
            'Progress rendering on the diagnostic stream: auto (plain text), '
            'plain, json (one event per line) or none.',
      )
      ..addOption(
        'progress-file',
        valueHelp: 'path',
        help:
            'Also write the latest status (one JSON document) to this path, '
            'replaced atomically at every update.',
      )
      ..addFlag(
        'fail-fast',
        defaultsTo: true,
        help:
            'Stop the suite at the first failing test: coverage of a red '
            'suite is not a verdict (--no-fail-fast runs every test).',
      )
      ..addFlag(
        'reuse-coverage',
        negatable: false,
        help:
            'Reuse the previous measurement when the manifests, lib/ and '
            'test/ are unchanged (a content hash keys the cache).',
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

    final failFast = args['fail-fast'] as bool;
    final minGiven = args.wasParsed('min');
    var min = double.tryParse(args['min'] as String);
    if (minGiven && (min == null || min < 0 || min > 100)) {
      _report('coverage: --min needs a percentage between 0 and 100');
      return 2;
    }
    _FloorChoice? floorChoice;
    final floorFileArg = args['floor-file'] as String?;
    if (!minGiven && floorFileArg != null) {
      final floorFile = File(
        p.isAbsolute(floorFileArg) ? floorFileArg : p.join(root, floorFileArg),
      );
      if (!floorFile.existsSync()) {
        _report('coverage: --floor-file ${floorFile.path} does not exist');
        return 2;
      }
      final _CoverageFloor table;
      try {
        table = _CoverageFloor.parse(floorFile.readAsStringSync());
      } on _FloorFormatException catch (error) {
        _report(
          'coverage: ${floorFile.path} is not a floor table: ${error.message}',
        );
        return 2;
      }
      floorChoice = table.resolve(hostOs, offPlatformOs);
      min = floorChoice.floor;
      if (floorChoice.warning != null) {
        _report('coverage-floor: ${floorChoice.warning}');
      }
    }
    min ??= 100;
    final testTimeout =
        args['test-timeout'] as String? ??
        (offPlatformOs == null ? null : '90s');
    final concurrency = int.tryParse(args['test-concurrency'] as String);
    if (concurrency == null || concurrency < 1) {
      _report('coverage: --test-concurrency needs a number, 1 or more');
      return 2;
    }

    final batchSizeRaw = args['batch-size'] as String?;
    int? batchSize;
    if (batchSizeRaw != null) {
      batchSize = int.tryParse(batchSizeRaw);
      if (batchSize == null || batchSize < 1) {
        _report('coverage: --batch-size needs a number, 1 or more');
        return 2;
      }
    }

    final lcovInputArg = args['lcov-input'] as String?;
    if (lcovInputArg != null && batchSize != null) {
      _report('coverage: --lcov-input cannot be combined with --batch-size');
      return 2;
    }

    final List<String> tags;
    final List<String> excludeTags;
    try {
      tags = _parseTags(args['tags'] as List<String>, '--tags');
      excludeTags = _parseTags(
        args['exclude-tags'] as List<String>,
        '--exclude-tags',
      );
    } on FormatException catch (error) {
      _report('coverage: ${error.message}');
      return 2;
    }

    File? lcovInputFile;
    if (lcovInputArg != null) {
      final candidate = File(
        p.isAbsolute(lcovInputArg) ? lcovInputArg : p.join(root, lcovInputArg),
      );
      if (!candidate.existsSync()) {
        _report('coverage: --lcov-input ${candidate.path} does not exist');
        return 2;
      }
      lcovInputFile = candidate;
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

    // One policy for every path: the report's exemptions and the bootstrap's
    // import set must agree, or a file is compiled that no verdict grades.
    final policy = _policyFor(args);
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
          min: min ?? 100,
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
      final testFileCount = _countTestFiles(testDir) + 1;
      progress?.phase('suite', unit: 'test files', total: testFileCount);
      var passedTests = 0;
      var failedTests = 0;
      var skippedTests = 0;
      String? currentTestFile;
      String? suiteDetail;
      final seenTestFiles = <String>{};
      void onSuiteLine(String line) {
        final parsed = _parseTestLine(line);
        if (parsed == null) return;
        passedTests = parsed.passed;
        failedTests = parsed.failed;
        skippedTests = parsed.skipped;
        final file = parsed.file;
        if (file != null) {
          currentTestFile = file;
          seenTestFiles.add(file);
        }
        // The counters ride on every advance, not only when a new test file
        // appears: a suite that runs many tests inside one file still shows
        // +N -M ~K moving, and the file denominator stays the one completed
        // count (completed never exceeds total).
        suiteDetail =
            '$passedTests passed, $failedTests failed, $skippedTests skipped'
            '${currentTestFile == null ? '' : ': $currentTestFile'}';
        progress?.update(
          seenTestFiles.isEmpty ? 0 : seenTestFiles.length - 1,
          total: testFileCount,
          detail: suiteDetail,
        );
      }

      Future<int?> runOneBatch({
        required List<String> targets,
        required String batchCoverageDir,
        required String batchLcovPath,
        required bool includesBootstrap,
      }) async {
        final initialCheckoutReport = _FileStamp.read(checkoutReport);
        // A silent compile is the case the heartbeat exists for: while the
        // suite runs, a periodic tick proves the operation is still alive and
        // repeats the latest counters and the tree's CPU time when readable.
        var suiteRunning = true;
        final heartbeat = progress == null
            ? null
            : Timer.periodic(heartbeatInterval, (_) async {
                final cpu = await processTreeCpuTime(pid);
                if (!suiteRunning) return;
                progress!.tick(detail: suiteDetail, cpu: cpu);
              });
        final ProcessResult suite;
        try {
          suite = usesFlutter
              ? await streamProcess(
                  'flutter',
                  <String>[
                    'test',
                    if (failFast) '--fail-fast',
                    '--coverage',
                    if (testTimeout != null) ...<String>[
                      '--timeout',
                      testTimeout,
                    ],
                    for (final tag in tags) ...<String>['--tags', tag],
                    for (final tag in excludeTags) ...<String>[
                      '--exclude-tags',
                      tag,
                    ],
                    '--concurrency',
                    '$concurrency',
                    '-j',
                    '$concurrency',
                    '--coverage-path',
                    batchLcovPath,
                    ...targets,
                  ],
                  root,
                  onLine: progress == null ? null : onSuiteLine,
                )
              : await streamProcess(
                  'dart',
                  <String>[
                    'test',
                    if (failFast) '--fail-fast',
                    if (testTimeout != null) ...<String>[
                      '--timeout',
                      testTimeout,
                    ],
                    for (final tag in tags) ...<String>['--tags', tag],
                    for (final tag in excludeTags) ...<String>[
                      '--exclude-tags',
                      tag,
                    ],
                    '--coverage=$batchCoverageDir',
                    '-j',
                    '$concurrency',
                    ...targets,
                  ],
                  root,
                  onLine: progress == null ? null : onSuiteLine,
                );
        } finally {
          suiteRunning = false;
          heartbeat?.cancel();
        }
        if (suite.exitCode != 0) {
          // Coverage of a red suite is not a verdict: some lines did not run
          // because the suite stopped, not because they are untested.
          _report(
            'coverage: the suite failed — coverage of a red suite cannot be '
            'trusted (exit ${suite.exitCode})',
          );
          final suiteOutput = '${suite.stdout}\n${suite.stderr}';
          final diagnostics = _diagnostics(suiteOutput);
          if (diagnostics.named.isNotEmpty) {
            _report('coverage: failing tests:');
            for (final line in diagnostics.named) {
              _report('  $line');
            }
          }
          for (final line in _tail(
            suiteOutput,
            exclude: diagnostics.excluded,
          )) {
            _report('  $line');
          }
          if (asJson) {
            _emit(
              _json(
                package: package,
                min: min ?? 100,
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
          // Newer Flutter honours --coverage-path; older versions write the
          // checkout report instead. Never let that fallback overwrite a direct
          // report, and never copy a file onto itself.
          final direct = File(batchLcovPath);
          final produced = checkoutReport;
          final sameReport = _samePath(produced.path, direct.path);
          final checkoutReportChanged =
              produced.existsSync() && !initialCheckoutReport.matches(produced);
          if (!direct.existsSync() && checkoutReportChanged && !sameReport) {
            direct.parent.createSync(recursive: true);
            produced.copySync(direct.path);
          }
          if (produced.existsSync() && !sameReport) {
            if (coverageExisted && checkoutReportChanged) {
              _report(
                'coverage: left the pre-existing ${checkoutCoverage.path} in '
                'place (flutter test overwrote its lcov.info)',
              );
            } else if (checkoutReportChanged) {
              // Remove only this batch's fallback so a later batch cannot reuse
              // it. The requested final report is copied after the batch and is
              // preserved by the outer cleanup.
              try {
                produced.deleteSync();
              } on FileSystemException {
                // Cleaned again in the outer finally.
              }
            }
          }
          if (!direct.existsSync()) {
            _report('coverage: flutter test wrote no coverage/lcov.info');
            return 2;
          }
        } else {
          if (includesBootstrap) {
            _foldBootstrapCoverage(workdir, batchCoverageDir);
          }
          _keepMeasuredHitMaps(
            root: root,
            libRelative: libRelative,
            package: package,
            coverage: Directory(batchCoverageDir),
          );
          progress?.phase('format');
          final formatted = await runProcess('dart', <String>[
            'run',
            'coverage:format_coverage',
            '--lcov',
            '--package=${Directory(root).absolute.path}',
            '--packages=${packageConfig.path}',
            '--report-on=$libRelative',
            '--in=$batchCoverageDir',
            '--out=$batchLcovPath',
          ], root);
          if (formatted.exitCode != 0) {
            _report(
              'coverage: could not format the report ($batchLcovPath) — the '
              'coverage package must be resolvable from this package, which it '
              'is when `test` is a dev dependency',
            );
            final formatOutput = '${formatted.stdout}\n${formatted.stderr}';
            final diagnostics = _diagnostics(formatOutput);
            if (diagnostics.named.isNotEmpty) {
              _report('coverage: formatter diagnostics:');
              for (final line in diagnostics.named) {
                _report('  $line');
              }
            }
            for (final line in _tail(
              formatOutput,
              exclude: diagnostics.excluded,
            )) {
              _report('  $line');
            }
            return 2;
          }
        }
        if (!File(batchLcovPath).existsSync()) {
          _report('coverage: $batchLcovPath was not produced');
          return 2;
        }
        return null;
      }

      if (batchSize == null) {
        final batchLcovPath = usesFlutter
            ? p.join(workdir.path, 'flutter-lcov.info')
            : lcovPath;
        final failed = await runOneBatch(
          targets: <String>[_slashes(relativeTest), bootstrap],
          batchCoverageDir: coverageDir,
          batchLcovPath: batchLcovPath,
          includesBootstrap: true,
        );
        if (failed != null) return finish(failed);
        if (usesFlutter && !_samePath(batchLcovPath, lcovPath)) {
          File(lcovPath).parent.createSync(recursive: true);
          File(batchLcovPath).copySync(lcovPath);
        }
        finalReportDelivered = true;
      } else {
        final List<String> testFiles;
        try {
          testFiles = _listTestFiles(root, testDir);
        } on FormatException catch (error) {
          _report('coverage: ${error.message}');
          return finish(2);
        }
        final batches = <List<String>>[
          for (var i = 0; i < testFiles.length; i += batchSize)
            testFiles.sublist(
              i,
              i + batchSize > testFiles.length
                  ? testFiles.length
                  : i + batchSize,
            ),
          <String>[bootstrap],
        ];
        final reports = <LcovReport>[];
        for (var i = 0; i < batches.length; i++) {
          final isBootstrap = i == batches.length - 1;
          final batchDir = Directory(p.join(workdir.path, 'batch_$i'))
            ..createSync(recursive: true);
          final batchRaw = p.join(batchDir.path, 'raw');
          final batchLcov = p.join(batchDir.path, 'lcov.info');
          suiteDetail = 'batch ${i + 1}/${batches.length}';
          progress?.phase('suite', unit: 'batches', total: batches.length);
          progress?.update(i, total: batches.length, detail: suiteDetail);
          try {
            final failed = await runOneBatch(
              targets: batches[i],
              batchCoverageDir: batchRaw,
              batchLcovPath: batchLcov,
              includesBootstrap: isBootstrap,
            );
            if (failed != null) return finish(failed);
            reports.add(LcovReport.parse(File(batchLcov).readAsStringSync()));
          } finally {
            // Drop raw VM JSON immediately so later batches do not stack hit
            // maps in disk/tmpfs.
            try {
              final rawDir = Directory(batchRaw);
              if (rawDir.existsSync()) rawDir.deleteSync(recursive: true);
            } on FileSystemException {
              // The outer finally removes the whole workdir.
            }
          }
        }
        final merged = LcovReport.merge(reports);
        File(lcovPath)
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(merged.toLcov());
        finalReportDelivered = true;
      }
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

  String _usage(ArgParser parser) => '''
Usage: zci coverage [--min 100] [--floor-file <path>]
                    [--test-timeout <duration>] [--lcov <path>]
                    [--lcov-input <path>] [--batch-size <N>]
                    [--tags <tag>] [--exclude-tags <tag>] [--lib lib]
                    [--test-dir test] [--test-concurrency 2]
                    [--sdk auto|dart|flutter] [--runner auto|dart|flutter]
                    [--exempt-file <glob>] [--exempt-marker <text>]
                    [--exempt-declaration <regex>] [--no-exempt] [--json]
                    [--progress auto|plain|json|none] [--progress-file <path>]
                    [--no-fail-fast] [--reuse-coverage]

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

/// A floor table read from `coverage-floor.txt`.
///
/// The format is one entry per line; comments take a whole line:
///
///     # calibrated on the Linux CI runner
///     # a one-number file is the calibrated default for every host
///     61.0
///     # a per-OS override
///     linux 61.0
///     darwin 55.2
///
/// A host grades against its own entry; with none it is warned and graded
/// against the calibrated entry instead - never silently against whatever it
/// happens to measure.
class _CoverageFloor {
  _CoverageFloor({required this.entries, this.defaultFloor});

  final Map<String, double> entries;
  final double? defaultFloor;

  static _CoverageFloor parse(String contents) {
    final entries = <String, double>{};
    double? fallback;
    final lines = contents.split('\n');
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index].trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final fields = line.split(RegExp(r'\s+'));
      final where = 'line ${index + 1} ("$line")';
      if (fields.length > 2) {
        throw _FloorFormatException(
          '$where: write "<os> <percent>" or one percent',
        );
      }
      final value = double.tryParse(fields.last);
      // NaN is neither < 0 nor > 100, and it crashes the percentage
      // formatting later: refuse it (and any infinity) as a usage error here.
      if (value == null || !value.isFinite || value < 0 || value > 100) {
        throw _FloorFormatException(
          '$where: "${fields.last}" is not a percentage between 0 and 100',
        );
      }
      if (fields.length == 1) {
        if (fallback != null) {
          throw _FloorFormatException(
            '$where: the default floor is declared twice',
          );
        }
        fallback = value;
        continue;
      }
      final os = normalizeOsName(fields.first);
      if (entries.containsKey(os)) {
        throw _FloorFormatException(
          '$where: ${fields.first} is declared twice',
        );
      }
      entries[os] = value;
    }
    if (entries.isEmpty && fallback == null) {
      throw _FloorFormatException('no floor declared');
    }
    return _CoverageFloor(entries: entries, defaultFloor: fallback);
  }

  /// The floor [host] is graded against, and the warning saying so when the
  /// host has no entry of its own.
  _FloorChoice resolve(String host, String? calibratedOs) {
    final own = entries[host];
    if (own != null) return _FloorChoice(floor: own, source: host);
    for (final candidate in <String?>[calibratedOs, 'linux']) {
      final entry = candidate == null ? null : entries[candidate];
      if (entry != null) {
        return _FloorChoice(
          floor: entry,
          source: candidate,
          warning:
              'no entry for $host; grading against the calibrated '
              '$candidate floor $entry',
        );
      }
    }
    if (defaultFloor != null) {
      // A one-number file IS the calibrated floor for every host: only a
      // per-OS table (a host is expected to have an entry) or a known
      // off-platform target makes the missing entry worth a warning.
      final warn = entries.isNotEmpty || calibratedOs != null;
      return _FloorChoice(
        floor: defaultFloor!,
        warning: warn
            ? 'no entry for $host; grading against the calibrated default '
                  '$defaultFloor'
            : null,
      );
    }
    final highest = entries.entries.reduce(
      (a, b) => a.value >= b.value ? a : b,
    );
    return _FloorChoice(
      floor: highest.value,
      source: highest.key,
      warning:
          'no entry for $host and no calibrated default; grading against the '
          'highest declared floor ${highest.value} (${highest.key})',
    );
  }
}

/// A resolved floor and where it came from.
class _FloorChoice {
  _FloorChoice({required this.floor, this.source, this.warning});

  final double floor;
  final String? source;
  final String? warning;
}

/// A malformed floor table: the caller reports it as a usage error.
class _FloorFormatException implements Exception {
  _FloorFormatException(this.message);

  final String message;
}

/// A `package:test` compact/expanded progress line.
final RegExp _testProgressLine = RegExp(
  r'^\s*\d+:\d+ \+(\d+)(?: -(\d+))?(?: ~(\d+))?: (.*)$',
);

/// The counters of one runner progress line, or null for other output.
///
/// Tolerant by contract: anything that does not match the reporter's shape is
/// ignored, never fatal.
({int passed, int failed, int skipped, String? file})? _parseTestLine(
  String line,
) {
  final match = _testProgressLine.firstMatch(line);
  if (match == null) return null;
  final tail = match.group(4) ?? '';
  return (
    passed: int.parse(match.group(1)!),
    failed: int.tryParse(match.group(2) ?? '') ?? 0,
    skipped: int.tryParse(match.group(3) ?? '') ?? 0,
    file: RegExp(r'[^\s:]+_test\.dart').firstMatch(tail)?.group(0),
  );
}

/// Normalizes repeatable and comma-separated tag lists; rejects blank entries.
List<String> _parseTags(List<String> raw, String flag) {
  final tags = <String>[];
  for (final entry in raw) {
    for (final piece in entry.split(',')) {
      final tag = piece.trim();
      if (tag.isEmpty) {
        throw FormatException('$flag contains a blank tag entry');
      }
      tags.add(tag);
    }
  }
  return tags;
}

/// Keeps only the raw VM hit-map entries that name a script in the measured
/// library, before `coverage:format_coverage` reads them.
///
/// `--report-on` filters at lcov emission, after `HitMap.parseFiles` has
/// already read, resolved and merged every dependency's hit map. The formatter
/// also receives a one-package config, so `Resolver.create` cannot enumerate
/// unrelated dependencies. Rewriting the raw JSON first leaves the formatter
/// only this package's library; every measured entry (the folded bootstrap's
/// included) reaches it unchanged.
void _keepMeasuredHitMaps({
  required String root,
  required String libRelative,
  required String package,
  required Directory coverage,
}) {
  if (!coverage.existsSync()) return;
  final givenLib = _slashes(p.normalize(p.absolute(p.join(root, libRelative))));
  final resolvedLib = _canonical(p.join(root, libRelative));
  for (final file
      in coverage
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.vm.json'))) {
    final String text;
    try {
      text = file.readAsStringSync();
    } on FileSystemException {
      continue;
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      continue;
    }
    if (decoded is! Map) continue;
    final entries = decoded['coverage'];
    if (entries is! List) continue;
    decoded['coverage'] = <Object?>[
      for (final entry in entries)
        if (_measuresScript(
          entry,
          package: package,
          givenLib: givenLib,
          resolvedLib: resolvedLib,
        ))
          entry,
    ];
    file.writeAsStringSync(jsonEncode(decoded));
  }
}

/// Whether a raw hit-map [entry] names a script in the measured library: this
/// package's own `package:` URIs, or a `file:` URI under the library through
/// the given path or its symlink-resolved spelling.
bool _measuresScript(
  Object? entry, {
  required String package,
  required String givenLib,
  required String resolvedLib,
}) {
  if (entry is! Map) return false;
  final source = entry['source'];
  if (source is! String) return false;
  final uri = Uri.tryParse(source);
  if (uri == null) return false;
  if (uri.scheme == 'package') return uri.path.startsWith('$package/');
  if (uri.scheme != 'file') return false;
  final path = _slashes(p.normalize(p.fromUri(uri)));
  return p.isWithin(givenLib, path) || p.isWithin(resolvedLib, path);
}

/// The exemption policy the flags describe. Both measurement paths build it
/// here, so a future exemption flag cannot land in only one of them.
ExemptionPolicy _policyFor(ArgResults args) => (args['no-exempt'] as bool)
    ? ExemptionPolicy(declarationPatterns: const <String>[])
    : ExemptionPolicy(
        declarationPatterns:
            (args['exempt-declaration'] as List<String>).isEmpty
            ? null
            : args['exempt-declaration'] as List<String>,
        filePatterns: args['exempt-file'] as List<String>,
        markers: args['exempt-marker'] as List<String>,
      );

/// package:test's default `filename` glob.
const String _defaultTestFilename = '*_test.dart';

bool _samePath(String first, String second) {
  String canonical(String path) {
    final file = File(path);
    try {
      if (file.existsSync()) {
        return _slashes(file.resolveSymbolicLinksSync());
      }
    } on FileSystemException {
      // Fall through to normalized absolute paths.
    }
    return _slashes(p.normalize(file.absolute.path));
  }

  return canonical(first) == canonical(second);
}

/// The identity of a checkout report before Flutter runs.
///
/// A pre-existing report must never become evidence for a suite that wrote no
/// new output. Size and modification time distinguish the normal rewrite; the
/// content hash also catches a same-size rewrite on a coarse filesystem clock.
final class _FileStamp {
  const _FileStamp({this.size, this.modified, this.hash});

  final int? size;
  final DateTime? modified;
  final String? hash;

  static _FileStamp read(File file) {
    if (!file.existsSync()) return const _FileStamp();
    try {
      final stat = file.statSync();
      return _FileStamp(
        size: stat.size,
        modified: stat.modified,
        hash: sha256Hex(file.readAsBytesSync()),
      );
    } on FileSystemException {
      return const _FileStamp();
    }
  }

  bool matches(File file) {
    if (size == null) return !file.existsSync();
    if (!file.existsSync()) return false;
    try {
      final stat = file.statSync();
      return stat.size == size &&
          stat.modified == modified &&
          sha256Hex(file.readAsBytesSync()) == hash;
    } on FileSystemException {
      return false;
    }
  }
}

/// The `filename` glob package:test enumerates test files with, read from
/// [root]'s `dart_test.yaml` (following `include:` chains), or null when the
/// default applies.
String? _configuredTestFilename(String root) {
  var file = File(p.join(root, 'dart_test.yaml'));
  final seen = <String>{};
  while (file.existsSync()) {
    if (!seen.add(p.normalize(file.absolute.path))) return null;
    final Object? document;
    try {
      document = loadYaml(file.readAsStringSync());
    } on YamlException catch (error) {
      throw FormatException('${file.path} is not valid YAML: $error');
    }
    if (document is! Map) return null;
    final filename = document['filename'];
    if (filename != null) return '$filename';
    final include = document['include'];
    if (include is! String) return null;
    file = File(p.join(file.parent.path, include));
  }
  return null;
}

/// Every test file under [directory], as sorted POSIX relative paths.
///
/// Batch mode enumerates the files itself, so it honors only package:test's
/// default `filename` glob: a custom one is refused instead of silently
/// running a smaller suite than a plain run would.
List<String> _listTestFiles(String root, Directory directory) {
  final filename = _configuredTestFilename(root);
  if (filename != null && filename != _defaultTestFilename) {
    throw FormatException(
      'dart_test.yaml sets filename: $filename, which --batch-size cannot '
      'honor; drop --batch-size or use $_defaultTestFilename',
    );
  }
  final List<FileSystemEntity> entities;
  try {
    entities = directory.listSync(recursive: true);
  } on FileSystemException catch (error) {
    throw FormatException('cannot list ${directory.path}: $error');
  }
  return <String>[
    for (final entity in entities)
      if (entity is File && entity.path.endsWith('_test.dart'))
        p.posix.joinAll(p.split(p.relative(entity.path, from: root))),
  ]..sort();
}

/// How many test files [directory] holds, recursively.
int _countTestFiles(Directory directory) {
  try {
    return directory
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => file.path.endsWith('_test.dart'))
        .length;
  } on FileSystemException {
    return 0;
  }
}

/// A content hash of everything that can change a coverage measurement.
String _coverageReuseKey({
  required String root,
  required Directory libDir,
  required Directory testDir,
  required bool usesFlutter,
  List<String> tags = const <String>[],
  List<String> excludeTags = const <String>[],
}) {
  final sortedTags = <String>[...tags]..sort();
  final sortedExcludeTags = <String>[...excludeTags]..sort();
  final parts = <String>[
    'runner=${usesFlutter ? 'flutter' : 'dart'}',
    'tags=${sortedTags.join(',')}',
    'excludeTags=${sortedExcludeTags.join(',')}',
  ];
  void add(String label, File file) {
    parts.add('$label\u0000${file.readAsStringSync()}');
  }

  void addTree(Directory directory) {
    final files =
        directory
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final file in files) {
      add(p.relative(file.path, from: root), file);
    }
  }

  addTree(libDir);
  addTree(testDir);
  for (final manifest in const <String>['pubspec.yaml', 'pubspec.lock']) {
    final file = File(p.join(root, manifest));
    if (file.existsSync()) add(manifest, file);
  }
  return sha256Hex(utf8.encode(parts.join('\u0001')));
}
