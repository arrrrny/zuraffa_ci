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
