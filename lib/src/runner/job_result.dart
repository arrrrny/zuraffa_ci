/// The verdict of one executed job.
library;

import 'step_process.dart';

/// The verdict for one job (one matrix combination).
class JobResult {
  JobResult({
    required this.workflowFile,
    required this.jobId,
    required this.matrix,
    required this.steps,
    required this.notes,
    required this.seconds,
    this.gaps = const <String>[],
    this.summary = '',
    this.offPlatform = false,
    this.foreignOs,
    this.continueOnError = false,
  });

  final String workflowFile;
  final String jobId;
  final Map<String, String> matrix;
  final List<StepResult> steps;
  final List<String> notes;

  /// The aggregated per-step `$GITHUB_STEP_SUMMARY` content, one
  /// `### <step name>` block per step that wrote any, in step order — what a
  /// job's run summary would carry. Empty when no step wrote one.
  final String summary;

  /// True when the job targets an OS this host is not: it was skipped without
  /// a pass or a fail verdict.
  final bool offPlatform;

  /// The OS the job's workflow was written for, when it ran here anyway
  /// (`--run-off-platform`). Null on an ordinary or a skipped run.
  final String? foreignOs;

  /// The job's `continue-on-error: true`: its failure is advisory.
  final bool continueOnError;

  /// The subset of [notes] that means "this run could not reproduce something".
  /// An informational note (a sweep's report staged, an artifact restored) is
  /// not a gap and must not colour the verdict.
  final List<String> gaps;
  final double seconds;

  bool get failed =>
      steps.any((step) => step.ran && !step.passed && !step.advisory);

  /// True when the job's failure must stop the workflow. A job marked
  /// `continue-on-error` fails without blocking.
  bool get blocking => failed && !continueOnError;

  /// The calibration reasons behind every failure of this job.
  List<String> get calibrations => <String>[
    for (final step in steps)
      if (step.ran && !step.passed && !step.advisory) ...step.calibrations,
  ];

  /// True when the job ran off-platform and every one of its failures is
  /// explained by that: a coverage floor calibrated for another OS, or a
  /// per-test timeout. The verdict is then inconclusive, not red
  /// (zuraffa_ci#68).
  bool get calibrationOnly {
    if (foreignOs == null || offPlatform || hung) return false;
    final failures = steps.where(
      (step) => step.ran && !step.passed && !step.advisory,
    );
    return failures.isNotEmpty &&
        failures.every((step) => step.calibrations.isNotEmpty);
  }

  /// True when the job finished but a step could not be reproduced locally.
  bool get partial => !failed && gaps.isNotEmpty;

  /// True when a step was killed by the idle watchdog, so the verdict is
  /// inconclusive rather than red.
  bool get hung => steps.any((step) => step.hung);

  /// A job that produced a verdict at all.
  bool get passed => !failed;

  /// True when at least one step actually executed.
  ///
  /// A job whose every step was skipped — an `if:` that evaluated to false, or
  /// a body of checkout/setup steps only — has a verdict of nothing. Reporting
  /// it as `PASS` made a skipped mutation sweep indistinguishable from a clean
  /// one: zorphy's `mutation_gate_shards` all read `PASS 1.2s` on a tree whose
  /// diff "changes nothing the sweep judges", so the report claimed a green
  /// mutation gate that never graded a mutant.
  bool get executed => steps.any((step) => step.ran);

  String get status {
    if (offPlatform) return 'INCONCLUSIVE-OFF-PLATFORM';
    if (hung) return 'INCONCLUSIVE-HUNG';
    if (calibrationOnly) return 'INCONCLUSIVE-OFF-PLATFORM';
    if (failed) return 'FAIL';
    if (partial) return 'PARTIAL';
    if (!executed) return 'SKIPPED';
    return 'PASS';
  }

  String get label {
    if (matrix.isEmpty) return jobId;
    return '$jobId [${matrix.entries.map((e) => '${e.key}=${e.value}').join(',')}]';
  }
}
