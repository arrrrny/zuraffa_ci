import 'dart:async';

import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

import '../janitor_fakes.dart';

void main() {
  JanitorAction action(
    JanitorActionKind kind, {
    String repo = 'o/r',
    int id = 1,
  }) => JanitorAction(
    kind: kind,
    repo: repo,
    runId: id,
    branch: 'b',
    workflow: 'CI',
    createdAt: DateTime.utc(2026, 9, 15),
  );

  /// A plan over every repo the actions name, preserving their order.
  JanitorPlan planOf(List<JanitorAction> actions) {
    final byRepo = <String, List<JanitorAction>>{};
    for (final a in actions) {
      byRepo.putIfAbsent(a.repo, () => <JanitorAction>[]).add(a);
    }
    return JanitorPlan(
      repos: <JanitorRepoPlan>[
        for (final entry in byRepo.entries)
          JanitorRepoPlan(
            repo: entry.key,
            totalRuns: entry.value.length,
            cancels: entry.value
                .where((a) => a.kind == JanitorActionKind.cancel)
                .toList(),
            deletes: entry.value
                .where((a) => a.kind == JanitorActionKind.delete)
                .toList(),
            kept: const <String>[],
            keptCount: 0,
            notes: const <String>[],
          ),
      ],
      cap: 1000,
      capReached: false,
      dropped: 0,
      olderThan: Duration.zero,
      now: DateTime.utc(2026, 12, 11),
    );
  }

  GitHubClient client(FakeHandler handler, {int rateFloor = 0}) =>
      GitHubClient(FakeGitHub(handler), rateFloor: rateFloor, maxAttempts: 1);

  group('forEachBounded', () {
    test('runs every item exactly once with concurrency 1', () async {
      final seen = <int>[];
      await forEachBounded<int>(
        <int>[1, 2, 3],
        1,
        (item) async => seen.add(item),
      );

      expect(seen, <int>[1, 2, 3]);
    });

    test('an empty list does no work', () async {
      var ran = false;
      await forEachBounded<int>(<int>[], 4, (_) async => ran = true);

      expect(ran, isFalse);
    });

    test(
      'never exceeds the bound even when items finish out of order',
      () async {
        var inFlight = 0;
        var peak = 0;
        final seen = <int>[];
        await forEachBounded<int>(<int>[1, 2, 3, 4, 5, 6], 2, (item) async {
          inFlight += 1;
          if (inFlight > peak) peak = inFlight;
          // Later items finish first, so a slot frees early and must still be
          // respected by the waiting workers.
          await Future<void>.delayed(Duration(milliseconds: 10 * (7 - item)));
          inFlight -= 1;
          seen.add(item);
        });

        expect(seen, hasLength(6));
        expect(peak, 2, reason: 'the bound is a cap, not a serialisation');
      },
    );

    test('a concurrency wider than the list runs every item at once', () async {
      var inFlight = 0;
      var peak = 0;
      await forEachBounded<int>(<int>[1, 2], 8, (_) async {
        inFlight += 1;
        if (inFlight > peak) peak = inFlight;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        inFlight -= 1;
      });

      expect(peak, 2);
    });

    test('a thrown error stops the fan-out and propagates', () async {
      final seen = <int>[];
      await expectLater(
        forEachBounded<int>(<int>[1, 2, 3], 1, (item) async {
          seen.add(item);
          if (item == 2) throw StateError('boom');
        }),
        throwsA(isA<StateError>()),
      );

      expect(seen, <int>[1, 2]);
    });

    test('a concurrency of 0 runs nothing and never hangs', () async {
      var ran = false;
      // `workers` is min(concurrency, length): 0 workers means no body runs,
      // which the executor reports as nothing attempted.
      await forEachBounded<int>(
        <int>[1],
        0,
        (_) async => ran = true,
      ).timeout(const Duration(seconds: 1));

      expect(ran, isFalse);
    });
  });

  group('executeJanitorPlan requests', () {
    test(
      'a cancel is a POST to the cancel endpoint, a delete a DELETE to the run',
      () async {
        final fake = FakeGitHub((_) async => GitHubReply(statusCode: 200));
        await executeJanitorPlan(
          planOf(<JanitorAction>[
            action(JanitorActionKind.cancel, id: 11),
            action(JanitorActionKind.delete, id: 22),
          ]),
          GitHubClient(fake, rateFloor: 0),
          concurrency: 1,
        );

        expect(
          fake.requests.map((r) => '${r.method} ${r.path}').toList(),
          <String>[
            'POST /repos/o/r/actions/runs/11/cancel',
            'DELETE /repos/o/r/actions/runs/22',
          ],
        );
      },
    );

    test(
      'every reply the API gives for a cancel counts as cancelled',
      () async {
        for (final status in <int>[200, 202, 204]) {
          final outcome = await executeJanitorPlan(
            planOf(<JanitorAction>[action(JanitorActionKind.cancel)]),
            client((_) async => GitHubReply(statusCode: status)),
            concurrency: 1,
          );

          expect(outcome.cancelled, 1, reason: 'HTTP $status');
          expect(outcome.deleted, 0, reason: 'HTTP $status');
        }
      },
    );

    test(
      'actions run cancels first, then deletes, each in plan order',
      () async {
        final fake = FakeGitHub((_) async => GitHubReply(statusCode: 200));
        await executeJanitorPlan(
          planOf(<JanitorAction>[
            action(JanitorActionKind.cancel, repo: 'o/a', id: 1),
            action(JanitorActionKind.delete, repo: 'o/b', id: 2),
            action(JanitorActionKind.cancel, repo: 'o/a', id: 3),
          ]),
          GitHubClient(fake, rateFloor: 0),
          concurrency: 1,
        );

        // `JanitorPlan.actions` is `[...cancels, ...deletes]` across every repo
        // group: both cancels go out before the delete, whatever the input
        // order was, and each kind keeps its own plan order.
        expect(
          fake.requests.map((r) => '${r.method} ${r.path}').toList(),
          <String>[
            'POST /repos/o/a/actions/runs/1/cancel',
            'POST /repos/o/a/actions/runs/3/cancel',
            'DELETE /repos/o/b/actions/runs/2',
          ],
        );
      },
    );
  });

  group('executeJanitorPlan audit and failures', () {
    test('a successful mutation is one audit line, verbatim', () async {
      final lines = <String>[];
      await executeJanitorPlan(
        planOf(<JanitorAction>[
          action(JanitorActionKind.cancel, id: 1),
          action(JanitorActionKind.delete, id: 2),
        ]),
        client((_) async => GitHubReply(statusCode: 200)),
        concurrency: 1,
        audit: lines.add,
      );

      expect(lines, <String>[
        action(JanitorActionKind.cancel, id: 1).auditLine,
        action(JanitorActionKind.delete, id: 2).auditLine,
      ]);
      expect(lines.first, startsWith('cancel o/r#1'));
      expect(lines.last, startsWith('delete o/r#2'));
    });

    test(
      'a refused mutation reports the status and the first line of the body',
      () async {
        final failures = <JanitorFailure>[];
        final outcome = await executeJanitorPlan(
          planOf(<JanitorAction>[action(JanitorActionKind.delete, id: 5)]),
          client(
            (_) async => GitHubReply(
              statusCode: 403,
              body: 'Resource not accessible\nmore detail',
            ),
          ),
          concurrency: 1,
          onFailure: failures.add,
        );

        expect(outcome.failed, 1);
        expect(outcome.failures, hasLength(1));
        expect(failures.single, same(outcome.failures.single));
        expect(failures.single.action.runId, 5);
        expect(failures.single.statusCode, 403);
        expect(failures.single.message, 'Resource not accessible');
        expect(
          failures.single.auditLine,
          'delete o/r#5 failed: Resource not accessible',
        );
      },
    );

    test('an empty refusal body reads as `no body`', () async {
      final outcome = await executeJanitorPlan(
        planOf(<JanitorAction>[action(JanitorActionKind.cancel)]),
        client((_) async => GitHubReply(statusCode: 500, body: '  \n ')),
        concurrency: 1,
      );

      expect(outcome.failures.single.message, 'no body');
    });

    test(
      'a dead connection carries status 0 and the transport message',
      () async {
        final failures = <JanitorFailure>[];
        final outcome = await executeJanitorPlan(
          planOf(<JanitorAction>[
            action(JanitorActionKind.cancel, id: 1),
            action(JanitorActionKind.cancel, id: 2),
          ]),
          client((request) async => throw TransportFailure(request, 'reset')),
          concurrency: 1,
          onFailure: failures.add,
        );

        expect(outcome.failed, 2);
        expect(failures.map((f) => f.statusCode), <int>[0, 0]);
        expect(failures.first.message, contains('transport failed'));
        expect(failures.first.auditLine, startsWith('cancel o/r#1 failed: '));
      },
    );

    test('the failure list is in action order', () async {
      final outcome = await executeJanitorPlan(
        planOf(<JanitorAction>[
          action(JanitorActionKind.cancel, id: 1),
          action(JanitorActionKind.cancel, id: 2),
          action(JanitorActionKind.cancel, id: 3),
        ]),
        client((_) async => GitHubReply(statusCode: 500)),
        concurrency: 1,
      );

      expect(outcome.failures.map((f) => f.action.runId), <int>[1, 2, 3]);
    });
  });

  group('executeJanitorPlan counters', () {
    test(
      'counters split per repo and the per-repo view is created on demand',
      () async {
        final outcome = await executeJanitorPlan(
          planOf(<JanitorAction>[
            action(JanitorActionKind.cancel, repo: 'o/a', id: 1),
            action(JanitorActionKind.cancel, repo: 'o/a', id: 2),
            action(JanitorActionKind.delete, repo: 'o/b', id: 3),
          ]),
          client((_) async => GitHubReply(statusCode: 200)),
          concurrency: 1,
        );

        expect(outcome.cancelled, 2);
        expect(outcome.deleted, 1);
        expect(outcome.mutated, 3);
        expect(outcome.forRepo('o/a').cancelled, 2);
        expect(outcome.forRepo('o/a').deleted, 0);
        expect(outcome.forRepo('o/b').cancelled, 0);
        expect(outcome.forRepo('o/b').deleted, 1);
        // An unknown repo gets its own empty outcome.
        expect(outcome.forRepo('o/zzz').cancelled, 0);
        expect(
          outcome.repos.keys,
          containsAll(<String>['o/a', 'o/b', 'o/zzz']),
        );
      },
    );

    test(
      'a skipped action is audited and never reported as a failure',
      () async {
        final lines = <String>[];
        final failures = <JanitorFailure>[];
        final outcome = await executeJanitorPlan(
          planOf(<JanitorAction>[
            action(JanitorActionKind.cancel, id: 1),
            action(JanitorActionKind.delete, id: 2),
          ]),
          client(
            (request) async =>
                GitHubReply(statusCode: request.method == 'POST' ? 409 : 404),
          ),
          concurrency: 1,
          audit: lines.add,
          onFailure: failures.add,
        );

        expect(outcome.skipped, 2);
        expect(outcome.failed, 0);
        expect(outcome.mutated, 0);
        expect(failures, isEmpty);
        expect(lines, <String>[
          'cancel o/r#1 skipped: HTTP 409',
          'delete o/r#2 skipped: HTTP 404',
        ]);
      },
    );

    test(
      'a delete refused 409 is a failure, a cancel refused 409 is a skip',
      () async {
        final outcome = await executeJanitorPlan(
          planOf(<JanitorAction>[
            action(JanitorActionKind.delete, id: 1),
            action(JanitorActionKind.cancel, id: 2),
          ]),
          client((_) async => GitHubReply(statusCode: 409)),
          concurrency: 1,
        );

        expect(outcome.skipped, 1);
        expect(outcome.failed, 1);
        expect(outcome.failures.single.action.kind, JanitorActionKind.delete);
        expect(outcome.forRepo('o/r').failed, 1);
      },
    );

    test('a run with no actions is an untouched outcome', () async {
      final fake = FakeGitHub((_) async => GitHubReply(statusCode: 200));
      final outcome = await executeJanitorPlan(
        planOf(<JanitorAction>[]),
        GitHubClient(fake, rateFloor: 0),
      );

      expect(fake.requests, isEmpty);
      expect(outcome.mutated, 0);
      expect(outcome.skipped, 0);
      expect(outcome.failed, 0);
      expect(outcome.notRun, 0);
      expect(outcome.stoppedByRateFloor, isFalse);
      expect(outcome.failures, isEmpty);
      expect(outcome.repos, isEmpty);
    });

    test('the default concurrency is 4', () async {
      // The bound is the measured-safe default the executor documents.
      final fake = FakeGitHub(
        (_) async => Future<GitHubReply>.delayed(
          const Duration(milliseconds: 40),
          () => GitHubReply(statusCode: 200),
        ),
      );
      await executeJanitorPlan(
        planOf(<JanitorAction>[
          for (var id = 1; id <= 12; id++)
            action(JanitorActionKind.cancel, id: id),
        ]),
        GitHubClient(fake, rateFloor: 0),
      );

      expect(fake.maxInFlight, 4);
    });

    test('the returned outcome carries the client rate snapshot', () async {
      final fake = FakeGitHub(
        (_) async => GitHubReply(
          statusCode: 200,
          headers: <String, String>{'x-ratelimit-remaining': '4321'},
        ),
      );
      final outcome = await executeJanitorPlan(
        planOf(<JanitorAction>[action(JanitorActionKind.cancel)]),
        GitHubClient(fake, rateFloor: 0),
      );

      expect(outcome.rate.remaining, 4321);
    });
  });

  group('executeJanitorPlan rate floor', () {
    test(
      'a floor reached on the first action leaves everything not run',
      () async {
        final outcome = await executeJanitorPlan(
          planOf(<JanitorAction>[
            action(JanitorActionKind.cancel, id: 1),
            action(JanitorActionKind.cancel, id: 2),
          ]),
          client((request) async => throw RateFloorReached(null, null, 500)),
          concurrency: 1,
        );

        expect(outcome.stoppedByRateFloor, isTrue);
        expect(outcome.failed, 0);
        expect(outcome.mutated, 0);
        expect(outcome.notRun, 2);
        expect(outcome.failures, isEmpty);
      },
    );

    test(
      'the floor is a clean stop, not a failure: no onFailure call',
      () async {
        final failures = <JanitorFailure>[];
        await executeJanitorPlan(
          planOf(<JanitorAction>[action(JanitorActionKind.cancel)]),
          client((request) async => throw RateFloorReached(null, null, 500)),
          concurrency: 1,
          onFailure: failures.add,
        );

        expect(failures, isEmpty);
      },
    );
  });

  group('JanitorOutcome and RepoOutcome', () {
    test('a fresh outcome is all zeros with an empty rate snapshot', () {
      final outcome = JanitorOutcome();

      expect(outcome.cancelled, 0);
      expect(outcome.deleted, 0);
      expect(outcome.skipped, 0);
      expect(outcome.failed, 0);
      expect(outcome.notRun, 0);
      expect(outcome.mutated, 0);
      expect(outcome.stoppedByRateFloor, isFalse);
      expect(outcome.rate.remaining, isNull);
      expect(outcome.rate.resetAt, isNull);
      expect(outcome.repos, isEmpty);
      expect(outcome.failures, isEmpty);
    });

    test('the constructor takes a rate snapshot', () {
      final resetAt = DateTime.utc(2027, 1, 1);
      final rate = RateSnapshot(remaining: 10, resetAt: resetAt);
      final outcome = JanitorOutcome(rate: rate);

      expect(outcome.rate.remaining, 10);
      expect(outcome.rate.resetAt, resetAt);
    });

    test('mutated is cancelled plus deleted', () {
      final outcome = JanitorOutcome()
        ..cancelled = 3
        ..deleted = 4;

      expect(outcome.mutated, 7);
    });

    test('forRepo returns the same instance for the same name', () {
      final outcome = JanitorOutcome();

      expect(outcome.forRepo('o/r'), same(outcome.forRepo('o/r')));
      expect(outcome.forRepo('o/r'), isNot(same(outcome.forRepo('o/s'))));
    });

    test('RepoOutcome counters start at zero', () {
      final repo = RepoOutcome();

      expect(repo.cancelled, 0);
      expect(repo.deleted, 0);
      expect(repo.skipped, 0);
      expect(repo.failed, 0);
    });

    test(
      'JanitorFailure.auditLine names the verb, the run and the message',
      () {
        final failure = JanitorFailure(
          action(JanitorActionKind.delete, id: 9),
          403,
          'denied',
        );

        expect(failure.auditLine, 'delete o/r#9 failed: denied');
        expect(failure.statusCode, 403);
        expect(failure.action.runId, 9);
      },
    );
  });
}
