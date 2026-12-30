/// Carries out a [JanitorPlan]: one bounded, audited mutation per action.
library;

import 'dart:async';

import '../strings.dart';
import 'github.dart';
import 'planner.dart';

/// One mutation the API refused.
class JanitorFailure {
  JanitorFailure(this.action, this.statusCode, this.message);

  final JanitorAction action;
  final int statusCode;
  final String message;

  String get auditLine =>
      '${action.verb} ${action.repo}#${action.runId} failed: $message';
}

/// What one repo ended up doing.
class RepoOutcome {
  int cancelled = 0;
  int deleted = 0;
  int skipped = 0;
  int failed = 0;
}

/// What the invocation did.
class JanitorOutcome {
  JanitorOutcome({this.rate = const RateSnapshot()});

  RateSnapshot rate;
  int cancelled = 0;
  int deleted = 0;
  int skipped = 0;
  int failed = 0;

  /// Planned mutations the run never attempted, because the budget ran out.
  int notRun = 0;

  bool stoppedByRateFloor = false;
  final Map<String, RepoOutcome> repos = <String, RepoOutcome>{};
  final List<JanitorFailure> failures = <JanitorFailure>[];

  RepoOutcome forRepo(String repo) =>
      repos.putIfAbsent(repo, () => RepoOutcome());

  int get mutated => cancelled + deleted;
}

/// Runs [body] over [items] with at most [concurrency] in flight.
///
/// A delete is bounded work per run, but 5,000 of them fanned out wide is how a
/// secondary rate limit is earned; four is the measured-safe default.
Future<void> forEachBounded<T>(
  List<T> items,
  int concurrency,
  Future<void> Function(T item) body,
) async {
  if (items.isEmpty) return;
  final workers = concurrency < items.length ? concurrency : items.length;
  var next = 0;
  Future<void> worker() async {
    while (true) {
      final index = next;
      next += 1;
      if (index >= items.length) return;
      await body(items[index]);
    }
  }

  await Future.wait(<Future<void>>[
    for (var slot = 0; slot < workers; slot += 1) worker(),
  ]);
}

/// Executes [plan] in order: cancels, then deletes, [concurrency] at a time.
///
/// [audit] receives one line per successful mutation and [onFailure] one per
/// refusal, so a log of the run is the record of what it touched. A
/// [RateFloorReached] stops the whole run cleanly: the remaining actions are
/// counted as not run rather than attempted into a wall.
Future<JanitorOutcome> executeJanitorPlan(
  JanitorPlan plan,
  GitHubClient client, {
  int concurrency = 4,
  void Function(String line)? audit,
  void Function(JanitorFailure failure)? onFailure,
}) async {
  final outcome = JanitorOutcome(rate: client.rate);
  final actions = plan.actions;
  var stopped = false;

  await forEachBounded<JanitorAction>(actions, concurrency, (action) async {
    if (stopped) return;
    final request = action.kind == JanitorActionKind.cancel
        ? GitHubRequest(
            'POST',
            '/repos/${action.repo}/actions/runs/${action.runId}/cancel',
          )
        : GitHubRequest(
            'DELETE',
            '/repos/${action.repo}/actions/runs/${action.runId}',
          );
    try {
      final reply = await client.call(request);
      final repo = outcome.forRepo(action.repo);
      if (reply.ok) {
        if (action.kind == JanitorActionKind.cancel) {
          outcome.cancelled += 1;
          repo.cancelled += 1;
        } else {
          outcome.deleted += 1;
          repo.deleted += 1;
        }
        audit?.call(action.auditLine);
      } else if (_skippable(action, reply.statusCode)) {
        outcome.skipped += 1;
        repo.skipped += 1;
        audit?.call(
          '${action.verb} ${action.repo}#${action.runId} '
          'skipped: HTTP ${reply.statusCode}',
        );
      } else {
        final failure = JanitorFailure(
          action,
          reply.statusCode,
          firstLine(reply.body),
        );
        outcome.failed += 1;
        repo.failed += 1;
        outcome.failures.add(failure);
        onFailure?.call(failure);
      }
    } on RateFloorReached {
      stopped = true;
    } on TransportFailure catch (error) {
      // The connection died mid-run: record it like a refusal so the summary
      // and the exit code still describe what happened.
      final failure = JanitorFailure(action, 0, error.message);
      outcome.failed += 1;
      outcome.forRepo(action.repo).failed += 1;
      outcome.failures.add(failure);
      onFailure?.call(failure);
    }
  });

  outcome.rate = client.rate;
  outcome.stoppedByRateFloor = stopped;
  if (stopped) {
    outcome.notRun =
        actions.length -
        (outcome.cancelled +
            outcome.deleted +
            outcome.skipped +
            outcome.failed);
  }
  return outcome;
}

/// GitHub refusing a mutation because there is nothing left to mutate is not
/// a failure: a cancel of a run that is already gone (404) or was never queued
/// (409), and a delete of a run already gone (404).
bool _skippable(JanitorAction action, int statusCode) =>
    statusCode == 404 ||
    (action.kind == JanitorActionKind.cancel && statusCode == 409);
