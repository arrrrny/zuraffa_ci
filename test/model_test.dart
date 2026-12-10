import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  group('CiJob.matrixCombinations', () {
    test('a job with no matrix has exactly one empty combination', () {
      final job = CiJob(
        id: 'analyze',
        name: 'analyze',
        needs: const <String>[],
        matrix: const <String, List<String>>{},
        steps: const <CiStep>[],
      );

      expect(job.matrixCombinations, hasLength(1));
      expect(job.matrixCombinations.single, isEmpty);
      expect(job.isParameterised, isFalse);
    });

    test('two dimensions produce the cartesian product', () {
      final job = CiJob(
        id: 'shard',
        name: 'shard',
        needs: const <String>[],
        matrix: const <String, List<String>>{
          'shard': <String>['0', '1', '2'],
          'sdk': <String>['3.5', '3.6'],
        },
        steps: const <CiStep>[],
      );

      expect(job.matrixCombinations, hasLength(6));
      expect(
        job.matrixCombinations.map((c) => '${c['shard']}-${c['sdk']}'),
        containsAll(<String>['0-3.5', '2-3.6']),
      );
    });
  });

  group('CiStep', () {
    test('splits toolchain actions from ones a local run cannot honour', () {
      final checkout = CiStep(name: 'checkout', uses: 'actions/checkout@v4');
      final upload = CiStep(name: 'upload', uses: 'actions/upload-artifact@v4');
      final setup = CiStep(name: 'dart', uses: 'dart-lang/setup-dart@v1');
      final run = CiStep(name: 'run', run: 'dart test');

      expect(checkout.isToolchainAction, isTrue);
      expect(setup.isToolchainAction, isTrue);
      expect(upload.isToolchainAction, isFalse);
      expect(upload.isUnsupportedAction, isTrue);
      expect(run.isRunnable, isTrue);
      expect(run.isUnsupportedAction, isFalse);
    });

    test('a blank run body is not runnable', () {
      expect(CiStep(name: 'empty', run: '   ').isRunnable, isFalse);
      expect(CiStep(name: 'none').isRunnable, isFalse);
    });
  });

  test('a mutation sweep job is recognised by its sharded id', () {
    CiJob job(String id) => CiJob(
          id: id,
          name: id,
          needs: const <String>[],
          matrix: const <String, List<String>>{},
          steps: const <CiStep>[],
        );

    expect(job('mutation_gate_shards').isMutationSweep, isTrue);
    expect(job('mutation_scope').isMutationSweep, isFalse);
    expect(job('test').isMutationSweep, isFalse);
  });
}
