import 'dart:io';

import 'package:test/test.dart';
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
  });
}
