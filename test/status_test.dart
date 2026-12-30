/// Tests for `status.dart` — the `zci status` subcommand.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/status.dart';

void main() {
  late Directory dir;
  late File log;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('status_test');
    log = File(p.join(dir.path, 'step.log'))..writeAsStringSync('running\n');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  StatusProbe probe({
    required bool alive,
    required List<Duration?> cpu,
    DateTime Function()? now,
    Duration heartbeat = const Duration(minutes: 2),
  }) {
    final samples = List<Duration?>.of(cpu);
    return StatusProbe(
      now: now ?? DateTime.now,
      isAlive: (_) => alive,
      cpuTime: (_) async =>
          samples.isEmpty ? Duration.zero : samples.removeAt(0),
      sleep: (_) async {},
      heartbeat: heartbeat,
    );
  }

  test('U6: alive pid with a fresh log is alive-progressing', () async {
    final status = await probe(
      alive: true,
      cpu: [const Duration(seconds: 1)],
    ).probe(pid: 42, phase: 'test', log: log.path);

    expect(status.verdict, OperationVerdict.aliveProgressing);
    expect(status.alive, isTrue);
    expect(status.phase, 'test');
    expect(status.lastOutputAge!.inSeconds, lessThan(5));
  });

  test('U7: alive, silent log, advancing CPU is alive-quiet', () async {
    log.setLastModifiedSync(
      DateTime.now().subtract(const Duration(minutes: 6)),
    );

    final status = await probe(
      alive: true,
      cpu: [const Duration(seconds: 30), const Duration(seconds: 44)],
    ).probe(pid: 42, phase: 'suite', log: log.path);

    expect(status.verdict, OperationVerdict.aliveQuiet);
    expect(status.lastOutputAge!.inMinutes, greaterThanOrEqualTo(5));
    expect(status.cpu!.inSeconds, 44);
  });

  test('U8: alive, silent log, no CPU advancing is suspected-hang', () async {
    log.setLastModifiedSync(
      DateTime.now().subtract(const Duration(minutes: 9)),
    );

    final status = await probe(
      alive: true,
      cpu: [const Duration(seconds: 12), const Duration(seconds: 12)],
    ).probe(pid: 42, log: log.path);

    expect(status.verdict, OperationVerdict.suspectedHang);
  });

  test(
    'U8c: a shrinking CPU sample (a descendant exited) is not a hang',
    () async {
      log.setLastModifiedSync(
        DateTime.now().subtract(const Duration(minutes: 9)),
      );

      // The tree sum is not monotonic: a reaped child takes its CPU with it,
      // so a decrease is inconclusive while the root may still be working.
      final status = await probe(
        alive: true,
        cpu: [const Duration(seconds: 10), const Duration(milliseconds: 1200)],
      ).probe(pid: 42, log: log.path);

      expect(status.verdict, OperationVerdict.aliveQuiet);
      expect(status.cpu, const Duration(milliseconds: 1200));
    },
  );

  test('U8b: an unreadable CPU sample is not a hang', () async {
    log.setLastModifiedSync(
      DateTime.now().subtract(const Duration(minutes: 9)),
    );

    final both = await probe(
      alive: true,
      cpu: <Duration?>[null, null],
    ).probe(pid: 42, log: log.path);
    final second = await probe(
      alive: true,
      cpu: <Duration?>[const Duration(seconds: 5), null],
    ).probe(pid: 42, log: log.path);
    final first = await probe(
      alive: true,
      cpu: <Duration?>[null, const Duration(seconds: 2)],
    ).probe(pid: 42, log: log.path);

    expect(both.verdict, OperationVerdict.aliveQuiet);
    expect(both.cpu, isNull);
    expect(second.verdict, OperationVerdict.aliveQuiet);
    expect(second.cpu, const Duration(seconds: 5));
    expect(first.verdict, OperationVerdict.aliveQuiet);
    expect(first.cpu, const Duration(seconds: 2));
  });

  test('U9: a dead pid is done or failed by its recorded exit code', () async {
    final done = await probe(
      alive: false,
      cpu: const [],
    ).probe(pid: 42, log: log.path, exitCode: 0);
    final failed = await probe(
      alive: false,
      cpu: const [],
    ).probe(pid: 42, log: log.path, exitCode: 3);
    final unknown = await probe(
      alive: false,
      cpu: const [],
    ).probe(pid: 42, log: log.path);

    expect(done.verdict, OperationVerdict.done);
    expect(done.exitCode, 0);
    expect(failed.verdict, OperationVerdict.failed);
    expect(failed.exitCode, 3);
    expect(unknown.verdict, OperationVerdict.unknown);
  });

  test(
    'U10: --json carries alive, phase, elapsed, cpu, age, counts, verdict',
    () async {
      final status = await probe(alive: true, cpu: [const Duration(seconds: 5)])
          .probe(
            pid: 42,
            phase: 'test',
            log: log.path,
            done: 12,
            total: 30,
            etaSeconds: 90,
          );

      final json = status.toJson();

      expect(json['pid'], 42);
      expect(json['alive'], isTrue);
      expect(json['phase'], 'test');
      expect(json['verdict'], 'aliveProgressing');
      expect(json['cpuSeconds'], 5);
      expect(json.containsKey('elapsedSeconds'), isTrue);
      expect(json.containsKey('lastOutputAgeSeconds'), isTrue);
      expect(json['done'], 12);
      expect(json['total'], 30);
      expect(json['etaSeconds'], 90);
      expect(jsonEncode(json), isA<String>());
    },
  );

  test('A2: one run() answers alive, how far and how long', () async {
    final lines = <String>[];
    final probeUnderTest = probe(
      alive: true,
      cpu: [const Duration(seconds: 9)],
    );
    final code = await probeUnderTest.run(<String>[
      '--pid',
      '42',
      '--phase',
      'suite',
      '--log',
      log.path,
      '--done',
      '4',
      '--total',
      '10',
    ], emit: lines.add);

    expect(code, 0);
    final text = lines.join('\n');
    expect(text, contains('alive'));
    expect(text, contains('suite'));
    expect(text, contains('4/10'));
  });

  test('A2b: --json prints the probed snapshot', () async {
    final lines = <String>[];

    final code = await probe(
      alive: true,
      cpu: [Duration.zero],
    ).run(<String>['--pid', '42', '--json'], emit: lines.add);

    expect(code, 0);
    expect(jsonDecode(lines.single), containsPair('pid', 42));
  });

  for (final args in <List<String>>[
    <String>['--pid', '0'],
    <String>['--pid', '-1'],
    <String>['--pid=-1'],
    <String>['--pid', '42', '--done', 'abc'],
    <String>['--pid', '42', '--total', 'abc'],
    <String>['--pid', '42', '--exit-code', 'abc'],
  ]) {
    test('run exits 2 for ${args.join(' ')}', () async {
      final lines = <String>[];
      expect(
        await StatusProbe().run(args, emit: lines.add),
        2,
        reason: '${args.join(' ')} must exit 2',
      );
    });
  }

  test('a missing log file reports a null age rather than crashing', () async {
    final status = await probe(
      alive: true,
      cpu: [const Duration(seconds: 1), const Duration(seconds: 3)],
    ).probe(pid: 42, log: p.join(dir.path, 'absent.log'));

    expect(status.lastOutputAge, isNull);
    expect(status.verdict, OperationVerdict.aliveQuiet);
  });

  group('the default probes', () {
    test('read a live pid and a dead one from the process table', () async {
      final probe = StatusProbe(
        heartbeat: Duration.zero,
        sampleWindow: Duration.zero,
      );

      final live = await probe.probe(pid: pid);
      expect(live.alive, isTrue);
      expect(live.cpu, isNotNull);
      expect(live.elapsed, isNotNull);

      final dead = await probe.probe(pid: 999999);
      expect(dead.alive, isFalse);
      expect(dead.cpu, isNull);
      expect(dead.verdict, OperationVerdict.unknown);
      expect(dead.render(), contains('not running'));
    });

    test('a dead pid with an exit code is done or failed', () async {
      final probe = StatusProbe(sampleWindow: Duration.zero);

      final done = await probe.probe(pid: 999999, exitCode: 0);
      expect(done.verdict, OperationVerdict.done);

      final failed = await probe.probe(pid: 999999, exitCode: 3);
      expect(failed.verdict, OperationVerdict.failed);
    });
  });

  group('process-tree CPU', () {
    test('parses ps rows and sums the pid with its live descendants', () {
      const table = '''
  100 1 Ss 00:10
  101 100 Sl 00:20
  102 101 R+ 00:05
  103 100 Z 00:30
  200 1 S 01:00
''';
      final samples = parseProcessTable(table);

      expect(samples, hasLength(5));
      expect(samples.first.pid, 100);
      expect(samples.first.parentPid, 1);
      expect(samples.first.state, 'Ss');
      expect(samples.first.cpu, const Duration(seconds: 10));
      // 100 + 101 + 102; the zombie 103 and the unrelated 200 are not counted.
      expect(processTreeCpuTime(samples, 100), const Duration(seconds: 35));
      expect(processTreeCpuTime(samples, 101), const Duration(seconds: 25));
      // A zombie has no CPU of its own to report.
      expect(processTreeCpuTime(samples, 103), isNull);
      // A pid that is not in the table is gone.
      expect(processTreeCpuTime(samples, 999), isNull);
    });

    test('skips malformed rows and unreadable times, never inventing zero', () {
      const table = '''
garbage
  100 1 S 00:10
  101 100 R ??
  102 101 S 00:02
''';
      final samples = parseProcessTable(table);

      expect(samples, hasLength(3));
      expect(processTreeCpuTime(samples, 100), const Duration(seconds: 12));
      // The unreadable row itself is skipped, its readable child still counts.
      expect(processTreeCpuTime(samples, 101), const Duration(seconds: 2));
      // Nothing in this tree has a readable time: no evidence, not zero.
      final unreadable = parseProcessTable('''
  300 1 S ??
  301 300 R ??
''');
      expect(processTreeCpuTime(unreadable, 300), isNull);
    });

    test('walks a cyclic table once', () {
      final table = <ProcessSample>[
        ProcessSample(
          pid: 1,
          parentPid: 2,
          state: 'S',
          cpu: const Duration(seconds: 1),
        ),
        ProcessSample(
          pid: 2,
          parentPid: 1,
          state: 'S',
          cpu: const Duration(seconds: 2),
        ),
      ];

      expect(processTreeCpuTime(table, 1), const Duration(seconds: 3));
    });

    test('samples a live tree from ps, and a dead pid is null', () async {
      expect(await sampleProcessTreeCpu(pid), isNotNull);
      expect(await sampleProcessTreeCpu(999999), isNull);
    });
  });

  group('a ProgressEvent snapshot from --progress-file', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('zci_progress_doc'));
    tearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    File write(Map<String, Object?> event) =>
        File(p.join(dir.path, 'progress.json'))
          ..writeAsStringSync(jsonEncode(event));

    test(
      'renders operation, phase, counts, elapsed, silence and ETA',
      () async {
        final file = write(<String, Object?>{
          'event': 'progress',
          'operation': 'coverage',
          'phase': 'running the suite',
          'completed': 12,
          'total': 30,
          'elapsedMs': 42000,
          'etaMs': 60000,
          'silenceMs': 3000,
        });
        final lines = <String>[];

        final code = await StatusProbe().run(<String>[
          '--status-file',
          file.path,
        ], emit: lines.add);

        expect(code, 0);
        final text = lines.single;
        expect(text, contains('alive'));
        expect(text, contains('coverage'));
        expect(text, contains('running the suite'));
        expect(text, contains('12/30'));
        expect(text, contains('elapsed 42s'));
        expect(text, contains('last output 3s ago'));
        expect(text, contains('eta 1m'));
        // A snapshot with no CPU reading never claims progress it cannot see.
        expect(text, contains('aliveQuiet'));
      },
    );

    test('a start event is alive and progressing', () async {
      final file = write(<String, Object?>{
        'event': 'start',
        'operation': 'coverage',
        'phase': 'prepare',
        'elapsedMs': 0,
      });
      final lines = <String>[];

      expect(
        await StatusProbe().run(<String>[
          '--status-file',
          file.path,
          '--json',
        ], emit: lines.add),
        0,
      );
      final document = jsonDecode(lines.single) as Map<String, Object?>;
      expect(document['alive'], isTrue);
      expect(document['verdict'], 'aliveProgressing');
      expect(document['elapsedSeconds'], 0);
    });

    test(
      '--json normalizes a ProgressEvent into the status vocabulary',
      () async {
        final file = write(<String, Object?>{
          'event': 'end',
          'operation': 'coverage',
          'phase': 'measuring',
          'elapsedMs': 90000,
          'phaseElapsedMs': 5000,
          'outcome': 'pass',
          'exitCode': 0,
          'detail': 'suite 80s, measuring 10s',
        });
        final lines = <String>[];

        final code = await StatusProbe().run(<String>[
          '--status-file',
          file.path,
          '--json',
        ], emit: lines.add);

        expect(code, 0);
        final document = jsonDecode(lines.single) as Map<String, Object?>;
        expect(document['event'], 'end');
        expect(document['operation'], 'coverage');
        expect(document['phase'], 'measuring');
        expect(document['alive'], isFalse);
        expect(document['verdict'], 'done');
        expect(document['exitCode'], 0);
        expect(document['outcome'], 'pass');
        expect(document['elapsedSeconds'], 90);
        expect(document['phaseElapsedSeconds'], 5);
        expect(document['detail'], 'suite 80s, measuring 10s');
        expect(document.containsKey('elapsedMs'), isFalse);
      },
    );

    test('an end event without an exit code reads its outcome', () async {
      for (final (outcome, verdict) in <(String?, String)>[
        ('pass', 'done'),
        ('fail', 'failed'),
        (null, 'unknown'),
      ]) {
        final file = write(<String, Object?>{
          'event': 'end',
          'operation': 'coverage',
          'phase': 'done',
          'elapsedMs': 1000,
          'outcome': ?outcome,
        });
        final lines = <String>[];

        expect(
          await StatusProbe().run(<String>[
            '--status-file',
            file.path,
            '--json',
          ], emit: lines.add),
          0,
        );
        expect(
          (jsonDecode(lines.single) as Map<String, Object?>)['verdict'],
          verdict,
          reason: '$outcome',
        );
      }
    });

    test(
      'a non-zero exit code is failed even when the outcome says pass',
      () async {
        final file = write(<String, Object?>{
          'event': 'end',
          'operation': 'coverage',
          'phase': 'done',
          'elapsedMs': 1000,
          'outcome': 'pass',
          'exitCode': 3,
        });
        final lines = <String>[];

        await StatusProbe().run(<String>[
          '--status-file',
          file.path,
          '--json',
        ], emit: lines.add);

        expect(
          (jsonDecode(lines.single) as Map<String, Object?>)['verdict'],
          'failed',
        );
      },
    );

    test('a zci run document is left unchanged', () {
      final document = <String, Object?>{
        'alive': true,
        'verdict': 'aliveQuiet',
        'phase': 'test',
      };

      expect(isProgressEventDocument(document), isFalse);
      expect(normalizeStatusDocument(document), same(document));
      // The event name and the millisecond field are both required.
      expect(
        isProgressEventDocument(<String, Object?>{
          'event': 'heartbeat',
          'elapsedMs': 1,
        }),
        isFalse,
      );
      expect(
        isProgressEventDocument(<String, Object?>{'event': 'progress'}),
        isFalse,
      );
    });

    test('a ProgressEvent cpuMs maps to cpuSeconds', () async {
      final file = File(p.join(dir.path, 'event.json'))
        ..writeAsStringSync(
          '{"event":"progress","operation":"coverage","phase":"suite",'
          '"elapsedMs":42000,"cpuMs":7250,"silenceMs":1000}',
        );
      final lines = <String>[];

      final code = await StatusProbe().run(<String>[
        '--status-file',
        file.path,
        '--json',
      ], emit: lines.add);

      expect(code, 0);
      final json = jsonDecode(lines.single) as Map<String, Object?>;
      expect(json['cpuSeconds'], 7);
      expect(json['elapsedSeconds'], 42);
    });
  });

  group('reading a document zci run wrote', () {
    test('renders the fields with the probe vocabulary', () async {
      final dir = Directory.systemTemp.createTempSync('zci_status_doc');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File(p.join(dir.path, 'run.json'))
        ..writeAsStringSync(
          '{"alive":true,"verdict":"aliveQuiet","phase":"test",'
          '"elapsedSeconds":42,"cpuSeconds":7,"lastOutputAgeSeconds":3,'
          '"done":12,"total":null,"timedOut":false}',
        );
      final lines = <String>[];

      final code = await StatusProbe().run(<String>[
        '--status-file',
        file.path,
      ], emit: lines.add);

      expect(code, 0);
      final text = lines.single;
      expect(text, contains('alive'));
      expect(text, contains('test'));
      expect(text, contains('12/?'));
      expect(text, contains('elapsed 42s'));
      expect(text, contains('aliveQuiet'));
    });

    test('--json prints the document unchanged', () async {
      final dir = Directory.systemTemp.createTempSync('zci_status_doc');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File(p.join(dir.path, 'run.json'))
        ..writeAsStringSync('{"alive":false,"verdict":"done","exitCode":0}');
      final lines = <String>[];

      final code = await StatusProbe().run(<String>[
        '--status-file',
        file.path,
        '--json',
      ], emit: lines.add);

      expect(code, 0);
      expect(lines.single, contains('"exitCode":0'));
    });

    test('a missing or unparseable document is exit 2', () async {
      final dir = Directory.systemTemp.createTempSync('zci_status_doc');
      addTearDown(() => dir.deleteSync(recursive: true));

      expect(
        await StatusProbe().run(<String>[
          '--status-file',
          p.join(dir.path, 'absent.json'),
        ], emit: (_) {}),
        2,
      );

      final broken = File(p.join(dir.path, 'broken.json'))
        ..writeAsStringSync('{not json');
      expect(
        await StatusProbe().run(<String>[
          '--status-file',
          broken.path,
        ], emit: (_) {}),
        2,
      );

      final notADocument = File(p.join(dir.path, 'list.json'))
        ..writeAsStringSync('[1,2]');
      expect(
        await StatusProbe().run(<String>[
          '--status-file',
          notADocument.path,
        ], emit: (_) {}),
        2,
      );
    });
  });

  group('the rendered snapshot', () {
    test('names a count only when both done and total are known', () {
      final doneOnly = OperationStatus(
        pid: 1,
        alive: true,
        verdict: OperationVerdict.aliveProgressing,
        done: 3,
      );
      final totalOnly = OperationStatus(
        pid: 1,
        alive: true,
        verdict: OperationVerdict.aliveProgressing,
        total: 9,
      );

      expect(doneOnly.render(), isNot(contains('3/')));
      expect(totalOnly.render(), isNot(contains('/9')));
    });

    test('silence exactly at the heartbeat is still progressing', () async {
      final fixed = DateTime(2026, 12, 18, 12);
      log.setLastModifiedSync(fixed.subtract(const Duration(minutes: 2)));

      final status = await StatusProbe(
        now: () => fixed,
        isAlive: (_) => true,
        cpuTime: (_) async => Duration.zero,
        elapsedTime: (_) async => Duration.zero,
        sleep: (_) async {},
        heartbeat: const Duration(minutes: 2),
      ).probe(pid: 42, log: log.path);

      expect(status.verdict, OperationVerdict.aliveProgressing);
    });
  });

  group('rendering a status document', () {
    test('a document with no alive flag reads not running', () {
      expect(
        renderStatusDocument(<String, Object?>{}),
        startsWith('not running'),
      );
      expect(
        renderStatusDocument(<String, Object?>{
          'alive': false,
          'verdict': 'done',
        }),
        startsWith('not running'),
      );
    });

    test('a timed-out document says so, and a finished one does not', () {
      expect(
        renderStatusDocument(<String, Object?>{
          'alive': false,
          'timedOut': true,
        }),
        contains('timed out'),
      );
      expect(
        renderStatusDocument(<String, Object?>{
          'alive': false,
          'timedOut': false,
        }),
        isNot(contains('timed out')),
      );
    });
  });

  group('the command line', () {
    late _CapturedStdout err;

    setUp(() => err = _CapturedStdout());
    tearDown(() => err.close());

    Future<int> run(List<String> arguments, {List<String>? lines}) =>
        IOOverrides.runZoned(
          () => StatusProbe().run(arguments, emit: (lines ?? <String>[]).add),
          stderr: () => err,
        );

    test('a malformed argument prints the error and the usage', () async {
      expect(await run(<String>['--bogus']), 2);

      expect(err.text, contains('status:'));
      expect(err.text, contains('Could not find an option named "--bogus"'));
      expect(err.text, contains('--status-file'));
    });

    test('--help prints the usage', () async {
      final lines = <String>[];

      expect(await run(<String>['--help'], lines: lines), 0);

      expect(lines.join('\n'), contains('--status-file'));
    });

    test('a missing status document names it', () async {
      expect(
        await run(<String>['--status-file', p.join(dir.path, 'absent.json')]),
        2,
      );

      expect(err.text, contains('no such document'));
    });

    test('an unparseable status document names it', () async {
      final broken = File(p.join(dir.path, 'broken.json'))
        ..writeAsStringSync('{not json');

      expect(await run(<String>['--status-file', broken.path]), 2);

      expect(err.text, contains('is not a document'));
    });

    test('a status file that is not an object names it', () async {
      final list = File(p.join(dir.path, 'list.json'))
        ..writeAsStringSync('[1,2]');

      expect(await run(<String>['--status-file', list.path]), 2);

      expect(err.text, contains('is not a status document'));
    });

    test('a missing --pid is a usage error', () async {
      expect(await run(<String>[]), 2);

      expect(err.text, contains('--pid is required'));
      expect(err.text, contains('--status-file'));
    });
  });

  group('the ETA', () {
    StatusProbe etaProbe(Future<Duration?> Function(int pid) elapsed) =>
        StatusProbe(
          isAlive: (_) => true,
          cpuTime: (_) async => Duration.zero,
          elapsedTime: elapsed,
          sleep: (_) async {},
        );

    Future<int?> eta(int done, int total, Duration elapsed) =>
        etaProbe((_) async => elapsed)
            .probe(pid: 42, done: done, total: total)
            .then((s) => s.etaSeconds);

    test('is derived from the throughput when a denominator exists', () async {
      expect(await eta(2, 10, const Duration(seconds: 10)), 40);
    });

    test('is null when the denominator cannot be trusted', () async {
      expect(await eta(0, 10, const Duration(seconds: 10)), isNull);
      expect(await eta(-1, 10, const Duration(seconds: 10)), isNull);
      expect(await eta(5, 5, const Duration(seconds: 10)), isNull);
      expect(await eta(10, 5, const Duration(seconds: 10)), isNull);
      expect(await eta(2, 10, const Duration(milliseconds: 500)), isNull);
      expect(await eta(2, 10, const Duration(seconds: -1)), isNull);
    });
  });

  group('parseElapsed', () {
    test('reads [[dd-]hh:]mm:ss, and rejects what is not that', () {
      expect(parseElapsed('01:02'), const Duration(minutes: 1, seconds: 2));
      expect(
        parseElapsed('02:03:04'),
        const Duration(hours: 2, minutes: 3, seconds: 4),
      );
      expect(
        parseElapsed('1-02:03:04'),
        const Duration(days: 1, hours: 2, minutes: 3, seconds: 4),
      );
      expect(parseElapsed(''), isNull);
      expect(parseElapsed('1:2:3:4'), isNull);
      expect(parseElapsed('x:02'), isNull);
      // An unparseable day part must not silently default to 0.
      expect(parseElapsed('foo-01:02'), isNull);
    });
  });

  group('renderSeconds', () {
    test('reads hours, minutes and seconds', () {
      expect(renderSeconds(3661), '1h 1m 1s');
      expect(renderSeconds(61), '1m 1s');
      expect(renderSeconds(5), '5s');
    });
  });

  group('parseCpuTime', () {
    test('reads every ps time shape, including the day prefix', () {
      expect(parseCpuTime('05'), const Duration(seconds: 5));
      expect(parseCpuTime('01:02'), const Duration(minutes: 1, seconds: 2));
      expect(
        parseCpuTime('02:03:04'),
        const Duration(hours: 2, minutes: 3, seconds: 4),
      );
      expect(
        parseCpuTime('1-02:03:04'),
        const Duration(days: 1, hours: 2, minutes: 3, seconds: 4),
      );
      expect(parseCpuTime(''), isNull);
      expect(parseCpuTime('1-02:03:04:05'), isNull);
      expect(parseCpuTime('x-02:03'), isNull);
    });
  });
}

/// A `Stdout` that records what a command writes to it.
///
/// `StatusProbe.run` writes its errors straight to the process `stderr`, which
/// an in-process test cannot see; `IOOverrides.runZoned(stderr: ...)` swaps
/// this in so the message itself is assertable.
class _CapturedStdout implements Stdout {
  final StringBuffer _buffer = StringBuffer();

  String get text => _buffer.toString();

  @override
  Encoding encoding = utf8;

  @override
  String lineTerminator = '\n';

  @override
  Future<void> get done => Future<void>.value();

  @override
  void add(List<int> data) => _buffer.write(utf8.decode(data));

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await stream.forEach((chunk) => _buffer.write(utf8.decode(chunk)));
  }

  @override
  Future<void> close() async {}

  @override
  Future<void> flush() async {}

  @override
  void write(Object? object) => _buffer.write(object);

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      _buffer.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => _buffer.writeCharCode(charCode);

  @override
  void writeln([Object? object = '']) => _buffer.writeln(object);

  @override
  bool get hasTerminal => false;

  @override
  int get terminalColumns => throw StdoutException('not a terminal');

  @override
  int get terminalLines => throw StdoutException('not a terminal');

  @override
  bool get supportsAnsiEscapes => false;

  @override
  IOSink get nonBlocking => throw UnsupportedError('not needed in a test');
}
