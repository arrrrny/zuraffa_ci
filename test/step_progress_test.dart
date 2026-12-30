import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/runner/step_process.dart';
import 'package:zuraffa_ci/src/secrets.dart';

/// The progress half of a step's process life: records split on `\r` as well
/// as `\n`, and the CPU-backed heartbeat that proves a silent step is alive.
void main() {
  late Directory runnerTemp;

  setUp(
    () => runnerTemp = Directory.systemTemp.createTempSync('zci_step_prog_'),
  );
  tearDown(() => runnerTemp.deleteSync(recursive: true));

  StepProcess step({
    void Function(String record)? onRecord,
    Duration? heartbeat,
    void Function(StepHeartbeat beat)? onHeartbeat,
    Future<Duration?> Function(int groupId)? cpuSample,
    Duration sampleWindow = const Duration(milliseconds: 10),
    int? idle,
  }) => StepProcess(
    runnerTemp: runnerTemp,
    masker: SecretMasker(const <String>[]),
    emit: (_) {},
    verbose: false,
    allowClean: false,
    testConcurrency: null,
    onRecord: onRecord,
    idleTimeoutSeconds: idle,
    heartbeatInterval: heartbeat,
    onHeartbeat: onHeartbeat,
    cpuSample: cpuSample,
    heartbeatSampleWindow: sampleWindow,
  );

  Future<StepResult> run(StepProcess process, String script) => process.run(
    name: 'probe',
    script: script,
    cwd: runnerTemp.path,
    env: const <String, String>{},
  );

  group('records', () {
    test(
      'a \\r-delimited record arrives while the output line waits',
      () async {
        final records = <String>[];
        final result = await run(
          step(onRecord: records.add),
          "printf 'one\\rtwo\\nthree'",
        );

        expect(records, <String>['one', 'two', 'three']);
        expect(result.output, <String>[
          'one\rtwo',
          'three',
        ], reason: 'the recorded output keeps its newline-only line buffering');
      },
    );

    test('the empty record between a \\r\\n is not reported', () async {
      final records = <String>[];
      await run(step(onRecord: records.add), "printf 'a\\r\\nb\\r\\n'");

      expect(records, <String>['a', 'b']);
    });

    test('a partial record is flushed at end of stream', () async {
      final records = <String>[];
      await run(step(onRecord: records.add), "printf 'tail'");

      expect(records, <String>['tail']);
    });

    test(
      'a record is masked before it reaches onRecord, streamed or trailing',
      () async {
        final records = <String>[];
        final process = StepProcess(
          runnerTemp: runnerTemp,
          masker: SecretMasker(const <String>['token-value']),
          emit: (_) {},
          verbose: false,
          allowClean: false,
          testConcurrency: null,
          onRecord: records.add,
        );
        await run(
          process,
          "printf 'count +12 of token-value\\rtail token-value'",
        );

        expect(
          records.join('\n'),
          contains('***'),
          reason: 'the live progress lane is output too',
        );
        expect(records.join('\n'), isNot(contains('token-value')));
      },
    );

    test('records end at whichever of \\r or \\n comes first', () async {
      final records = <String>[];
      await run(step(onRecord: records.add), r"printf 'a\nb\rc\r\nd'");

      expect(records, <String>['a', 'b', 'c', 'd']);
    });

    test('no callback means no record splitting at all', () async {
      final result = await run(step(), "printf 'a\\rb\\n'");

      expect(result.output, <String>['a\rb']);
    });
  });

  group('heartbeat', () {
    test('a silent step beats with advancing CPU evidence', () async {
      final beats = <StepHeartbeat>[];
      var cpu = Duration.zero;
      await run(
        step(
          heartbeat: const Duration(milliseconds: 100),
          onHeartbeat: beats.add,
          cpuSample: (_) async {
            cpu += const Duration(milliseconds: 20);
            return cpu;
          },
        ),
        'sleep 0.6',
      );

      expect(beats, isNotEmpty);
      expect(
        beats.every(
          (beat) => beat.silence >= const Duration(milliseconds: 100),
        ),
        isTrue,
      );
      expect(beats.last.cpuAdvancing, isTrue);
    });

    test('flat CPU is the hang shape', () async {
      final beats = <StepHeartbeat>[];
      await run(
        step(
          heartbeat: const Duration(milliseconds: 100),
          onHeartbeat: beats.add,
          cpuSample: (_) async => const Duration(seconds: 3),
        ),
        'sleep 0.6',
      );

      expect(beats, isNotEmpty);
      expect(beats.last.cpuAdvancing, isFalse);
    });

    test(
      'advancing CPU keeps a silent step alive past the idle window',
      () async {
        var cpu = Duration.zero;
        final beats = <StepHeartbeat>[];
        final result = await run(
          step(
            idle: 1,
            heartbeat: const Duration(milliseconds: 100),
            onHeartbeat: beats.add,
            cpuSample: (_) async {
              cpu += const Duration(milliseconds: 50);
              return cpu;
            },
          ),
          'sleep 2',
        );

        expect(beats, isNotEmpty);
        expect(beats.last.cpuAdvancing, isTrue);
        expect(result.hung, isFalse, reason: 'CPU evidence is activity');
        expect(result.exitCode, 0);
      },
    );

    test(
      'advancing CPU keeps a silent step alive without a heartbeat consumer',
      () async {
        var cpu = Duration.zero;
        final result = await run(
          step(
            idle: 1,
            heartbeat: const Duration(milliseconds: 100),
            cpuSample: (_) async {
              cpu += const Duration(milliseconds: 50);
              return cpu;
            },
          ),
          'sleep 2',
        );

        expect(
          result.hung,
          isFalse,
          reason: 'the watchdog needs the CPU evidence, not a display',
        );
        expect(result.exitCode, 0);
      },
    );

    test('flat CPU still lets the idle watchdog kill a silent step', () async {
      final result = await run(
        step(
          idle: 1,
          heartbeat: const Duration(milliseconds: 100),
          onHeartbeat: (_) {},
          cpuSample: (_) async => const Duration(seconds: 3),
        ),
        'sleep 5',
      );

      expect(result.hung, isTrue);
    });

    test('an unreadable sample proves no activity', () async {
      final result = await run(
        step(
          idle: 1,
          heartbeat: const Duration(milliseconds: 100),
          onHeartbeat: (_) {},
          cpuSample: (_) async => null,
        ),
        'sleep 5',
      );

      expect(result.hung, isTrue);
    });

    test('an unreadable sample is never a hang', () async {
      final beats = <StepHeartbeat>[];
      await run(
        step(
          heartbeat: const Duration(milliseconds: 100),
          onHeartbeat: beats.add,
          cpuSample: (_) async => null,
        ),
        'sleep 0.6',
      );

      expect(beats, isNotEmpty);
      expect(beats.last.cpuAdvancing, isNull);
    });

    test('a throwing sample is never an unhandled error', () async {
      final beats = <StepHeartbeat>[];
      final result = await run(
        step(
          heartbeat: const Duration(milliseconds: 100),
          onHeartbeat: beats.add,
          cpuSample: (_) async =>
              throw ProcessException('ps', const <String>[]),
        ),
        'sleep 0.35',
      );

      expect(result.exitCode, 0);
      expect(beats, isEmpty);
    });

    test('output resets the silence, so a busy step does not beat', () async {
      final beats = <StepHeartbeat>[];
      await run(
        step(
          heartbeat: const Duration(milliseconds: 200),
          onHeartbeat: beats.add,
          cpuSample: (_) async => Duration.zero,
        ),
        'for i in 1 2 3 4 5 6 7 8 9 10; do echo \$i; sleep 0.02; done',
      );

      expect(beats, isEmpty);
    });

    test('cpuAdvancing needs both samples to be readable', () {
      expect(StepHeartbeat(silence: Duration.zero).cpuAdvancing, isNull);
      expect(
        StepHeartbeat(
          silence: Duration.zero,
          cpuAfter: const Duration(seconds: 1),
        ).cpuAdvancing,
        isNull,
      );
      expect(
        StepHeartbeat(
          silence: Duration.zero,
          cpuBefore: const Duration(seconds: 1),
        ).cpuAdvancing,
        isNull,
      );
    });

    test('a tick landing while a sample is in flight is dropped', () async {
      var inFlight = 0;
      var maxInFlight = 0;
      await run(
        step(
          heartbeat: const Duration(milliseconds: 50),
          sampleWindow: const Duration(milliseconds: 300),
          onHeartbeat: (_) {},
          cpuSample: (_) async {
            inFlight += 1;
            if (inFlight > maxInFlight) maxInFlight = inFlight;
            await Future<void>.delayed(const Duration(milliseconds: 100));
            inFlight -= 1;
            return const Duration(seconds: 3);
          },
        ),
        'sleep 0.8',
      );

      expect(maxInFlight, 1, reason: 'ticks must not stack samples');
    });

    test('no heartbeat is delivered after the step ended', () async {
      final beats = <StepHeartbeat>[];
      await run(
        step(
          heartbeat: const Duration(milliseconds: 100),
          onHeartbeat: beats.add,
          cpuSample: (_) async => Duration.zero,
        ),
        'sleep 0.35',
      );
      final atEnd = beats.length;

      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(beats, hasLength(atEnd));
    });
  });

  group('process group CPU', () {
    test('the group leader is used when no pid file was written', () {
      final dir = Directory.systemTemp.createTempSync('zci_group_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final absent = File(p.join(dir.path, 'absent.pid'));

      expect(stepGroupPid(leader: 4242, pidFile: absent), 4242);
    });

    test('the recorded child group wins over the wrapper', () {
      final dir = Directory.systemTemp.createTempSync('zci_group_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final pidFile = File(p.join(dir.path, 'step.pid'))
        ..writeAsStringSync(' 777\n');

      expect(stepGroupPid(leader: 4242, pidFile: pidFile), 777);
    });

    test('an unreadable pid file falls back to the leader', () {
      final dir = Directory.systemTemp.createTempSync('zci_group_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final pidFile = File(p.join(dir.path, 'step.pid'))
        ..writeAsStringSync('not a pid\n');

      expect(stepGroupPid(leader: 4242, pidFile: pidFile), 4242);
    });

    test('rows of the requested group are summed, others ignored', () {
      const table = '''
  101 00:00:01
  202 00:00:02
  101 00:00:03
  not-a-row
  101 00:00:04
''';

      expect(parseGroupCpuTime(table, 101), const Duration(seconds: 8));
      expect(parseGroupCpuTime(table, 999), isNull);
    });

    test('a malformed time column is skipped, never summed as zero', () {
      const table = '''
  101 00:00:01
  101 nonsense
''';

      expect(parseGroupCpuTime(table, 101), const Duration(seconds: 1));
    });

    test('an unreadable ps answer is unknown, not zero', () async {
      expect(
        await processGroupCpuTime(
          101,
          run: (_) async => ProcessResult(0, 1, '', 'ps: bad option'),
        ),
        isNull,
      );
    });

    test('a readable ps answer is parsed', () async {
      expect(
        await processGroupCpuTime(
          101,
          run: (arguments) async {
            expect(arguments, <String>['-eo', 'pgid=,time=']);
            return ProcessResult(0, 0, '  101 00:00:02\n  202 00:00:05\n', '');
          },
        ),
        const Duration(seconds: 2),
      );
    });
  });
}
