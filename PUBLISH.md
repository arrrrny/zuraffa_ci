# Publish Configuration for zuraffa_ci

<!-- The flow a `Publish arrrrny/zuraffa_ci [environment]` pool task follows. -->

## Package manager

- **Registry**: `pub.dev` — `pubspec.yaml` declares no `publish_to`, so
  `dart pub publish` targets pub.dev. `pub.zuzu.dev` mirrors it; there is no
  second registry to publish to.
- **Packages**: `zuraffa_ci` (one package, one artifact).
- **Version**: `pubspec.yaml`'s `version:` — already committed on the default
  branch together with its `CHANGELOG.md` section. The flow never bumps it.
- **Tag**: `v<version>`.

## Scripts

- **Publish**: `./scripts/release.sh <environment>` — the whole flow: the
  release gate on a pristine clone, the repo's own publish validation, tag +
  push, `dart pub publish`, the live-artifact verification, and the GitHub
  release.
- **The gate alone**: `./scripts/local_ci.sh` — this repository's CI,
  reproduced locally (the release gate runs the analyze + test jobs).

## Environments

| environment | what `release.sh` does |
|---|---|
| `development` | the release gate + `zci publish-check` dry run only: nothing is tagged, published or released |
| `staging` | the real flow |
| `production` | the real flow |

This package has ONE registry, so `staging == production`: the environment is
recorded in the output, never gated on. Do not invent a staging pass (there is
no staging registry), and do not refuse a task for being labelled one or the
other.

## What the script owns (do not do these by hand)

- The **release gate**: a fresh clone of the release commit runs the same
  steps as `.github/workflows/ci.yml`'s `analyze` and `test` jobs (`dart
  format --set-exit-if-changed .`, `dart pub get --enforce-lockfile`, `dart
  analyze --fatal-infos`, `dart run api_summary --check`, the coverage gate at
  the committed floor). A red gate aborts before the tag, before the push and
  before the publish. The mutation sweep stays CI's job: it is hours, not a
  gate.
- The **tag** `v<version>` and its push.
- **`dart pub publish --force`**.
- The **verification** of the published artifact: `zci publish-check
  --wait-live` (this repository's own tool) polls the registry until the
  version is live and resolvable.
- The **GitHub release** `v<version>`, whose notes are the version's
  `CHANGELOG.md` section.

## Workflow

1. Land the version bump + the `CHANGELOG.md` entry on `master` through the
   pool (a PR; the pool's merge task merges it).
2. From a clean `master` checkout that is level with `origin/master`:
   `./scripts/release.sh production` (or `staging`; same flow).
3. The script prints the registry/tag/release state it found, runs the gate,
   then ships. Record what it printed.

## Resume: a listed version is never re-published

pub versions are immutable. The script asks the registry, the remote tag and
the GitHub release BEFORE anything mutates:

- all three exist → "nothing to ship", exit 0.
- the version is listed but the tag or release is missing → the upload is
  skipped and only the missing steps run (the state that used to strand a
  release, forklift#1936).
- not listed → the normal flow.

Never re-run a publish to "fix" a listed version, and never bump a new version
to work around the refusal — the registry is doing its job.

## Notes

- `dart pub publish` needs the operator's pub.dev credentials; the tag push
  and the GitHub release need a `gh` login with push rights to
  `arrrrny/zuraffa_ci`.
- `pubspec.lock` is committed: the gate resolves with `--enforce-lockfile`,
  and a dependency change is a reviewed lockfile diff, never a silent
  re-resolve.
- A release that ships nothing new is still a release: the state check above
  makes a re-run honest instead of a duplicate-version failure.
