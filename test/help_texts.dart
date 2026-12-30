/// Help text shared by the help pins and the usage/parse-error pins.
///
/// One constant per entrypoint: the help test compares it exactly, the command
/// test checks it is contained in the usage output, so a help edit touches one
/// place instead of two files.
const String janitorHelp =
    r'''Usage: zci janitor [--owner <login>] [--repos a,b] [--older-than 30]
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

    --owner                   The GitHub user whose repos to clean (defaults to the authenticated user).
    --repos=<name>            Restrict to these repos of the owner (repeatable, comma-separated; a bare name is read as <owner>/<name>).
    --older-than              Delete completed runs created more than this many days ago (accepts 30 or 30d).
                              (defaults to "30")
    --max-age-hours           Cancel active runs created more than this many hours ago, even the newest run of their workflow (0 disables).
                              (defaults to "0")
    --cap                     The most mutations one invocation may perform, cancels first.
                              (defaults to "1000")
    --concurrency             How many mutations may be in flight at once.
                              (defaults to "4")
    --rate-floor              Stop before the next request once X-RateLimit-Remaining is at or below this, and say so in the report.
                              (defaults to "500")
    --dry-run                 Print the exact plan (counts, and one line per run with -v) and mutate nothing.
    --yes                     Actually cancel and delete. Without it the plan is printed and the exit is 2.
    --progress                Progress rendering on the diagnostic stream.
                              [auto (default), plain, json, none]
    --progress-file=<path>    Also write the latest status snapshot to this path.
    --json                    Print the machine-readable report on stdout. The human report goes to stderr.
-v, --verbose                 Print one line per planned run, the runs kept included.
-h, --help                    Show this help.''';

const String coverageHelp =
    r'''Usage: zci coverage [--min 100] [--floor-file <path>]
                    [--test-timeout <duration>] [--lcov <path>]
                    [--lcov-input <path>] [--batch-size <N>]
                    [--tags <tag>] [--exclude-tags <tag>] [--lib lib]
                    [--test-dir test] [--test-concurrency 2]
                    [--sdk auto|dart|flutter] [--runner auto|dart|flutter]
                    [--exempt-file <glob>] [--exempt-marker <text>]
                    [--exempt-declaration <regex>] [--no-exempt] [--json]
                    [--progress auto|plain|json|none] [--progress-file <path>]
                    [--no-fail-fast] [--reuse-coverage]

Runs the suite with coverage, formats lcov, and holds the package's own lib/ to
a line-coverage floor.

  only lib/          the lcov also carries pub-cache dependencies and the test
                     files themselves; only this package's lib/ is measured
  completeness       `dart test --coverage` records only COMPILED files, so a
                     lib source no test imports would pass vacuously. A
                     throwaway bootstrap test imports every non-generated lib
                     source in the same run; it lives in a temp directory, never
                     in the checkout, and the tree is byte-identical afterwards
  runner             --runner auto (default) runs `flutter test` when the
                     package declares Flutter, else `dart test`; --runner
                     dart|flutter forces one. --sdk is its older alias: the
                     two name one choice and cannot disagree
  exemptions         --exempt-declaration leaves out the body of a declaration
                     whose name matches (default ^\$, the zorphy
                     generator-input archetypes); --exempt-file leaves out a
                     whole path; --exempt-marker leaves out a whole file whose
                     source contains the text (e.g. // GENERATED BY
                     zuraffa_codegen). Every exempted line is printed

Exit codes: 0 pass (or nothing to cover yet), 1 below --min, 2 usage, 3 the
suite itself failed — coverage of a red suite cannot be trusted.

    --min                           Required line-coverage percentage of the package's own lib/.
                                    (defaults to "100")
    --floor-file=<path>             Read the floor from this file instead of --min: a bare number is the calibrated default, "<os> <number>" lines override it per OS, and the host's entry is the one graded.
    --test-timeout=<duration>       Per-test timeout passed to the suite runner (e.g. 90s). Default: 90s under --run-off-platform (ZCI_OFF_PLATFORM set), else the runner's own.
    --lcov                          Write the lcov report here. A relative path resolves against the package root. Default: the temp workdir, so nothing lands in the checkout.
    --lcov-input=<path>             Grade an existing lcov report instead of running the suite and formatter (mutually exclusive with --batch-size).
    --batch-size=<N>                Run test files in batches of N, format and delete raw VM JSON after each batch, run the bootstrap in its own final batch, and merge the resulting lcov reports.
    --tags=<tag>                    Run only tests with ALL of these tags (repeatable; boolean selectors such as "a || b" are supported).
    --exclude-tags=<tag>            Exclude tests matching these tags from the coverage run (repeatable or comma-separated).
    --lib                           The tree whose lines are measured (relative to the package).
                                    (defaults to "lib")
    --test-dir                      The suite to run with the bootstrap appended.
                                    (defaults to "test")
    --test-concurrency              The `dart test -j` / `flutter test -j` value (default 2).
                                    (defaults to "2")
    --sdk                           Alias of --runner, kept for callers that predate it. The two flags are one choice: they cannot disagree.
                                    [auto (default), dart, flutter]
    --runner                        The suite runner. auto (default) picks flutter when the package declares it, else dart; dart / flutter force one.
                                    [auto (default), dart, flutter]
    --exempt-file=<glob>            Leave a whole lib path out of the measurement (repeatable, e.g. "src/**/*.g.dart").
    --exempt-marker=<text>          Leave a whole lib file out when its source contains this text (repeatable, e.g. "// GENERATED BY zuraffa_codegen").
    --exempt-declaration=<regex>    Exempt the body of any top-level declaration whose simple name matches (repeatable). Default: ^\$ — the zorphy generator-input archetypes.
    --no-exempt                     Measure every line: no declaration or file exemption.
    --json                          Print the machine-readable report on stdout. The human report goes to stderr.
    --progress                      Progress rendering on the diagnostic stream: auto (plain text), plain, json (one event per line) or none.
                                    [auto (default), plain, json, none]
    --progress-file=<path>          Also write the latest status (one JSON document) to this path, replaced atomically at every update.
    --[no-]fail-fast                Stop the suite at the first failing test: coverage of a red suite is not a verdict (--no-fail-fast runs every test).
                                    (defaults to on)
    --reuse-coverage                Reuse the previous measurement when the manifests, lib/ and test/ are unchanged (a content hash keys the cache).
-h, --help                          Show this help.''';

const String appGateHelp =
    r'''Usage: zci app-gate [--skip <step>]... [--coverage-min 100] [--matrix]

The strict v8 app gate, in one deterministic command. Every gate runs in this
order, and the first failure stops the chain:

  1  format     dart format --set-exit-if-changed .
  2  analyze    dart analyze --fatal-infos
  3  manifest   zci manifest-check --profile app
  4  audit      zfa audit
  5  tdd        zfa tdd verify --branch
  6  xray-020   zfa proof check --app . - the ZFA020 release X-Ray leak check:
                an ext.zuraffa.* registration or X-Ray diagnostic field outside
                the generated seam's assert guard fails here
  7  coverage   zci coverage - Flutter-aware, exempting ^\$, **/*.zorphy.dart and
                // GENERATED BY zuraffa_codegen
  8  xray-e2e   dart test test/xray -j 2 (only when the suite exists)
  9  matrix     zfa test --matrix (only with --matrix)
 10  mutation   dart run zuraffa_mutation_gate:zmutation_gate [--config mutation-scope.xml|--auto-scope] --changed-only
                --changed-only

--skip leaves a gate out; the mutation sweep is the expensive one.

    --skip=<step>             Leave a gate out (repeatable): format, analyze, manifest, audit, tdd, xray-020, coverage, xray-e2e, matrix, mutation.
    --coverage-min            The line-coverage floor the coverage gate enforces.
                              (defaults to "100")
    --matrix                  Also run the optional `zfa test --matrix` before the sweep.
    --progress                Progress rendering on the diagnostic stream.
                              [auto (default), plain, json, none]
    --progress-file=<path>    Also write the latest status snapshot to this path.
-h, --help                    ''';

const String initHelp = r'''Usage: zci init --profile <kernel|ecosystem-dart|ecosystem-flutter|federated-plugin|app> [--dir <path>] [--ref <sha|tag>]
                [--default-branch <name>] [--force] [--dry-run] [--mutation]
                [--mutation-ref <ref>]

Scaffolds the smallest gated repository, per profile:

  .github/workflows/ci.yml   a caller of the fleet's reusable workflow, pinned
                             to --ref (or ZCI_WORKFLOW_REF; there is no
                             moving-branch default), triggered by pull_request
                             and the --default-branch push, with one ref-scoped
                             latest-run concurrency group:
                               kernel, ecosystem-dart -> reusable-dart.yml
                               ecosystem-flutter     -> reusable-flutter.yml
                               federated-plugin      -> reusable-federated-plugin.yml
                               app                   -> reusable-zuraffa-app.yml
  scripts/local_ci.sh        the local gate adapter
  scripts/zci_engine.sh      the activation contract a global-engine adapter
                             sources (ZURAFFA_CI_VERSION pin, default ^1.0.0)
  scripts/install_hooks.sh   registers the hooks (hooksman, or .git/hooks)
  hooks/pre_commit.sh        staged format + analyze + manifest-check
  hooks/pre_push.sh          stacked-PR integrity, then the local gate

--mutation also scaffolds the hosted mutation callers and runs
`zmutation_gate init --no-workflow` in the target:

  .github/workflows/mutation.yml               the PR changed slice
  .github/workflows/mutation-certification.yml post-merge + daily, via the
                                              shared certification workflow
                                              (exact-HEAD 24h evidence)

Full-scope mutation is hosted-only; the local mutation sweep stays changed-scope.
An existing file is refused unless --force; --dry-run prints the plan and writes
nothing.

    --profile           The stack to scaffold for.
                        [kernel, ecosystem-dart, ecosystem-flutter, federated-plugin, app]
    --dir               Where to write (absolute, or relative to the cwd).
                        (defaults to ".")
    --ref               The zuraffa_ci ref the caller pins. Default: ZCI_WORKFLOW_REF; there is no moving-branch default.
    --force             Overwrite files that already exist.
    --dry-run           Print what would be written and run nothing.
    --mutation          Also scaffold the hosted mutation callers and run `zmutation_gate init --no-workflow` in the target.
    --default-branch    The default branch the caller certifies on push (and the branch the push trigger names).
                        (defaults to "master")
    --mutation-ref      The zuraffa_mutation_gate ref its shared mutation workflows are called at. Required with --mutation; there is no moving-branch default.
-h, --help              ''';

const String apiGoldenHelp = r'''Usage: zci api-golden check [--package-path <path>] [--normalize|--strict]
       zci api-golden write [--package-path <path>]

Grades a committed api.txt golden by the API contract it records instead of
the resolved dependency graph it embeds. api_summary writes the golden from
the package's current public API; its environment: and dependencies: blocks
and every " (^<version>)" annotation are resolution data, which a family
version bump rewrites without moving a declaration.

  check      regenerate the golden into a temp file and compare it against the
             committed api.txt after normalization (the default): the
             environment/dependencies blocks are dropped and resolved
             constraints become one placeholder, so a version bump is
             invisible while a renamed, added, removed or retyped declaration
             still fails, with the isolated lines printed
  --strict   compare the raw golden, for a repo that wants the resolved graph
             pinned too
  --normalize
             the explicit spelling of the default compare; --no-normalize is
             the raw compare
  write      regenerate the committed api.txt in place (the fix command the
             gate names)

There is no --allow-non-public-types: api_summary accepts it only with
--check, and this command generates with --output, where no type-exposure
validation runs.

Exit codes: 0 the golden matches, 1 the golden differs or api_summary failed,
2 usage.''';

const String versionHelp = r'''Usage: zci version [--satisfies <constraint>]

Prints the engine version -- just the number, for a script to read -- or with
--satisfies answers whether it satisfies a pub constraint such as ^1.0.0:
exit 0 satisfied, exit 1 not, exit 2 a bad constraint.

    --satisfies    Exit 0 when this engine satisfies the constraint, 1 when not.
-h, --help         Show this help.''';

const String hooksHelp =
    r'''Usage: zci hooks <install|uninstall|status|run> [options]

Installs the git hooks that run the same gates a merge needs:

  pre-commit  dart format and dart analyze over the staged Dart files, then
              manifest-check --profile <profile>
  pre-push    stacked-PR integrity: refuses a push that drops merge commits
              already on the remote branch (STACK_REBASE_OK=1 bypasses it)

Only hooks carrying the "# zci-hooks: managed by `zci hooks`" marker
are overwritten or removed, so a repo can adopt hooksman later without a
fight. Hooks are written to the directory git actually uses
(`git rev-parse --git-path hooks`, honouring core.hooksPath).

    --force      Overwrite a hook that zci does not manage.
    --profile    manifest-check profile the pre-commit hook runs.
                 [kernel (default), ecosystem-dart, ecosystem-flutter, federated-plugin, app]
-h, --help       ''';

const String fileLengthCheckHelp = r'''Usage: zci file-length-check [options]

Enforce a physical line-count ceiling on hand-written .dart files.

  --max-lines <int>     Ceiling (default 600). Exit 2 when < 1
                        or not an integer (fail closed).
  --roots <csv>         Comma-separated roots or globs, relative to the
                        repository root (default "lib").
                        A literal root that does not exist exits 2.
  --exclude <glob>      Extra glob patterns to skip (repeatable). The
                        generated-output excludes are always active and cannot
                        be removed.
  --allowlist <path>    Ratchet allowlist: one "<path> <baseline-lines>" per
                        line (comments with #). An entry that is stale, that
                        is now <= --max-lines, or whose file grew past the
                        baseline exits 1 — allowlists only shrink, never rot.
  --format <text|json>  Output (default text). Deterministic and sorted; no
                        timestamps or absolute paths.

Counting: POSIX wc -l strict — the count is the number of newline characters,
so a file without a trailing newline counts one line fewer than it has
visual lines.

Exit codes: 0 pass, 1 violation or allowlist problem, 2 config error or zero
non-excluded files matched (fail closed).

    --max-lines    The ceiling; fail closed when below 1 or not an integer.
                   (defaults to "600")
    --roots        Comma-separated roots or globs, relative to the repository root.
                   (defaults to "lib")
    --exclude      Extra glob patterns to skip; the generated-output excludes are always active.
    --allowlist    Ratchet allowlist (path + recorded baseline). Only shrinks.
    --format       Output format; deterministic, no timestamps or absolute paths.
                   [text (default), json]
-h, --help         ''';

const String proofCheckHelp = r'''Usage: zci proof-check [--app <path>]

Runs `zfa proof check --json` (the package chain) or, with --app, `zfa proof
check --app <path> --json` (consumer-app hygiene), validates a committed
.zfa/proof_allowlist.json (every entry needs reason+issue+expires), and exits
through the zfa ExitProtocol: 0 pass, 1 fail, and 2 on a usage error. The tool version is pinned by
the caller (zuraffa_codegen 8.0.0-dev.70 in the reusable workflows).

    --app     Audit the consumer application at <path> instead of the package chain.
-h, --help    ''';

const String statusHelp = r'''    --pid            The step process to probe.
    --phase          The phase name to echo back.
    --log            The step log; its mtime is the last output.
    --done           Units of work finished.
    --total          Units of work planned.
    --exit-code      The exit code, once the step has ended.
    --status-file    Print a status document `zci run` wrote, or a normalized ProgressEvent snapshot, instead of probing.
    --json           Print the snapshot as JSON.
-h, --help           ''';

const String runHelp =
    r'''    --status               Write the status document here.
    --log                  Write the command output here, flushed per write.
    --profile              Override the detected command profile.
    --cwd                  Working directory for the command.
    --heartbeat-seconds    How long silence must last before a heartbeat is written.
    --max-seconds          Stop the command after this long.
    --kill-after           How long after the stop to kill outright.
    --quiet                Do not echo the output.
    --json                 Print the final document.
-h, --help                 ''';

const String trainHelp =
    r'''    --version        The fleet target version, e.g. 8.0.0-dev.51.
    --version-for    A per-repo version, as <repo>=<version>. Repeatable.
    --root           Directory holding the checkouts. Default: ~/Developer, ~/releases.
    --log-dir        Where logs and the summary live.
    --registry       The registry the train dedupes against.
    --only           Comma-separated repo name prefixes.
    --skip           Forward --skip to each repo path.
    --dry-run        Print the plan, change nothing.
    --resume         Skip the repos already ok.
    --list           List the fleet and its kinds.
-h, --help           ''';

const String releaseAuditHelp =
    r'''    --root        Directory holding the checkouts. Default: cwd.
    --branch      The branch a clone gets. Default: each repo's origin/HEAD.
    --only        Comma-separated repo name prefixes.
    --skip        Comma-separated repo name prefixes outside the fleet.
    --no-fetch    Audit what is on disk.
    --json        Print the findings as JSON.
-h, --help        ''';

const String sweepProgressUsage =
    r'''usage: zci sweep-progress <measure-dir> [--json]''';
