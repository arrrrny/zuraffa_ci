import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

void main() {
  late Directory repo;

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_wf_');
    final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(workflows.path, 'pr_ci.yaml')).writeAsStringSync(
      File('test/fixtures/pr_ci.yaml').readAsStringSync(),
    );
    File(p.join(workflows.path, 'not-a-workflow.txt'))
        .writeAsStringSync('ignore me');
  });

  tearDown(() => repo.deleteSync(recursive: true));

  test('loadAll reads only the workflow files', () {
    final workflows = WorkflowLoader(repo.path).loadAll();
    expect(workflows, hasLength(1));
    expect(workflows.single.file, 'pr_ci.yaml');
  });

  test('loadForEvent selects by trigger, not by file name', () {
    File(p.join(repo.path, '.github', 'workflows', 'push_only.yml'))
        .writeAsStringSync('''
name: push only
on:
  push:
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo push
''');

    final loader = WorkflowLoader(repo.path);
    expect(loader.loadForEvent('push').map((w) => w.file),
        <String>['push_only.yml']);
    expect(loader.loadForEvent('pull_request').map((w) => w.file),
        <String>['pr_ci.yaml']);
  });

  test('a pull_request workflow is distinguished from a push-only one', () {
    expect(WorkflowLoader(repo.path).loadPullRequestWorkflows(), hasLength(1));
  });

  test('parses triggers, jobs, needs (string and list) and matrices', () {
    final workflow = WorkflowLoader(repo.path).loadAll().single;

    expect(workflow.triggers,
        containsAll(<String>['pull_request', 'workflow_dispatch']));
    expect(workflow.runsOnPullRequest, isTrue);
    expect(
        workflow.jobs.keys,
        containsAll(<String>[
          'guard',
          'matrix_job',
          'subdir_job',
          'mutation_gate_shards'
        ]));

    final matrixJob = workflow.jobs['matrix_job']!;
    expect(matrixJob.needs, <String>['guard'],
        reason: 'a bare `needs:` is one id');
    expect(matrixJob.matrix, <String, List<String>>{
      'sdk': <String>['3.5', '3.6'],
    });
    expect(matrixJob.matrixCombinations, hasLength(2));

    final sweep = workflow.jobs['mutation_gate_shards']!;
    expect(sweep.isMutationSweep, isTrue);
    expect(sweep.matrix['shard'], <String>['0', '1']);
  });

  test('keeps uses:, working-directory and run bodies verbatim', () {
    final workflow = WorkflowLoader(repo.path).loadAll().single;

    final guard = workflow.jobs['guard']!;
    expect(guard.steps.first.uses, 'actions/checkout@v4');
    expect(guard.steps.first.isToolchainAction, isTrue);

    final subdir = workflow.jobs['subdir_job']!.steps.single;
    expect(subdir.workingDirectory, 'pkg');
    expect(subdir.run, 'pwd');

    final unreachable = workflow.jobs['unreachable_context']!.steps.single;
    expect(
        unreachable.run, contains(r'${{ github.event.pull_request.number }}'));
  });

  test('workflow-level and job-level env are both parsed', () {
    final workflow = WorkflowLoader(repo.path).loadAll().single;

    expect(workflow.env, <String, String>{'SCOPE_FILE': 'mutation-scope.xml'});
    expect(workflow.jobs['guard']!.env, isEmpty);
  });

  test('a step without a name is named from its first command line', () {
    final workflow = WorkflowLoader(repo.path).loadAll().single;
    final upload = workflow.jobs['github_only']!.steps.first;
    expect(upload.name, 'upload');
    expect(upload.isUploadArtifact, isTrue);
    expect(upload.withInputs['name'], 'report');
  });

  test('a directory with no workflows yields an empty list', () {
    final empty = Directory.systemTemp.createTempSync('zuraffa_ci_empty_');
    addTearDown(() => empty.deleteSync(recursive: true));
    expect(WorkflowLoader(empty.path).loadAll(), isEmpty);
  });
}
