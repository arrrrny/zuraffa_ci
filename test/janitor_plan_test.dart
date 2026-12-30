import 'dart:convert';

import 'package:test/test.dart';
import 'package:zuraffa_ci/zuraffa_ci.dart';

import 'janitor_fakes.dart';

/// The instant every plan in this file is made at. Fixed, so a fixture cannot
/// drift against the wall clock.
final DateTime now = DateTime.utc(2026, 12, 11, 12);

JanitorPlan plan({
  Duration olderThan = const Duration(days: 30),
  int cap = 1000,
  Duration? maxActiveAge,
  Map<String, Set<int>> openPullRequestsByRepo = const <String, Set<int>>{},
}) => planJanitor(
  runsByRepo: fixtureRuns(),
  now: now,
  olderThan: olderThan,
  cap: cap,
  maxActiveAge: maxActiveAge,
  openPullRequestsByRepo: openPullRequestsByRepo,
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
        expect(refs(built.cancels), <String>[
          'arrrrny/zorphy#493',
          'arrrrny/zuraffa#490',
        ]);
      },
    );

    test('each repo plan records what it read and what it decided', () {
      final repoPlan = built.repos.firstWhere(
        (r) => r.repo == 'arrrrny/zuraffa',
      );
      expect(repoPlan.notes, <String>[
        '${repoPlan.totalRuns} run(s) read, '
            '${repoPlan.cancels.length} cancelled, '
            '${repoPlan.deletes.length} past the window',
      ]);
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
      expect(refs(built.deletes), <String>[
        'arrrrny/zorphy#590',
        'arrrrny/zorphy#570',
        'arrrrny/zuraffa#450',
        'arrrrny/zuraffa#499',
        'arrrrny/zuraffa#460',
      ]);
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

    test('a kept run still in flight records why it was kept', () {
      final runs = <String, List<WorkflowRun>>{
        'arrrrny/demo': <WorkflowRun>[
          WorkflowRun(
            id: 1,
            workflowId: 10,
            name: 'CI',
            headBranch: 'main',
            status: 'pending',
            conclusion: null,
            createdAt: now.subtract(const Duration(days: 40)),
          ),
        ],
      };
      final planned = planJanitor(
        runsByRepo: runs,
        now: now,
        olderThan: const Duration(days: 30),
      );
      expect(planned.repos.single.kept, <String>[
        'keep arrrrny/demo#1 (main: pending, not completed)',
      ]);
      expect(planned.repos.single.deletes, isEmpty);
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
      expect(
        built.repos.firstWhere((r) => r.repo == 'arrrrny/zuraffa').kept,
        hasLength(5),
      );
      expect(
        built.repos.firstWhere((r) => r.repo == 'arrrrny/zorphy').kept,
        hasLength(5),
      );
    });
  });

  group('the window', () {
    test('a zero window reaches every completed run that is not a branch head', () {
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
      expect(refs(capped.deletes), <String>[
        'arrrrny/zorphy#590',
        'arrrrny/zorphy#570',
      ]);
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

    test('the dropped count includes cancels the cap held back', () {
      // cap 1 takes one cancel and no delete: 1 cancel + 5 deletes dropped.
      final capped = plan(cap: 1);
      expect(refs(capped.cancels), hasLength(1));
      expect(capped.dropped, 6);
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
          '(CI Gate, chore/docs, superseded by 494)',
        );
      },
    );

    test('a delete names the workflow and the creation time', () {
      final delete = plan().deletes.first;
      expect(
        delete.auditLine,
        'delete arrrrny/zorphy#590 (CI Gate, 2026-10-01T06:00:00Z)',
      );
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
    }) => WorkflowRun(
      id: id,
      workflowId: workflowId ?? (name == 'CI Gate' ? 1 : name.hashCode),
      name: name,
      headBranch: branch,
      status: status,
      conclusion: status == 'completed' ? 'success' : null,
      createdAt: DateTime.utc(2026, 12, 11, hour),
    );

    test(
      'a newer run of another workflow on the branch does not supersede',
      () {
        // A scheduled janitor run is the newest run of master, but it is not a
        // newer run of the CI Gate workflow: the active CI Gate run is the one
        // somebody is waiting for and must survive.
        final built = planOf(<WorkflowRun>[
          run(602, 'Janitor', 'master', 'in_progress', 6),
          run(501, 'CI Gate', 'master', 'in_progress', 5),
        ]);
        expect(refs(built.cancels), isEmpty);
      },
    );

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

  group('the closed-PR and active-age rules', () {
    WorkflowRun run(
      int id, {
      String branch = 'feat/x',
      List<int> prs = const <int>[],
      String status = 'in_progress',
      DateTime? createdAt,
    }) => WorkflowRun(
      id: id,
      workflowId: 1,
      name: 'CI Gate',
      headBranch: branch,
      status: status,
      conclusion: null,
      createdAt: createdAt ?? DateTime.utc(2026, 12, 11, 8),
      event: 'pull_request',
      pullRequestNumbers: prs,
    );

    JanitorPlan planOf(
      List<WorkflowRun> runs, {
      Duration? maxActiveAge,
      Map<String, Set<int>> open = const <String, Set<int>>{},
    }) => planJanitor(
      runsByRepo: <String, List<WorkflowRun>>{'arrrrny/zuraffa': runs},
      now: now,
      olderThan: const Duration(days: 30),
      maxActiveAge: maxActiveAge,
      openPullRequestsByRepo: open,
    );

    test('an active run whose pull request is no longer open is cancelled', () {
      final built = planOf(
        <WorkflowRun>[
          run(10, prs: <int>[42]),
        ],
        open: <String, Set<int>>{
          'arrrrny/zuraffa': <int>{7},
        },
      );
      expect(refs(built.cancels), <String>['arrrrny/zuraffa#10']);
      expect(
        built.cancels.single.auditLine,
        'cancel arrrrny/zuraffa#10 '
        '(CI Gate, feat/x, PR #42 closed or merged)',
      );
      expect(built.cancels.single.supersededBy, isNull);
    });

    test('an active run whose pull request is still open is kept', () {
      final built = planOf(
        <WorkflowRun>[
          run(10, prs: <int>[42]),
        ],
        open: <String, Set<int>>{
          'arrrrny/zuraffa': <int>{42},
        },
      );
      expect(built.cancels, isEmpty);
      expect(
        built.repos.single.kept.single,
        contains('newest run of its workflow'),
      );
    });

    test('a run with several pull requests needs none of them open', () {
      final kept = planOf(
        <WorkflowRun>[
          run(10, prs: <int>[42, 43]),
        ],
        open: <String, Set<int>>{
          'arrrrny/zuraffa': <int>{43},
        },
      );
      expect(kept.cancels, isEmpty);

      final closed = planOf(
        <WorkflowRun>[
          run(10, prs: <int>[42, 43]),
        ],
        open: <String, Set<int>>{
          'arrrrny/zuraffa': <int>{7},
        },
      );
      expect(
        closed.cancels.single.auditLine,
        'cancel arrrrny/zuraffa#10 '
        '(CI Gate, feat/x, PR #42, #43 closed or merged)',
      );
    });

    test('a run without pull request numbers or a known open set is kept', () {
      final push = planOf(
        <WorkflowRun>[run(10)],
        open: <String, Set<int>>{'arrrrny/zuraffa': <int>{}},
      );
      expect(push.cancels, isEmpty);

      final unknown = planOf(<WorkflowRun>[
        run(11, prs: <int>[42]),
      ]);
      expect(unknown.cancels, isEmpty);
    });

    test(
      'an active run past the age cap is cancelled even as the workflow tip',
      () {
        final built = planOf(<WorkflowRun>[
          run(10, createdAt: DateTime.utc(2026, 12, 10, 11)),
        ], maxActiveAge: const Duration(hours: 24));
        expect(refs(built.cancels), <String>['arrrrny/zuraffa#10']);
        expect(
          built.cancels.single.auditLine,
          'cancel arrrrny/zuraffa#10 '
          '(CI Gate, feat/x, active longer than 24h)',
        );
      },
    );

    test(
      'an active run exactly at the age cap is kept, one second older is not',
      () {
        final atCap = planOf(<WorkflowRun>[
          run(10, createdAt: DateTime.utc(2026, 12, 10, 12)),
        ], maxActiveAge: const Duration(hours: 24));
        expect(atCap.cancels, isEmpty);

        final past = planOf(<WorkflowRun>[
          run(10, createdAt: DateTime.utc(2026, 12, 10, 11, 59, 59)),
        ], maxActiveAge: const Duration(hours: 24));
        expect(refs(past.cancels), <String>['arrrrny/zuraffa#10']);
      },
    );

    test('supersession outranks the closed-PR and age rules', () {
      final built = planOf(
        <WorkflowRun>[
          run(11, prs: <int>[42], createdAt: DateTime.utc(2026, 12, 11, 10)),
          run(10, prs: <int>[42], createdAt: DateTime.utc(2026, 12, 9, 10)),
        ],
        maxActiveAge: const Duration(hours: 24),
        open: <String, Set<int>>{'arrrrny/zuraffa': <int>{}},
      );
      expect(refs(built.cancels), <String>[
        'arrrrny/zuraffa#11',
        'arrrrny/zuraffa#10',
      ]);
      expect(built.cancels[0].auditLine, contains('PR #42 closed or merged)'));
      expect(built.cancels[1].auditLine, contains('superseded by 11)'));
    });

    test('the closed-PR rule outranks the age rule', () {
      final built = planOf(
        <WorkflowRun>[
          run(10, prs: <int>[42], createdAt: DateTime.utc(2026, 12, 10, 10)),
        ],
        maxActiveAge: const Duration(hours: 24),
        open: <String, Set<int>>{'arrrrny/zuraffa': <int>{}},
      );
      expect(
        built.cancels.single.auditLine,
        endsWith('PR #42 closed or merged)'),
      );
    });
  });

  group('JanitorAction', () {
    JanitorAction action(JanitorActionKind kind) => JanitorAction(
      kind: kind,
      repo: 'o/r',
      runId: 7,
      branch: 'b',
      workflow: 'CI Gate',
      createdAt: DateTime.utc(2026, 9, 15, 8),
      supersededBy: 8,
    );

    test('verb names the pass', () {
      expect(action(JanitorActionKind.cancel).verb, 'cancel');
      expect(action(JanitorActionKind.delete).verb, 'delete');
    });

    test('auditLine is the one-line trail, per pass', () {
      expect(
        action(JanitorActionKind.cancel).auditLine,
        'cancel o/r#7 (CI Gate, b, superseded by 8)',
      );
      expect(
        action(JanitorActionKind.delete).auditLine,
        'delete o/r#7 (CI Gate, 2026-09-15T08:00:00Z)',
      );
    });
  });

  test('JanitorRepoPlan.mutations counts both passes', () {
    JanitorAction action(JanitorActionKind kind, int id) => JanitorAction(
      kind: kind,
      repo: 'o/r',
      runId: id,
      branch: 'b',
      workflow: 'CI',
      createdAt: DateTime.utc(2026, 9, 15),
    );
    final repoPlan = JanitorRepoPlan(
      repo: 'o/r',
      totalRuns: 5,
      cancels: [
        action(JanitorActionKind.cancel, 1),
        action(JanitorActionKind.cancel, 2),
      ],
      deletes: [action(JanitorActionKind.delete, 3)],
      kept: const <String>[],
      keptCount: 2,
      notes: const <String>[],
    );

    expect(repoPlan.mutations, 3);
  });

  group('the janitor reports', () {
    test('the plan header names owner, repos, window, cap and rate floor', () {
      final lines = renderJanitorPlan(
        plan: plan(),
        owner: 'arrrrny',
        rateFloor: 500,
        verbose: false,
      );

      expect(
        lines.first,
        'janitor: owner arrrrny, 2 repo(s), older than 30d, '
        'cap 1000, rate floor 500',
      );
      expect(lines.last, startsWith('plan: '));
    });

    test('the plan header names the active-run age cap when one is set', () {
      final lines = renderJanitorPlan(
        plan: plan(maxActiveAge: const Duration(hours: 24)),
        owner: 'arrrrny',
        rateFloor: 500,
        verbose: false,
      );

      expect(
        lines.first,
        'janitor: owner arrrrny, 2 repo(s), older than 30d, '
        'active older than 24h, cap 1000, rate floor 500',
      );
    });

    test('verbose adds each action and each kept run', () {
      final built = plan();
      final lines = renderJanitorPlan(
        plan: built,
        owner: 'arrrrny',
        rateFloor: 500,
        verbose: true,
      );

      expect(lines, contains('    ${built.cancels.first.auditLine}'));
      expect(lines.any((line) => line.startsWith('    keep ')), isTrue);
    });

    test('a dry run says nothing changed and stops there', () {
      expect(
        renderJanitorSummary(plan(), JanitorOutcome(), dryRun: true),
        <String>['janitor: dry run — nothing was cancelled or deleted'],
      );
    });

    test('the summary counts, names failures and the rate floor', () {
      final built = plan();
      final outcome = JanitorOutcome()
        ..cancelled = 2
        ..deleted = 1
        ..skipped = 3
        ..failed = 1
        ..notRun = 4
        ..stoppedByRateFloor = true;
      outcome.failures.add(JanitorFailure(built.cancels.first, 403, 'denied'));

      final lines = renderJanitorSummary(built, outcome, dryRun: false);

      expect(
        lines,
        contains(
          'janitor: ${built.cancels.first.verb} '
          '${built.cancels.first.repo}#${built.cancels.first.runId} '
          'failed: denied',
        ),
      );
      expect(
        lines,
        contains(
          'janitor: 2 cancelled, 1 deleted, 3 skipped, 10 kept, 1 failed',
        ),
      );
      expect(lines, contains(contains('rate floor')));
      expect(lines, contains(contains('4 mutation(s) not run')));
    });

    test('the JSON report carries each failure and the skip counts', () {
      final built = plan();
      final outcome = JanitorOutcome()
        ..cancelled = 1
        ..skipped = 2;
      outcome.forRepo('arrrrny/zuraffa').skipped = 2;
      final failure = JanitorFailure(built.cancels.first, 403, 'denied');
      outcome.failures.add(failure);

      final payload = jsonDecode(
        renderJanitorJson(plan: built, outcome: outcome, dryRun: false),
      ) as Map<String, Object?>;

      expect(payload['cancelled'], 1);
      expect(payload['skipped'], 2);
      final repos = (payload['repos'] as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(
        repos.firstWhere(
          (repo) => repo['repo'] == 'arrrrny/zuraffa',
        )['skipped'],
        2,
      );
      expect(
        repos.firstWhere((repo) => repo['repo'] == 'arrrrny/zorphy')['skipped'],
        0,
      );
      expect(payload['failures'], <Map<String, Object?>>[
        <String, Object?>{
          'repo': failure.action.repo,
          'run': failure.action.runId,
          'action': 'cancel',
          'status': 403,
          'message': 'denied',
        },
      ]);
    });
  });

  group('pass 1 never cancels an active tag build or a release/publish/deploy run', () {
    JanitorPlan planOfRuns(List<WorkflowRun> runs) => planJanitor(
      runsByRepo: <String, List<WorkflowRun>>{'arrrrny/zuraffa': runs},
      now: now,
      olderThan: const Duration(days: 30),
    );

    WorkflowRun activeRun(
      int id,
      String name,
      String? branch,
      int hour, {
      int? workflowId,
    }) => WorkflowRun(
      id: id,
      workflowId: workflowId,
      name: name,
      headBranch: branch,
      status: 'in_progress',
      conclusion: null,
      createdAt: DateTime.utc(2026, 12, 11, hour),
    );

    test(
      'two active tag builds of one workflow are both kept, zero cancels',
      () {
        // A tag build has no branch, so the planner folds every tag build of a
        // workflow into one family. Cancelling the older one would kill a build
        // still running. 'Build' is deliberately not a release/publish/deploy
        // name, so this isolates the tag-build rule from the name rule.
        final built = planOfRuns(<WorkflowRun>[
          activeRun(701, 'Build', null, 6, workflowId: 10),
          activeRun(700, 'Build', null, 5, workflowId: 10),
        ]);
        expect(refs(built.cancels), isEmpty);
        final keptLines = built.repos.single.kept;
        expect(
          keptLines,
          contains(
            'keep arrrrny/zuraffa#700 (tag build — never auto-cancelled)',
          ),
        );
        expect(
          keptLines,
          contains(
            'keep arrrrny/zuraffa#701 (tag build — never auto-cancelled)',
          ),
        );
      },
    );

    test('active release/publish/deploy workflows are kept, zero cancels', () {
      // Each pair is one workflow on master with an older active run a newer
      // active run superseded. None of the three names may be cancelled.
      final built = planOfRuns(<WorkflowRun>[
        activeRun(711, 'Publish package', 'master', 6, workflowId: 20),
        activeRun(710, 'Publish package', 'master', 5, workflowId: 20),
        activeRun(721, 'Release', 'master', 6, workflowId: 21),
        activeRun(720, 'Release', 'master', 5, workflowId: 21),
        activeRun(731, 'Deploy prod', 'master', 6, workflowId: 22),
        activeRun(730, 'Deploy prod', 'master', 5, workflowId: 22),
      ]);
      expect(refs(built.cancels), isEmpty);
      final keptLines = built.repos.single.kept;
      expect(
        keptLines,
        contains(
          'keep arrrrny/zuraffa#710 (release/publish/deploy workflow — never auto-cancelled)',
        ),
      );
      expect(
        keptLines,
        contains(
          'keep arrrrny/zuraffa#730 (release/publish/deploy workflow — never auto-cancelled)',
        ),
      );
    });

    test('a superseded CI run on a branch is still cancelled', () {
      // Negative control: the exemption is not over-broad. 'CI' matches none of
      // the protected names and the run has a branch, so the older one still
      // dies exactly as before.
      final built = planOfRuns(<WorkflowRun>[
        activeRun(741, 'CI', 'feat/foo', 6, workflowId: 30),
        activeRun(740, 'CI', 'feat/foo', 5, workflowId: 30),
      ]);
      expect(refs(built.cancels), <String>['arrrrny/zuraffa#740']);
    });
  });
}

JanitorPlan builtZero() => plan(olderThan: Duration.zero);
JanitorPlan builtFour() => plan(cap: 4);
