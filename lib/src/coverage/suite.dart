part of 'command.dart';

/// The suite half of a coverage run: run `dart test` / `flutter test` (one
/// batch or all of them), turn the raw output into lcov, and keep the progress
/// counters moving.
///
/// It is a separate module because it is the run's biggest phase and the one
/// with the most state; the command keeps the option policy, the progress
/// lifecycle and the final measurement.
class _SuiteRun {
  _SuiteRun({
    required this.command,
    required this.root,
    required this.libRelative,
    required this.package,
    required this.workdir,
    required this.coverageDir,
    required this.packageConfig,
    required this.checkoutReport,
    required this.checkoutCoverage,
    required this.coverageExisted,
    required this.usesFlutter,
    required this.failFast,
    required this.testTimeout,
    required this.tags,
    required this.excludeTags,
    required this.concurrency,
    required this.progress,
    required this.heartbeatInterval,
    required this.asJson,
    required this.min,
    required this.lcovPath,
    required this.bootstrap,
    required this.relativeTest,
    required this.batchSize,
    required this.testDir,
  });

  final CoverageCommand command;
  final String root;
  final String libRelative;
  final String package;
  final Directory workdir;
  final String coverageDir;
  final File packageConfig;
  final File checkoutReport;
  final Directory checkoutCoverage;
  final bool coverageExisted;
  final bool usesFlutter;
  final bool failFast;
  final String? testTimeout;
  final List<String> tags;
  final List<String> excludeTags;
  final int concurrency;
  final ProgressReporter? progress;
  final Duration heartbeatInterval;
  final bool asJson;
  final double min;
  final String lcovPath;
  final String bootstrap;
  final String relativeTest;
  final int? batchSize;
  final Directory testDir;

  int passedTests = 0;
  int failedTests = 0;
  int skippedTests = 0;
  String? currentTestFile;
  String? suiteDetail;
  final Set<String> seenTestFiles = <String>{};

  /// How many test files the suite plan accounts for: the package's own test
  /// files plus the bootstrap.
  late final int testFileCount = _countTestFiles(testDir) + 1;

  /// True once the requested lcov report was written where [lcovPath] names.
  bool delivered = false;

  /// Runs the suite, or every batch of it, and returns null when the lcov
  /// report was delivered; a non-null exit code means stop with that verdict.
  Future<int?> run() async {
    progress?.phase('suite', unit: 'test files', total: testFileCount);
    final size = batchSize;
    if (size == null) {
      final batchLcovPath = usesFlutter
          ? p.join(workdir.path, 'flutter-lcov.info')
          : lcovPath;
      final failed = await _runOneBatch(
        targets: <String>[_slashes(relativeTest), bootstrap],
        batchCoverageDir: coverageDir,
        batchLcovPath: batchLcovPath,
        includesBootstrap: true,
      );
      if (failed != null) return failed;
      if (usesFlutter && !_samePath(batchLcovPath, lcovPath)) {
        File(lcovPath).parent.createSync(recursive: true);
        File(batchLcovPath).copySync(lcovPath);
      }
      delivered = true;
    } else {
      final List<String> testFiles;
      try {
        testFiles = _listTestFiles(root, testDir);
      } on FormatException catch (error) {
        command._report('coverage: ${error.message}');
        return 2;
      }
      final batches = <List<String>>[
        for (var i = 0; i < testFiles.length; i += size)
          testFiles.sublist(
            i,
            i + size > testFiles.length ? testFiles.length : i + size,
          ),
        <String>[bootstrap],
      ];
      final reports = <LcovReport>[];
      // Open the batch phase once, before the loop: re-opening it per batch
      // reset the phase timer and broke the duration/ETA log.
      progress?.phase('suite', unit: 'batches', total: batches.length);
      for (var i = 0; i < batches.length; i++) {
        final isBootstrap = i == batches.length - 1;
        final batchDir = Directory(p.join(workdir.path, 'batch_$i'))
          ..createSync(recursive: true);
        final batchRaw = p.join(batchDir.path, 'raw');
        final batchLcov = p.join(batchDir.path, 'lcov.info');
        suiteDetail = 'batch ${i + 1}/${batches.length}';
        progress?.update(i, total: batches.length, detail: suiteDetail);
        try {
          final failed = await _runOneBatch(
            targets: batches[i],
            batchCoverageDir: batchRaw,
            batchLcovPath: batchLcov,
            includesBootstrap: isBootstrap,
          );
          if (failed != null) return failed;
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
      delivered = true;
    }
    return null;
  }

  void _onSuiteLine(String line) {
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

  Future<int?> _runOneBatch({
    required List<String> targets,
    required String batchCoverageDir,
    required String batchLcovPath,
    required bool includesBootstrap,
  }) async {
    final timeout = testTimeout;
    final initialCheckoutReport = _FileStamp.read(checkoutReport);
    // A silent compile is the case the heartbeat exists for: while the
    // suite runs, a periodic tick proves the operation is still alive and
    // repeats the latest counters and the tree's CPU time when readable.
    var suiteRunning = true;
    final heartbeat = progress == null
        ? null
        : Timer.periodic(heartbeatInterval, (_) async {
            final cpu = await sampleProcessTreeCpu(pid);
            if (!suiteRunning) return;
            progress!.tick(detail: suiteDetail, cpu: cpu);
          });
    final ProcessResult suite;
    try {
      suite = usesFlutter
          ? await command.streamProcess(
              'flutter',
              <String>[
                'test',
                if (failFast) '--fail-fast',
                '--coverage',
                if (timeout != null) ...<String>['--timeout', timeout],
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
              onLine: progress == null ? null : _onSuiteLine,
            )
          : await command.streamProcess(
              'dart',
              <String>[
                'test',
                if (failFast) '--fail-fast',
                if (timeout != null) ...<String>['--timeout', timeout],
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
              onLine: progress == null ? null : _onSuiteLine,
            );
    } finally {
      suiteRunning = false;
      heartbeat?.cancel();
    }
    if (suite.exitCode != 0) {
      // Coverage of a red suite is not a verdict: some lines did not run
      // because the suite stopped, not because they are untested.
      command._report(
        'coverage: the suite failed — coverage of a red suite cannot be '
        'trusted (exit ${suite.exitCode})',
      );
      final suiteOutput = '${suite.stdout}\n${suite.stderr}';
      final diagnostics = _diagnostics(suiteOutput);
      if (diagnostics.named.isNotEmpty) {
        command._report('coverage: failing tests:');
        for (final line in diagnostics.named) {
          command._report('  $line');
        }
      }
      for (final line in _tail(suiteOutput, exclude: diagnostics.excluded)) {
        command._report('  $line');
      }
      if (asJson) {
        command._emit(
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
          command._report(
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
        command._report('coverage: flutter test wrote no coverage/lcov.info');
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
      final formatted = await command.runProcess('dart', <String>[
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
        command._report(
          'coverage: could not format the report ($batchLcovPath) — the '
          'coverage package must be resolvable from this package, which it '
          'is when `test` is a dev dependency',
        );
        final formatOutput = '${formatted.stdout}\n${formatted.stderr}';
        final diagnostics = _diagnostics(formatOutput);
        if (diagnostics.named.isNotEmpty) {
          command._report('coverage: formatter diagnostics:');
          for (final line in diagnostics.named) {
            command._report('  $line');
          }
        }
        for (final line in _tail(formatOutput, exclude: diagnostics.excluded)) {
          command._report('  $line');
        }
        return 2;
      }
    }
    if (!File(batchLcovPath).existsSync()) {
      command._report('coverage: $batchLcovPath was not produced');
      return 2;
    }
    return null;
  }
}
