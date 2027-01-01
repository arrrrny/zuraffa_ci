# Chore Implementation: `zci deps` follow-latest gate + `enforce-latest` workflow input

- **Slug**: deps-follow-latest
- **Implemented**: 2027-01-01
- **Assessment**: ./assessment.md
- **Issue**: https://github.com/arrrrny/zuraffa_ci/issues/429
- **Status**: applied

## Summary

Added `zci deps check|latest` (the fleet's follow-latest dependency gate) and an
`enforce-latest` input on `reusable-dart.yml`, so "every `zuraffa*` repo references
the latest published fleet version" becomes a verified invariant instead of a
convention. Nothing is hand-pinned: the carets stay dynamic, and the gate proves
they equal the registry's latest.

## Changes

| File | Change | Notes |
|------|--------|-------|
| `lib/src/deps.dart` | added | `parseFleetDependencies`, `handPinnedFleetEntries`, `latestOnLine`, `rewriteFleetCarets`, `defaultRegistry`, the `Deps` command (`check`, `latest`, `run`), `depsHelp`. No new dependency: `http`, `yaml`, `pub_semver`, `args`, `path` were already in the floor. |
| `lib/src/cli.dart` | modified | `case 'deps':` dispatch with `close()` in `finally` (the `ManifestCheck` pattern). |
| `lib/src/cli/options.dart` | modified | `deps` row in `_subcommandsHelp`. |
| `lib/zuraffa_ci.dart` | modified | `export 'src/deps.dart' show Deps, FleetDependency, parseFleetDependencies, depsHelp;` |
| `lib/src/version.dart`, `pubspec.yaml` | modified | `1.5.14` → `1.5.15`. |
| `.github/workflows/reusable-dart.yml` | modified | boolean input `enforce-latest` (default `false`); analyze job step `deps check (fleet carets at latest)` gated on the dual-form `== true \|\| == 'true'`, after `dart pub get`, before `dart analyze`. |
| `test/deps_test.dart` | added | 26 tests: parser (carets only, line index, non-fleet/path/git/exact ignored, name-prefix guard, multi-line block), `check` (0/1/2, `--package`, 404), `latest` (idempotent rewrite preserving comments and key order, `--dry-run` writes nothing, at-latest 0, `--package`, hand pin reported and never rewritten), registry (500, no `latest.version`, non-semver, `PUB_HOSTED_URL` default, flag wins, non-http 2), `run` (no subcommand 2, `--help` 0, check 0, latest --dry-run 1, `--json` documents). |
| `test/reusable_workflows_test.dart` | modified | 3 tests pin the input (boolean, default false), the gated step and its position between `pub get` and `analyze`. |
| `test/help_text_test.dart` | modified | root `--help` block gains the `deps` row; `deps --help` pinned to `depsHelp`. |
| `api.txt` | regenerated | carries `Deps`, `FleetDependency`, `parseFleetDependencies`, `depsHelp`, 1.5.15. |
| `mutation-scope.xml` | modified | `lib/src/deps.dart` added to the 100% scope. |
| `README.md` | modified | two Usage lines, a `## zci deps` section, `enforce-latest` in the caller snippet. |
| `AGENTS.md` | modified | subcommand row. |
| `CHANGELOG.md` | modified | `## 1.5.15` → `### Added`. |

## Design decisions (what the tests pin)

- **Only plain `^<version>` carets are parsed and rewritten.** An exact pin
  (`8.0.0-dev.72`), a range, a `path:` or `git:` block is a hand decision:
  `deps latest` reports it (`not a caret; rewrite it by hand`), still brings
  the carets to latest, and exits `1` so the sweep knows a human has to act.
- **A dev-line caret follows `dev.N` only.** `latestOnLine` adopts the
  registry's latest solely when it shares the declared `[major, minor, patch]`
  core and prerelease-ness; a repo on `8.0.0-dev` never jumps to a stable or
  another prerelease line.
- **The rewrite is line-scoped.** `rewriteFleetCarets` edits only the
  `^<version>` token on the exact lines the parser found, so comments, key
  order and non-fleet entries survive byte for byte (running twice is
  byte-identical).
- **Registry resolution matches `zci train`:** `--registry` flag wins;
  otherwise `PUB_HOSTED_URL`; otherwise `https://pub.dev`.
- **Exit codes follow the package contract:** `0` current / applied, `1` stale
  or would-change or hand-pin present, `2` usage or registry error.
- **`enforce-latest` defaults to `false`** so every existing caller stays
  byte-identical; the gate uses the dual-form `if:` the coverage artifact gate
  already uses (real GitHub compares the boolean, the local plan stringifies).

## Verification (evidence recorded 2027-01-01)

- `dart analyze --fatal-infos` → `No issues found!`
- `dart format --set-exit-if-changed .` → `Formatted 212 files (0 changed)`, exit 0
- `dart test -j 2` (full suite) → 2323/2324 after the feature; the one failure
  (`mutation_scope_inventory_test`: weights table must list every scoped file)
  was fixed by adding the `lib/src/deps.dart 92` row plus its 92-line / 57-span
  census; the inventory suite then passed 6/6.
- `dart run zuraffa_ci:api_summary --check` → exit 0 after regenerating `api.txt`.
- `zmutation_gate --measure-weights` on `lib/src/deps.dart` → **92 mutants**.
- Graded sweep on `lib/src/deps.dart` → see PR body (the gate refuses a dirty
  tree, so it runs on the committed tree).

## Original verification plan

See the PR body for the recorded command output. Commands run:

- `dart analyze --fatal-infos` → `No issues found!`
- `dart format --set-exit-if-changed .` → `0 changed`
- `dart test -j 2` (full suite) → see PR body
- `dart run zuraffa_ci:api_summary --check` → passes after regeneration
- `dart run zuraffa_ci:zci deps check` on this repo itself (`zuraffa_mutation_gate`,
  `zuraffa_mutation_test` are the fleet deps here) → see PR body

## Deviations from Assessment

- `FleetDependency` has no `isCaret` field: the parser returns carets only,
  and `handPinnedFleetEntries` is the separate scanner for hand pins. The
  assessment described the parser as returning both shapes with a flag; one
  scanner per shape is simpler and keeps the rewrite's input unambiguous.
- The `check` 404 line reads `zuraffa_core is not on the registry` (a distinct
  message from a generic non-200) so the remedy is obvious in the log.

## Follow-ups

- Release-train hook (`zuraffa/scripts/release_train.sh` → kick a fleet
  `zci deps latest` sweep after the last stop) and the scheduled sweep
  workflow. `Depends on:` this release (`1.5.15`).
- Consumers adopt by flipping `enforce-latest: true` after `1.5.15` publishes.
- The mutation sweep on `lib/src/deps.dart` runs in the nightly hosted gate
  (AGENTS.md: a file enters the scope only when its sweep is clean; the local
  full-scope run is refused by design).

## Mutation gate (the 100% proof)

First targeted sweep (`deps.dart` × `test/deps_test.dart`): 92 mutants, 6 survived.
Each survivor closed at its cause:

| survivor | cause | fix |
|---|---|---|
| `latestOnLine` `minor ==` → `\|\|` | no minor-only-differs case | test: `8.1.0-dev` stays on the `8.0.0-dev` line |
| `_ownsClient = client == null` | owned-client close never asserted | `_ClosableClient` test: caller's client survives `close()` |
| hand-pin scan `--package` filter | excluded pin never exercised | test: excluded hand pin is not reported |
| `run()` `--help \|\| -h \|\| isEmpty` | `-h` never invoked | test: `-h` prints help, exit 0 |
| `check()` count filter `packages == null` | `packages: []` never passed directly | test: `check(packages: [])` counts all |
| `run()` count filter, 1 selected | negated filter counts the same number | test: two selected + one excluded (2 vs 1) |
| `isFleetPackage` `name != 'zuraffa'` | dead helper, never called | removed (no callers, not exported) |
| parser top-level `&&` guard | equivalent mutant (`dependencies:` consumed above) | collapsed the section tracking into one `key` test |

Final sweep: **92 killed / 0 survived, `mutation_gate: pass`.**

### After the pool's review-fix round (#430, merged as `c0e1aca`)

The pool pushed two review-fix commits onto the PR branch (`3fbe5ca`,
`4112fb6`): a `_fleetBlockKey` scanner that reports a fleet key with a
nested `path:`/`git:` block as a hand pin, and a fail-closed `--package`
no-match guard (exit `2`). `lib/src/deps.dart` grew from **92 to 107
mutants**, so the census was re-measured
(`zmutation_gate --measure-weights`, `cdc16de`) and the graded sweep
re-run on the pool-fixed tree: **106 killed / 1 survived**.

| survivor | cause | fix |
|---|---|---|
| `handPinnedFleetEntries` block loop `nextIndent <= indent` → `==` | no test had a block body followed directly by a *less*-indented top-level key (the `==` mutant swallowed `dev_dependencies:` into the pin's `declared`) | test: `git:` block then `dev_dependencies:` with no blank line; `declared` pinned exactly |

Kill proven by hand-applied mutant (red under `==`, green on `<=`). The
killing test landed **after** the pool merged #430, so it ships in the
follow-up PR `chore/deps-survivor-kill` (one commit, `test/deps_test.dart`
only). Final sweep on that tree: see the follow-up PR body.

