import 'dart:io';

import 'package:test/test.dart';

/// The help text every entrypoint prints, pinned line for line.
///
/// `--help` writes to the real stdout, which an in-process test cannot
/// capture, so each assertion runs the CLI for real. The pin is exact: a
/// mutant that changes any character of the text (or drops the write) fails.
Future<String> help(List<String> arguments) async {
  final result = await Process.run(
    Platform.resolvedExecutable,
    <String>['run', 'bin/local_ci.dart', ...arguments, '--help'],
  );
  expect(result.exitCode, 0, reason: '${result.stderr}');
  return result.stdout as String;
}

void main() {
  test('the flat command --help is pinned', () async {
    expect(await help(<String>[]), '$_flatHelp\n');
  });

  test('workspace --help is pinned', () async {
    expect(await help(<String>['workspace']), '$_workspaceHelp\n');
  });

  test('manifest-check --help is pinned', () async {
    expect(await help(<String>['manifest-check']), '$_manifestCheckHelp\n');
  });

  test('publish-check --help is pinned', () async {
    expect(await help(<String>['publish-check']), '$_publishCheckHelp\n');
  });

  test('janitor --help is pinned', () async {
    expect(await help(<String>['janitor']), '$_janitorHelp\n');
  });

  test('coverage --help is pinned', () async {
    expect(await help(<String>['coverage']), '$_coverageHelp\n');
  });
}

const String _flatHelp =
    r'''-r, --repo                Repository to gate (defaults to the cwd).
                          (defaults to ".")
    --workflow            Restrict to workflow files (repeatable, comma-separated).
-j, --job                 Restrict to job ids (repeatable, comma-separated).
    --base                Branch the PR targets (supplies github.base_ref).
                          (defaults to "origin/master")
    --head                Branch under test (supplies github.head_ref).
                          (defaults to "HEAD")
    --diff-only           Grade only the files the diff touches instead of the whole scope a PR run judges. Leaves github.base_ref empty, which is how each workflow picks the pushed-range scope. Combine with --before to name the commit the range starts at.
    --before              Commit the simulated push started from, for github.event.before. Defaults to the merge base with --base, which is the range a local run judges.
    --merge-with          Merge this ref into the checkout first, in a throwaway worktree.
    --event               GitHub event to simulate: pull_request (default) or push.
                          (defaults to "pull_request")
    --include-mutation    Also run the mutation sweeps (hours).
    --mutation            Run only the mutation chain: the scope census, the shards and the grader that consumes their reports.
    --run-off-platform    Run jobs whose `runs-on:` names another OS instead of reporting them INCONCLUSIVE-OFF-PLATFORM. Each such job runs natively here and every verdict carries the OS it was written for; a step needing that OS's tooling fails honestly.
    --dry-run             Print the plan and its cost hints, run nothing.
    --plan                Alias for --dry-run, as the earlier scripts had.
    --keep-going          Keep running unrelated jobs after one fails.
    --list                List the workflows and jobs found, run nothing.
    --json                Print the machine-readable report.
-q, --quiet               Print the report only, not each step.
    --parallel            How many jobs to run at once. Above 1, each job gets its own worktree so two jobs cannot write the same working files.
                          (defaults to "1")
    --jobs                Alias of --parallel: how many jobs to run at once.
    --test-concurrency    Cap the concurrency of a bare `dart test` / `flutter test` in every step (env LOCAL_CI_TEST_CONCURRENCY). --optimal defaults it to 2, the shared-host cap.
    --optimal             Choose --parallel from this machine: one job per core, one core left free, and no more than the memory allows.
    --timeout             Kill any step still running after this many seconds. A killed step fails the job, naming the timeout.
    --step-timeout        The hard ceiling for one step (default 45m). Accepts seconds or a duration such as 45m; --timeout is its old spelling.
    --idle-timeout        Kill a step that emits no output for this long (default 15m, env LOCAL_CI_STEP_IDLE_MINUTES). The run then exits 4, because a silent step is inconclusive, not red.
    --min-free-mb         Abort with exit 4 before running jobs when the volume has less than this many MB free (default 256, env LOCAL_CI_MIN_FREE_MB; 0 disables the guard).
    --allow-clean         Run `flutter clean` / `pub cache clean` lines instead of skipping them. Off by default: the cache is the host's.
    --keep-worktree       Leave the throwaway merge and per-job worktrees on disk.
-h, --help                Show this help.
Subcommands (zci <command> --help for each):
  workspace <format|analyze|test|all> [--packages <glob>] [--test-concurrency <N>]
  manifest-check --profile <kernel|ecosystem-dart|ecosystem-flutter|app>
  publish-check --package <name> --version <semver> [--wait-live] [--wait-seconds 180]
  janitor [--owner <login>] [--repos a,b] [--older-than 30] [--cap 1000]
          [--concurrency 4] [--rate-floor 500] [--dry-run] [--yes] [--json]
  coverage [--min 100] [--lcov <path>] [--exempt-file <glob>]
           [--exempt-declaration <regex>] [--json]''';

const String _workspaceHelp =
    r'''Usage: zci workspace <format|analyze|test|all> [options]

Discovers the workspace's packages - the root pubspec's workspace: entries and
the federated packages/*, *_platform_interface, *_android, *_ios, *_macos,
*_windows, *_linux and *_web directories - orders them by internal
dependencies, and runs one operation in each:

  format   dart format --output=none --set-exit-if-changed .
  analyze  dart analyze --fatal-infos
  test     flutter test --concurrency=<N> when the package declares Flutter,
           else dart test -j <N>
  all      format, then analyze, then test, per package

    --packages            Only packages whose name or path matches this glob.
    --test-concurrency    Concurrent test files/suites (default 2, the fleet cap).
                          (defaults to "2")
-h, --help                ''';

const String _manifestCheckHelp =
    r'''Usage: zci manifest-check --profile <kernel|ecosystem-dart|ecosystem-flutter|app>

Scans every pubspec.yaml and lib/ source under the current directory with pure
YAML + text matching (no package:analyzer).

  kernel             lockstep, zorphy/.g.dart, v7 symbols, proof.v2 skew,
                     zorphy_annotation >=3.8.0, no dependency_overrides
  ecosystem-dart     kernel + banned production dependencies
  ecosystem-flutter  kernel + banned production dependencies
  app                lockstep, v7 symbols, proof.v2 skew

Every profile except app rejects a zorphy_annotation constraint that permits
versions below 3.8.0 (a stale emergency pin) and any committed non-empty
dependency_overrides: block. app is exempt from both.

    --profile    Rule set to apply.
                 [kernel, ecosystem-dart, ecosystem-flutter, app]
-h, --help       ''';

const String _publishCheckHelp =
    r'''Usage: zci publish-check --package <name> --version <semver> [options]

Runs `dart pub publish --dry-run` in a clean git worktree at HEAD (a dirty tree
is refused, so uncommitted or untracked drift cannot slip into a release), then
optionally polls pub.dev until the version is live and resolvable.

    --package                     Package name to verify.
    --version                     Version that must be publishable/live.
    --wait-live                   Poll pub.dev until the version is live and resolvable.
    --wait-seconds                How long --wait-live keeps polling (default 180).
                                  (defaults to "180")
    --check-consumer=<package>    Materialize a throwaway consumer depending on this published package with a local dependency_overrides for the candidate, then run `dart pub get` and `dart analyze --fatal-infos`.
-h, --help                        ''';

const String _janitorHelp =
    r'''Usage: zci janitor [--owner <login>] [--repos a,b] [--older-than 30]
                   [--cap 1000] [--concurrency 4] [--rate-floor 500]
                   [--dry-run] [--yes] [--json] [-v]

An account-level cleanup of an owner's GitHub Actions history, in two passes.

  pass 1, cancel   an in_progress / queued / waiting run whose own branch has a
                   NEWER run is stale: `concurrency: cancel-in-progress` only
                   covers a ref somebody pushed again, so a run left behind by a
                   rebase, a force-push or a deleted branch keeps its runner
                   slot. The newest run of a branch is never cancelled.
  pass 2, delete   a completed run older than --older-than is dead weight: the
                   record and its artifacts fill the small store. The newest run
                   of each branch is kept whatever its age, so the head verdict
                   stays readable, and a run that is not completed is never
                   touched.

The plan is printed before anything is mutated. --dry-run stops there and
mutates nothing; without --yes the plan is printed and the exit is 2.

Reads are one page of 100 runs per request, and the budget is watched rather
than discovered: the run stops before the next request once
X-RateLimit-Remaining is at or below --rate-floor, backs off on `retry-after`
(capped at 60s), and deletes at most --concurrency at a time.

Auth: GITHUB_TOKEN, else `gh auth token`.

Exit codes: 0 clean, 1 a cancel or delete failed, 2 usage, 3 the rate floor
stopped the run early.

    --owner           The GitHub user whose repos to clean (defaults to the authenticated user).
    --repos=<name>    Restrict to these repos of the owner (repeatable, comma-separated; a bare name is read as <owner>/<name>).
    --older-than      Delete completed runs created more than this many days ago (accepts 30 or 30d).
                      (defaults to "30")
    --cap             The most mutations one invocation may perform, cancels first.
                      (defaults to "1000")
    --concurrency     How many mutations may be in flight at once.
                      (defaults to "4")
    --rate-floor      Stop before the next request once X-RateLimit-Remaining is at or below this, and say so in the report.
                      (defaults to "500")
    --dry-run         Print the exact plan (counts, and one line per run with -v) and mutate nothing.
    --yes             Actually cancel and delete. Without it the plan is printed and the exit is 2.
    --json            Print the machine-readable report on stdout. The human report goes to stderr.
-v, --verbose         Print one line per planned run, the runs kept included.
-h, --help            Show this help.''';

const String _coverageHelp =
    r'''Usage: zci coverage [--min 100] [--lcov <path>] [--lib lib] [--test-dir test]
                    [--test-concurrency 2] [--exempt-file <glob>]
                    [--exempt-declaration <regex>] [--no-exempt] [--json]

Runs the suite with coverage, formats lcov, and holds the package's own lib/ to
a line-coverage floor.

  only lib/          the lcov also carries pub-cache dependencies and the test
                     files themselves; only this package's lib/ is measured
  completeness       `dart test --coverage` records only COMPILED files, so a
                     lib source no test imports would pass vacuously. A
                     throwaway bootstrap test imports every non-generated lib
                     source in the same run; it lives in a temp directory, never
                     in the checkout, and the tree is byte-identical afterwards
  exemptions         --exempt-declaration leaves out the body of a declaration
                     whose name matches (default ^\$, the zorphy
                     generator-input archetypes); --exempt-file leaves out a
                     whole path. Every exempted line is printed

Exit codes: 0 pass (or nothing to cover yet), 1 below --min, 2 usage, 3 the
suite itself failed — coverage of a red suite cannot be trusted.

    --min                           Required line-coverage percentage of the package's own lib/.
                                    (defaults to "100")
    --lcov                          Write the lcov report here. Default: the temp workdir, so nothing lands in the checkout.
    --lib                           The tree whose lines are measured (relative to the package).
                                    (defaults to "lib")
    --test-dir                      The suite to run with the bootstrap appended.
                                    (defaults to "test")
    --test-concurrency              The `dart test -j` value for the suite (default 2).
                                    (defaults to "2")
    --exempt-file=<glob>            Leave a whole lib path out of the measurement (repeatable, e.g. "src/**/*.g.dart").
    --exempt-declaration=<regex>    Exempt the body of any top-level declaration whose simple name matches (repeatable). Default: ^\$ — the zorphy generator-input archetypes.
    --no-exempt                     Measure every line: no declaration or file exemption.
    --json                          Print the machine-readable report on stdout. The human report goes to stderr.
-h, --help                          Show this help.''';
