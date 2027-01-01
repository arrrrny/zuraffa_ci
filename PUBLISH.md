# Publish Configuration for zuraffa_ci

<!-- Issue #60: the fleet publish contract. The PUBLISH task invokes `./scripts/release.sh <environment>` verbatim. -->

## Package Manager

- **Type**: `pub.dev` (the live tier — a single registry)
- **Package**: `zuraffa_ci` (the CI engine; installed as `zci` and `local_ci`)
- **Version line**: `1.x` semver. The pubspec `version:` and
  `lib/src/version.dart` `engineVersion` are the two sources of truth, held in
  lockstep by `test/version_test.dart`; `--version` rewrites both together.

## Scripts

- **Publish**: `./scripts/release.sh <environment> [--version <v>] [--dry-run] [--skip]`
  — runs the release gate (the pull-request CI steps through the repo's own
  `scripts/local_ci.sh`), then publishes to pub.dev.
- **Skip the checks (explicit only)**: `./scripts/release.sh <environment> --skip`
  — bypasses the check steps (the release gate and the production
  `publish-check`) and still publishes and tags. Every skipped check is
  printed where it would have run and repeated in the summary. The production
  preflight (clean tree, unused tag) is never skipped, and a red gate never
  implies `--skip`: pass it only when a check is red for a reason unrelated to
  the release.
- **Preview a release**: `./scripts/release.sh staging --dry-run` — prints
  every step the release would take and changes nothing (no file rewritten, no
  tag, no publish, no network).
- **Verify after publishing**: part of `release.sh` on production — it polls
  `https://pub.dev/api/packages/zuraffa_ci` until the released version is
  listed (`RELEASE_WAIT_SECONDS`, default 120).

## Environments

This package publishes to a **single registry** (pub.dev): there is no
separate staging registry, so the environment token selects the publish
action, not a registry.

- **development** — gate + `dart pub publish --dry-run` (build & verify, ships
  nothing).
- **staging** — gate + `dart pub publish --dry-run` (the pass that must be
  green before a production publish).
- **production** — preflight (clean tree, `v<version>` untagged) + gate +
  `zci publish-check --enforce-lockfile` (the repo's own clean-worktree verify)
  + real `dart pub publish`, then tags `v<version>`, pushes the tag and waits
  for the version to appear on pub.dev.

## Workflow

1. Update `CHANGELOG.md` and bump `pubspec.yaml` + `lib/src/version.dart`,
   then regenerate `example/pubspec.lock` (`dart pub get` in `example/`) — the
   release gate's `dart pub get --enforce-lockfile` aborts (exit 65) when the
   example lock is stale (misfire #432).
2. Commit and merge the release commit.
3. `./scripts/release.sh staging --dry-run` — confirm the plan.
4. `./scripts/release.sh staging` — the staging pass (dry-run publish).
5. `./scripts/release.sh production` — the live publish, tag, tag push and
   registry wait.

## Automation

A production publish must be non-interactive when nobody is at the prompt.
`scripts/release.sh` publishes with `--force` (or `--yes`) when passed the
flag, or when `CI` is set, or when `PUB_NONINTERACTIVE=1`, or when stdin is
not a TTY; the interactive prompt is kept only for a human on a TTY with none
of those. A TTY-allocating harness (a terminal multiplexer, an agent harness,
`script(1)`) holds a TTY but is not a human, so it must set one of the
non-interactive signals — `[ -t 0 ]` alone must not be relied on:

    ./scripts/release.sh production --force
    # or, unattended:
    CI=1 ./scripts/release.sh production

## Notes

- A release is proven only by a clean checkout, never a maintainer's machine
  (the fleet release-gate rule): the PUBLISH task's `/tmp` clone is exactly
  that checkout, and `production` refuses a dirty tree or an existing tag.
- `pubspec.lock` is committed: the gate and `publish-check` resolve with
  `--enforce-lockfile`, never by deleting the lock.
- The gate is `scripts/local_ci.sh --job analyze --job test` (format, analyze
  `--fatal-infos`, `api_summary`, the coverage floor) — the same steps
  `.github/workflows/ci.yml` runs; the mutation job is a post-merge master
  gate and is not part of a release.
