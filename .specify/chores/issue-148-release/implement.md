# Chore Implementation: Prepare zuraffa_ci 1.5.0

- **Slug**: issue-148-release
- **Implemented**: 2026-12-20T09:46:17Z
- **Assessment**: ./assessment.md
- **Status**: applied

## Summary

Prepared the 1.5.0 release with `zuraffa_mutation_test` 2.0.0 replacing `mutation_test`, `zuraffa_mutation_gate` 0.18.0, synchronized version constants, the resolved lockfile, the API golden, and release notes for all changes accumulated on `master` since 1.4.0.

## Changes

| File | Change | Notes |
|------|--------|-------|
| `pubspec.yaml` | modified | Version 1.5.0; `zuraffa_mutation_test: ^2.0.0`; `zuraffa_mutation_gate: ^0.18.0`; removed `mutation_test`. |
| `pubspec.lock` | modified | Resolved hosted `zuraffa_mutation_test` 2.0.0 and `zuraffa_mutation_gate` 0.18.0. |
| `lib/src/version.dart` | modified | `engineVersion` synchronized to 1.5.0. |
| `api.txt` | modified | Regenerated for the two version constants. |
| `CHANGELOG.md` | modified | Added the 1.5.0 section covering merged reliability, coverage, Flutter, registry, and mutation-stack changes. |
| `.specify/chores/issue-148-release/` | added | Fetched issue, assessment, and implementation record. |

## Diff Highlights

```yaml
dev_dependencies:
  test: ^1.25.0
  zuraffa_mutation_gate: ^0.18.0
  zuraffa_mutation_test: ^2.0.0
```

## Verification

- `dart pub get` → resolved `zuraffa_mutation_test 2.0.0` and `zuraffa_mutation_gate 0.18.0`; removed `mutation_test 1.8.1`.
- `dart test -j 2 test/version_test.dart test/mutation_scope_inventory_test.dart test/sweep_progress_test.dart` → 54 tests passed.
- `dart format --set-exit-if-changed lib bin test` → 130 files, 0 changed.
- `dart analyze --fatal-infos` → no issues.
- `dart run api_summary --write && dart run api_summary --check` → golden regenerated and passing.
- `dart pub get --enforce-lockfile && dart pub publish --dry-run` on committed `f484e1e` → **0 warnings**.
- `zfa tdd verify --branch` on committed `f484e1e` → FAIL, 0/1: `lib/src/version.dart` changed while `test/version_test.dart` was untouched. This is a release-version constant bump, not new behavior; the PR body carries the explicit `test-after waiver:` required by the fleet rule. The existing lockstep test was run and passed after the bump.
- `dart test -j 2` → **1,504 tests passed**, exit 0; log `/tmp/zci-148-full-test.log`.
- `bash scripts/check_coverage.sh --floor-file coverage-floor.txt` → **passed**, exit 0: 93.85% >= required 92.96%; 1,505 tests passed in the coverage suite; log `/tmp/zci-148-coverage.log`.
- `dart pub publish --dry-run` before commit → only the expected modified-checked-in-files warning; must be repeated from the committed clean tree.
- Published archive inspection of `zuraffa_mutation_test` 2.0.0 → declares both `mutation_test` and `zuraffa_mutation_test` executables, preserving existing engine command lines and process detection.

## Deviations from Assessment

- `api.txt` was added to the affected paths because the version constants are part of the public API golden.
- The changelog also records the already merged PR #153 registry fix because open issues #154 and #155 explicitly require that fix in this release.
- No runtime source or test behavior was changed; the earlier idea of changing sweep process detection was abandoned after verifying that 2.0.0 retains the `mutation_test` executable.

## Follow-ups

- Commit the release preparation and repeat the publish dry run from the clean tree.
- Open the chore PR for pool review and merge.
- Publish manually on `MacbookBro-i9` after merge, then verify both registries and run `zci release-audit`.
- Handle the exact `zik_zak` 1.4.0 pin and merge-gate verification separately under #154/#155.
