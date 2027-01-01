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
dart run zuraffa_ci:local_ci --mutation --allow-local-full  # explicit operator full run
dart run zuraffa_ci:local_ci --json          # machine-readable report
dart run zuraffa_ci:local_ci --optimal       # pick --parallel from this machine
dart run zuraffa_ci:local_ci --parallel 6    # run up to six jobs at once
dart run zuraffa_ci:local_ci --jobs 6        # alias of --parallel
dart run zuraffa_ci:local_ci --test-concurrency 2  # cap `dart test` / `flutter test`
dart run zuraffa_ci:local_ci --idle-timeout 5m     # kill a step silent and CPU-flat for 5m
dart run zuraffa_ci:local_ci --step-timeout 45m    # hard ceiling per step
dart run zuraffa_ci:local_ci --min-free-mb 256     # abort below this free space
dart run zuraffa_ci:local_ci --allow-clean  # let `flutter clean` actually run
dart run zuraffa_ci:local_ci --timeout 1800  # kill any step past 30 minutes
dart run zuraffa_ci:local_ci --version   # print the engine version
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
zci manifest-check --profile federated-plugin  # the federated plugin contract
zci publish-check --package zuraffa_ci --version 1.0.0 --wait-live
zci hooks install                            # pre-commit and pre-push
zci app-gate                                # the strict v8 app gate, one command
zci init --profile app --ref <sha>           # scaffold a gated repository
zci api-golden check                        # grade api.txt by the contract, not the resolved graph
zci release-audit                           # every published version must live on its branch
zci deps check                              # every zuraffa_* caret IS the registry's latest
zci deps latest --dry-run                   # plan the caret bump; drop --dry-run to apply
zci zorphy regen --dry-run                  # plan the *.zorphy.dart class regen in this package
zci run --status /tmp/zci-run.json --log /tmp/zci-run.log -- dart test -j 2
zci status --status-file /tmp/zci-run.json    # inspect a zci run status document
zci version --satisfies '^1.0.0'             # does this engine meet the pin? (0/1)
```

For fleet-wide adoption and AI-agent progress tracking rules (`zci run`,
`zci status`, `zci sweep-progress`, `--progress` / `--progress-file`,
`zci_engine.sh`, and exit/timeout contracts), see
[`doc/local-ci-agent-guidelines.md`](doc/local-ci-agent-guidelines.md).

The engine names itself. `zci version` prints its version, every run opens
with `zci <version>` (the `--json` report carries it as `engine`), and
`ZCI_MIN_VERSION=<version>` makes the engine refuse to run (exit `2`) when it
is older than the workflow requires, naming the activation remedy. An adapter
that runs a globally activated engine sources `scripts/zci_engine.sh` (which
`zci init` scaffolds) and calls `zci_engine_guard` first: it activates
`ZURAFFA_CI_VERSION` (default `^1.0.0`) when the activated engine does not
satisfy the pin, and fails with the remedy instead of running a stranger.

Exit codes: `0` pass, `1` a step failed, `2` configuration/usage error, `3`
inconclusive (an off-platform run's only failures were calibration: a coverage
floor for another OS or a per-test timeout; a plan where every job targets
another OS runs off-platform automatically), `4` a step was killed by the
wrapper's idle watchdog.

## `zci sweep-progress`, `status` and `train`

Three operational tools, one shape: injected seams, `--json` where a report is
read, and an exit code from the repository's own convention.

```bash
zci sweep-progress ~/sweep-logs/measure/zuraffa_core/mutation-scope
zci status --pid $(pgrep -f "dart test") --phase suite --log step.log --json
zci train --version 8.0.0-dev.51 --skip --dry-run
zci train --list
```

`zci sweep-progress` reads a sharded `mutation_test` sweep: a **live** shard's log
carries `Total [(cur/max)]`, a **finished** shard's numbers live in
`shard-out-<n>/mutation-test-report.md` (its log ends on `(571) ~0s`, with no
counter at all). Reading only the live shape made a finished shard vanish from
both sides of the total — `2101/2908` read `1696/2337` the moment a shard
completed. The report is the authority, so the total only grows.

`zci status` answers the question an operator asks a long step, in one call:
alive, phase, elapsed, cpu, last-output age, ETA, and a verdict —
`alive-progressing` (output inside the heartbeat), `alive-quiet` (silent, CPU
still advancing), `suspected-hang` (silent, no CPU), `done`, `failed`. A missing
log is a null age, never evidence of progress.

`zci train` releases the fleet: discovery and dependency tiers, release-kind
classification, one version across a federated repo's members (with their
intra-repo constraints), registry dedupe, a resolvability wait so a dependent
publish does not fail on a stale solve, workspace publish rounds where "already
exists" is success, tag assertion on the remote, and a resumable summary. It
never touches an own-line repo (`zorphy`), the tooling (`zuraffa_ci`,
`zuraffa_mutation_gate`), a private package, an editor extension or a scratch
checkout, and every one of those is printed with its reason.

## Development gate

This repository is gated by itself: `.github/workflows/ci.yml` runs the
analyze/test jobs through `scripts/local_ci.sh`, and a 100% mutation gate
(`mutation-scope.xml` + `mutation-weights.txt`, driven by
`zuraffa_mutation_gate`) covers every hand-written file under `lib/src/`.

```bash
./scripts/local_ci.sh                 # the same CI, locally (mutation is changed-scope)
dart test -j 2                        # the suite (concurrency is capped on purpose)
dart run zuraffa_ci:api_summary --check  # the public API matches the api.txt golden
# the full mutation sweep is hosted-only (the certification caller);
# a local sweep is a changed slice:
dart run zuraffa_mutation_gate:zmutation_gate --changed-only
```

Requires **Dart 3.14+**: `environment.sdk` is `^3.14.0` (matching the
committed `pubspec.lock`, `xml 7`, and the temporarily vendored `api_summary`
under `lib/api_summary/` carrying the `dart-lang/tools#3009` patch until
upstream publishes; run `dart run zuraffa_ci:api_summary --check`).

## `zci manifest-check`

The package-manifest contract, per profile (`kernel`, `ecosystem-dart`,
`ecosystem-flutter`, `federated-plugin`, `app`): version lockstep across
workspace members, Zorphy/`.g.dart` misuse, retired v7 symbols, `proof.v2`
header skew, the `zorphy_annotation >=3.8.0` floor, and committed
`dependency_overrides`.

A `pubspec_overrides.yaml` that git does not track (untracked or git-ignored)
is a machine-local resolution aid and is skipped; a committed or staged one is
still held to the `dependency_overrides` ban and the registry law.

`--profile federated-plugin` adds the federated contract: every
`flutter.plugin.platforms.<os>.default_package` endorsement names a real
package and every platform package is endorsed, the app-facing package, its
`*_platform_interface` and its OS implementations share one version, the
platform interface depends on `zuraffa_core` only (no Flutter widgets), and
both barrels carry an `api.txt` golden and a test referencing
`ZfaPlatformConformanceSuite` (zuraffa_core#362).

`--profile app` is the strict v8 app profile: on top of the app exemptions it
rejects the legacy v7 dependencies (`go_router`, `get_it`, `provider`,
`hive_ce_generator`, `json_serializable`, `zuraffa_inappwebview`) in either
dependency section, and private `package:zuraffa/src/` /
`package:zuraffa_core/src/` imports.

It also enforces the strict single-registry law, in every profile:

- `dual-host-drift` — a package that exists on `pub.zuzu.dev` must declare
  `publish_to: https://pub.zuzu.dev`, and a pub.dev-only package (`zorphy*`,
  `zuraffa*`) must never target `pub.zuzu.dev`.
- `zuzu-override-of-pubdev-package` — a dependency on a pub.dev-only package
  must not be hosted on `pub.zuzu.dev`; a `dependency_overrides` entry is
  judged by the host it resolves through, so a `path:`/`git:`/bare override
  (which cannot reach the registry) is lawful, while a `pub.zuzu.dev`-hosted
  override is a violation.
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

## `zci file-length-check`

The strict 600-LOC ceiling on every hand-written `.dart` file (issue #202),
with a ratchet allowlist for staged adoption. A deterministic physical
line-count scan — POSIX `wc -l` strict, i.e. the count is the number of
newline characters, so a file without a trailing newline counts one line
fewer than it has visual lines.

```
zci file-length-check [--max-lines N] [--roots csv] [--exclude glob ...]
                      [--allowlist path] [--format text|json]
```

- `--max-lines <int>` — the ceiling, default `600`. Exit `2` when `< 1` or
  not an integer (fail closed).
- `--roots <csv>` — roots or globs relative to the repository root, default
  `lib` (e.g. `lib,packages/*/lib`). A literal root that does not exist
  exits `2`. A single file root is accepted.
- `--exclude <glob>` — extra globs to skip (repeatable). The generated-output
  excludes are **always** active and cannot be removed: `**/*.g.dart`,
  `**/*.zorphy.dart`, `**/*.zorphy2.dart`, `**/*.g.theme.dart`,
  `**/*.freezed.dart`, `**/oss_licenses.dart`. Nothing hand-written is
  silently excluded.
- `--allowlist <path>` — a ratchet allowlist, one `<path> <baseline-lines>`
  per line (paths relative to the repository root, forward slashes; `#`
  comments and blank lines ignored). It only ever shrinks: an entry that is
  stale (file gone), that is now `<= --max-lines` (the file no longer needs
  it — prune it), or whose file grew past its recorded baseline, all exit
  `1`. A file over the ceiling that is allowlisted within its baseline passes.
- `--format text|json` — deterministic, sorted output with no timestamps or
  absolute paths (paths are repository-relative).

Exit codes: `0` pass, `1` a file exceeds the ceiling or the allowlist is
stale/shrunk/over-baseline, `2` a config error or zero non-excluded files
matched (fails closed — never a silent pass).

The reusable workflows expose the gate as an optional `max-file-lines` input
(default `600`, `0` opts the step out) — see
[Reusable workflows](#reusable-workflows).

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

- **cancel** an `in_progress` / `queued` / `waiting` run when its own branch has
  a newer run **of the same workflow** (a scheduled janitor run on the default
  branch is not a supersession of another workflow's active run), when the run
  belongs to a pull request that is no longer open, or when it is older than
  `--max-age-hours` (default 0 = off). The newest run of a workflow on a branch
  is kept unless the pull-request or age rule applies.
- a cancel GitHub refuses as already gone or never queued (HTTP 404/409), and a
  delete of a run already gone (404), count as **skipped**, not failed.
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

`--json` owns stdout (`cancelled`, `deleted`, `skipped`, `kept`, `failed`,
`repos`, `rateLimit`), and every human line goes to stderr. Exit codes: `0` clean, `1` a
cancel or delete failed, `2` usage (including a plan printed without `--yes`),
`3` the rate floor stopped the run early.

Each repo wraps it in `scripts/ci_queue_janitor.sh`, so the adapter is one line
and the behaviour cannot drift per repository.

## `zci coverage`

The 100% line-coverage gate, for any Dart package. `dart test --coverage` only
records the files a suite COMPILED, so a lib source no test imports is absent
from the report — and a gate that sums what it finds passes vacuously on exactly
the file nobody tested. A throwaway bootstrap importing every non-generated lib
source the exemption policy does not drop closes that hole, in a temp directory
rather than in the checkout: the tree is byte-identical afterwards, which a test
asserts. Only the package's own `lib/` is measured; the lcov also carries every
pub-cache dependency and the test files, and summing those measures nothing.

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

`--runner auto` (the default) runs `flutter test --coverage` when the package
declares Flutter, else `dart test --coverage`; `--runner dart|flutter` forces
one. `--sdk` is the older name for the same choice: the two flags cannot
disagree, and a conflicting pair is a usage error (exit 2). The bootstrap stays
outside the checkout in both cases, and the lcov
`flutter test` writes into the checkout is moved to the workdir and its
directory removed. `--exempt-marker <text>` drops a whole file whose source
contains a generator header such as `// GENERATED BY zuraffa_codegen`.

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

## `zci app-gate`

The strict v8 app gate as one deterministic command. Each gate runs in order and
the first failure stops the chain:

1. `dart format --set-exit-if-changed .`
2. `dart analyze --fatal-infos`
3. `zci manifest-check --profile app`
4. `zfa audit`
5. `zfa tdd verify --branch`
6. `zfa proof check --app .` — the ZFA020 release X-Ray leak check: an
   `ext.zuraffa.*` registration or X-Ray diagnostic field outside the generated
   seam's `assert` guard fails here
7. `zci coverage` — Flutter-aware, exempting `^\$`, `*.zorphy.dart` and
   `// GENERATED BY zuraffa_codegen`
8. the headless `XrayTestClient` E2E (`dart test test/xray`), when the app
   emitted that suite
9. `zfa test --matrix`, only with `--matrix`
10. `zmutation_gate --auto-scope --changed-only`

```bash
zci app-gate                          # the whole chain
zci app-gate --skip mutation --matrix  # skip the sweep, add the matrix
zci app-gate --coverage-min 95
```

## `zci init`

Scaffolds the smallest gated repository for one profile
(`kernel`, `ecosystem-dart`, `ecosystem-flutter`, `federated-plugin`, `app`):

- `.github/workflows/ci.yml` — a caller of the matching reusable workflow,
  pinned to `--ref` (or `ZCI_WORKFLOW_REF`; there is no moving-branch
  default), triggered by `pull_request` and the `--default-branch` push (the
  post-merge certification of the cumulative HEAD), with one ref-scoped
  concurrency group and `cancel-in-progress: true` so the newest run wins.
  A release/publish workflow is the opposite case and is never made
  cancelable.
- `scripts/local_ci.sh` and `scripts/zci_engine.sh` — the local gate adapter
  and the activation contract it sources.
- `hooks/pre_commit.sh`, `hooks/pre_push.sh`, `scripts/install_hooks.sh` —
  hooksman hook sources: staged format/analyze plus the manifest contract, and
  the stacked-PR integrity guard before a push.
- with `--mutation`, the hosted mutation callers are scaffolded too:
  `.github/workflows/mutation.yml` (the PR changed slice, via the shared
  `reusable-mutation.yml`) and
  `.github/workflows/mutation-certification.yml` (post-merge on the
  default-branch push plus the daily backstop, via the shared
  `reusable-certification.yml`). `--mutation-ref` pins both shared workflows;
  it is required with `--mutation` and there is no moving-branch default. The
  shared workflow owns the skip/run decision: it skips only on a successful,
  complete, full-scope aggregate grade for the exact HEAD less than 24 hours
  old. `zmutation_gate init --no-workflow` still writes the scope manifest and
  weights.

```bash
zci init --profile kernel --ref v1.0.0
zci init --profile app --dir ~/code/my_app --ref <sha> --mutation --mutation-ref <tag>
zci init --profile federated-plugin --dry-run --default-branch main
```

An existing file is refused unless `--force`.

## Hosted CI and the local scope

Hosted Actions is the certification path; a local run is a fast, changed-scope
pre-check.

- `zci` refuses a full-scope mutation sweep (a shard fan-out or a full
  manifest run) before it starts. Pass `--allow-local-full` only for an
  explicit operator-requested run; automation never does.
- A changed slice needs no flag: `--changed-only`, `--changed-since` and the
  app-gate mutation step run unchanged. `--diff-only` changes what the
  workflow sees (`github.base_ref` empty), so a workflow that branches on it
  emits the changed command.
- A private repository whose Actions is unavailable (CI parked on
  `workflow_dispatch`) still runs its parked workflows locally as a stopgap,
  with an explicit `MIGRATION-BLOCKED` notice. A full-scope mutation sweep is
  refused there: it is not the fallback for hosted certification.

## `zci api-golden`

Grades a committed `api.txt` golden by the API contract it records instead of
the resolved dependency graph it embeds. `api_summary` opens the golden with
the package's `environment:` and `dependencies:` blocks and annotates
cross-package types with the version a dependency resolved to (` (^3.9.1)`);
a family version bump rewrites those lines while moving no declaration, so a
raw compare reddens every consumer's api job for pure noise.

```bash
zci api-golden check                 # normalized compare: versions are invisible
zci api-golden check --strict        # raw compare: the resolved graph pinned too
zci api-golden check --package-path packages/foo
zci api-golden write                 # regenerate the committed api.txt
```

`check` regenerates the golden into a temp file (`api_summary --output`) and
compares it against the committed `api.txt` after normalization: the
`environment:`/`dependencies:` blocks are dropped and every ` (^<version>)`
annotation becomes one placeholder. A renamed, added, removed or retyped
declaration still fails, with the isolated `-`/`+` lines printed. `--strict`
skips the normalization, so a version-only diff is a declared choice to pin the
resolved graph rather than a blind truncation. There is no
`--allow-non-public-types`: `api_summary` accepts it only with `--check`, and
the generation path here runs no type-exposure validation to waive.

Exit codes: `0` the golden matches, `1` the golden differs or `api_summary`
failed, `2` usage.

## `zci release-audit`

A release is not finished when the registry has the artifact: the version must
also live on the branch a clone gets. `zuraffa_ci` 1.3.0 shipped from a release
commit that sat on no remote branch, and the registry gate could not see it.
`release-audit` joins the three facts that only mean something together:

| fact | source |
| --- | --- |
| the version the branch claims | `origin/<branch>:pubspec.yaml`, or a federated repo's first publishable `packages/*` member |
| whether any registry has it | `/api/packages/<name>` on pub.zuzu.dev and pub.dev |
| whether the release commit is on the branch | `git merge-base --is-ancestor v<version> origin/<branch>` (or `HEAD` when untagged) |

```bash
zci release-audit                      # every zuraffa*/zorphy* checkout under the cwd
zci release-audit --root ~/Developer   # the fleet root
zci release-audit --only zuraffa --skip zuraffa_old --json
zci release-audit --branch master --no-fetch
```

The audited branch is each repository's `origin/HEAD` (the branch a clone
gets), or `--branch`. Verdicts: `ok`, `offBranch` (the registry has the
version, but the release commit is on no remote branch), `unpublished`,
`notAPackage` and `unreadable`. A registry that cannot be asked (transport
error, timeout, non-404 failure) is `unreadable`, never a false
`unpublished`.

Exit codes: `0` every audited version is on its branch, `1` a real
disagreement, `2` configuration or usage error (including a `--root` that
does not exist).

## `zci deps`

The zuraffa fleet shares one dev-prerelease line (`8.0.0-dev.N`, one or two
releases a day) and most fleet packages gitignore their root `pubspec.lock`. A
caret over a prerelease admits every later `dev.N`, so a consumer declaring
`zuraffa_core: ^8.0.0-dev.51` resolves to whichever kernel published last on a
fresh checkout, and the fleet's stale carets make "which kernel did this PR
test against" a matter of timing. `zci deps` turns "references the latest"
into a verified invariant (#429).

```bash
zci deps check                              # exit 0 = every zuraffa_* caret IS the latest
zci deps check --json                       # {"stale":bool,"findings":[{package,current,latest}]}
zci deps latest --dry-run                   # the plan, exit 1 when something would change
zci deps latest                             # rewrite the stale carets (idempotent)
zci deps check --package zuraffa_core       # one package only (repeatable)
zci deps check --registry https://pub.zuzu.dev
```

- Both modes read `dependencies` and `dev_dependencies` for every `zuraffa` /
  `zuraffa_*` key; nothing else in the file is touched.
- `check` exits `0` when every caret equals the registry's latest, `1` naming
  each `package current -> latest`, `2` on a usage or registry error.
- `latest` rewrites only the `^<version>` token on each stale line, so
  comments and key order survive byte for byte. A hand pin (`8.0.0-dev.72`,
  a range, a `path:` block) is reported with `not a caret; rewrite it by
  hand` and left alone; the carets are still brought to latest and the exit
  code stays `1` so the sweep knows a human has a decision to make.
- A dev-line caret follows `dev.N` only: the registry's latest is adopted
  when it shares the declared `[major, minor, patch]` core and its
  prerelease-ness, so a repo on `8.0.0-dev` never jumps to a stable or
  another prerelease line.
- `--registry` defaults to `PUB_HOSTED_URL` when set, pub.dev otherwise, the
  same resolution `zci train` uses.

Consumers adopt the gate by flipping `enforce-latest: true` in their
`reusable-dart.yml` caller (see below); a scheduled `zci deps latest` sweep
over the fleet opens the bump PRs, so a same-day kernel publish is followed
within minutes instead of reddening the next fresh checkout.

## Reusable workflows

Four `workflow_call` providers ship in `.github/workflows/`, each with explicit
minimal `permissions:` (contents: read) and SHA-pinned actions:

| workflow | lane |
|---|---|
| `reusable-dart.yml` | pure-Dart packages: analyze, format, manifest-check, the 600-LOC `file-length-check` gate, test |
| `reusable-flutter.yml` | Flutter packages: flutter analyze, format, manifest-check, the 600-LOC gate, flutter test |
| `reusable-federated-plugin.yml` | the federated manifest profile, the 600-LOC gate, plus `workspace all` |
| `reusable-zuraffa-app.yml` | the v8 app: a headless Linux pure-Dart PR lane and a macOS Flutter/FFI/X-Ray UI/golden lane |

### Caller snippet and rollout

Enable the gate from any caller by calling the reusable workflow and passing
`max-file-lines` (default `600`; `0` opts the step out explicitly):

```yaml
jobs:
  gate:
    uses: arrrrny/zuraffa_ci/.github/workflows/reusable-dart.yml@<sha>
    with:
      manifest-profile: ecosystem-dart
      # On the fleet's dev train: fail the analyze job when a zuraffa_* caret
      # is not the registry's latest (`zci deps check`, #429). Default false.
      enforce-latest: true
      max-file-lines: 600
```

Roll it out across every `zuraffa*` repo and `zorphy`. For a repo still
splitting oversized files (e.g. `zuraffa_ui`'s 35), adopt with a ratchet
allowlist that records each oversized file's current line count, and let it
only shrink: as a file is split below the ceiling, remove its entry — the
gate fails on any entry that goes stale, drops to `<= --max-lines`, or grows
past its baseline, so the allowlist can never rot. The allowlist format is
one `<path> <baseline-lines>` per line, relative to the repo root.

`test/reusable_workflows_test.dart` pins each one: `workflow_call`-only
trigger, least-privilege permissions, a 40-hex commit pin on every
third-party action, and the caller expansion into runnable jobs.

A generated caller is often nothing but one pinned call. `local_ci` resolves
those before planning: every job-level `uses: owner/repo/.github/workflows/
<file>@<ref>` under `.github/workflows` is fetched at exactly that ref (the raw
file first; the contents API with a GitHub token for a private repository),
nested calls are followed, and the called jobs are inlined like a repo-local
call. A reference that cannot be fetched is kept as a skipped job and named,
and the empty-plan error lists every skipped job and still points at
`--job` / `--workflow` for slicing the plan.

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
  reusable workflows, repo-local (`uses: ./.github/workflows/...`) or remote
  and pinned (`uses: owner/repo/.github/workflows/<file>@<ref>`), with
  `inputs.*` and `github.action_path` bound. A remote call is fetched at its
  pinned ref before the plan is built; an unfetchable one is kept as a skipped
  job and named in the plan and the empty-plan error. A caller's
  `strategy.matrix` multiplies the inlined jobs, and its `secrets:` mapping
  (or `secrets: inherit`) decides what the callee may read: no `secrets:`
  means none, exactly as on GitHub. Nesting is capped at 5: a cycle or a
  deeper chain exits `2`. Remote actions are never fetched.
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
- Every step runs in its own process group. A step that emits no output and
  advances no CPU for `--idle-timeout` (default 15m) is killed group-wide and
  the run exits `4` (`INCONCLUSIVE_HUNG`), so no `flutter_tester` / `dartvm`
  child survives it. The heartbeat's CPU sample counts as activity: a long
  silent suite that keeps working is not killed as idle.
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
| `INCONCLUSIVE-OFF-PLATFORM` | `runs-on:` targets another OS, so nothing was run or graded (exit `3` when every matching job is off-platform); or the job ran under `--run-off-platform` and its only failures were calibration — a coverage floor for another OS, or a per-test timeout (exit `3`, with the calibrated platform in the notes) |
| `INCONCLUSIVE-HUNG` | a step stopped emitting output and was killed with its process group; the run exits `4` |
