import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/src/cleanup.dart';
import 'package:zuraffa_ci/src/process.dart';

void main() {
  group('processRun', () {
    test(
      'complete lines reach the sink while the full output is returned',
      () async {
        final lines = <String>[];
        final result = await processRun(
          'bash',
          <String>['-c', 'echo one; echo two'],
          Directory.current.path,
          onLine: lines.add,
        );

        expect(lines, <String>['one', 'two']);
        expect(result.exitCode, 0);
        expect(result.stdout, contains('one'));
        expect(result.stdout, contains('two'));
      },
    );

    test(
      'a partial line is held until its newline, and flushed at the end',
      () async {
        final lines = <String>[];
        await processRun(
          'bash',
          <String>['-c', "printf 'a'; printf 'b\\n'; printf 'tail'"],
          Directory.current.path,
          onLine: lines.add,
        );

        expect(lines, <String>['ab', 'tail']);
      },
    );

    test(r'\r-delimited records reach the sink as they arrive', () async {
      final lines = <String>[];
      final result = await processRun(
        'bash',
        <String>['-c', "printf 'one\\rtwo\\r\\nthree\\n'; printf 'tail'"],
        Directory.current.path,
        onLine: lines.add,
      );

      expect(lines, <String>['one', 'two', 'three', 'tail']);
      expect(result.stdout, 'one\rtwo\r\nthree\ntail');
    });

    test('a multi-byte character split across reads is not mangled', () async {
      final lines = <String>[];
      // The first two bytes of "é" (U+00E9) arrive in their own read, the last
      // one after a pause: the decoder must hold the partial sequence.
      await processRun(
        'bash',
        <String>[
          '-c',
          "printf '\\303'; sleep 0.2; printf '\\251 done\\r'; sleep 0.2",
        ],
        Directory.current.path,
        onLine: lines.add,
      );

      expect(lines, <String>['é done']);
    });

    test('without a sink the output is still collected verbatim', () async {
      final result = await processRun('bash', <String>[
        '-c',
        "printf 'one\\rtwo\\n'",
      ], Directory.current.path);

      expect(result.stdout, 'one\rtwo\n');
    });

    test('a child that reads stdin sees EOF instead of blocking', () async {
      final result = await processRun('bash', <String>[
        '-c',
        'read x; echo done',
      ], Directory.current.path).timeout(const Duration(seconds: 10));

      expect(result.exitCode, 0);
      expect(result.stdout, contains('done'));
    });

    test(
      'stderr lines are forwarded too, and the exit code is preserved',
      () async {
        final lines = <String>[];
        final result = await processRun(
          'bash',
          <String>['-c', 'echo out; echo err >&2; exit 7'],
          Directory.current.path,
          onLine: lines.add,
        );

        expect(lines, containsAll(<String>['out', 'err']));
        expect(result.exitCode, 7);
        expect(result.stderr, contains('err'));
      },
    );

    test(r'a \r and a \n split across reads are one terminator', () async {
      final lines = <String>[];
      final result = await processRun(
        'bash',
        <String>[
          '-c',
          "printf 'one\\r'; sleep 0.2; printf '\\ntwo\\r\\n'; sleep 0.2; "
              "printf 'three'",
        ],
        Directory.current.path,
        onLine: lines.add,
      );

      expect(lines, <String>['one', 'two', 'three']);
      expect(result.stdout, 'one\r\ntwo\r\nthree');
    });

    test(r'every terminator ends a record, even an empty one', () async {
      final lines = <String>[];
      await processRun(
        'bash',
        <String>['-c', "printf 'a\\n\\nb\\r\\r\\n'"],
        Directory.current.path,
        onLine: lines.add,
      );

      expect(lines, <String>['a', '', 'b', '']);
    });

    test(
      'a timeout kills the child and returns its signal exit code',
      () async {
        final watch = Stopwatch()..start();
        final result = await processRun(
          'bash',
          <String>['-c', 'echo before; exec sleep 60'],
          Directory.current.path,
          timeout: const Duration(milliseconds: 300),
        );
        watch.stop();

        expect(
          result.exitCode,
          Platform.isWindows ? isNot(0) : -ProcessSignal.sigterm.signalNumber,
        );
        expect(
          watch.elapsed,
          lessThan(const Duration(seconds: 10)),
          reason: 'the hung child was not killed by the timeout',
        );
        expect(result.stdout, contains('before'));
      },
    );

    test(
      'a child that ignores SIGTERM is killed after the grace period',
      () async {
        final watch = Stopwatch()..start();
        final result = await processRun(
          'bash',
          <String>['-c', 'trap "" TERM; echo ready; sleep 5'],
          Directory.current.path,
          timeout: const Duration(milliseconds: 300),
        );
        watch.stop();

        expect(result.stdout, contains('ready'));
        expect(
          result.exitCode,
          Platform.isWindows ? isNot(0) : -ProcessSignal.sigkill.signalNumber,
          reason: 'SIGTERM was ignored and never escalated',
        );
        // The `sleep` grandchild inherits the ignored SIGTERM and the output
        // pipe: the run must settle on the escalation, not on the pipe's EOF.
        expect(
          watch.elapsed,
          lessThan(const Duration(seconds: 3)),
          reason: 'a surviving grandchild held the output pipe open',
        );
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );

    test('the timeout is not armed when none is asked for', () async {
      final result = await processRun('bash', <String>[
        '-c',
        'sleep 0.3; echo done',
      ], Directory.current.path);

      expect(result.exitCode, 0);
      expect(result.stdout, contains('done'));
    });

    test('runCleanup kills a child while it is active', () async {
      final registry = CleanupRegistry.instance;
      final running = processRun('bash', <String>[
        '-c',
        'exec sleep 60',
      ], Directory.current.path);
      while (!registry.hasCallbacks) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      await registry.runCleanup();

      final result = await running.timeout(const Duration(seconds: 10));
      expect(result.exitCode, isNot(0));
    });

    test('the child registration is removed once the run completes', () async {
      final registry = CleanupRegistry.instance;
      await processRun('bash', <String>['-c', 'true'], Directory.current.path);

      expect(registry.hasCallbacks, isFalse);
    });
  });
}
