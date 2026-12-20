## Summary

Prepare `zuraffa_ci` 1.5.0 for the accumulated `master` changes and switch the development mutation stack to the published drop-in replacement.

- Replace `mutation_test: ^1.8.1` with `zuraffa_mutation_test: ^2.0.0`.
- Update `zuraffa_mutation_gate` from `^0.12.1` to `^0.18.0`.
- Synchronize `pubspec.yaml`, `lib/src/version.dart`, `pubspec.lock`, and `api.txt` at 1.5.0.
- Record the merged coverage, runner reliability, Flutter, idle-watchdog, and DWS registry-classification changes in the 1.5.0 changelog. This includes PR #153, required by open issues #154 and #155.

The published `zuraffa_mutation_test` 2.0.0 archive declares both `mutation_test` and `zuraffa_mutation_test` executables, so existing engine command lines and `sweep-progress` process detection remain compatible. No runtime source behavior or test behavior changes in this PR.

## Verification

- `dart pub get` → resolved `zuraffa_mutation_test 2.0.0` and `zuraffa_mutation_gate 0.18.0`; removed `mutation_test 1.8.1`.
- `dart format --set-exit-if-changed lib bin test` → 130 files, 0 changed.
- `dart analyze --fatal-infos` → no issues.
- `dart run api_summary --check` → passed after regenerating the two version constants.
- `dart test -j 2` → **1,504 tests passed**.
- `bash scripts/check_coverage.sh --floor-file coverage-floor.txt` → **passed**, 93.85% >= required 92.96%; coverage suite reported 1,505 passing tests.
- `dart pub get --enforce-lockfile && dart pub publish --dry-run` on committed head `f484e1e` → **0 warnings**.
- `zfa tdd verify --branch` on `f484e1e` → **FAIL, 0/1**: the auditor flags `lib/src/version.dart` because the release-version constant changed without a test edit. The existing lockstep version test passed after the bump.

test-after waiver: 2026-12-20 — release-only `engineVersion` constant bump in `lib/src/version.dart`; no new behavior, and the existing `test/version_test.dart` lockstep test plus the full 1,504-test suite passed after the change.

Assessment: `.specify/chores/issue-148-release/assessment.md`
Implementation: `.specify/chores/issue-148-release/implement.md`

Manual publication on `MacbookBro-i9` follows pool review and merge, as required by the release owner. Both pub.dev and pub.zuzu.dev results and `zci release-audit` must be verified after publication. The exact `zik_zak` 1.4.0 pin and its merge-gate verification remain downstream follow-up under #154/#155.

Closes #148
