# zuraffa_ci

Reproduce a repository's GitHub Actions **pull-request** CI locally: parse the
workflows, expand the job graph, run the same commands in the same working
directories, and report a per-job verdict with timings.

The fleet's CI is a queue we do not control. This answers the one question a
pushed commit cannot: *would this merge go green, and how long does that take?*

## Usage

```bash
# from a repository root
dart run zuraffa_ci:local_ci                 # every pull_request job except the sweeps
dart run zuraffa_ci:local_ci --dry-run       # the plan, with a cost hint per job
dart run zuraffa_ci:local_ci --list          # workflows and job ids
dart run zuraffa_ci:local_ci --job test --job analyze
dart run zuraffa_ci:local_ci --merge-with origin/master   # grade the merge result
dart run zuraffa_ci:local_ci --mutation      # the whole mutation chain, graded
dart run zuraffa_ci:local_ci --mutation --diff-only   # only the pushed range
dart run zuraffa_ci:local_ci --json          # machine-readable report
dart run zuraffa_ci:local_ci --optimal       # pick --parallel from this machine
dart run zuraffa_ci:local_ci --parallel 6    # run up to six jobs at once
dart run zuraffa_ci:local_ci --jobs 6        # alias of --parallel
dart run zuraffa_ci:local_ci --test-concurrency 2  # cap `dart test` / `flutter test`
dart run zuraffa_ci:local_ci --idle-timeout 5m     # kill a step silent for 5m
dart run zuraffa_ci:local_ci --step-timeout 45m    # hard ceiling per step
dart run zuraffa_ci:local_ci --min-free-mb 256     # abort below this free space
dart run zuraffa_ci:local_ci --allow-clean  # let `flutter clean` actually run
dart run zuraffa_ci:local_ci --timeout 1800  # kill any step past 30 minutes
```

Secrets reach a local run through the environment: `LOCAL_CI_SECRET_<NAME>`
(or a JSON map in `LOCAL_CI_SECRETS`) is `secrets.<NAME>`. An unset secret is
`''`, which makes a step whose `if:` depends on it a neutral
`SKIPPED-SECRET-UNSET`, never a `PARTIAL`. Every active secret is masked in
output as raw text, base64, URL-encoded and per line.

Each repo wraps it in `scripts/local_ci.sh`, so the adapter is one line and the
behaviour cannot drift per repository. The same entrypoint is installed as
`zci`:

```bash
zci workspace all --packages 'packages/*'    # format/analyze/test every package
zci workspace pub-get --parallel 4           # resolve every package, four at once
zci workspace pub:get -- --enforce-lockfile   # a scripts.yaml task, via sip_cli
zci manifest-check --profile ecosystem-dart  # the package manifest contract
zci publish-check --package zuraffa_ci --version 1.0.0 --wait-live
zci hooks install                            # pre-commit and pre-push
```

Exit codes: `0` pass, `1` a step failed, `2` configuration/usage error, `3`
inconclusive (every matching job was off-platform), `4` a step was killed by
the wrapper's idle watchdog.

## Development gate

This repository is gated by itself: `.github/workflows/ci.yml` runs the
analyze/test jobs through `scripts/local_ci.sh`, and a 100% mutation gate
(`mutation-scope.xml` + `mutation-weights.txt`, driven by
`zuraffa_mutation_gate`) covers every hand-written file under `lib/src/`.

```bash
./scripts/local_ci.sh                 # the same CI, locally
dart test -j 2                        # the suite (concurrency is capped on purpose)
dart run api_summary --check          # the public API matches the api.txt golden
dart run zuraffa_mutation_gate:zmutation_gate \
  --config mutation-scope.xml --weights mutation-weights.txt
```

Development needs **Dart 3.14+**: the committed `pubspec.lock` resolves
`xml 7` through the dev-only `zuraffa_mutation_gate` and `mutation_test`,
and that package's SDK floor is 3.14. `environment.sdk` is `^3.8.0`:
that is the floor of the dev toolchain this package is gated with
(`lints 6`), and every runtime dependency supports it; the lock is a dev
artifact and the dev toolchain is what needs the newer SDK.

## `zci manifest-check`

The package-manifest contract, per profile (`kernel`, `ecosystem-dart`,
`ecosystem-flutter`, `app`): version lockstep across workspace members,
Zorphy/`.g.dart` misuse, retired v7 symbols, `proof.v2` header skew, the
`zorphy_annotation >=3.8.0` floor, and committed `dependency_overrides`.

It also enforces the strict single-registry law, in every profile:

- `dual-host-drift` — a package that exists on `pub.zuzu.dev` must declare
  `publish_to: https://pub.zuzu.dev`, and a pub.dev-only package (`zorphy*`,
  `zuraffa*`, `dws_contract`, `dart_web_scraper`, `dws_testing`) must never
  target `pub.zuzu.dev`.
- `zuzu-override-of-pubdev-package` — no `dependency_overrides` entry and no
  `hosted: https://pub.zuzu.dev` dependency may target a pub.dev-only package.
- `reverse-registry-leakage` — a pub.dev package must not depend on a package
  hosted on `pub.zuzu.dev`.

The pub.zuzu.dev catalogue is offline by default: `--registry <file>` reads a
YAML list of package names (or a map with the list under `pub_zuzu_dev:` or
`packages:`), and
`--live` probes `https://pub.zuzu.dev/api/packages/<name>` instead. Inside a
scanned tree, a pubspec declaring `publish_to: https://pub.zuzu.dev` also counts
as catalogue knowledge.

The dual-host ruling (issue #25) exempts `dart_web_scraper`, `dws_contract`,
`dws_testing`, `zuraffa_browser_core`, `dart_curl` and `dart_curl_flutter` from
the publish side: they may declare `publish_to: https://pub.zuzu.dev`, but must
still consume `zorphy*`/`zuraffa*` from pub.dev.

## `zci janitor`

An account-level cleanup of an owner's Actions history, in one command. A
workflow's `concurrency: cancel-in-progress` only covers a ref somebody pushed
again, so a run left behind by a rebase, a force-push or a deleted branch keeps
its place in the queue and holds a runner slot — and every run record keeps its
artifacts, which is what eventually fills the small artifact quota. Measured on
this account: 53 repos, 3 stale runs to cancel, ~40,000 runs of history
(zuraffa 12,188, zuraffa_codegen 5,032, pi 3,728, zorphy 3,301), of which a
5,000 cap deleted 4,992. Both passes are planned and printed before anything is
touched: a cleanup nobody can review before it acts is a script, not a gate.

- **cancel** an `in_progress` / `queued` / `waiting` run whose own branch has a
  newer run **of the same workflow** — a scheduled janitor run on the default
  branch is not a supersession of another workflow's active run. The newest run
  of a workflow on a branch is never cancelled — it is the run somebody is
  waiting for.
- **delete** a `completed` run older than `--older-than` (default 30 days). The
  newest run of each branch stays whatever its age, so the head verdict is still
  readable, and a run that is not `completed` is never touched.

```bash
dart run zuraffa_ci:zci janitor --dry-run -v     # the exact plan, mutate nothing
dart run zuraffa_ci:zci janitor --yes            # apply it: cap 1000, cancels first
dart run zuraffa_ci:zci janitor --repos zuraffa_core --yes      # one repo
dart run zuraffa_ci:zci janitor --older-than 60 --cap 500 --json
dart run zuraffa_ci:zci janitor --concurrency 8 --rate-floor 800
```

Auth is `GITHUB_TOKEN`, else `gh auth token` — a run with neither exits 2 and
names both. Reads are one page of 100 runs per request (one paginated listing
per repo answers both passes), mutations run `--concurrency` at a time, and the
run stops before the next request once `X-RateLimit-Remaining` is at or below
`--rate-floor` (default 500), because that budget is shared with the release
train and spending the last of it blocks unrelated work for an hour. A rate
rejection backs off on its `retry-after`, capped at 60 seconds.

Every mutation prints one line, so a log is the audit trail:

```
cancel arrrrny/zuraffa#490 (feat/x, superseded by 491)
delete arrrrny/zuraffa#450 (CI Gate, 2026-09-15T08:00:00Z)
```

`--json` owns stdout (`cancelled`, `deleted`, `kept`, `failed`, `repos`,
`rateLimit`), and every human line goes to stderr. Exit codes: `0` clean, `1` a
cancel or delete failed, `2` usage (including a plan printed without `--yes`),
`3` the rate floor stopped the run early.

Each repo wraps it in `scripts/ci_queue_janitor.sh`, so the adapter is one line
and the behaviour cannot drift per repository.

## `zci coverage`

The 100% line-coverage gate, for any Dart package. `dart test --coverage` only
records the files a suite COMPILED, so a lib source no test imports is absent
from the report — and a gate that sums what it finds passes vacuously on exactly
the file nobody tested. A throwaway bootstrap importing every non-generated lib
source closes that hole, in a temp directory rather than in the checkout: the
tree is byte-identical afterwards, which a test asserts. Only the package's own
`lib/` is measured; the lcov also carries every pub-cache dependency and the test
files, and summing those measures nothing.

```bash
dart run zuraffa_ci:zci coverage                      # hold lib/ to 100%
dart run zuraffa_ci:zci coverage --min 95             # a lower floor
dart run zuraffa_ci:zci coverage --lcov coverage/lcov.info   # keep the report
dart run zuraffa_ci:zci coverage --exempt-file 'src/**/*.g.dart'
dart run zuraffa_ci:zci coverage --exempt-declaration '^\$'  # the default
dart run zuraffa_ci:zci coverage --json               # machine-readable report
```

The one exemption the fleet needed is generator-input vocabulary: zorphy's
`$`-prefixed archetypes are build-time input, their hand-written bodies never
run, and covering them would widen the public surface (zuraffa_core#94). So the
body of a top-level declaration whose name matches `--exempt-declaration`
(default `^\$`) is left out — narrowly (comments and strings are masked first, so
a `$` in documentation never matches), loudly (every exempted line is printed
with its declaration), and fail-closed (an unreadable source or an unbounded
range is an error, never a silent pass).

Every uncovered line is named with its file, and exit codes separate the cases:
`0` pass (or nothing to cover yet), `1` below `--min`, `2` usage, `3` the suite
itself failed — coverage of a red suite cannot be trusted.

Each repo wraps it in `scripts/check_coverage.sh`, so the adapter is one line and
the behaviour cannot drift per repository.

`--sdk auto` (the default) picks the runner: a package that declares Flutter runs
`flutter test -j N --coverage-path`, which writes lcov itself; a pure Dart
package keeps `dart test --coverage` plus `coverage:format_coverage`.
`--sdk dart|flutter` forces one.

## `zci hooks`

The git hooks that run the same gates a merge needs, installed into the
directory git actually uses (`git rev-parse --git-path hooks`, so
`core.hooksPath` is honoured):

```bash
zci hooks install          # write pre-commit and pre-push
zci hooks status           # managed / foreign / absent, per hook
zci hooks uninstall        # remove only the hooks zci wrote
```

- `pre-commit` formats and analyzes the staged Dart files, then runs
  `manifest-check` (`--profile`, default `kernel`).
- `pre-push` enforces stacked-PR integrity: a push that would drop merge
  commits already on the remote branch is refused, because the PRs they landed
  stay MERGED while their content never reaches the branch. `STACK_REBASE_OK=1`
  bypasses it for an intentional rebase.

Every hook carries a sentinel line; a hook without it is never overwritten
(`--force` excepted) or removed, so a repo can adopt `hooksman` later without a
fight.

## What it does not do

- It treats `actions/cache` and `Swatinem/rust-cache` as no-ops, and emulates
  checkout, the SDK setup actions (probing the local toolchain), and the two
  artifact actions. A step it had to skip is a `gap`, and a job carrying a gap
  is `PARTIAL` — never `PASS`.
- It does not supply contexts a local run has no source for (the event fields
  beyond the ones it can fill). `secrets.*` does resolve, from the environment
  (see above), and a step carrying an expression it still cannot resolve is
  skipped, with the expression named in the reason.
- It expands matrix `include` / `exclude`, cascades `defaults.run` from
  workflow to job to step, evaluates job- and step-level `if:`, and honours
  `continue-on-error`. An `if:` outside the supported subset is run and
  recorded as a gap rather than guessed.
- It runs repo-local composite actions (`uses: ./.github/actions/...`) and
  repo-local reusable workflows (`uses: ./.github/workflows/...`), with
  `inputs.*` and `github.action_path` bound. A caller's `strategy.matrix`
  multiplies the inlined jobs, and its `secrets:` mapping (or
  `secrets: inherit`) decides what the callee may read: no `secrets:` means
  none, exactly as on GitHub. Nesting is capped at 5: a cycle or a deeper
  chain exits `2`. Remote actions and workflows are never fetched.
- A job-level `concurrency.group` is honoured inside one run: two jobs that
  expand to the same group never run at once. Workflow-level `concurrency:`
  is a no-op locally, where there is no competing run to queue against.
- It runs jobs in dependency order. `--parallel N` (or `--jobs N`) runs up to N
  at once, and `--optimal` derives N from the machine (one job per core, one
  core left free, capped by memory at an assumed 2 GB per job and divided by
  `--test-concurrency`). Each concurrent job gets its own `git worktree`,
  because the mutation shards each write `shard-config.xml` and `shard-out/`
  beside themselves: without the separation shard 3 would sweep shard 7's
  partition and the union check would still pass, with the wrong numbers. A
  parallel run needs a committed tree, since a worktree is checked out at
  `HEAD`.
- Every step runs in its own process group. A step that emits no output for
  `--idle-timeout` (default 15m) is killed group-wide and the run exits `4`
  (`INCONCLUSIVE_HUNG`), so no `flutter_tester` / `dartvm` child survives it.
  `--step-timeout` (default 45m, the old `--timeout`) is the hard ceiling and
  fails the job. The run also aborts with exit `4` when the volume has less
  than `--min-free-mb` free.
- A standalone `flutter clean` / `dart pub cache clean` line is skipped (the
  cache belongs to the host) with a `SKIPPED-DESTRUCTIVE-CACHE-CMD` line; the
  rest of the step still runs and the job is not downgraded. `--allow-clean`
  runs it.

## Verdicts

| verdict | meaning |
|---|---|
| `PASS` | every runnable step exited 0 |
| `FAIL` | a step exited non-zero; the job stopped there and the plan stopped with it |
| `PARTIAL` | the job finished, but a step could not be reproduced locally (named in the notes) |
| `SKIPPED` | every step was skipped (an `if:` that is false, or only setup steps) |
| `INCONCLUSIVE-OFF-PLATFORM` | `runs-on:` targets another OS, so nothing was run or graded; exit `3` when every matching job is off-platform |
| `INCONCLUSIVE-HUNG` | a step stopped emitting output and was killed with its process group; the run exits `4` |
