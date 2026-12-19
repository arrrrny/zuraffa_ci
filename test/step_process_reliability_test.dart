import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/cleanup.dart';
import 'package:zuraffa_ci/src/runner/step_process.dart';
import 'package:zuraffa_ci/src/secrets.dart';

/// The three reliability bugs of zuraffa_ci#133, observed through the step's
/// own process life: unique temp files that do not outlive the step, a
/// SIGTERM grace before SIGKILL on abort, and bounded in-memory output.
void main() {
  late Directory runnerTemp;

  setUp(() {
    runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_rel_');
  });

  tearDown(() {
    if (runnerTemp.existsSync()) runnerTemp.deleteSync(recursive: true);
  });

  StepProcess stepProcess() => StepProcess(
    runnerTemp: runnerTemp,
    masker: SecretMasker(const <String>[]),
    emit: (_) {},
    verbose: false,
    allowClean: false,
    testConcurrency: null,
  );

  Iterable<String> stepTempFiles() => runnerTemp
      .listSync()
      .map((entity) => p.basename(entity.path))
      .where((name) => name.startsWith('step_'));

  test(
    'concurrent runs keep their own script and leave no temp files',
    () async {
      Future<String> runOne(String marker) async {
        final result = await stepProcess().run(
          name: marker,
          // The pause widens the window a shared script file would lose in:
          // the second write would make both shells run the same command.
          script: 'echo "$marker-start"; sleep 0.3; echo "$marker-end"',
          cwd: runnerTemp.path,
          env: const <String, String>{},
        );
        expect(result.exitCode, 0);
        return result.output.join('\n');
      }

      final outputs = await Future.wait(<Future<String>>[
        for (var i = 0; i < 8; i++) runOne('run$i'),
      ]);

      for (var i = 0; i < outputs.length; i++) {
        expect(outputs[i], contains('run$i-start'));
        expect(outputs[i], contains('run$i-end'));
        for (var other = 0; other < outputs.length; other++) {
          if (other == i) continue;
          expect(
            outputs[i],
            isNot(contains('run$other-')),
            reason: 'run $i executed run $other\'s script',
          );
        }
      }

      expect(
        stepTempFiles(),
        isEmpty,
        reason: 'the step script/wrapper/pid files must not outlive the step',
      );
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );

  test('an abort lets a TERM handler run before escalating to KILL', () async {
    final marker = File(p.join(runnerTemp.path, 'handled'));
    final pidFile = File(p.join(runnerTemp.path, 'step.pid'));
    // The handler sleeps first: under an immediate SIGKILL it is killed
    // before it can write the marker, so the file is the evidence that a
    // grace window really existed. A quarter of the grace keeps the margin
    // proportional to it under the shared host's load.
    final handlerDelay = abortGracePeriod.inMilliseconds ~/ 4;
    final script =
        "trap 'sleep ${handlerDelay / 1000}; echo handled > \"${marker.path}\"; exit 0' TERM\n"
        'echo \$\$ > "${pidFile.path}"\n'
        'sleep 60\n';
    final running = stepProcess().run(
      name: 'trap',
      script: script,
      cwd: runnerTemp.path,
      env: const <String, String>{},
    );
    for (var attempt = 0; attempt < 100 && !pidFile.existsSync(); attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(pidFile.existsSync(), isTrue, reason: 'the step never started');
    final stepPid = int.parse(pidFile.readAsStringSync().trim());
    addTearDown(() {
      Process.runSync('bash', <String>[
        '-c',
        'kill -KILL -- -$stepPid 2>/dev/null || true',
      ]);
    });

    CleanupRegistry.instance.runCleanup();
    final result = await running;

    expect(result.exitCode, isNotNull);
    expect(
      marker.existsSync(),
      isTrue,
      reason: 'the TERM handler was SIGKILLed before it could run',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a spawn that throws leaves no step temp files behind', () async {
    await expectLater(
      stepProcess().run(
        name: 'nospawn',
        script: 'echo never runs',
        cwd: p.join(runnerTemp.path, 'missing'),
        env: const <String, String>{},
      ),
      throwsA(isA<ProcessException>()),
    );

    expect(stepTempFiles(), isEmpty);
  });

  test('a chatty step keeps a bounded amount of output in memory', () async {
    final result = await stepProcess().run(
      name: 'chatty',
      script: r'for i in $(seq 1 5000); do echo "line $i"; done',
      cwd: runnerTemp.path,
      env: const <String, String>{},
    );

    expect(result.exitCode, 0);
    expect(
      result.output.length,
      lessThan(5000),
      reason: 'every one of the 5000 lines was kept in memory',
    );
    expect(result.output, contains('line 1'));
    expect(result.output, contains('line 5000'));
  }, timeout: const Timeout(Duration(minutes: 1)));

  group('step temp names', () {
    test('one microsecond stamp still yields a distinct name per step', () {
      final stamp = DateTime.now().microsecondsSinceEpoch;
      final names = <String>{
        for (var i = 0; i < 100; i++) stepTempName('step', stamp, '.sh'),
      };

      expect(names, hasLength(100));
      expect(names.every((name) => name.startsWith('step_${stamp}_')), isTrue);
      expect(names.every((name) => name.endsWith('.sh')), isTrue);
    });
  });

  group('the abort grace', () {
    test('returns as soon as the target exits', () {
      var calls = 0;
      final watch = Stopwatch()..start();
      final gone = waitUntilGone(
        () {
          calls += 1;
          return calls < 3;
        },
        grace: const Duration(seconds: 5),
        poll: const Duration(milliseconds: 5),
      );

      expect(gone, isTrue);
      expect(calls, 3);
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    });

    test('is bounded when the target ignores TERM', () {
      final watch = Stopwatch()..start();
      final gone = waitUntilGone(
        () => true,
        grace: const Duration(milliseconds: 50),
        poll: const Duration(milliseconds: 5),
      );

      expect(gone, isFalse);
      expect(
        watch.elapsed,
        greaterThanOrEqualTo(const Duration(milliseconds: 50)),
      );
    });

    test('the default window is short but non-zero', () {
      expect(abortGracePeriod, greaterThan(Duration.zero));
      expect(abortGracePeriod, lessThanOrEqualTo(const Duration(seconds: 1)));
    });
  });

  group('bounded output', () {
    StepResult resultOf(List<String> output) =>
        StepResult(name: 'step', seconds: 0, exitCode: 1, output: output);

    List<String> chattyLog() {
      final lines = <String>[];
      void filler(String tag, int count) {
        for (var i = 0; i < count; i++) {
          lines.add('$tag $i');
        }
      }

      filler('head', 300);
      lines.addAll(<String>[
        '00:01 +0 -1: test/alpha_test.dart: alpha fails [E]',
        'TimeoutException after 0:00:30.000000: Test timed out after 30 seconds.',
        'test/alpha_test.dart 20:5  main.<fn>',
        '::endgroup::',
      ]);
      filler('middle', 300);
      lines.addAll(<String>[
        '::group::❌ test/beta_test.dart: beta fails (failed)',
        'Test timed out after 45 seconds',
        'test/beta_test.dart 42:1  main.<fn>',
        '00:05 +10 -2: Some tests failed.',
        'zci-off-platform-inconclusive',
      ]);
      filler('tail', 300);
      return lines;
    }

    test('the failure scan and calibrations survive the cap', () {
      final full = chattyLog();
      final buffer = StepOutputBuffer(maxLines: 20);
      for (final line in full) {
        buffer.add(line);
      }
      final bounded = buffer.toList();

      expect(bounded.length, lessThan(full.length));
      expect(resultOf(bounded).timedOutTests, resultOf(full).timedOutTests);
      expect(
        resultOf(bounded).timedOutTestFiles,
        resultOf(full).timedOutTestFiles,
      );
      expect(resultOf(bounded).calibrations, resultOf(full).calibrations);
    });

    test('a seeded random interleaving keeps the same verdicts', () {
      final random = Random(1337);
      final alphabet = <String Function()>[
        () =>
            '00:0${random.nextInt(10)} +0 -1: test/r${random.nextInt(5)}_test.dart: case [E]',
        () => '::group::❌ test/g${random.nextInt(5)}_test.dart: case (failed)',
        () => '::group::✅ test/p${random.nextInt(5)}_test.dart: passing',
        () => '::endgroup::',
        () =>
            'TimeoutException after 0:00:${random.nextInt(60)}.000000: Test timed out after 30 seconds.',
        () => 'Test timed out after ${random.nextInt(60)} seconds',
        () => '00:05 +10 -2: Some tests failed.',
        () =>
            'test/s${random.nextInt(5)}_test.dart ${random.nextInt(90)}:5  main.<fn>',
        () => 'zci-off-platform-inconclusive',
        () => 'filler ${random.nextInt(1000)}',
      ];
      for (var round = 0; round < 50; round++) {
        final full = <String>[
          for (var i = 0; i < 40 + random.nextInt(60); i++)
            alphabet[random.nextInt(alphabet.length)](),
        ];
        final buffer = StepOutputBuffer(maxLines: 10);
        for (final line in full) {
          buffer.add(line);
        }
        final bounded = buffer.toList();
        final reason = 'round $round: $full';

        expect(
          resultOf(bounded).timedOutTests,
          resultOf(full).timedOutTests,
          reason: reason,
        );
        expect(
          resultOf(bounded).timedOutTestFiles,
          resultOf(full).timedOutTestFiles,
          reason: reason,
        );
        expect(
          resultOf(bounded).calibrations,
          resultOf(full).calibrations,
          reason: reason,
        );
      }
    });

    test('only filler is capped, and the cap is honoured exactly', () {
      final buffer = StepOutputBuffer(maxLines: 10);
      for (var i = 0; i < 1000; i++) {
        buffer.add('line $i');
      }
      final lines = buffer.toList();

      expect(lines, hasLength(11)); // five head, five tail, one marker
      expect(lines.first, 'line 0');
      expect(lines.last, 'line 999');
      expect(lines[5], contains('output truncated'));
      expect(lines[5], contains('990 line(s) dropped'));
    });

    test('a short output is kept verbatim, without a marker', () {
      final buffer = StepOutputBuffer(maxLines: 100);
      const input = <String>['one', 'two', 'three'];
      for (final line in input) {
        buffer.add(line);
      }

      expect(buffer.toList(), input);
    });

    test('a failure block between the head and the tail is kept', () {
      final buffer = StepOutputBuffer(maxLines: 10);
      for (var i = 0; i < 50; i++) {
        buffer.add('noise $i');
      }
      buffer.add('00:00 +0 -1: test/mid_test.dart: mid [E]');
      buffer.add('TimeoutException after 0:00:10.000000');
      for (var i = 0; i < 50; i++) {
        buffer.add('more $i');
      }

      expect(
        buffer.toList(),
        contains('00:00 +0 -1: test/mid_test.dart: mid [E]'),
      );
      expect(
        buffer.toList(),
        contains('TimeoutException after 0:00:10.000000'),
      );
    });

    test('a failure block keeps its error lines, not just its header', () {
      final buffer = StepOutputBuffer(maxLines: 10);
      for (var i = 0; i < 50; i++) {
        buffer.add('noise $i');
      }
      const block = <String>[
        '00:00 +0 -1: test/mid_test.dart: mid [E]',
        '  Expected: <42>',
        '    Actual: <7>',
        '   Which: is different.',
        '  package:test_api  src/expect.dart 12:3',
        '::endgroup::',
      ];
      for (final line in block) {
        buffer.add(line);
      }
      for (var i = 0; i < 50; i++) {
        buffer.add('more $i');
      }

      expect(buffer.toList(), containsAllInOrder(block));
      // The block ended at `::endgroup::`: the filler after it is capped.
      expect(buffer.toList(), contains('more 49'));
      expect(buffer.toList(), isNot(contains('more 20')));
    });

    test('the suite summary ends the failure block', () {
      final buffer = StepOutputBuffer(maxLines: 10);
      buffer.add('00:00 +0 -1: test/a_test.dart: a [E]');
      buffer.add('  assertion detail');
      buffer.add('00:01 +10 -2: Some tests failed.');
      for (var i = 0; i < 100; i++) {
        buffer.add('filler $i');
      }
      final lines = buffer.toList();

      expect(lines, contains('  assertion detail'));
      expect(lines, contains('00:01 +10 -2: Some tests failed.'));
      expect(lines, contains('filler 99'));
      expect(lines, isNot(contains('filler 50')));
    });

    test('a passing group ends the failure block', () {
      final buffer = StepOutputBuffer(maxLines: 10);
      buffer.add('00:00 +0 -1: test/a_test.dart: a [E]');
      buffer.add('  the assertion message');
      buffer.add('::group::✅ test/b_test.dart: b');
      for (var i = 0; i < 100; i++) {
        buffer.add('filler $i');
      }
      final lines = buffer.toList();

      expect(lines, contains('  the assertion message'));
      expect(lines, contains('::group::✅ test/b_test.dart: b'));
      expect(lines, contains('filler 99'));
      expect(lines, isNot(contains('filler 50')));
    });
  });
}
