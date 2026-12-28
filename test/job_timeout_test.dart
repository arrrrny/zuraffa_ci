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
  budget_kill:
    runs-on: ubuntu-latest
    timeout-minutes: 1
    steps:
      - name: start
        run: touch started.txt
      - name: killed by budget
        run: touch killing.txt; sleep 5
      - name: cleanup
        if: always()
        run: touch cleanup.txt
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
    expect(result.steps.single.name, 'job timeout-minutes');
    expect(result.steps.single.timedOut, isTrue);
    expect(result.notes, contains('job timeout-minutes 0 exceeded'));
  });

  test('a step killed by the job budget records the overrun once', () async {
    // One second is left when the second step starts, so that step runs and
    // is killed by the budget; the clock then reads the budget as spent.
    final base = DateTime(2026, 1, 1);
    DateTime clock() {
      if (file('killing.txt').existsSync()) {
        return base.add(const Duration(seconds: 61));
      }
      if (file('started.txt').existsSync()) {
        return base.add(const Duration(seconds: 59));
      }
      return base;
    }

    final result = await run('budget_kill', now: clock);

    final killed = result.steps
        .where((step) => step.name == 'killed by budget')
        .toList();
    expect(killed, hasLength(1));
    expect(killed.single.timedOut, isTrue);
    expect(
      result.steps.where((step) => step.name == 'job timeout-minutes'),
      isEmpty,
      reason: 'the killed step already records the overrun',
    );
    expect(
      result.notes.where((note) => note.contains('timeout-minutes')).toList(),
      <String>['job timeout-minutes 1 exceeded'],
    );
    expect(
      file('cleanup.txt').existsSync(),
      isFalse,
      reason: 'a spent budget stops every later step, if: always() included',
    );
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

    test('at the reported 1796s mark a 60-minute job still allows the step (issue #287)', () {
      // The ci__analyze kill: the analyze step was killed at 1796s against a
      // 30-minute job budget (1800s, 4s left). The same step timestamp under
      // the raised 60-minute budget (3600s) still has the step's remaining
      // time; the engine's min(remaining, ceiling) is unchanged, only the
      // declared job budget grew.
      elapsed = const Duration(seconds: 1796);

      expect(
        budget(30).boundStepTimeout(null),
        4,
        reason: 'old 30-minute cap: 4s left at 1796s',
      );
      expect(
        budget(60).boundStepTimeout(null),
        1804,
        reason: 'raised 60-minute cap: 1804s left at 1796s',
      );
    });
  });
}
