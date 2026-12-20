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
  composite_failure:
    runs-on: ubuntu-latest
    steps:
      - name: composite
        uses: ./.github/actions/inner
      - name: outer default
        run: touch outer-default.txt
      - name: outer always
        if: always()
        run: touch outer-always.txt
  unknown_if:
    runs-on: ubuntu-latest
    steps:
      - name: unknown gate
        if: steps.changed.outputs.run == 'true'
        run: touch unknown-ran.txt
''';

/// A composite action whose first step fails: the job status it shares with
/// the caller drives both inner and outer `if:` gates.
const String _compositeAction = '''
name: inner
description: a composite action that fails
runs:
  using: composite
  steps:
    - name: inner fail
      shell: bash
      run: exit 1
    - name: inner default
      shell: bash
      run: touch inner-default.txt
    - name: inner failure
      if: failure()
      shell: bash
      run: touch inner-failure.txt
    - name: inner always
      if: always()
      shell: bash
      run: touch inner-always.txt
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
    final action = Directory(p.join(repo.path, '.github', 'actions', 'inner'))
      ..createSync(recursive: true);
    File(p.join(action.path, 'action.yml')).writeAsStringSync(_compositeAction);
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

  test('a step whose if: cannot be evaluated is skipped, not run', () async {
    final result = await run('unknown_if');

    expect(
      file('unknown-ran.txt').existsSync(),
      isFalse,
      reason: 'an unevaluable condition must never execute the step',
    );
    expect(result.status, 'PARTIAL');
    expect(result.gaps.join('\n'), contains('`if:` not evaluated'));
    expect(result.steps.single.skippedReason, contains('`if:` not evaluated'));
  });

  test('if: always() runs when every prior step passed', () async {
    await run('no_failure');

    expect(file('always-ok.txt').existsSync(), isTrue);
  });

  test(
    'a failure inside a composite action drives the shared job status',
    () async {
      final result = await run('composite_failure');

      // Inner steps read the same failed status: no-`if:` skips, the explicit
      // gates run.
      expect(file('inner-default.txt').existsSync(), isFalse);
      expect(file('inner-failure.txt').existsSync(), isTrue);
      expect(file('inner-always.txt').existsSync(), isTrue);
      // The failure survives the composite boundary.
      expect(file('outer-default.txt').existsSync(), isFalse);
      expect(file('outer-always.txt').existsSync(), isTrue);
      expect(result.status, 'FAIL');
    },
  );
}
