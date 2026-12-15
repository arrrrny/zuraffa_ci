/// Help text shared by the help pins and the usage/parse-error pins.
///
/// One constant per entrypoint: the help test compares it exactly, the command
/// test checks it is contained in the usage output, so a help edit touches one
/// place instead of two files.
const String janitorHelp =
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

const String coverageHelp =
    r'''Usage: zci coverage [--min 100] [--lcov <path>] [--lib lib] [--test-dir test]
                    [--test-concurrency 2] [--sdk auto|dart|flutter]
                    [--exempt-file <glob>]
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
  flutter            --sdk auto (default) runs `flutter test -j N
                     --coverage-path` when the package declares Flutter, which
                     writes lcov directly; --sdk dart forces `dart test`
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
    --test-concurrency              The `dart test -j` / `flutter test -j` value (default 2).
                                    (defaults to "2")
    --sdk                           Which test runner to use. auto picks flutter when the package declares Flutter (default auto).
                                    [auto (default), dart, flutter]
    --exempt-file=<glob>            Leave a whole lib path out of the measurement (repeatable, e.g. "src/**/*.g.dart").
    --exempt-declaration=<regex>    Exempt the body of any top-level declaration whose simple name matches (repeatable). Default: ^\$ — the zorphy generator-input archetypes.
    --no-exempt                     Measure every line: no declaration or file exemption.
    --json                          Print the machine-readable report on stdout. The human report goes to stderr.
-h, --help                          Show this help.''';
