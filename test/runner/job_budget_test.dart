import 'package:test/test.dart';
import 'package:zuraffa_ci/src/runner/job_budget.dart';

void main() {
  final start = DateTime(2027, 1, 1, 9);
  var elapsed = Duration.zero;

  setUp(() => elapsed = Duration.zero);

  JobBudget budget(int minutes, {DateTime Function()? now}) => JobBudget(
    minutes,
    startedAt: start,
    now: now ?? () => start.add(elapsed),
  );

  group('JobBudget.remainingSeconds', () {
    test('a fresh budget is the declared minutes in seconds', () {
      expect(budget(1).remainingSeconds, 60);
      expect(budget(45).remainingSeconds, 2700);
      expect(budget(0).remainingSeconds, 0);
    });

    test('time spent is deducted', () {
      elapsed = const Duration(seconds: 20);

      expect(budget(1).remainingSeconds, 40);
    });

    test(
      'sub-second remainders round up so a fraction still runs its step',
      () {
        elapsed = const Duration(milliseconds: 59_100);

        expect(budget(1).remainingSeconds, 1);
      },
    );

    test('a deadline reached exactly is spent', () {
      elapsed = const Duration(minutes: 1);

      expect(budget(1).remainingSeconds, 0);
    });

    test('an overspent budget never goes negative', () {
      elapsed = const Duration(hours: 5);

      expect(budget(1).remainingSeconds, 0);
    });

    test('a clock that reads before the start yields the whole budget and '
        'its sub-second fraction', () {
      final budget_ = JobBudget(
        1,
        startedAt: start,
        now: () => start.subtract(const Duration(milliseconds: 500)),
      );

      expect(budget_.remainingSeconds, 61);
    });
  });

  group('JobBudget.boundStepTimeout', () {
    test('a step without its own ceiling gets the remaining budget', () {
      elapsed = const Duration(seconds: 15);

      expect(budget(1).boundStepTimeout(null), 45);
    });

    test('a step ceiling smaller than the remainder wins', () {
      elapsed = const Duration(seconds: 10);

      expect(budget(1).boundStepTimeout(30), 30);
    });

    test('a step ceiling equal to the remainder is the same number', () {
      elapsed = const Duration(seconds: 30);

      expect(budget(1).boundStepTimeout(30), 30);
    });

    test(
      'a step ceiling larger than the remainder is cut to the remainder',
      () {
        elapsed = const Duration(seconds: 55);

        expect(budget(1).boundStepTimeout(1800), 5);
      },
    );

    test('a spent budget gives a step nothing, whatever its ceiling', () {
      elapsed = const Duration(minutes: 2);

      expect(budget(1).boundStepTimeout(null), 0);
      expect(budget(1).boundStepTimeout(600), 0);
    });

    test('a step ceiling of 0 stays 0: the step is given no time', () {
      expect(budget(1).boundStepTimeout(0), 0);
    });
  });

  group('JobBudget.exceededNote', () {
    test('names the declared minutes', () {
      expect(budget(30).exceededNote, 'job timeout-minutes 30 exceeded');
      expect(budget(1).exceededNote, 'job timeout-minutes 1 exceeded');
    });

    test('is the same line whether or not the budget is spent', () {
      elapsed = const Duration(minutes: 9);

      expect(budget(5).exceededNote, 'job timeout-minutes 5 exceeded');
    });
  });

  test('the budget reads the injected clock on every call', () {
    final budget_ = budget(1);
    expect(budget_.remainingSeconds, 60);

    elapsed = const Duration(seconds: 59);
    expect(budget_.remainingSeconds, 1);

    elapsed = const Duration(seconds: 61);
    expect(budget_.remainingSeconds, 0);
  });

  test('a budget with the default clock counts down real time', () {
    final budget_ = JobBudget(1, startedAt: DateTime.now());

    expect(budget_.remainingSeconds, anyOf(59, 60));
  });
}
