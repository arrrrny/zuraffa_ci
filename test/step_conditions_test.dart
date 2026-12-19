import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// A failed step sets the job status that `success()`, `failure()` and
/// `always()` read, and a step without an `if:` is implicitly
/// `if: success()`.
const String _workflow = '''
name: step conditions
on:
  pull_request:
jobs:
  after_failure:
    runs-on: ubuntu-latest
    steps:
      - name: fail on purpose
        run: exit 3
      - name: default after failure
        run: touch default-ran.txt
      - name: success after failure
        if: success()
        run: touch success-ran.txt
      - name: failure after failure
        if: failure()
        run: touch failure-ran.txt
      - name: always after failure
        if: always()
        run: touch always-ran.txt
  no_failure:
    runs-on: ubuntu-latest
    steps:
      - name: succeed
        run: echo ok
      - name: failure without failure
        if: failure()
        run: touch failure-no-cause.txt
      - name: always without failure
        if: always()
        run: touch always-ok.txt
''';

void main() {
  late Directory repo;
  late Directory runnerTemp;
  late CiWorkflow workflow;

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_cond_');
    runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_condt_');
    final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync(_workflow);
    workflow = WorkflowLoader(repo.path).loadAll().single;
  });

  tearDown(() {
    repo.deleteSync(recursive: true);
    runnerTemp.deleteSync(recursive: true);
  });

  Future<JobResult> run(String job) async {
    final plan = PlanBuilder(
      includeMutationSweeps: false,
      jobFilter: <String>{job},
      hostOs: 'linux',
    ).buildForWorkflow(workflow);
    final results = await LocalCiRunner(
      repoRoot: repo.path,
      runnerTemp: runnerTemp,
      verbose: false,
    ).runPlan(plan);
    return results.single;
  }

  File file(String name) => File(p.join(repo.path, name));

  test('a step without an if: is skipped after a failure', () async {
    await run('after_failure');

    expect(file('default-ran.txt').existsSync(), isFalse);
  });

  test('if: success() is skipped after a failure', () async {
    await run('after_failure');

    expect(file('success-ran.txt').existsSync(), isFalse);
  });

  test('if: failure() runs after a failure', () async {
    await run('after_failure');

    expect(file('failure-ran.txt').existsSync(), isTrue);
  });

  test('if: always() runs after a failure', () async {
    await run('after_failure');

    expect(file('always-ran.txt').existsSync(), isTrue);
  });

  test('the job still reports FAIL after its cleanup steps ran', () async {
    final result = await run('after_failure');

    expect(result.status, 'FAIL');
  });

  test('if: failure() does not run when every prior step passed', () async {
    final result = await run('no_failure');

    expect(file('failure-no-cause.txt').existsSync(), isFalse);
    expect(result.status, 'PASS');
  });

  test('if: always() runs when every prior step passed', () async {
    await run('no_failure');

    expect(file('always-ok.txt').existsSync(), isTrue);
  });
}
