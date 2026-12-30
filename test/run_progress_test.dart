import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/progress.dart';
import 'package:zuraffa_ci/src/run_progress.dart';

/// A clock the test moves by hand, so throttling and heartbeats are
/// deterministic.
class FakeClock {
  Duration _elapsed = Duration.zero;

  Duration now() => _elapsed;

  void advance(Duration by) => _elapsed += by;
}

void main() {
  group('RunProgress', () {
    late FakeClock clock;
    late List<ProgressEvent> events;
    late Directory dir;
    late String snapshot;

    RunProgress progress() => RunProgress(
      emit: events.add,
      snapshotPath: snapshot,
      clock: clock.now,
      minInterval: const Duration(seconds: 5),
      heartbeatInterval: const Duration(seconds: 30),
    );

    Map<String, Object?> snapshotDocument() =>
        jsonDecode(File(snapshot).readAsStringSync()) as Map<String, Object?>;

    setUp(() {
      clock = FakeClock();
      events = <ProgressEvent>[];
      dir = Directory.systemTemp.createTempSync('zci_run_progress_');
      snapshot = p.join(dir.path, 'status.json');
    });

    tearDown(() => dir.deleteSync(recursive: true));

    test('start names the plan and its job total', () {
      progress()
        ..start(jobs: 3)
        ..end(0);

      expect(events.first.kind, ProgressKind.start);
      expect(events.first.operation, 'local_ci');
      final plan = events.firstWhere((event) => event.phase == 'plan');
      expect(plan.total, 3);
      expect(plan.unit, 'jobs');
    });

    test(
      'jobs are numbered over the total and each job starts its phase at zero',
      () {
        final run = progress()..start(jobs: 2);

        run.jobStarted('analyze', steps: 2);
        clock.advance(const Duration(seconds: 1));
        run.stepFinished('analyze', 'format', passed: true);

        run.jobStarted('test', steps: 1);

        final second = events.last;
        expect(second.phase, 'job 2/2: test');
        expect(second.total, 1);
        expect(second.completed, 0);
        expect(second.unit, 'steps');
      },
    );

    test('interleaved jobs keep their step counters apart', () {
      final run = progress()..start(jobs: 2);
      run.jobStarted('analyze', steps: 2);
      run.jobStarted('test', steps: 1);

      // analyze settles a step while test owns the phase line: its count must
      // be tracked and emitted, labeled with its job, not dropped.
      run.stepFinished('analyze', 'format', passed: true);
      final analyzeEvent = events.last;
      expect(analyzeEvent.phase, 'job 2/2: test');
      expect(
        analyzeEvent.completed,
        1,
        reason: "analyze's step must not be dropped",
      );
      expect(analyzeEvent.detail, 'analyze: step: format (pass)');

      // a step started in analyze is shown too (the old code swallowed it)
      final before = events.length;
      run.stepStarted('analyze', 'lint');
      expect(
        events.length,
        before + 1,
        reason: "analyze's stepStarted must not be dropped",
      );
      expect(events.last.detail, 'analyze: step: lint');
      expect(events.last.completed, 1);

      // test's own step still lands in its phase, unlabeled (it owns the phase)
      run.stepFinished('test', 'suite', passed: true);
      expect(events.last.phase, 'job 2/2: test');
      expect(events.last.completed, 1);
      expect(events.last.detail, 'step: suite (pass)');
      expect(events.last.total, 1);
    });

    test('a step transition is written even inside the throttle window', () {
      final run = progress()..start(jobs: 1);
      run.jobStarted('guard', steps: 2);

      run.stepStarted('guard', 'first');
      final started = events.last;
      expect(started.detail, 'step: first');
      expect(started.completed, 0);

      run.stepFinished('guard', 'first', passed: true);
      final finished = events.last;
      expect(finished.detail, 'step: first (pass)');
      expect(finished.completed, 1);

      run.stepFinished('guard', 'second', passed: false);
      expect(events.last.detail, 'step: second (fail)');
      expect(events.last.completed, 2);
    });

    test('test counters from a record land in the detail', () {
      final run = progress()..start(jobs: 1);
      run.jobStarted('test', steps: 1);

      clock.advance(const Duration(seconds: 6));
      run.record('00:01 +12: a passing test');
      expect(events.last.detail, 'tests +12');

      clock.advance(const Duration(seconds: 6));
      run.record('00:02 +12 -3: three failed');
      expect(events.last.detail, 'tests +12 -3 failed');
    });

    test('a record names its job and reports that job\'s step count', () {
      final run = progress()..start(jobs: 2);
      run.jobStarted('analyze', steps: 2);
      run.jobStarted('test', steps: 1);
      run.stepFinished('analyze', 'format', passed: true); // analyze count 1

      clock.advance(const Duration(seconds: 6));
      run.record('00:01 +5: a passing test', job: 'analyze');
      expect(events.last.completed, 1, reason: 'analyze step count');
      expect(events.last.detail, 'tests +5');

      clock.advance(const Duration(seconds: 6));
      run.record('00:02 +7: another', job: 'test');
      expect(events.last.completed, 0, reason: 'test count is untouched');
      expect(events.last.detail, 'tests +7');
    });

    test('a record without counters is not progress', () {
      final run = progress()..start(jobs: 1);
      run.jobStarted('test', steps: 1);
      final before = events.length;

      run.record('compiling test/slow_test.dart');

      expect(events, hasLength(before));
    });

    test('a settled job reports its outcome', () {
      final run = progress()..start(jobs: 2);
      run.jobStarted('guard', steps: 1);

      run.jobSettled(outcome: 'done');
      expect(events.last.detail, 'job 1/2 settled: done');

      run.jobSettled(outcome: 'failed');
      expect(events.last.detail, 'job 2/2 settled: failed');
    });

    test('the default heartbeat window is 30 seconds', () {
      final run = RunProgress(emit: events.add);

      expect(run.heartbeatInterval, const Duration(seconds: 30));
      expect(run.heartbeatSampleWindow, const Duration(seconds: 1));
    });

    test('heartbeat: advancing CPU is aliveQuiet', () {
      final run = progress()..start(jobs: 1);
      clock.advance(const Duration(seconds: 31));
      run.heartbeat(
        silence: const Duration(seconds: 31),
        cpuBefore: const Duration(seconds: 4),
        cpuAfter: const Duration(seconds: 6),
      );

      final beat = events.last;
      expect(beat.silence, const Duration(seconds: 31));
      expect(beat.detail, contains('aliveQuiet'));
      expect(beat.detail, contains('advancing'));
    });

    test('heartbeat: flat CPU is suspectedHang', () {
      final run = progress()..start(jobs: 1);
      clock.advance(const Duration(seconds: 31));
      run.heartbeat(
        silence: const Duration(seconds: 31),
        cpuBefore: const Duration(seconds: 4),
        cpuAfter: const Duration(seconds: 4),
      );

      expect(events.last.detail, contains('suspectedHang'));
      expect(events.last.detail, contains('flat'));
    });

    test('heartbeat: an unreadable sample proves nothing, so aliveQuiet', () {
      final run = progress()..start(jobs: 1);
      clock.advance(const Duration(seconds: 31));
      run.heartbeat(silence: const Duration(seconds: 31));

      expect(events.last.detail, contains('aliveQuiet'));
      expect(events.last.detail, contains('cpu unknown'));
    });

    test('heartbeat: only one CPU sample still names the CPU it saw', () {
      final run = progress()..start(jobs: 1);
      clock.advance(const Duration(seconds: 31));
      run.heartbeat(
        silence: const Duration(seconds: 31),
        cpuBefore: const Duration(seconds: 5),
      );
      expect(events.last.detail, contains('aliveQuiet'));
      expect(events.last.detail, contains('5000ms'));
      expect(events.last.detail, isNot(contains('advancing')));
      expect(events.last.detail, isNot(contains('flat')));

      run.heartbeat(
        silence: const Duration(seconds: 31),
        cpuAfter: const Duration(seconds: 7),
      );
      expect(events.last.detail, contains('7000ms'));
    });

    test('a heartbeat inside the silence window prints nothing', () {
      final run = progress()..start(jobs: 1);
      final before = events.length;
      clock.advance(const Duration(seconds: 5));
      run.heartbeat(silence: const Duration(seconds: 5));

      expect(events, hasLength(before));
    });

    test('the end event defaults its outcome from the exit code', () {
      progress()
        ..start(jobs: 1)
        ..end(0);
      expect(events.last.outcome, 'pass');
      expect(events.last.exitCode, 0);

      progress()
        ..start(jobs: 1)
        ..end(1);
      expect(events.last.outcome, 'fail');
      expect(events.last.exitCode, 1);
    });

    test('without an injected clock the stopwatch still measures', () async {
      final run = RunProgress(emit: events.add);
      run.start(jobs: 1);
      await Future<void>.delayed(const Duration(milliseconds: 15));
      run.end(0);

      expect(events.last.elapsed, greaterThan(Duration.zero));
    });

    test(
      'the snapshot always holds the latest event, and the end is terminal',
      () {
        final run = progress()..start(jobs: 1);
        run.jobStarted('guard', steps: 1);
        run.stepStarted('guard', 'echo');

        final mid = snapshotDocument();
        expect(mid['phase'], 'job 1/1: guard');
        expect(mid['detail'], 'step: echo');
        expect(mid.containsKey('elapsedMs'), isTrue);

        run.end(1, outcome: 'fail');

        final last = snapshotDocument();
        expect(last['event'], 'end');
        expect(last['outcome'], 'fail');
        expect(last['exitCode'], 1);
        expect(
          dir.listSync().map((entity) => p.basename(entity.path)),
          <String>['status.json'],
          reason: 'the temp file is renamed away, never left behind',
        );
      },
    );

    test('a nested snapshot path is created for the reader', () {
      snapshot = p.join(dir.path, 'nested', 'deep', 'status.json');
      progress()
        ..start(jobs: 1)
        ..end(0);

      expect(File(snapshot).existsSync(), isTrue);
    });

    test('an unwritable snapshot path is a report, not a crash', () {
      final blocker = File(p.join(dir.path, 'blocker'))
        ..writeAsStringSync('not a directory');
      snapshot = p.join(blocker.path, 'status.json');

      final run = progress();
      expect(() => run.start(jobs: 1), returnsNormally);
      expect(() => run.end(0), returnsNormally);

      expect(events, isNotEmpty);
      expect(events.last.kind, ProgressKind.end);
      expect(events.last.exitCode, 0);
      expect(blocker.readAsStringSync(), 'not a directory');
    });

    test('a throwing sink never changes the run', () {
      final run = RunProgress(
        emit: (_) => throw const FileSystemException('closed pipe'),
        clock: clock.now,
      );

      expect(() => run.start(jobs: 1), returnsNormally);
      expect(() => run.jobStarted('guard', steps: 1), returnsNormally);
      expect(
        () => run.heartbeat(silence: const Duration(minutes: 1)),
        returnsNormally,
      );
      expect(() => run.end(3), returnsNormally);
    });
  });
}
