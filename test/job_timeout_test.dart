import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:zuraffa_ci/src/runner/job_budget.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// A job's `timeout-minutes` is a wall-clock budget for the whole job: once
/// it is spent no further step starts, and the job reports FAIL.
const String _workflow = '''
name: job timeout
on:
  pull_request
jobs:
  bounded:
    runs-on: ubuntu-latest
    timeout-minutes: 1
    steps:
      - name: first step
        run: touch first.txt
      - name: over the budget
        run: touch second.txt
  zero_budget:
    runs-on: ubuntu-latest
    timeout-minutes: 0
    steps:
      - name: no budget left
        run: touch zero.txt
  unbounded:
    runs-on: ubuntu-latest
    steps:
      - name: first step
        run: touch unbounded-first.txt
      - name: second step
        run: touch unbounded-second.txt
''';

void main() {
  late Directory repo;
  late Directory runnerTemp;
  late CiWorkflow workflow;

  setUp(() {
    repo = Directory.systemTemp.createTempSync('zuraffa_ci_jt_');
    runnerTemp = Directory.systemTemp.createTempSync('zuraffa_ci_jtt_');
    final workflows = Directory(p.join(repo.path, '.github', 'workflows'))
      ..createSync(recursive: true);
    File(p.join(workflows.path, 'ci.yaml')).writeAsStringSync(_workflow);
    workflow = WorkflowLoader(repo.path).loadAll().single;
  });

  tearDown(() {
    repo.deleteSync(recursive: true);
    runnerTemp.deleteSync(recursive: true);
  });

  File file(String name) => File(p.join(repo.path, name));

  Future<JobResult> run(String job, {DateTime Function()? now}) async {
    final plan = PlanBuilder(
      includeMutationSweeps: false,
      jobFilter: <String>{job},
      hostOs: 'linux',
    ).buildForWorkflow(workflow);
    final results = await LocalCiRunner(
      repoRoot: repo.path,
      runnerTemp: runnerTemp,
      verbose: false,
      now: now ?? DateTime.now,
    ).runPlan(plan);
    return results.single;
  }

  test('timeout-minutes stops the steps once the budget is spent', () async {
    // The clock jumps a minute past the budget as soon as the first step has
    // run, so a real one-minute wait is not needed to watch the overrun.
    final base = DateTime(2026, 1, 1);
    DateTime clock() =>
        base.add(Duration(seconds: file('first.txt').existsSync() ? 61 : 0));

    final result = await run('bounded', now: clock);

    expect(file('first.txt').existsSync(), isTrue);
    expect(
      file('second.txt').existsSync(),
      isFalse,
      reason: 'the job budget was spent before the second step',
    );
    expect(result.status, 'FAIL');
    expect(result.notes.join('\n'), contains('timeout-minutes'));
  });

  test('a job with no budget left runs no step', () async {
    final result = await run('zero_budget');

    expect(file('zero.txt').existsSync(), isFalse);
    expect(result.status, 'FAIL');
  });

  test('a job without timeout-minutes runs every step', () async {
    final result = await run('unbounded');

    expect(file('unbounded-first.txt').existsSync(), isTrue);
    expect(file('unbounded-second.txt').existsSync(), isTrue);
    expect(result.status, 'PASS');
  });

  group('JobBudget', () {
    final start = DateTime(2026, 1, 1);
    var elapsed = Duration.zero;

    setUp(() => elapsed = Duration.zero);

    JobBudget budget(int minutes) =>
        JobBudget(minutes, startedAt: start, now: () => start.add(elapsed));

    test('the whole budget is left at the start', () {
      expect(budget(1).remainingSeconds, 60);
    });

    test('exactly at the deadline no seconds are left', () {
      elapsed = const Duration(seconds: 60);

      expect(budget(1).remainingSeconds, 0);
    });

    test('a spent budget never reports negative seconds', () {
      elapsed = const Duration(seconds: 61);

      expect(budget(1).remainingSeconds, 0);
    });

    test('a fraction of a second still rounds up to one second', () {
      elapsed = const Duration(milliseconds: 59500);

      expect(budget(1).remainingSeconds, 1);
    });

    test('the step ceiling wins while the job has more time', () {
      elapsed = const Duration(seconds: 10);

      expect(budget(1).boundStepTimeout(30), 30);
    });

    test('the job budget bounds a longer step ceiling', () {
      elapsed = const Duration(seconds: 50);

      expect(budget(1).boundStepTimeout(30), 10);
    });

    test('a step without its own ceiling gets the job budget', () {
      elapsed = const Duration(seconds: 50);

      expect(budget(1).boundStepTimeout(null), 10);
    });

    test('the exceeded note names the declared minutes', () {
      expect(budget(3).exceededNote, 'job timeout-minutes 3 exceeded');
    });
  });
}
