Closes #429

## Why

The zuraffa fleet is on a rapid dev-prerelease train (`8.0.0-dev.N`, 1–2 releases/day). A caret over a prerelease admits **every** later `dev.N`, so a consumer declaring `zuraffa_core: ^8.0.0-dev.51` resolves to whichever kernel published last on a fresh checkout. 21 fleet repos gitignore their root `pubspec.lock` and `reusable-dart.yml` ran a bare `dart pub get` with no resolve-strictness input. Empirically (fresh clone of `zuraffa_vendure`, empty `PUB_CACHE`): resolved `zuraffa_core 8.0.0-dev.73` where the last CI ran on `dev.72`; `analyze` green, **2 tests red**. That is the caret-drift `arrrrny/zuraffa_vendure#122` warns about.

## What

One implementation in the gate every fleet repo already depends on:

- **`zci deps check`** — holds every `zuraffa` / `zuraffa_*` caret in `pubspec.yaml` (`dependencies` + `dev_dependencies`) against the registry's latest. Exit `0` current, `1` naming each `package current -> latest`, `2` usage/registry error.
- **`zci deps latest`** — rewrites the stale carets idempotently, preserving comments and key order byte for byte. A hand pin (exact version, range, `path:` block) is reported with `not a caret; rewrite it by hand` and left alone; carets are still brought to latest and the exit stays `1`. `--dry-run` plans only.
- A dev-line caret follows `dev.N` only: the registry's latest is adopted when it shares the declared `[major, minor, patch]` core and prerelease-ness, so a repo on `8.0.0-dev` never jumps to a stable or another prerelease line.
- `--package` (repeatable), `--registry` (defaults to `PUB_HOSTED_URL` when set, pub.dev otherwise — the `zci train` resolution), `--json`.
- **`reusable-dart.yml` input `enforce-latest`** (default `false`): when `true`, the analyze job runs `zci deps check` after `dart pub get`, so a PR cannot merge carrying a stale fleet caret. Off keeps every existing caller byte-identical.

## Evidence

- TDD: `test/deps_test.dart` written first (26 tests red → green), grown to **36** by the mutation-killing round; `test/reusable_workflows_test.dart` +3 pins for the input, default and gated step (red → green).
- `dart analyze --fatal-infos` → `No issues found!`
- `dart format --set-exit-if-changed .` → exit 0
- `dart test -j 2` → full suite green (`+2324`, rerun on the shipped tree below)
- `api.txt` regenerated; `dart run zuraffa_ci:api_summary --check` → exit 0
- **Mutation gate on `lib/src/deps.dart`: 92/92 mutants killed, 0 survived, `mutation_gate: pass`.** The first targeted sweep found 6 survivors; each was closed with a killing test (dev-line minor segment, caller-owned client, `--package` filters, `-h`) or by removing the mutant's home (a dead `isFleetPackage` helper, a redundant parser guard that was an equivalent mutant). The file is in `mutation-scope.xml` with its measured census in `mutation-weights.txt` (row + 48 mutant-lines + 56 spans; `mutation_scope_inventory_test` green).
- Version → `1.5.15`; `CHANGELOG.md` `### Added`; `README.md` Usage lines + `## zci deps` section + caller-snippet input; `AGENTS.md` subcommand row; `_subcommandsHelp` row and `deps --help` pinned in `test/help_text_test.dart`.

## Out of scope (follow-ups, `Depends on:` this release)

- The release-train hook (`zuraffa/scripts/release_train.sh` → kick the fleet `deps latest` sweep after the last stop) and the scheduled fleet sweep workflow.
- Any per-consumer `pubspec.yaml` edit — consumers adopt by flipping `enforce-latest: true` after `zuraffa_ci 1.5.15` publishes.

skill sync: n/a
