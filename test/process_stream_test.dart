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
  });
}
