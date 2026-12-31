import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

/// A step verdict: ran (an exit code) and passed (exit 0) by default.
StepResult step(String name, {int? exitCode = 0, bool advisory = false}) =>
    StepResult(
      name: name,
      seconds: 0.5,
      exitCode: exitCode,
      advisory: advisory,
    );

/// A job over [steps]; `ran: false` steps become skipped (null exit code).
JobResult job(
  List<StepResult> steps, {
  String jobId = 'build',
  Map<String, String> matrix = const <String, String>{},
  bool offPlatform = false,
  String? foreignOs,
  bool continueOnError = false,
  List<String> gaps = const <String>[],
}) => JobResult(
  workflowFile: 'ci.yaml',
  jobId: jobId,
  matrix: matrix,
  steps: steps,
  notes: const <String>[],
  seconds: 1.5,
  gaps: gaps,
  offPlatform: offPlatform,
  foreignOs: foreignOs,
  continueOnError: continueOnError,
);

/// The off-platform coverage marker that explains a failure by calibration.
const String _calibrated =
    'zci-off-platform-inconclusive: coverage floor calibrated for linux';

void main() {
  group('JobResult.failed / passed / executed', () {
    test('every step passed', () {
      final result = job(<StepResult>[step('a'), step('b')]);

      expect(result.failed, isFalse);
      expect(result.passed, isTrue);
      expect(result.executed, isTrue);
    });

    test('a failed step fails the job', () {
      final result = job(<StepResult>[step('a'), step('b', exitCode: 1)]);

      expect(result.failed, isTrue);
      expect(result.passed, isFalse);
    });

    test('a skipped step is neither a pass nor a fail', () {
      final result = job(<StepResult>[step('a', exitCode: null)]);

      expect(result.failed, isFalse);
      expect(result.passed, isTrue);
      expect(result.executed, isFalse);
    });

    test('an advisory failure does not fail the job', () {
      final result = job(<StepResult>[step('a', exitCode: 1, advisory: true)]);

      expect(result.failed, isFalse);
      expect(result.passed, isTrue);
    });

    test('a skipped step and a failed one: only the failure counts', () {
      final result = job(<StepResult>[
        step('a', exitCode: null),
        step('b', exitCode: 2),
      ]);

      expect(result.failed, isTrue);
    });

    test('an advisory step that passed is just a pass', () {
      final result = job(<StepResult>[step('a', exitCode: 0, advisory: true)]);

      expect(result.failed, isFalse);
      expect(result.executed, isTrue);
    });
  });

  group('JobResult.blocking', () {
    test('a failed job blocks', () {
      expect(job(<StepResult>[step('a', exitCode: 1)]).blocking, isTrue);
    });

    test('a passing job does not block', () {
      expect(job(<StepResult>[step('a')]).blocking, isFalse);
    });

    test('a continue-on-error job fails without blocking', () {
      final result = job(<StepResult>[
        step('a', exitCode: 1),
      ], continueOnError: true);

      expect(result.failed, isTrue);
      expect(result.blocking, isFalse);
    });

    test('a job with only advisory failures never blocks', () {
      final result = job(<StepResult>[step('a', exitCode: 1, advisory: true)]);

      expect(result.failed, isFalse);
      expect(result.blocking, isFalse);
    });
  });

  group('JobResult.calibrations', () {
    test('the failure reasons of every failing step, in step order', () {
      final calibrated = StepResult(
        name: 'coverage',
        seconds: 1,
        exitCode: 1,
        output: const <String>[_calibrated],
      );
      final result = job(<StepResult>[
        step('build'),
        calibrated,
        step('lint', exitCode: 1),
      ]);

      expect(result.calibrations, <String>['coverage floor shortfall']);
      expect(result.calibrations, hasLength(1));
    });

    test('a passing step carries no calibration even with the marker', () {
      final passing = StepResult(
        name: 'coverage',
        seconds: 1,
        exitCode: 0,
        output: const <String>[_calibrated],
      );
      final result = job(<StepResult>[passing]);

      expect(result.calibrations, <String>[]);
    });

    test('an advisory failure is excluded from the calibration reasons', () {
      final calibrated = StepResult(
        name: 'coverage',
        seconds: 1,
        exitCode: 1,
        advisory: true,
        output: const <String>[_calibrated],
      );
      final result = job(<StepResult>[calibrated]);

      expect(result.calibrations, <String>[]);
    });
  });

  group('JobResult.calibrationOnly', () {
    StepResult calibrated(String name) => StepResult(
      name: name,
      seconds: 1,
      exitCode: 1,
      output: const <String>[_calibrated],
    );

    test('an off-platform run whose every failure is calibrated is '
        'inconclusive', () {
      // `--run-off-platform`: offPlatform is false (it ran here) and the
      // foreign OS is recorded; this is the shape calibrationOnly judges.
      final result = job(<StepResult>[
        calibrated('coverage'),
      ], foreignOs: 'linux');

      expect(result.calibrationOnly, isTrue);
      expect(result.status, 'INCONCLUSIVE-OFF-PLATFORM');
    });

    test('a run on its own platform is never calibration-only', () {
      final result = job(<StepResult>[calibrated('coverage')]);

      expect(result.calibrationOnly, isFalse);
      expect(result.status, 'FAIL');
    });

    test('a skipped off-platform run with no foreign OS recorded is not '
        'calibration-only', () {
      // foreignOs is null here, so there is nothing to attribute the
      // failure to; the verdict is off-platform, never calibration-only.
      final result = job(<StepResult>[
        calibrated('coverage'),
      ], offPlatform: true);

      expect(result.calibrationOnly, isFalse);
      expect(result.status, 'INCONCLUSIVE-OFF-PLATFORM');
    });

    test('a foreign-OS run that was not skipped is judged calibration-only '
        'when every failure is calibrated', () {
      // `--run-off-platform`: the job ran here anyway, so offPlatform is false
      // and the foreign OS is recorded.
      final result = job(<StepResult>[
        calibrated('coverage'),
      ], foreignOs: 'linux');

      expect(result.calibrationOnly, isTrue);
      expect(result.status, 'INCONCLUSIVE-OFF-PLATFORM');
    });

    test('a foreign-OS run that was skipped is not calibration-only', () {
      final result = job(
        <StepResult>[step('a')],
        offPlatform: true,
        foreignOs: 'linux',
      );

      expect(result.calibrationOnly, isFalse);
      expect(result.status, 'INCONCLUSIVE-OFF-PLATFORM');
    });

    test('one uncalibrated failure among calibrated ones is a real fail', () {
      final result = job(<StepResult>[
        calibrated('coverage'),
        step('test', exitCode: 1),
      ], foreignOs: 'linux');

      expect(result.calibrationOnly, isFalse);
      expect(result.status, 'FAIL');
    });

    test('a hung foreign-OS run is never calibration-only', () {
      final result = job(<StepResult>[
        StepResult(
          name: 'test',
          seconds: 1,
          exitCode: 124,
          hung: true,
          output: const <String>[_calibrated],
        ),
      ], foreignOs: 'linux');

      expect(result.calibrationOnly, isFalse);
      expect(result.status, 'INCONCLUSIVE-HUNG');
    });

    test('a passing foreign-OS run is not calibration-only', () {
      final result = job(<StepResult>[step('a')], foreignOs: 'linux');

      expect(result.calibrationOnly, isFalse);
      expect(result.status, 'PASS');
    });
  });

  group('JobResult.status', () {
    test('PASS, FAIL, PARTIAL and SKIPPED on the host platform', () {
      expect(job(<StepResult>[step('a')]).status, 'PASS');
      expect(job(<StepResult>[step('a', exitCode: 1)]).status, 'FAIL');
      expect(
        job(<StepResult>[step('a')], gaps: const <String>['x']).status,
        'PARTIAL',
      );
      expect(job(<StepResult>[step('a', exitCode: null)]).status, 'SKIPPED');
      expect(job(<StepResult>[]).status, 'SKIPPED');
    });

    test('a gap never colours a failure into PARTIAL', () {
      final result = job(
        <StepResult>[step('a', exitCode: 1)],
        gaps: const <String>['x'],
      );

      expect(result.partial, isFalse);
      expect(result.status, 'FAIL');
    });

    test('HUNG outranks FAIL and OFF-PLATFORM outranks both', () {
      final hung = StepResult(name: 'a', seconds: 1, exitCode: 124, hung: true);
      expect(job(<StepResult>[hung]).status, 'INCONCLUSIVE-HUNG');
      expect(
        job(<StepResult>[hung], offPlatform: true).status,
        'INCONCLUSIVE-OFF-PLATFORM',
      );
      expect(
        job(<StepResult>[hung, step('b', exitCode: 1)]).status,
        'INCONCLUSIVE-HUNG',
      );
    });

    test('PARTIAL outranks SKIPPED only when a step ran', () {
      final result = job(
        <StepResult>[step('a', exitCode: null)],
        gaps: const <String>['x'],
      );

      expect(result.partial, isTrue);
      expect(result.status, 'PARTIAL');
    });

    test('a skipped job with no steps is SKIPPED', () {
      expect(job(<StepResult>[]).executed, isFalse);
      expect(job(<StepResult>[]).status, 'SKIPPED');
    });
  });

  group('JobResult.label', () {
    test('a job without a matrix is its id', () {
      expect(job(<StepResult>[]).label, 'build');
    });

    test('a matrix is rendered key=value, comma-joined, in order', () {
      final result = job(
        <StepResult>[],
        matrix: const <String, String>{'os': 'linux', 'sdk': 'stable'},
      );

      expect(result.label, 'build [os=linux,sdk=stable]');
    });

    test('a job with one matrix entry', () {
      expect(
        job(
          <StepResult>[],
          matrix: const <String, String>{'os': 'macos'},
        ).label,
        'build [os=macos]',
      );
    });

    test('the job id is part of the label', () {
      expect(job(<StepResult>[], jobId: 'test').label, 'test');
    });
  });

  group('JobResult.gaps', () {
    test('gaps default to empty and a passing job is not partial', () {
      final result = JobResult(
        workflowFile: 'ci.yaml',
        jobId: 'build',
        matrix: const <String, String>{},
        steps: const <StepResult>[],
        notes: const <String>[],
        seconds: 0,
      );

      expect(result.gaps, isEmpty);
      expect(result.summary, '');
      expect(result.partial, isFalse);
    });

    test('gaps do not change a failure verdict', () {
      final result = job(
        <StepResult>[step('a', exitCode: 1)],
        gaps: const <String>['mutation sweep report staged'],
      );

      expect(result.status, 'FAIL');
    });
  });
}
