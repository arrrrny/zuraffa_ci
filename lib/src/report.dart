/// Formats the local CI verdict as text and as JSON.
library;

import 'dart:convert';

import 'model.dart';
import 'plan.dart';
import 'runner.dart';
import 'secrets.dart';
import 'version.dart';

/// Renders the plan (used by `--dry-run` and `--list`).
String renderPlan(List<WorkflowPlan> plans) {
  final buffer = StringBuffer();
  for (final plan in plans) {
    buffer.writeln('${plan.workflow.file} (${plan.jobs.length} job run(s))');
    for (final job in plan.jobs) {
      buffer.writeln('  - ${job.label}  ~${job.costHint}');
    }
    for (final note in plan.notes) {
      buffer.writeln('  ! $note');
    }
  }
  return buffer.toString();
}

/// Renders the per-job verdicts and the total.
String renderResults(List<JobResult> results, {SecretMasker? masker}) {
  final mask = masker?.mask ?? (String value) => value;
  final buffer = StringBuffer();
  if (results.isEmpty) {
    buffer.writeln('no jobs ran');
    return buffer.toString();
  }

  final width = results
      .map((r) => r.label.length)
      .reduce((a, b) => a > b ? a : b);
  // A verdict only means what the engine that produced it means: 0.3.0 does
  // not provide `$GITHUB_PATH`, so its failures are its own (zuraffa_ci#54).
  buffer.writeln('');
  buffer.writeln('local CI: $engineVersionLine');
  buffer.writeln('${'job'.padRight(width)}  verdict  duration');
  buffer.writeln('${'-' * width}  -------  --------');
  var total = 0.0;
  for (final result in results) {
    total += result.seconds;
    buffer.writeln(
      '${result.label.padRight(width)}  ${result.status.padRight(7)}  '
      '${formatSeconds(result.seconds)}',
    );
    for (final note in result.notes) {
      buffer.writeln('    ! ${mask(note)}');
    }
  }
  buffer.writeln('');
  buffer.writeln('local CI total: ${formatSeconds(total)}');
  return buffer.toString();
}

/// The machine-readable report.
String renderJson({
  required String repoRoot,
  required List<JobResult> results,
  required List<WorkflowPlan> plans,
  SecretMasker? masker,
}) {
  final mask = masker?.mask ?? (String value) => value;
  final total = results.fold<double>(0, (sum, result) => sum + result.seconds);
  // `blocking` is what makes the run red (a continue-on-error failure does
  // not). An all-off-platform result set graded nothing, so it is
  // inconclusive, never a pass.
  final allOffPlatform =
      results.isNotEmpty && results.every((result) => result.offPlatform);
  final payload = <String, Object?>{
    'repo': repoRoot,
    // The engine that produced the verdicts: a stale one is the root cause of
    // gates that fail in ways no step explains.
    'engine': engineVersion,
    'totalSeconds': total,
    'passed':
        results.isNotEmpty &&
        !allOffPlatform &&
        results.every((result) => !result.blocking),
    'jobs': results
        .map(
          (result) => <String, Object?>{
            'workflow': mask(result.workflowFile),
            'job': mask(result.jobId),
            'matrix': result.matrix.map(
              (key, value) => MapEntry(mask(key), mask(value)),
            ),
            'status': result.status,
            'seconds': result.seconds,
            'summary': mask(result.summary),
            'notes': result.notes.map(mask).toList(),
            'gaps': result.gaps.map(mask).toList(),
            'steps': result.steps
                .map(
                  (step) => <String, Object?>{
                    'name': mask(step.name),
                    'seconds': step.seconds,
                    'exitCode': step.exitCode,
                    // Failure classification an agent would otherwise have to
                    // grep out of the log: a timeout is not an assertion, and
                    // a hung step is not a slow one.
                    'timedOut': step.timedOut,
                    'hung': step.hung,
                    'timedOutTests': step.timedOutTests,
                    if (step.timedOutTestFiles.isNotEmpty)
                      'timedOutTestFiles': step.timedOutTestFiles
                          .map(mask)
                          .toList(),
                    if (step.skippedReason != null)
                      'skipped': mask(step.skippedReason!),
                  },
                )
                .toList(),
          },
        )
        .toList(),
    'planned': plans
        .map(
          (plan) => <String, Object?>{
            'workflow': mask(plan.workflow.file),
            'jobs': plan.jobs.map((job) => mask(job.label)).toList(),
            'notes': plan.notes.map(mask).toList(),
          },
        )
        .toList(),
  };
  return const JsonEncoder.withIndent('  ').convert(payload);
}

/// `12.4s` or `3m05s`.
String formatSeconds(double seconds) {
  if (seconds < 59.95) return '${seconds.toStringAsFixed(1)}s';
  final total = seconds.round();
  final minutes = total ~/ 60;
  final remainder = total % 60;
  return '${minutes}m${remainder.toString().padLeft(2, '0')}s';
}

/// Names the mutation sweeps a plan left out, so a green run is never mistaken
/// for the whole of CI.
String renderScopeNotice(List<CiWorkflow> workflows, List<WorkflowPlan> plans) {
  final ran = plans.map((plan) => plan.workflow.file).toSet();
  final omitted = workflows
      .where((w) => !ran.contains(w.file))
      .map((w) => w.file);
  if (omitted.isEmpty) return '';
  return 'workflows with no local job: ${omitted.join(', ')}\n';
}
