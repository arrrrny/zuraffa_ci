# Feature Specification: `zci zorphy regen`

**Feature Branch**: `feat/issue-436`
**Issue**: https://github.com/arrrrny/zuraffa_ci/issues/436
**Status**: In Progress

## Problem

The fleet's publish-prep zorphy class regeneration currently lives in bash
(`arrrrny/zuraffa` `scripts/publish_tooling_train.sh`, `regen_zorphy`): every
consumer repo with a zorphy dependency and a `build.yaml` gets
`dart run build_runner build --delete-conflicting-outputs` on the publish
prep, so a zorphy version bump regenerates the `*.zorphy.dart` classes
fleet-wide. That per-repo capability belongs in the zci engine as a
first-class subcommand, so the train script can call `zci zorphy regen` per
repo instead of re-implementing the Dart process spawn in bash.

## User Scenarios & Acceptance Criteria

- **US1 (P1) — Regenerate the package's zorphy classes**: As an operator
  running `zci zorphy regen` in a package, the command runs
  `dart run build_runner build` in that package directory so the generated
  `*.zorphy.dart` classes match the resolved zorphy version.
  - **AC-1**: The command spawns `dart` with arguments
    `run build_runner build` and the package directory as working directory.
  - **AC-2**: `--delete-conflicting-outputs` is passed by default (a regen
    must overwrite stale generated outputs); `--no-delete-conflicting-outputs`
    disables it.
  - **AC-3**: The package directory defaults to the command's root (the
    current directory); `--package-path <path>` selects another package.
  - **AC-4**: Exit `0` when build_runner succeeds; exit `1` with the failing
    output tail on stderr when it fails (fail-closed — a regen that did not
    run is never reported as done).

- **US2 (P1) — Package preconditions**: The command validates the package
  before spawning anything.
  - **AC-5**: A package directory without `pubspec.yaml` is a usage error
    (exit `2`) naming the directory.
  - **AC-6**: A package without `build.yaml` is a usage error (exit `2`):
    the zorphy builder is configured there, and without it a regen would
    silently do nothing.

- **US3 (P2) — Dry run, help and CLI contract**:
  - **AC-7**: `--dry-run` prints the exact command it would run (with the
    working directory) and spawns nothing; exit `0`.
  - **AC-8**: `zci zorphy regen --help` documents the flags and exits `0`;
    `zci zorphy` without the `regen` action is a usage error (exit `2`);
    unknown flags are a usage error (exit `2`).
  - **AC-9**: `zci --help` lists the `zorphy` subcommand,
    `test/help_texts.dart` matches the updated help text, and `api.txt`
    matches the new public API surface (`dart run api_summary --check`).

## Out of Scope

- Fleet-wide consumer scanning/orchestration stays in the train script;
  this subcommand is the per-repo capability only.
- Running build_runner with builders other than the package's configured
  ones, or passing through arbitrary build_runner flags.
- Modifying downstream consumer repositories.
