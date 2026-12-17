import 'dart:convert';

import 'package:test/test.dart';
import 'package:zuraffa_ci/src/progress.dart';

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
}
