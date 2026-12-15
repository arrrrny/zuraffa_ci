import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

const String _workflow = r'''
name: secrets fixture
on:
  pull_request:
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - name: needs a token
        if: secrets.DEPLOY_TOKEN != ''
        run: echo "deployed" > deployed.txt
      - name: always runs
        run: echo "after" > after.txt
  echo:
    runs-on: ubuntu-latest
    steps:
      - name: print the token
        run: echo "the token is ${{ secrets.DEPLOY_TOKEN }}"
  named:
    runs-on: ubuntu-latest
    steps:
      - name: deploy token-value
        run: exit 1
''';

void main() {
  late Directory repo;
  late Directory runnerTemp;
  late CiWorkflow workflow;

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_sec_');
    runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_sect_');
    final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync(_workflow);
    workflow = WorkflowLoader(repo.path).loadAll().single;
  });

  tearDown(() {
    repo.deleteSync(recursive: true);
    runnerTemp.deleteSync(recursive: true);
  });

  LocalCiRunner runner({
    Map<String, String> secrets = const <String, String>{},
    void Function(String line)? onEvent,
  }) =>
      LocalCiRunner(
        repoRoot: repo.path,
        runnerTemp: runnerTemp,
        baseBranch: 'master',
        verbose: false,
        secrets: secrets,
        onEvent: onEvent,
      );

  WorkflowPlan planFor(String job) => PlanBuilder(
        includeMutationSweeps: false,
        jobFilter: <String>{job},
        hostOs: 'linux',
      ).buildForWorkflow(workflow);

  test(
      'a step whose if: is false only because a secret is unset is '
      'SKIPPED-SECRET-UNSET, not PARTIAL', () async {
    final results = await runner().runPlan(planFor('deploy'));
    final result = results.single;

    expect(result.status, 'PASS', reason: 'the unset secret is not a gap');
    expect(result.gaps, isEmpty);
    expect(
      result.steps.first.skippedReason,
      contains('SKIPPED-SECRET-UNSET'),
    );
    expect(File(p.join(repo.path, 'deployed.txt')).existsSync(), isFalse);
    expect(File(p.join(repo.path, 'after.txt')).existsSync(), isTrue);
  });

  test('the same step runs when the secret is supplied', () async {
    final results = await runner(
      secrets: <String, String>{'DEPLOY_TOKEN': 'token-value'},
    ).runPlan(planFor('deploy'));

    expect(results.single.status, 'PASS');
    expect(File(p.join(repo.path, 'deployed.txt')).existsSync(), isTrue);
  });

  test('a step that prints a secret has it masked in the recorded output',
      () async {
    final results = await runner(
      secrets: <String, String>{'DEPLOY_TOKEN': 'token-value'},
    ).runPlan(planFor('echo'));
    final output = results.single.steps.single.output.join('\n');

    expect(output, contains('***'));
    expect(output, isNot(contains('token-value')));
  });

  test('a live status line is masked as well as the step output', () async {
    final events = <String>[];
    final results = await runner(
      secrets: <String, String>{'DEPLOY_TOKEN': 'token-value'},
      onEvent: events.add,
    ).runPlan(planFor('named'));

    expect(results.single.status, isNot('PASS'));
    expect(events.join('\n'), isNot(contains('token-value')));
    expect(events.join('\n'), contains('***'));
  });

  test('the JSON report carries no secret either', () async {
    final plans = <WorkflowPlan>[planFor('echo')];
    final results = await runner(
      secrets: <String, String>{'DEPLOY_TOKEN': 'token-value'},
    ).runPlan(plans.single);

    final json = renderJson(
      repoRoot: repo.path,
      results: results,
      plans: plans,
      masker: SecretMasker(<String>['token-value']),
    );
    expect(json, isNot(contains('token-value')));
  });
}
