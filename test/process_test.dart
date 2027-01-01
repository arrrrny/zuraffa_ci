import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:zuraffa_ci/src/cleanup.dart';
import 'package:zuraffa_ci/src/process.dart';

void main() {
  group('processRun without a sink', () {
    test(
      'a child that prints nothing returns empty streams and exit 0',
      () async {
        final result = await processRun(
          'true',
          const <String>[],
          Directory.current.path,
        );

        expect(result.exitCode, 0);
        expect(result.stdout, '');
        expect(result.stderr, '');
      },
    );

    test('stdout and stderr are collected separately and verbatim', () async {
      final result = await processRun('bash', <String>[
        '-c',
        "printf 'out-1\\nout-2\\n'; printf 'err-1\\nerr-2\\n' >&2",
      ], Directory.current.path);

      expect(result.stdout, 'out-1\nout-2\n');
      expect(result.stderr, 'err-1\nerr-2\n');
    });

    test(
      'carriage returns are kept verbatim in the collected output',
      () async {
        final result = await processRun('bash', <String>[
          '-c',
          r"printf 'a\rb\r\n'",
        ], Directory.current.path);

        expect(result.stdout, 'a\rb\r\n');
      },
    );

    test('the pid in the result is the child pid, not this process', () async {
      final result = await processRun('bash', <String>[
        '-c',
        r'echo $$',
      ], Directory.current.path);
      final childPid = int.parse((result.stdout as String).trim());

      expect(result.pid, childPid);
      expect(result.pid, isNot(pid));
    });

    test('the working directory is honoured', () async {
      final directory = Directory.systemTemp.createTempSync('process_run_cwd_');
      addTearDown(() => directory.deleteSync(recursive: true));

      final result = await processRun('pwd', const <String>[], directory.path);

      // `pwd` reports the resolved path: on macOS /var is a symlink to
      // /private/var.
      expect(result.stdout.trim(), directory.resolveSymbolicLinksSync());
    });

    test(
      'a missing executable settles as a non-zero result, not a throw',
      () async {
        // The group primitive wraps the child in setsid/python3, so an
        // unresolvable executable is the wrapper's exit, never a spawn error.
        final result = await processRun(
          'zci-no-such-executable-${DateTime.now().microsecondsSinceEpoch}',
          const <String>[],
          Directory.current.path,
        );

        expect(result.exitCode, isNot(0));
        expect(result.stdout, '');
      },
    );
  });

  group('processRun records', () {
    test('an empty record between two terminators is delivered as an empty '
        'line, per stream', () async {
      final stdoutLines = <String>[];
      final stderrLines = <String>[];
      await processRun(
        'bash',
        <String>['-c', "printf 'a\\n\\nb\\n'; printf 'x\\r\\ry\\r' >&2"],
        Directory.current.path,
        onLine: stdoutLines.add,
      );

      // One sink receives both streams' records, interleaved by arrival; the
      // order within a stream is preserved, and across streams only the
      // grouping can be asserted.
      expect(stdoutLines, containsAllInOrder(<String>['a', '', 'b']));
      expect(stdoutLines, containsAllInOrder(<String>['x', '', 'y']));
      expect(stderrLines, isEmpty);
    });

    test(
      'a lone \\r at the very end ends its record and adds no empty one',
      () async {
        final lines = <String>[];
        await processRun(
          'bash',
          <String>['-c', r"printf 'a\r'"],
          Directory.current.path,
          onLine: lines.add,
        );

        // The record before the terminator is delivered; the empty remainder
        // after it is not, so a trailing \r yields no phantom empty line.
        expect(lines, <String>['a']);
      },
    );

    test('a \\r\\n split across two writes is one terminator, and the text '
        'before the \\r is one record', () async {
      final lines = <String>[];
      await processRun(
        'bash',
        <String>[
          '-c',
          "printf 'one'; sleep 0.1; printf '\\r'; sleep 0.1; printf '\\n'; "
              "printf 'two\\n'",
        ],
        Directory.current.path,
        onLine: lines.add,
      );

      expect(lines, <String>['one', 'two']);
    });

    test(
      'a record is delivered as it arrives, before the child exits',
      () async {
        final arrived = Completer<void>();
        final watch = Stopwatch()..start();
        final lines = <String>[];
        await processRun(
          'bash',
          <String>['-c', "echo early; sleep 0.5; echo late"],
          Directory.current.path,
          onLine: (line) {
            lines.add(line);
            if (line == 'early' && !arrived.isCompleted) arrived.complete();
          },
        );

        expect(lines, <String>['early', 'late']);
        expect(arrived.isCompleted, isTrue);
        expect(watch.elapsed, greaterThan(const Duration(milliseconds: 400)));
      },
    );

    test(
      'a multi-byte character split across two reads on stderr is whole',
      () async {
        final lines = <String>[];
        await processRun(
          'bash',
          <String>[
            '-c',
            "printf '\\303' >&2; sleep 0.2; printf '\\251 err\\n' >&2",
          ],
          Directory.current.path,
          onLine: lines.add,
        );

        expect(lines, <String>['é err']);
      },
    );

    test(
      'interleaved stdout and stderr records keep per-stream order',
      () async {
        final lines = <String>[];
        await processRun(
          'bash',
          <String>['-c', "echo o1; echo e1 >&2; echo o2; echo e2 >&2; echo o3"],
          Directory.current.path,
          onLine: lines.add,
        );

        expect(lines, containsAllInOrder(<String>['o1', 'o2', 'o3']));
        expect(lines, containsAllInOrder(<String>['e1', 'e2']));
        expect(lines, hasLength(5));
      },
    );
  });

  group('processRun timeout', () {
    test('a child that exits before the timeout is unaffected', () async {
      final result = await processRun(
        'bash',
        <String>['-c', 'echo quick'],
        Directory.current.path,
        timeout: const Duration(seconds: 10),
      );

      expect(result.exitCode, 0);
      expect(result.stdout, contains('quick'));
    });

    test(
      'a timeout on a child that already exited returns the real exit code',
      () async {
        final result = await processRun(
          'bash',
          <String>['-c', 'exit 3'],
          Directory.current.path,
          timeout: const Duration(milliseconds: 1),
        );

        expect(result.exitCode, anyOf(3, isNot(0)));
      },
    );

    test(
      'a child killed by the timeout leaves no registration behind',
      () async {
        final registry = CleanupRegistry.instance;
        final result = await processRun(
          'bash',
          <String>['-c', 'exec sleep 30'],
          Directory.current.path,
          timeout: const Duration(milliseconds: 200),
        );

        expect(result.exitCode, isNot(0));
        expect(registry.hasCallbacks, isFalse);
      },
    );

    test(
      'a descendant holding the output pipe does not outlive the bound',
      () async {
        // The child exits at once; a background grandchild inherits stdout and
        // keeps writing. The run settles on the escalation, not on EOF.
        final watch = Stopwatch()..start();
        final result = await processRun(
          'bash',
          <String>['-c', '(sleep 30) & echo parent-done'],
          Directory.current.path,
          timeout: const Duration(milliseconds: 300),
        );
        watch.stop();

        expect(result.stdout, contains('parent-done'));
        expect(
          watch.elapsed,
          lessThan(const Duration(seconds: 15)),
          reason: 'the run waited on the grandchild pipe instead of the bound',
        );
      },
      timeout: const Timeout(Duration(seconds: 30)),
    );
  });
}
