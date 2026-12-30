import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/paths.dart';
import 'package:zuraffa_ci/src/progress.dart';

/// A clock the test moves by hand, so throttling and ETA are deterministic.
class FakeClock {
  Duration _elapsed = Duration.zero;

  Duration now() => _elapsed;

  void advance(Duration by) => _elapsed += by;
}

void main() {
  group('ProgressEvent', () {
    test(
      'a progress event encodes as one JSON object with the contract fields',
      () {
        final event = ProgressEvent(
          kind: ProgressKind.progress,
          operation: 'coverage',
          phase: 'suite',
          completed: 3,
          total: 10,
          unit: 'tests',
          elapsed: const Duration(seconds: 5),
          eta: const Duration(seconds: 10),
          detail: 'test/coverage_command_test.dart',
        );

        final expected = <String, Object?>{
          'event': 'progress',
          'operation': 'coverage',
          'phase': 'suite',
          'completed': 3,
          'total': 10,
          'unit': 'tests',
          'elapsedMs': 5000,
          'etaMs': 10000,
          'detail': 'test/coverage_command_test.dart',
        };
        expect(event.toJson(), expected);
        expect(jsonDecode(event.toJsonLine()), expected);
        expect(event.toJsonLine(), isNot(contains('\n')));

        final start = ProgressEvent(
          kind: ProgressKind.start,
          operation: 'coverage',
          phase: 'prepare',
          elapsed: Duration.zero,
        );
        expect(start.toJson(), <String, Object?>{
          'event': 'start',
          'operation': 'coverage',
          'phase': 'prepare',
          'elapsedMs': 0,
        });
      },
    );
  });

  group('ProgressReporter', () {
    test('a reporter emits its start event immediately, before any update', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
      );

      reporter.start();

      expect(events, hasLength(1));
      final start = events.single;
      expect(start.kind, ProgressKind.start);
      expect(start.operation, 'coverage');
      expect(start.phase, 'prepare');
      expect(start.elapsed, Duration.zero);
    });

    test('repeated updates inside the throttle window print once', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: const Duration(seconds: 5),
      );

      reporter.start();
      reporter.phase('suite', unit: 'tests', total: 10);
      reporter.update(1);
      clock.advance(const Duration(seconds: 6));
      reporter.update(2);
      reporter.update(3);
      clock.advance(const Duration(seconds: 6));
      reporter.update(4);

      final progress = events
          .where((event) => event.kind == ProgressKind.progress)
          .map((event) => event.completed)
          .toList();
      expect(progress, <int?>[0, 2, 4]);
    });

    test('a phase change always prints and resets the counters', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: const Duration(minutes: 5),
      );

      reporter.start();
      reporter.phase('suite', unit: 'tests', total: 10);
      clock.advance(const Duration(minutes: 6));
      reporter.update(4);
      expect(events.last.total, 10);
      expect(events.last.completed, 4);

      clock.advance(const Duration(seconds: 1));
      reporter.phase('format');

      final format = events.last;
      expect(format.phase, 'format');
      expect(format.completed, isNull);
      expect(format.total, isNull);

      clock.advance(const Duration(minutes: 6));
      reporter.update(1);
      expect(events.last.phase, 'format');
      expect(events.last.total, isNull);
      expect(events.last.completed, 1);
    });

    test('ETA is derived from elapsed and completed against a known total', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
      );

      reporter.start();
      reporter.phase('suite', unit: 'tests', total: 10);
      clock.advance(const Duration(seconds: 20));
      reporter.update(4);

      expect(events.last.completed, 4);
      expect(events.last.total, 10);
      expect(events.last.eta, const Duration(seconds: 30));
    });

    test('ETA and rate measure the phase, not the whole operation', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
      );

      reporter.start();
      clock.advance(const Duration(seconds: 60));
      reporter.phase('suite', unit: 'tests', total: 10);
      clock.advance(const Duration(seconds: 1));
      reporter.update(2);

      expect(events.last.phaseElapsed, const Duration(seconds: 1));
      expect(events.last.eta, const Duration(seconds: 4));
      expect(renderPlain(events.last), contains('2.0 tests/s'));
    });

    test('ETA falls back to the previous run when no total exists', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
        previousRun: const Duration(minutes: 2),
      );

      reporter.start();
      reporter.phase('suite', unit: 'tests');
      clock.advance(const Duration(seconds: 30));
      reporter.update(3);

      expect(events.last.eta, const Duration(seconds: 90));
    });

    test('ETA is unknown without a total or a history entry', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
      );

      reporter.start();
      reporter.phase('suite');
      clock.advance(const Duration(seconds: 5));
      reporter.update(1);

      expect(events.last.eta, isNull);
      expect(etaLabel(events.last.eta), 'ETA unknown');
      expect(etaLabel(const Duration(minutes: 1, seconds: 32)), 'ETA 1m32s');
    });

    test('ETA is zero once the phase has run past its total', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
      );

      reporter.start();
      reporter.phase('suite', unit: 'tests', total: 4);
      clock.advance(const Duration(seconds: 8));
      reporter.update(6);

      expect(events.last.completed, 6);
      expect(events.last.eta, Duration.zero);
    });

    test('ETA for one unit left is the per-unit time, never zero', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
      );

      reporter.start();
      reporter.phase('suite', unit: 'tests', total: 5);
      clock.advance(const Duration(seconds: 10));
      reporter.update(4);

      expect(events.last.eta, const Duration(milliseconds: 2500));
    });

    test('ETA for several units left counts every remaining unit', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
      );

      reporter.start();
      reporter.phase('suite', unit: 'tests', total: 5);
      clock.advance(const Duration(seconds: 9));
      reporter.update(3);

      expect(events.last.eta, const Duration(seconds: 6));
    });

    test('a phase starts with the previous run as its ETA', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
        previousRun: const Duration(minutes: 2),
      );

      reporter.start();
      clock.advance(const Duration(seconds: 30));
      reporter.phase('suite', unit: 'tests', total: 10);

      expect(events.last.eta, const Duration(seconds: 90));
      expect(renderPlain(events.last), contains('ETA 1m30s'));
    });

    test('a heartbeat carries the live detail and the sampled CPU', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: const Duration(seconds: 5),
        heartbeatInterval: const Duration(seconds: 30),
      );

      reporter.start();
      reporter.phase('suite', unit: 'tests', total: 10);
      clock.advance(const Duration(seconds: 31));
      reporter.tick(
        detail: '3 passed, 1 failed, 2 skipped: test/a_test.dart',
        cpu: const Duration(seconds: 12, milliseconds: 500),
      );

      expect(events.last.silence, const Duration(seconds: 31));
      expect(
        events.last.detail,
        '3 passed, 1 failed, 2 skipped: test/a_test.dart',
      );
      expect(events.last.cpu, const Duration(seconds: 12, milliseconds: 500));
      expect(
        renderPlain(events.last),
        '[coverage] heartbeat: still running, no output for 31.0s '
        '(elapsed 31.0s, cpu 12.5s) - '
        '3 passed, 1 failed, 2 skipped: test/a_test.dart',
      );
      expect(jsonDecode(events.last.toJsonLine())['cpuMs'], 12500);
    });

    test('the plain renderer prints the documented grammar', () {
      final progress = ProgressEvent(
        kind: ProgressKind.progress,
        operation: 'coverage',
        phase: 'suite',
        completed: 4,
        total: 10,
        unit: 'tests',
        elapsed: const Duration(seconds: 20),
        eta: const Duration(seconds: 30),
        detail: 'test/a_test.dart',
      );
      expect(
        renderPlain(progress),
        '[coverage] suite: 4/10 tests - 20.0s elapsed, 0.2 tests/s, '
        'ETA 30.0s - test/a_test.dart',
      );

      final start = ProgressEvent(
        kind: ProgressKind.start,
        operation: 'coverage',
        phase: 'prepare',
        elapsed: Duration.zero,
      );
      expect(renderPlain(start), '[coverage] prepare: started');

      final end = ProgressEvent(
        kind: ProgressKind.end,
        operation: 'coverage',
        phase: 'measure',
        elapsed: const Duration(minutes: 3, seconds: 2),
        outcome: 'pass',
        exitCode: 0,
        detail: 'prepare 2.0s, suite 2m45s',
      );
      expect(
        renderPlain(end),
        '[coverage] summary: pass (exit 0) after 3m02s - '
        'prepare 2.0s, suite 2m45s',
      );

      final failed = ProgressEvent(
        kind: ProgressKind.end,
        operation: 'coverage',
        phase: 'measure',
        elapsed: const Duration(seconds: 2),
        exitCode: 2,
      );
      expect(
        renderPlain(failed),
        '[coverage] summary: fail (exit 2) after 2.0s',
      );
    });
  });

  group('SnapshotSink', () {
    test(
      'the snapshot sink always leaves one complete latest-event document',
      () {
        final dir = Directory.systemTemp.createTempSync('zci_progress_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = p.join(dir.path, 'status.json');
        final sink = SnapshotSink(path);

        sink.add(
          ProgressEvent(
            kind: ProgressKind.start,
            operation: 'coverage',
            phase: 'prepare',
            elapsed: Duration.zero,
          ),
        );
        expect(File(path).existsSync(), isTrue);
        final first =
            jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
        expect(first['event'], 'start');

        sink.add(
          ProgressEvent(
            kind: ProgressKind.progress,
            operation: 'coverage',
            phase: 'suite',
            completed: 2,
            total: 5,
            unit: 'tests',
            elapsed: const Duration(seconds: 3),
          ),
        );
        final second =
            jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
        expect(second['event'], 'progress');
        expect(second['completed'], 2);
        expect(
          dir.listSync().map((entity) => p.basename(entity.path)),
          <String>['status.json'],
          reason: 'the temp file is renamed away, never left behind',
        );
      },
    );
  });

  group('sink isolation', () {
    test('a throwing sink neither propagates nor changes the exit code', () {
      final clock = FakeClock();
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: (_) => throw const FileSystemException('closed pipe'),
        minInterval: Duration.zero,
      );

      expect(() => reporter.start(), returnsNormally);
      expect(() => reporter.phase('suite', total: 2), returnsNormally);
      expect(() => reporter.update(1), returnsNormally);
      expect(reporter.end(exitCode: 3, outcome: 'fail'), 3);
    });
  });

  group('heartbeat', () {
    test('a heartbeat prints after the interval with no new information', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: const Duration(seconds: 5),
        heartbeatInterval: const Duration(seconds: 30),
      );

      reporter.start();
      reporter.phase('suite', unit: 'tests', total: 10);
      clock.advance(const Duration(seconds: 5));
      reporter.tick();
      expect(events, hasLength(2), reason: 'nothing to say inside the window');

      clock.advance(const Duration(seconds: 26));
      reporter.tick();
      expect(events.last.phase, 'suite');
      expect(events.last.silence, const Duration(seconds: 31));
      expect(
        renderPlain(events.last),
        '[coverage] heartbeat: still running, no output for 31.0s '
        '(elapsed 31.0s)',
      );
    });

    test('the plain heartbeat carries the CPU evidence when present', () {
      final event = ProgressEvent(
        kind: ProgressKind.progress,
        operation: 'local_ci',
        phase: 'job 1/1: guard',
        elapsed: const Duration(seconds: 31),
        silence: const Duration(seconds: 31),
        detail: 'aliveQuiet (cpu 4000ms, advancing)',
      );

      expect(
        renderPlain(event),
        '[local_ci] heartbeat: still running, no output for 31.0s '
        '(elapsed 31.0s) - aliveQuiet (cpu 4000ms, advancing)',
      );
    });

    test('the default heartbeat interval is 30 seconds', () {
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: () => Duration.zero,
        emit: (_) {},
      );

      expect(reporter.heartbeatInterval, const Duration(seconds: 30));
    });

    test('a heartbeat measures silence and phase from the last emit', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
        heartbeatInterval: const Duration(seconds: 30),
      );

      reporter.start();
      clock.advance(const Duration(seconds: 60));
      reporter.phase('suite', unit: 'tests', total: 10);
      clock.advance(const Duration(seconds: 31));
      reporter.tick();

      expect(events.last.silence, const Duration(seconds: 31));
      expect(events.last.phaseElapsed, const Duration(seconds: 31));
    });
  });

  group('ProgressHistory', () {
    test(
      'a corrupt file is ignored and a completed run records its duration',
      () {
        final dir = Directory.systemTemp.createTempSync('zci_history_');
        addTearDown(() => dir.deleteSync(recursive: true));
        final path = p.join(dir.path, 'progress-history.json');
        File(path).writeAsStringSync('{not json');

        final history = ProgressHistory(path);
        expect(history.durationFor('coverage'), isNull);

        history.record('coverage', const Duration(minutes: 2));

        expect(
          ProgressHistory(path).durationFor('coverage'),
          const Duration(minutes: 2),
        );
        expect(
          dir.listSync().map((entity) => p.basename(entity.path)),
          <String>['progress-history.json'],
          reason: 'the record replaces the document atomically',
        );
      },
    );
  });

  group('short runs', () {
    test('a run shorter than the threshold prints only its summary', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
        displayThreshold: const Duration(seconds: 10),
      );

      reporter.start();
      reporter.phase('suite', total: 2);
      clock.advance(const Duration(seconds: 3));
      reporter.update(1);
      reporter.end(exitCode: 0, outcome: 'pass');
      expect(events.map((event) => event.kind), <ProgressKind>[
        ProgressKind.end,
      ]);

      final longClock = FakeClock();
      final longEvents = <ProgressEvent>[];
      final long = ProgressReporter(
        operation: 'coverage',
        clock: longClock.now,
        emit: longEvents.add,
        minInterval: Duration.zero,
        displayThreshold: const Duration(seconds: 10),
      );
      long.start();
      longClock.advance(const Duration(seconds: 11));
      long.phase('suite', total: 2);
      expect(longEvents.map((event) => event.kind), <ProgressKind>[
        ProgressKind.start,
        ProgressKind.progress,
      ]);
    });
  });

  group('summary', () {
    test('the terminal event carries every phase duration', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
      );

      reporter.start();
      clock.advance(const Duration(seconds: 4));
      reporter.phase('suite');
      clock.advance(const Duration(seconds: 30));
      reporter.phase('measure');
      clock.advance(const Duration(seconds: 2));
      reporter.end(exitCode: 0, outcome: 'pass');

      expect(events.last.detail, 'prepare 4.0s, suite 30.0s, measure 2.0s');
      expect(renderPlain(events.last), contains(' - prepare 4.0s'));
    });

    test('the end event defaults its outcome from a non-zero exit code', () {
      final clock = FakeClock();
      final events = <ProgressEvent>[];
      final reporter = ProgressReporter(
        operation: 'coverage',
        clock: clock.now,
        emit: events.add,
        minInterval: Duration.zero,
      );

      reporter.start();
      clock.advance(const Duration(seconds: 1));
      reporter.end(exitCode: 3);

      expect(events.last.outcome, 'fail');
      expect(events.last.exitCode, 3);
    });
  });

  group('processTreeCpuTime', () {
    test(
      'sums the CPU of every descendant of the root, and only those',
      () async {
        // 100 is the root: its own 10s is the caller's, not the tree's.
        const table =
            '1 0 00:00:01\n'
            '100 1 00:00:10\n'
            '200 100 00:00:05\n'
            '300 200 00:01:02\n'
            '400 999 00:00:07\n';
        final cpu = await processTreeCpuTime(
          100,
          runProcess: (arguments) async {
            expect(arguments, <String>['-eo', 'pid=,ppid=,time=']);
            return ProcessResult(1, 0, table, '');
          },
        );

        expect(cpu, const Duration(minutes: 1, seconds: 7));
      },
    );

    test('an unreadable table answers null, never a guess', () async {
      expect(
        await processTreeCpuTime(
          1,
          runProcess: (arguments) async =>
              ProcessResult(1, 1, '', 'ps: illegal option'),
        ),
        isNull,
      );
      expect(
        await processTreeCpuTime(
          1,
          runProcess: (arguments) async =>
              throw ProcessException('ps', arguments),
        ),
        isNull,
      );
    });

    test('a readable table with no descendants is zero', () async {
      expect(
        await processTreeCpuTime(
          1,
          runProcess: (arguments) async =>
              ProcessResult(1, 0, '1 0 00:00:01\n', ''),
        ),
        Duration.zero,
      );
    });

    test('a day-prefixed ps time is counted, never silently zero', () async {
      const table = '100 1 00:00:10\n200 100 1-02:03:04\n';
      final cpu = await processTreeCpuTime(
        100,
        runProcess: (arguments) async => ProcessResult(1, 0, table, ''),
      );

      expect(cpu, const Duration(days: 1, hours: 2, minutes: 3, seconds: 4));
    });

    test('the legacy helper stays root-omitting: the root cpu is never summed', () async {
      // The consolidation boundary: the coverage heartbeat moved to the
      // root-inclusive status/process.dart implementation; this helper keeps
      // the pinned descendants-only contract (rootPid's own cpu excluded) so
      // the two must not be confused downstream.
      const table =
          '100 1 00:00:10\n'
          '200 100 00:00:05\n';
      final cpu = await processTreeCpuTime(
        100,
        runProcess: (arguments) async => ProcessResult(1, 0, table, ''),
      );

      // Root 100's own 10s is excluded; only the descendant 200's 5s is summed.
      expect(cpu, const Duration(seconds: 5));
    });
  });

  group('history location', () {
    test(
      'the default history lives in the user cache, never in a checkout',
      () {
        final cache = defaultUserCacheDir();
        expect(p.basename(cache.path), 'zuraffa_ci');
        final historyPath = p.join(cache.path, progressHistoryFile);
        expect(historyPath, endsWith('progress-history.json'));

        final checkout = Directory.systemTemp.createTempSync('zci_checkout_');
        addTearDown(() => checkout.deleteSync(recursive: true));
        expect(inside(checkout.path, historyPath), isFalse);
      },
    );

    test('the user cache follows HOME when XDG_CACHE_HOME is unset', () async {
      final dir = Directory.systemTemp.createTempSync('zci_cache_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final script = File(p.join(dir.path, 'main.dart'))
        ..writeAsStringSync(
          "import 'package:zuraffa_ci/src/progress.dart';\n"
          "void main() => print(defaultUserCacheDir().path);\n",
        );
      final resolved = await Isolate.resolvePackageUri(
        Uri.parse('package:zuraffa_ci/zuraffa_ci.dart'),
      );
      final root = Directory(resolved!.toFilePath()).parent.parent.path;
      final result = await Process.run(
        Platform.resolvedExecutable,
        <String>[
          '--packages=${p.join(root, '.dart_tool', 'package_config.json')}',
          script.path,
        ],
        // A fully controlled environment: no XDG_CACHE_HOME, so the HOME
        // branch is the one under test.
        environment: <String, String>{'HOME': '/tmp/zci-fake-home'},
        includeParentEnvironment: false,
      );

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(
        '${result.stdout}'.trim(),
        p.join('/tmp/zci-fake-home', '.cache', 'zuraffa_ci'),
      );
    });

    test('a history key names the operation and the package path', () {
      expect(progressHistoryKey('coverage', '/tmp/pkg/'), 'coverage:/tmp/pkg');
      expect(
        progressHistoryKey('workspace', '/tmp/pkg'),
        isNot(progressHistoryKey('app-gate', '/tmp/pkg')),
      );
    });
  });
}
