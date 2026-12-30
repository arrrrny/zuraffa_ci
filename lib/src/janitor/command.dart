/// The `zci janitor` subcommand: account-level CI cleanup with a plan/execute
/// split.
///
/// Two ad-hoc scripts did this by hand (`ci_cancel_stale.sh`,
/// `ci_delete_old_runs.py`); this is the one implementation, and the repos hold
/// a one-line adapter each. Everything the scratch versions got wrong is a rule
/// here, and each rule is a test:
///
/// * **the plan is printed before anything is mutated**, and `--yes` is what
///   turns a plan into mutations (`--dry-run` never does). A bare invocation
///   prints the plan and exits 2.
/// * **reads are batched.** One paginated listing per repo answers both passes.
///   The scratch pass 1 asked for a branch's tip once per active run.
/// * **the rate budget is the dominant failure mode, not permissions.** It
///   stops at `--rate-floor` (default 500) before the next request, backs off on
///   `retry-after` with a cap, and deletes with bounded concurrency.
/// * **`--json` owns stdout**; every human line goes to stderr, so a caller can
///   pipe the report and still read the audit trail.
/// * **every mutation prints one line**, which is the audit trail of what a run
///   touched and why.
library;

import 'dart:io';

import '../progress.dart';
import '../strings.dart';

import 'package:args/args.dart';
import 'package:http/http.dart' as http;

import 'executor.dart';
import 'github.dart';
import 'planner.dart';
import 'report.dart';
import 'runs.dart';

/// A transport that opens a fresh `HttpGitHubTransport` per send and closes
/// it in `finally`, so a timeout on one request never closes the client another
/// request is using. `HttpGitHubTransport`'s pinned close-on-timeout contract
/// is untouched; this is what `JanitorCommand` uses when it owns no shared
/// client, so one stalled repo cannot poison its siblings.
class _PerRequestHttpTransport implements GitHubTransport {
  _PerRequestHttpTransport({
    required this.token,
    required this.base,
    required this.timeout,
  });

  final String token;
  final String base;
  final Duration timeout;

  @override
  Future<GitHubReply> send(GitHubRequest request) async {
    final transport = HttpGitHubTransport(
      token: token,
      base: base,
      timeout: timeout,
    );
    try {
      return await transport.send(request);
    } finally {
      transport.close();
    }
  }
}

/// Runs `janitor` and returns the process exit code.
///
/// Exit codes, as the README documents them: 0 clean, 1 something failed to
/// cancel or delete, 2 usage, 3 the rate floor stopped the run early.
class JanitorCommand {
  JanitorCommand({
    this._httpClient,
    this._transport,
    this._resolveToken,
    this._now,
    this._sleep,
    this.apiBase,
    this.requestTimeout,
    void Function(String line)? report,
    void Function(String document)? emit,
  }) : _report = report ?? stderr.writeln,
       _emit = emit ?? stdout.writeln;

  /// The HTTP client a live transport sends with; tests leave it null.
  final http.Client? _httpClient;

  /// The transport to send with. When null, a live one is built from the token.
  final GitHubTransport? _transport;

  final Future<String?> Function()? _resolveToken;
  final DateTime Function()? _now;
  final Future<void> Function(Duration duration)? _sleep;

  /// The API base and the per-request timeout the default transports send
  /// with. Defaults reproduce the production values (`api.github.com`, 60 s);
  /// the two seams exist so the concurrency test can drive the default path
  /// against a local server with a short timeout without changing production
  /// behaviour.
  final String? apiBase;
  final Duration? requestTimeout;

  /// Human output (stderr by default): the plan, the audit lines, the summary.
  final void Function(String line) _report;

  /// The machine report (stdout by default): only written under `--json`.
  final void Function(String document) _emit;

  /// Progress sink for a long janitor pass; null when progress is off.
  ProgressReporter? _progress;

  HttpGitHubTransport? _ownedTransport;

  Future<int> run(List<String> arguments) async {
    _progress = null;
    try {
      final code = await _run(arguments);
      _progress?.end(exitCode: code);
      return code;
    } finally {
      _ownedTransport?.close();
      _ownedTransport = null;
    }
  }

  Future<int> _run(List<String> arguments) async {
    final parser = ArgParser()
      ..addOption(
        'owner',
        help:
            'The GitHub user whose repos to clean (defaults to the '
            'authenticated user).',
      )
      ..addMultiOption(
        'repos',
        valueHelp: 'name',
        help:
            'Restrict to these repos of the owner (repeatable, '
            'comma-separated; a bare name is read as <owner>/<name>).',
      )
      ..addOption(
        'older-than',
        defaultsTo: '30',
        help:
            'Delete completed runs created more than this many days ago '
            '(accepts 30 or 30d).',
      )
      ..addOption(
        'max-age-hours',
        defaultsTo: '0',
        help:
            'Cancel active runs created more than this many hours ago, even '
            'the newest run of their workflow (0 disables).',
      )
      ..addOption(
        'cap',
        defaultsTo: '1000',
        help: 'The most mutations one invocation may perform, cancels first.',
      )
      ..addOption(
        'concurrency',
        defaultsTo: '4',
        help: 'How many mutations may be in flight at once.',
      )
      ..addOption(
        'rate-floor',
        defaultsTo: '500',
        help:
            'Stop before the next request once X-RateLimit-Remaining is at '
            'or below this, and say so in the report.',
      )
      ..addFlag(
        'dry-run',
        negatable: false,
        help:
            'Print the exact plan (counts, and one line per run with -v) '
            'and mutate nothing.',
      )
      ..addFlag(
        'yes',
        negatable: false,
        help:
            'Actually cancel and delete. Without it the plan is printed '
            'and the exit is 2.',
      )
      ..addOption(
        'progress',
        allowed: const <String>['auto', 'plain', 'json', 'none'],
        defaultsTo: 'auto',
        help: 'Progress rendering on the diagnostic stream.',
      )
      ..addOption(
        'progress-file',
        valueHelp: 'path',
        help: 'Also write the latest status snapshot to this path.',
      )
      ..addFlag(
        'json',
        negatable: false,
        help:
            'Print the machine-readable report on stdout. The human report '
            'goes to stderr.',
      )
      ..addFlag(
        'verbose',
        abbr: 'v',
        negatable: false,
        help: 'Print one line per planned run, the runs kept included.',
      )
      ..addFlag('help', abbr: 'h', negatable: false, help: 'Show this help.');

    final ArgResults args;
    try {
      args = parser.parse(arguments);
    } on FormatException catch (error) {
      _report('janitor: ${error.message}\n\n${_usage(parser)}');
      return 2;
    }
    if (args['help'] as bool) {
      stdout.writeln(_usage(parser));
      return 0;
    }

    final days = _days(args['older-than'] as String);
    if (days == null || days < 0) {
      _report(
        'janitor: --older-than needs a number of days, such as 30 or 30d',
      );
      return 2;
    }
    final maxAgeHours = int.tryParse(args['max-age-hours'] as String);
    if (maxAgeHours == null || maxAgeHours < 0) {
      _report('janitor: --max-age-hours needs a number, 0 or more');
      return 2;
    }
    final cap = int.tryParse(args['cap'] as String);
    if (cap == null || cap < 0) {
      _report('janitor: --cap needs a number, 0 or more');
      return 2;
    }
    final concurrency = int.tryParse(args['concurrency'] as String);
    if (concurrency == null || concurrency < 1) {
      _report('janitor: --concurrency needs a number, 1 or more');
      return 2;
    }
    final rateFloor = int.tryParse(args['rate-floor'] as String);
    if (rateFloor == null || rateFloor < 0) {
      _report('janitor: --rate-floor needs a number, 0 or more');
      return 2;
    }

    final token = await (_resolveToken ?? resolveGithubToken)();
    if (token == null || token.isEmpty) {
      // Both sources are named: a caller that set one and not the other needs
      // to know which one this looked for.
      _report(
        'janitor: no GitHub token — set GITHUB_TOKEN or GH_TOKEN, or run '
        '`gh auth login` so `gh auth token` answers. None was available.',
      );
      return 2;
    }

    final GitHubTransport transport;
    if (_transport != null) {
      transport = _transport;
    } else if (_httpClient != null) {
      transport = _ownedTransport = HttpGitHubTransport(
        token: token,
        client: _httpClient,
        base: apiBase ?? 'https://api.github.com',
        timeout: requestTimeout ?? const Duration(seconds: 60),
      );
    } else {
      transport = _PerRequestHttpTransport(
        token: token,
        base: apiBase ?? 'https://api.github.com',
        timeout: requestTimeout ?? const Duration(seconds: 60),
      );
    }
    final client = GitHubClient(
      transport,
      rateFloor: rateFloor,
      now: _now,
      sleep: _sleep,
    );
    final now = (_now ?? () => DateTime.now().toUtc())();
    final olderThan = Duration(days: days);
    final maxActiveAge = maxAgeHours > 0 ? Duration(hours: maxAgeHours) : null;

    // The repo set. It costs no request when the caller names its repos, which
    // is how every adapter runs: one repo, its own.
    final requested = splitAll(args['repos'] as List<String>);
    final ownerArg = args['owner'] as String?;
    final String owner;
    final List<String> repos;
    try {
      // The authenticated login is read only when it decides something: the
      // owner of a bare --repos name, or which listing to read. The public
      // /users/{owner}/repos listing omits private repos, so an explicit
      // --owner that names the authenticated user must still use the
      // authenticated listing.
      final login = ownerArg == null || requested.isEmpty
          ? await client.authenticatedLogin()
          : null;
      owner = ownerArg ?? login!;
      repos = requested.isEmpty
          ? await client.listOwnerRepos(
              owner,
              authenticated: login != null && login == owner,
            )
          : <String>[
              for (final name in requested)
                name.contains('/') ? name : '$owner/$name',
            ];
    } on RateFloorReached catch (error) {
      return _stoppedBeforePlanning(
        error,
        client,
        asJson: args['json'] as bool,
        now: now,
        olderThan: olderThan,
        cap: cap,
      );
    } on GitHubFailure catch (error) {
      _report('janitor: ${error.message}');
      return 1;
    } on TransportFailure catch (error) {
      _report('janitor: ${error.message}');
      return 1;
    }

    final runsByRepo = <String, List<WorkflowRun>>{};
    final readFailures = <String>[];
    var stopped = false;
    await forEachBounded<String>(repos, concurrency, (repo) async {
      if (stopped) return;
      try {
        runsByRepo[repo] = await client.listRuns(repo);
      } on RateFloorReached {
        stopped = true;
      } on GitHubFailure catch (error) {
        readFailures.add('$repo: ${error.message}');
      } on TransportFailure catch (error) {
        readFailures.add('$repo: ${error.message}');
      }
    });

    // The pull-request rule needs the open set for a repo with an active run
    // that came from a pull request. A push or schedule run answers the
    // question itself, so a repo without one spends no request here.
    final openPullRequestsByRepo = <String, Set<int>>{};
    if (!stopped && readFailures.isEmpty) {
      await forEachBounded<String>(repos, concurrency, (repo) async {
        if (stopped) return;
        final runs = runsByRepo[repo]!;
        if (!runs.any(
          (run) => run.active && run.pullRequestNumbers.isNotEmpty,
        )) {
          return;
        }
        try {
          openPullRequestsByRepo[repo] = await client
              .listOpenPullRequestNumbers(repo);
        } on RateFloorReached {
          stopped = true;
        } on GitHubFailure catch (error) {
          readFailures.add('$repo: ${error.message}');
        } on TransportFailure catch (error) {
          readFailures.add('$repo: ${error.message}');
        }
      });
    }

    if (stopped || readFailures.isNotEmpty) {
      // A partial read is not a plan: mutating on one would cancel a run whose
      // newer sibling sat on a page that was never fetched.
      final empty = JanitorPlan(
        repos: const <JanitorRepoPlan>[],
        cap: cap,
        capReached: false,
        dropped: 0,
        olderThan: olderThan,
        now: now.toUtc(),
      );
      for (final failure in readFailures) {
        _report('janitor: read failed — $failure');
      }
      final outcome = JanitorOutcome(rate: client.rate);
      if (stopped) {
        _report(
          'janitor: rate floor — ${client.rate} left; nothing was '
          'cancelled or deleted, because a plan from a partial read would '
          'cancel the wrong runs',
        );
        outcome.stoppedByRateFloor = true;
      } else {
        _report('janitor: nothing was cancelled or deleted');
      }
      // A caller parsing stdout must see a document on every path that exits
      // with --json, or empty output reads as "clean".
      if (args['json'] as bool) {
        _emit(
          renderJanitorJson(
            plan: empty,
            outcome: outcome,
            dryRun: args['dry-run'] as bool,
          ),
        );
      }
      return stopped ? 3 : 1;
    }

    final progressMode = args['progress'] as String;
    final snapshotPath = args['progress-file'] as String?;
    if (progressMode != 'none') {
      final stopwatch = Stopwatch()..start();
      final sinks = <void Function(ProgressEvent)>[
        if (progressMode == 'json')
          (event) => _report(event.toJsonLine())
        else
          (event) => _report(renderPlain(event)),
        if (snapshotPath != null) SnapshotSink(snapshotPath).add,
      ];
      _progress = ProgressReporter(
        operation: 'janitor',
        clock: () => stopwatch.elapsed,
        emit: (event) {
          for (final sink in sinks) {
            sink(event);
          }
        },
        minInterval: Duration.zero,
      )..start();
    }
    _progress?.phase('plan');
    final plan = planJanitor(
      runsByRepo: runsByRepo,
      now: now,
      olderThan: olderThan,
      cap: cap,
      maxActiveAge: maxActiveAge,
      openPullRequestsByRepo: openPullRequestsByRepo,
    );

    final verbose = args['verbose'] as bool;
    for (final line in renderJanitorPlan(
      plan: plan,
      owner: owner,
      rateFloor: rateFloor,
      verbose: verbose,
    )) {
      _report(line);
    }

    final dryRun = args['dry-run'] as bool;
    final confirmed = args['yes'] as bool;
    final asJson = args['json'] as bool;

    if (dryRun || !confirmed) {
      final outcome = JanitorOutcome(rate: client.rate);
      for (final line in renderJanitorSummary(plan, outcome, dryRun: dryRun)) {
        _report(line);
      }
      if (!dryRun) {
        _report(
          'janitor: nothing was cancelled or deleted — pass --yes to '
          'apply this plan',
        );
        if (asJson) {
          _emit(renderJanitorJson(plan: plan, outcome: outcome, dryRun: true));
        }
        return 2;
      }
      if (asJson) {
        _emit(renderJanitorJson(plan: plan, outcome: outcome, dryRun: true));
      }
      return 0;
    }

    _progress?.phase('execute', unit: 'actions', total: plan.actions.length);
    var done = 0;
    final outcome = await executeJanitorPlan(
      plan,
      client,
      concurrency: concurrency,
      audit: (line) {
        done += 1;
        _progress?.update(done, total: plan.actions.length, detail: line);
        _report(line);
      },
      onFailure: (failure) => _report('janitor: ${failure.auditLine}'),
    );
    for (final line in renderJanitorSummary(plan, outcome, dryRun: false)) {
      _report(line);
    }
    if (asJson) {
      _emit(renderJanitorJson(plan: plan, outcome: outcome, dryRun: false));
    }

    // The floor outranks a failure: exit 3 says "this did not finish, run it
    // again", which is what a scheduler needs to know.
    if (outcome.stoppedByRateFloor) return 3;
    if (outcome.failed > 0) return 1;
    return 0;
  }

  /// The report for a run the budget stopped before any plan existed.
  int _stoppedBeforePlanning(
    RateFloorReached error,
    GitHubClient client, {
    required bool asJson,
    required DateTime now,
    required Duration olderThan,
    required int cap,
  }) {
    _report('janitor: rate floor — $error');
    _report('janitor: nothing was cancelled or deleted');
    if (asJson) {
      _emit(
        renderJanitorJson(
          plan: JanitorPlan(
            repos: const <JanitorRepoPlan>[],
            cap: cap,
            capReached: false,
            dropped: 0,
            olderThan: olderThan,
            now: now.toUtc(),
          ),
          outcome: JanitorOutcome(rate: client.rate)..stoppedByRateFloor = true,
          dryRun: false,
        ),
      );
    }
    return 3;
  }

  /// `30` or `30d` as a day count. A number too large for an int is a usage
  /// error, not a crash.
  int? _days(String raw) {
    final match = RegExp(r'^(\d+)\s*d?$').firstMatch(raw.trim());
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  String _usage(ArgParser parser) => '''
Usage: zci janitor [--owner <login>] [--repos a,b] [--older-than 30]
                   [--max-age-hours 0] [--cap 1000] [--concurrency 4]
                   [--rate-floor 500] [--dry-run] [--yes] [--json] [-v]

An account-level cleanup of an owner's GitHub Actions history, in two passes.

  pass 1, cancel   an in_progress / queued / waiting run is stale when its own
                   branch has a NEWER run, when its pull request is no longer
                   open, or when it is older than --max-age-hours (0 disables):
                   `concurrency: cancel-in-progress` only covers a ref somebody
                   pushed again, so a run left behind by a rebase, a force-push
                   or a deleted branch keeps its runner slot. The newest run of
                   a branch is kept unless the pull-request or age rule applies.
  pass 2, delete   a completed run older than --older-than is dead weight: the
                   record and its artifacts fill the small store. The newest run
                   of each branch is kept whatever its age, so the head verdict
                   stays readable, and a run that is not completed is never
                   touched.

A cancel GitHub refuses as already gone or never queued (404/409), and a delete
of a run already gone (404), are skipped, not failed.

The plan is printed before anything is mutated. --dry-run stops there and
mutates nothing; without --yes the plan is printed and the exit is 2.

Reads are one page of 100 runs per request, and the budget is watched rather
than discovered: the run stops before the next request once
X-RateLimit-Remaining is at or below --rate-floor, backs off on `retry-after`
(capped at 60s), and deletes at most --concurrency at a time.

Auth: GITHUB_TOKEN, else GH_TOKEN, else `gh auth token`.

Exit codes: 0 clean, 1 a cancel or delete failed, 2 usage, 3 the rate floor
stopped the run early.

${parser.usage}''';
}
