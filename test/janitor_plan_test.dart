import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

import 'janitor_fakes.dart';

/// The instant every plan in this file is made at. Fixed, so a fixture cannot
/// drift against the wall clock.
final DateTime now = DateTime.utc(2026, 12, 11, 12);

JanitorPlan plan({
  Duration olderThan = const Duration(days: 30),
  int cap = 1000,
}) =>
    planJanitor(
      runsByRepo: fixtureRuns(),
      now: now,
      olderThan: olderThan,
      cap: cap,
    );

List<String> refs(Iterable<JanitorAction> actions) => <String>[
      for (final action in actions) '${action.repo}#${action.runId}',
    ];

void main() {
  group('the mixed fixture', () {
    late JanitorPlan built;

    setUp(() => built = plan());

    test(
        'cancels exactly the active runs a newer run of their workflow replaced',
        () {
      // 490 is in_progress on feat/x while 491 is queued on the same branch, and
      // 493 is older than its branch's CI Gate tip. The workflow's
      // `concurrency: cancel-in-progress` never reaches these: they were left
      // behind by a rebase and hold a runner slot. 599 is a Release run on
      // v3.8.0 where the newer run (600) is a CI Gate run — a different
      // workflow, so it is not a supersession.
      expect(
        refs(built.cancels),
        <String>[
          'arrrrny/zorphy#493',
          'arrrrny/zuraffa#490',
        ],
      );
    });

    test('never cancels the newest run of a branch', () {
      // 491 is feat/x's tip, 600 is v3.8.0's, 494 is chore/docs'. Cancelling a
      // branch's newest active run would throw away the verdict someone is
      // waiting for.
      final cancelled = refs(built.cancels).toSet();
      for (final id in <String>[
        'arrrrny/zuraffa#491',
        'arrrrny/zorphy#600',
        'arrrrny/zorphy#494',
      ]) {
        expect(cancelled, isNot(contains(id)));
      }
    });

    test('deletes only completed runs older than the cutoff', () {
      expect(
        refs(built.deletes),
        <String>[
          'arrrrny/zorphy#590',
          'arrrrny/zorphy#570',
          'arrrrny/zuraffa#450',
          'arrrrny/zuraffa#499',
          'arrrrny/zuraffa#460',
        ],
      );
    });

    test('never deletes a run that is not completed', () {
      // A queued or in-progress run has no verdict yet: deleting it would erase
      // the record of work that may still be the answer.
      for (final action in built.deletes) {
        expect(
          <int>[490, 491, 480, 493, 599],
          isNot(contains(action.runId)),
          reason: 'run ${action.runId} is active, not completed',
        );
      }
    });

    test('keeps the newest run of every branch, however old it is', () {
      // 470 is old-branch's head verdict and 580 is the tag group's: both are
      // past the cutoff and both stay, because the head verdict must be
      // readable.
      final deleted = refs(built.deletes).toSet();
      expect(deleted, isNot(contains('arrrrny/zuraffa#470')));
      expect(deleted, isNot(contains('arrrrny/zorphy#580')));
      expect(refs(built.deletes), contains('arrrrny/zuraffa#460'));
    });

    test('a queued run on a branch that no longer exists is kept', () {
      // 480 is queued on feat/gone: it is that branch's newest run, and the one
      // rule that outranks every other heuristic is "never cancel the newest
      // run of a branch". It is reported as kept, with the reason, so a human
      // can see the decision instead of guessing at it.
      expect(refs(built.cancels), isNot(contains('arrrrny/zuraffa#480')));
      final kept = built.repos
          .expand((repo) => repo.kept)
          .firstWhere((line) => line.contains('#480'));
      expect(kept, contains('newest run of its workflow'));
    });

    test('a recent completed run is kept although it is not a branch head', () {
      // 496 completed six hours before `now` on feat/x: inside the window, so
      // housekeeping does not touch it even though 491 is the branch's tip.
      expect(refs(built.deletes), isNot(contains('arrrrny/zuraffa#496')));
    });

    test('counts what it leaves alone, per repo and in total', () {
      expect(built.kept, 10);
      expect(built.repos.firstWhere((r) => r.repo == 'arrrrny/zuraffa').kept,
          hasLength(5));
      expect(built.repos.firstWhere((r) => r.repo == 'arrrrny/zorphy').kept,
          hasLength(5));
    });
  });

  group('the window', () {
    test('a zero window reaches every completed run that is not a branch head',
        () {
      // The same fixture with --older-than 0: 496 is now old enough to be dead
      // weight, and it goes; 470 and 580 stay, because they are heads.
      final swept = builtZero();
      expect(refs(swept.deletes), contains('arrrrny/zuraffa#496'));
      expect(refs(swept.deletes), hasLength(6));
      expect(swept.kept, 9);
    });
  });

  group('the cap', () {
    test('bounds the total mutations and spends them on cancels first', () {
      // A queued run holding a runner slot is the urgent problem; a two-year-old
      // run record is not. The cap is spent in that order.
      final capped = plan(cap: 2);
      expect(refs(capped.cancels), hasLength(2));
      expect(capped.deletes, isEmpty);
      expect(capped.capReached, isTrue);
      expect(capped.kept, greaterThan(0));
    });

    test('a cap above the cancels spills into the deletes', () {
      final capped = builtFour();
      expect(refs(capped.cancels), hasLength(2));
      expect(refs(capped.deletes),
          <String>['arrrrny/zorphy#590', 'arrrrny/zorphy#570']);
      expect(capped.capReached, isTrue);
    });

    test('a cap nothing reaches is not reported as reached', () {
      final all = plan();
      expect(all.capReached, isFalse);
      expect(all.dropped, 0);
    });

    test('the cap reports how many mutations it dropped', () {
      // 2 cancels and 5 deletes planned; cap 2 takes two cancels.
      final capped = plan(cap: 2);
      expect(capped.dropped, 5);
      final lines = renderJanitorPlan(
        plan: capped,
        owner: 'arrrrny',
        rateFloor: 500,
        verbose: false,
      );
      expect(lines.join('\n'), contains('cap 2 reached: 5 more mutation(s)'));
    });
  });

  group('the audit line', () {
    test(
        'a cancel names the workflow, the branch and the run that superseded it',
        () {
      final cancel = plan().cancels.first;
      expect(
          cancel.auditLine,
          'cancel arrrrny/zorphy#493 '
          '(CI Gate, chore/docs, superseded by 494)');
    });

    test('a delete names the workflow and the creation time', () {
      final delete = plan().deletes.first;
      expect(delete.auditLine,
          'delete arrrrny/zorphy#590 (CI Gate, 2026-10-01T06:00:00Z)');
    });
  });

  group('supersession is scoped by workflow', () {
    JanitorPlan planOf(List<WorkflowRun> runs) => planJanitor(
          runsByRepo: <String, List<WorkflowRun>>{'arrrrny/zuraffa': runs},
          now: now,
          olderThan: const Duration(days: 30),
        );

    WorkflowRun run(
      int id,
      String name,
      String branch,
      String status,
      int hour, {
      int? workflowId,
    }) =>
        WorkflowRun(
          id: id,
          workflowId: workflowId ?? (name == 'CI Gate' ? 1 : name.hashCode),
          name: name,
          headBranch: branch,
          status: status,
          conclusion: status == 'completed' ? 'success' : null,
          createdAt: DateTime.utc(2026, 12, 11, hour),
        );

    test('a newer run of another workflow on the branch does not supersede',
        () {
      // A scheduled janitor run is the newest run of master, but it is not a
      // newer run of the CI Gate workflow: the active CI Gate run is the one
      // somebody is waiting for and must survive.
      final built = planOf(<WorkflowRun>[
        run(602, 'Janitor', 'master', 'in_progress', 6),
        run(501, 'CI Gate', 'master', 'in_progress', 5),
      ]);
      expect(refs(built.cancels), isEmpty);
    });

    test('a newer run of the same workflow on the branch still supersedes', () {
      final built = planOf(<WorkflowRun>[
        run(503, 'CI Gate', 'master', 'queued', 6),
        run(502, 'CI Gate', 'master', 'in_progress', 5),
      ]);
      expect(refs(built.cancels), <String>['arrrrny/zuraffa#502']);
      expect(built.cancels.single.supersededBy, 503);
    });

    test('two workflows sharing a display name are not one family', () {
      // Names are neither unique nor stable: these are two distinct workflow
      // files both called CI Gate. The id, not the name, decides family.
      final built = planOf(<WorkflowRun>[
        run(602, 'CI Gate', 'master', 'in_progress', 6, workflowId: 2),
        run(501, 'CI Gate', 'master', 'in_progress', 5, workflowId: 1),
      ]);
      expect(refs(built.cancels), isEmpty);
    });
  });

  group('a run with no branch', () {
    test('a tag build is grouped by tag, so only the newest one stays', () {
      // 570 and 580 are tag builds: head_branch is null. Grouping them as one
      // family keeps the newest tag verdict readable without pinning every tag
      // build forever.
      final swept = builtZero();
      expect(refs(swept.deletes), contains('arrrrny/zorphy#570'));
      expect(refs(swept.deletes), isNot(contains('arrrrny/zorphy#580')));
    });
  });
}

JanitorPlan builtZero() => plan(olderThan: Duration.zero);
JanitorPlan builtFour() => plan(cap: 4);
