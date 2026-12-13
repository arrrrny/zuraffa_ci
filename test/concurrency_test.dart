import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  group('optimalParallelism', () {
    test('divides the cores by the per-job test concurrency', () {
      expect(
        optimalParallelism(
          cores: 8,
          memoryBytes: 1 << 40,
          testConcurrency: 2,
        ),
        3,
        reason: '7 usable cores, 2 per job',
      );
      expect(
        optimalParallelism(
          cores: 12,
          memoryBytes: 1 << 40,
          testConcurrency: 1,
        ),
        11,
      );
    });

    test('never goes below one job', () {
      expect(
        optimalParallelism(
          cores: 4,
          memoryBytes: 1 << 40,
          testConcurrency: 8,
        ),
        1,
      );
    });
  });

  group('the runner cap', () {
    late Directory repo;
    late Directory runnerTemp;

    const workflow = r'''
name: concurrency
on:
  pull_request:
jobs:
  tests:
    runs-on: ubuntu-latest
    steps:
      - name: fake dart
        run: |
          dart() { echo "dart $*" > dart-args.txt; }
          dart test
''';

    setUp(() {
      repo = Directory.systemTemp.createTempSync('zuraffa_ci_conc_');
      runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_conct_');
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync(workflow);
    });

    tearDown(() {
      repo.deleteSync(recursive: true);
      runnerTemp.deleteSync(recursive: true);
    });

    Future<JobResult> run({int? testConcurrency}) async {
      final parsed = WorkflowLoader(repo.path).loadAll().single;
      final plan = PlanBuilder(includeMutationSweeps: false, hostOs: 'linux')
          .buildForWorkflow(parsed);
      final results = await LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        baseBranch: 'master',
        verbose: false,
        testConcurrency: testConcurrency,
      ).runPlan(plan);
      return results.single;
    }

    test('a bare dart test gets -j <n>', () async {
      final result = await run(testConcurrency: 2);

      expect(result.status, 'PASS');
      expect(
        File(p.join(repo.path, 'dart-args.txt')).readAsStringSync().trim(),
        'dart test -j 2',
      );
    });

    test('no cap leaves the command as written', () async {
      await run();

      expect(
        File(p.join(repo.path, 'dart-args.txt')).readAsStringSync().trim(),
        'dart test',
      );
    });
  });

  group('the CLI', () {
    test('--jobs and --test-concurrency are accepted', () async {
      final repo = Directory.systemTemp.createTempSync('zuraffa_ci_cli_conc_');
      addTearDown(() => repo.deleteSync(recursive: true));
      Process.runSync('git', <String>['-C', repo.path, 'init']);
      final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
        ..createSync(recursive: true);
      File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync('''
name: cli
on:
  pull_request:
jobs:
  quick:
    runs-on: ubuntu-latest
    steps:
      - run: echo ok
''');

      expect(
        await runLocalCi(<String>[
          '--repo',
          repo.path,
          '--dry-run',
          '--jobs',
          '2',
          '--test-concurrency',
          '2',
        ]),
        0,
      );
    });
  });
}
