/// Renders a janitor plan and its outcome: human lines for stderr, JSON for
/// stdout.
library;

import 'dart:convert';

import 'executor.dart';
import 'planner.dart';

/// The plan, as the human report on stderr. With [verbose], one line per run the
/// plan touches and one per run it deliberately leaves alone.
List<String> renderJanitorPlan({
  required JanitorPlan plan,
  required String owner,
  required int rateFloor,
  required bool verbose,
}) {
  final activeCap = plan.maxActiveAge == null
      ? ''
      : ', active older than ${plan.maxActiveAge!.inHours}h';
  final lines = <String>[
    'janitor: owner $owner, ${plan.repos.length} repo(s), '
        'older than ${plan.olderThan.inDays}d$activeCap, cap ${plan.cap}, '
        'rate floor $rateFloor',
  ];
  final width = plan.repos
      .map((repo) => repo.repo.length)
      .fold<int>(0, (widest, length) => length > widest ? length : widest);
  for (final repo in plan.repos) {
    lines.add(
      '  ${repo.repo.padRight(width)}  '
      'cancel ${repo.cancels.length}  '
      'delete ${repo.deletes.length}  '
      'keep ${repo.keptCount}',
    );
    if (!verbose) continue;
    for (final action in <JanitorAction>[...repo.cancels, ...repo.deletes]) {
      lines.add('    ${action.auditLine}');
    }
    for (final kept in repo.kept) {
      lines.add('    $kept');
    }
  }
  lines.add(
    'plan: ${plan.cancels.length} cancel, '
    '${plan.deletes.length} delete, ${plan.kept} keep',
  );
  if (plan.capReached) {
    lines.add(
      'cap ${plan.cap} reached: ${plan.dropped} more mutation(s) wait '
      'for a later invocation',
    );
  }
  return lines;
}

/// What the invocation did, as human lines on stderr.
List<String> renderJanitorSummary(
  JanitorPlan plan,
  JanitorOutcome outcome, {
  required bool dryRun,
}) {
  final lines = <String>[];
  if (dryRun) {
    lines.add('janitor: dry run — nothing was cancelled or deleted');
    return lines;
  }
  for (final failure in outcome.failures) {
    lines.add('janitor: ${failure.auditLine}');
  }
  lines.add(
    'janitor: ${outcome.cancelled} cancelled, '
    '${outcome.deleted} deleted, ${outcome.skipped} skipped, '
    '${plan.kept} kept, ${outcome.failed} failed',
  );
  if (outcome.stoppedByRateFloor) {
    lines.add(
      'janitor: rate floor — stopped with ${outcome.notRun} mutation(s) '
      'not run; the budget is (${outcome.rate}) and the rest is a later '
      'invocation',
    );
  }
  return lines;
}

/// The machine-readable report: the only thing on stdout under `--json`.
String renderJanitorJson({
  required JanitorPlan plan,
  required JanitorOutcome outcome,
  required bool dryRun,
}) {
  final rate = outcome.rate;
  final payload = <String, Object?>{
    'cancelled': outcome.cancelled,
    'deleted': outcome.deleted,
    'skipped': outcome.skipped,
    'kept': plan.kept,
    'failed': outcome.failed,
    'repos': <Map<String, Object?>>[
      for (final repo in plan.repos)
        <String, Object?>{
          'repo': repo.repo,
          'cancelled': outcome.repos[repo.repo]?.cancelled ?? 0,
          'deleted': outcome.repos[repo.repo]?.deleted ?? 0,
          'skipped': outcome.repos[repo.repo]?.skipped ?? 0,
          'failed': outcome.repos[repo.repo]?.failed ?? 0,
          'kept': repo.keptCount,
          'runs': repo.totalRuns,
          'planned': <String, Object?>{
            'cancel': repo.cancels.length,
            'delete': repo.deletes.length,
          },
        },
    ],
    'rateLimit': <String, Object?>{
      'remaining': rate.remaining,
      'resetAt': rate.resetAt?.toUtc().toIso8601String(),
    },
    'dryRun': dryRun,
    'planned': <String, Object?>{
      'cancel': plan.cancels.length,
      'delete': plan.deletes.length,
    },
    'cap': plan.cap,
    'capReached': plan.capReached,
    'olderThanDays': plan.olderThan.inDays,
    'runsScanned': plan.totalRuns,
    'notRun': outcome.notRun,
    'stoppedByRateFloor': outcome.stoppedByRateFloor,
    'failures': <Map<String, Object?>>[
      for (final failure in outcome.failures)
        <String, Object?>{
          'repo': failure.action.repo,
          'run': failure.action.runId,
          'action': failure.action.verb,
          'status': failure.statusCode,
          'message': failure.message,
        },
    ],
  };
  return const JsonEncoder.withIndent('  ').convert(payload);
}
