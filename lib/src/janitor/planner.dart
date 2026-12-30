/// Decides what an account-level CI cleanup would do, without doing it.
///
/// The plan is a pure function of the runs a repo reports plus a clock, which is
/// what makes the rules below testable on a fixture instead of on 40,000 live
/// runs:
///
/// * **pass 1, cancel.** An `in_progress` / `queued` / `waiting` run is stale
///   when its own branch has a newer run **of the same workflow**.
///   `concurrency: cancel-in-progress` only
///   covers a ref somebody pushed again, so a run left behind by a rebase, a
///   force-push or a deleted branch sits in the queue holding a runner slot.
///   Supersession is scoped by (workflow, branch): a scheduled janitor run on
///   the default branch is the newest run of that branch, but it is not a newer
///   run of the CI workflow it would otherwise cancel. The newest run of a
///   workflow on a branch is never cancelled — it is the run a human is
///   waiting for.
/// * **pass 2, delete.** A `completed` run older than the window is dead weight:
///   GitHub keeps the record and its artifacts, and the artifact store is the
///   small quota. The newest run of each branch is kept whatever its age, so the
///   head verdict stays readable, and a run that is not `completed` is never
///   touched.
/// * **the cap** bounds the total mutations, and it is spent on cancels first: a
///   queued run blocking a runner is urgent, a two-year-old record is not.
library;

import 'runs.dart';

enum JanitorActionKind { cancel, delete }

/// One mutation the plan intends.
class JanitorAction {
  JanitorAction({
    required this.kind,
    required this.repo,
    required this.runId,
    required this.branch,
    required this.workflow,
    required this.createdAt,
    this.supersededBy,
    this.reason,
  });

  final JanitorActionKind kind;

  /// `owner/name`.
  final String repo;
  final int runId;
  final String? branch;
  final String workflow;
  final DateTime createdAt;

  /// The newer run of the same workflow on the same branch, for a cancel.
  final int? supersededBy;

  /// Why a cancel is stale, as a short phrase for the audit line. Null on a
  /// hand-built action that only names [supersededBy].
  final String? reason;

  String get verb => kind == JanitorActionKind.cancel ? 'cancel' : 'delete';

  /// The one line a mutation prints. It is the audit trail: what was touched,
  /// why, and what made it stale.
  String get auditLine => kind == JanitorActionKind.cancel
      ? 'cancel $repo#$runId ($workflow, ${branch ?? '(no branch)'}, '
            '${reason ?? 'superseded by $supersededBy'})'
      : 'delete $repo#$runId ($workflow, ${isoSeconds(createdAt)})';

  /// The same line without the run id, for a report that names the run once.
  @override
  String toString() => auditLine;
}

/// One repo's share of the plan.
class JanitorRepoPlan {
  JanitorRepoPlan({
    required this.repo,
    required this.totalRuns,
    required this.cancels,
    required this.deletes,
    required this.kept,
    required this.keptCount,
    required this.notes,
  });

  final String repo;
  final int totalRuns;
  final List<JanitorAction> cancels;
  final List<JanitorAction> deletes;

  /// One line per run the plan deliberately leaves alone, each with its reason.
  final List<String> kept;

  /// How many runs the plan does not mutate — the runs above plus everything the
  /// cap pushed out of it.
  final int keptCount;

  final List<String> notes;

  int get mutations => cancels.length + deletes.length;
}

/// The whole plan: what would be cancelled, what would be deleted, what stays.
class JanitorPlan {
  JanitorPlan({
    required this.repos,
    required this.cap,
    required this.capReached,
    required this.dropped,
    required this.olderThan,
    required this.now,
    this.maxActiveAge,
  });

  final List<JanitorRepoPlan> repos;
  final int cap;

  /// True when the cap cut the plan short — the rest is a later invocation.
  final bool capReached;

  /// Mutations the cap pushed out of this plan: the draft had them, the budget
  /// did not. This is what a "cap reached" line can honestly count.
  final int dropped;
  final Duration olderThan;
  final DateTime now;

  /// Active runs older than this are cancelled even when they are the newest
  /// run of their workflow on the branch — including a release/publish/deploy
  /// run the never-cancel policy would otherwise protect. Null disables the
  /// age rule.
  final Duration? maxActiveAge;

  List<JanitorAction> get cancels => <JanitorAction>[
    for (final repo in repos) ...repo.cancels,
  ];

  List<JanitorAction> get deletes => <JanitorAction>[
    for (final repo in repos) ...repo.deletes,
  ];

  /// Cancels first: the urgent pass runs before the housekeeping one.
  List<JanitorAction> get actions => <JanitorAction>[...cancels, ...deletes];

  int get kept => repos.fold<int>(0, (sum, repo) => sum + repo.keptCount);

  int get totalRuns => repos.fold<int>(0, (sum, repo) => sum + repo.totalRuns);
}

/// Builds the plan from runs grouped by repo. The input order does not matter:
/// every list is sorted here, so two invocations over the same runs print the
/// same plan.
JanitorPlan planJanitor({
  required Map<String, List<WorkflowRun>> runsByRepo,
  required DateTime now,
  required Duration olderThan,
  int cap = 1000,
  Duration? maxActiveAge,
  Map<String, Set<int>> openPullRequestsByRepo = const <String, Set<int>>{},
}) {
  final utcNow = now.toUtc();
  final cutoff = utcNow.subtract(olderThan);
  final names = runsByRepo.keys.toList()..sort();

  final drafts = <_RepoDraft>[
    for (final name in names)
      _draftFor(
        name,
        runsByRepo[name]!,
        cutoff,
        olderThan,
        utcNow,
        maxActiveAge,
        openPullRequestsByRepo,
      ),
  ];

  // The cap: cancels first, across repos in name order, then deletes.
  var budget = cap;
  final cancels = <String, List<JanitorAction>>{};
  final deletes = <String, List<JanitorAction>>{};
  for (final draft in drafts) {
    final take = draft.cancels.take(budget).toList();
    cancels[draft.repo] = take;
    budget -= take.length;
  }
  for (final draft in drafts) {
    final take = draft.deletes.take(budget).toList();
    deletes[draft.repo] = take;
    budget -= take.length;
  }
  final dropped = drafts.fold<int>(
    0,
    (sum, draft) =>
        sum +
        (draft.cancels.length - cancels[draft.repo]!.length) +
        (draft.deletes.length - deletes[draft.repo]!.length),
  );
  final capReached = dropped > 0;

  final plans = <JanitorRepoPlan>[
    for (final draft in drafts)
      JanitorRepoPlan(
        repo: draft.repo,
        totalRuns: draft.totalRuns,
        cancels: cancels[draft.repo]!,
        deletes: deletes[draft.repo]!,
        kept: draft.kept,
        keptCount:
            draft.totalRuns -
            cancels[draft.repo]!.length -
            deletes[draft.repo]!.length,
        notes: draft.notes,
      ),
  ];

  return JanitorPlan(
    repos: plans,
    cap: cap,
    capReached: capReached,
    dropped: dropped,
    olderThan: olderThan,
    now: utcNow,
    maxActiveAge: maxActiveAge,
  );
}

class _RepoDraft {
  _RepoDraft(this.repo, this.totalRuns);
  final String repo;
  final int totalRuns;
  final List<JanitorAction> cancels = <JanitorAction>[];
  final List<JanitorAction> deletes = <JanitorAction>[];
  final List<String> kept = <String>[];
  final List<String> notes = <String>[];
}

_RepoDraft _draftFor(
  String repo,
  List<WorkflowRun> runs,
  DateTime cutoff,
  Duration olderThan,
  DateTime now,
  Duration? maxActiveAge,
  Map<String, Set<int>> openPullRequestsByRepo,
) {
  final draft = _RepoDraft(repo, runs.length);
  final ordered = <WorkflowRun>[...runs]..sort(_newestFirst);
  final openPullRequests = openPullRequestsByRepo[repo];

  // The first run seen for a branch is that branch's head. Runs arrive newest
  // first, and the sort makes that true even for a fixture written out of
  // order. A tag build has no branch, so every tag build shares one family.
  // The delete pass keeps a branch's head verdict, while cancellation is
  // scoped to a workflow on a branch: a scheduled janitor run must not cancel
  // another workflow's active run on the same branch.
  final head = <String, WorkflowRun>{};
  final workflowHead = <String, WorkflowRun>{};
  for (final run in ordered) {
    head.putIfAbsent(_branchKey(run), () => run);
    workflowHead.putIfAbsent(_workflowBranchKey(run), () => run);
  }

  for (final run in ordered) {
    final label = run.headBranch ?? '(no branch)';

    if (run.active) {
      final newest = workflowHead[_workflowBranchKey(run)]!;
      final ageExceeded =
          maxActiveAge != null &&
          run.createdAt.isBefore(now.subtract(maxActiveAge));
      // An explicit age cap cancels a run active longer than allowed even when
      // it is the newest run of its workflow on the branch — including a
      // release/publish/deploy run the never-cancel policy would otherwise
      // protect (a release stuck past the cap is stale). A superseded run keeps
      // the supersession path below.
      if (_isNonCancelable(run) && newest.id == run.id && ageExceeded) {
        draft.cancels.add(
          JanitorAction(
            kind: JanitorActionKind.cancel,
            repo: repo,
            runId: run.id,
            branch: run.headBranch,
            workflow: run.name,
            createdAt: run.createdAt,
            reason: 'active longer than ${maxActiveAge.inHours}h',
          ),
        );
        continue;
      }
      if (_isNonCancelable(run)) {
        final why = run.headBranch == null
            ? 'tag build — never auto-cancelled'
            : 'release/publish/deploy workflow — never auto-cancelled';
        draft.kept.add('keep $repo#${run.id} ($why)');
        continue;
      }
      final prs = run.pullRequestNumbers;
      if (newest.id != run.id) {
        draft.cancels.add(
          JanitorAction(
            kind: JanitorActionKind.cancel,
            repo: repo,
            runId: run.id,
            branch: run.headBranch,
            workflow: run.name,
            createdAt: run.createdAt,
            supersededBy: newest.id,
            reason: 'superseded by ${newest.id}',
          ),
        );
      } else if (prs.isNotEmpty &&
          openPullRequests != null &&
          !prs.any(openPullRequests.contains)) {
        draft.cancels.add(
          JanitorAction(
            kind: JanitorActionKind.cancel,
            repo: repo,
            runId: run.id,
            branch: run.headBranch,
            workflow: run.name,
            createdAt: run.createdAt,
            reason:
                'PR ${prs.map((number) => '#$number').join(', ')} '
                'closed or merged',
          ),
        );
      } else if (ageExceeded) {
        draft.cancels.add(
          JanitorAction(
            kind: JanitorActionKind.cancel,
            repo: repo,
            runId: run.id,
            branch: run.headBranch,
            workflow: run.name,
            createdAt: run.createdAt,
            reason: 'active longer than ${maxActiveAge.inHours}h',
          ),
        );
      } else {
        draft.kept.add(
          'keep $repo#${run.id} ($label: newest run of its workflow on the '
          'branch, so it is the verdict someone is waiting for)',
        );
      }
      continue;
    }

    if (!run.completed) {
      draft.kept.add(
        'keep $repo#${run.id} ($label: ${run.status}, not completed)',
      );
      continue;
    }

    final branchHead = head[_branchKey(run)]!;
    if (branchHead.id == run.id) {
      draft.kept.add(
        'keep $repo#${run.id} ($label: newest run of its branch — the head '
        'verdict stays readable)',
      );
      continue;
    }

    if (run.createdAt.isAfter(cutoff)) {
      draft.kept.add(
        'keep $repo#${run.id} ($label: completed ${isoSeconds(run.createdAt)}, '
        'inside the ${olderThan.inDays}d window)',
      );
      continue;
    }

    draft.deletes.add(
      JanitorAction(
        kind: JanitorActionKind.delete,
        repo: repo,
        runId: run.id,
        branch: run.headBranch,
        workflow: run.name,
        createdAt: run.createdAt,
      ),
    );
  }

  draft.notes.add(
    '${draft.totalRuns} run(s) read, '
    '${draft.cancels.length} cancelled, ${draft.deletes.length} past the window',
  );
  return draft;
}

String _branchKey(WorkflowRun run) => run.headBranch ?? '\u0000tag';

/// A run pass 1 must never cancel: a tag build has no branch to supersede on,
/// and a release/publish/deploy workflow is a shipping operation — cancelling
/// it mid-run leaves a half-released version.
bool _isNonCancelable(WorkflowRun run) =>
    run.headBranch == null ||
    RegExp(
      r'\b(release|publish|deploy)\b',
      caseSensitive: false,
    ).hasMatch(run.name);

/// Supersession is scoped to one workflow on one branch: a newer run of a
/// different workflow on the same branch is not a replacement. The workflow is
/// its id, not its display name — names are neither unique nor stable.
String _workflowBranchKey(WorkflowRun run) =>
    '${run.workflowId ?? run.name}\u0000${run.headBranch ?? '\u0000tag'}';

int _newestFirst(WorkflowRun a, WorkflowRun b) {
  final byTime = b.createdAt.compareTo(a.createdAt);
  return byTime != 0 ? byTime : b.id.compareTo(a.id);
}
