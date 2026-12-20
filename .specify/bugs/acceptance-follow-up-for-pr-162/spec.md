# Specification: Refresh the AppGate API golden for macOS release acceptance

## Background

PR #162 added the public `AppGate.offPlatformOs` constructor parameter and getter but did not regenerate `api.txt`. The clean macOS staging gate therefore stopped in the analyze job before reaching the test and coverage jobs.

## Acceptance criteria

- [x] AC-1: The checked-in API golden describes the `AppGate.offPlatformOs` constructor parameter and getter exposed by the merged public API.
- [x] AC-2: A committed, clean checkout completes `./scripts/release.sh staging` on macOS with analyze, format, API check, tests, coverage, and publish dry-run all passing and no checks skipped.

## Functional requirements

- **FR-1:** Regenerate `api.txt` with the repository's documented `dart run api_summary --write` command.
- **FR-2:** Limit the golden diff to the `AppGate.offPlatformOs` API addition from PR #162.
- **FR-3:** Do not change library behavior, test expectations, coverage floors, or release-check enforcement.

## Out of scope

- Changing the off-platform environment behavior fixed by PR #162.
- Dependency resolver package-config scoping tracked by `zuraffa_ci#165`.
- Publishing a production release; this bug validates the staging gate only.
