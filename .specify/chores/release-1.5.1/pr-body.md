## Summary

Prepare `zuraffa_ci` 1.5.1 from merged master `11e9611`, packaging the fixes already reviewed and merged in #157, #159, #160, #164, #165 and #167.

- Synchronize `pubspec.yaml` and `lib/src/version.dart` at 1.5.1.
- Record the scoped coverage resolver, dependency hit-map filtering, off-platform environment, coverage exemption, and macOS AppGate golden changes in the changelog.
- Regenerate `api.txt`; its only differences are the two release version constants.
- Keep dependencies and the committed lockfile unchanged.

This release supplies the `^1.5.1` engine required by `zuraffa_core#469`, including the fix that keeps coverage formatting scoped to the measured package rather than enumerating dependency packages.

## Verification

- `dart pub get --enforce-lockfile` → passed; no lockfile change.
- `dart format --output=none --set-exit-if-changed .` → 130 files, 0 changed.
- `dart analyze --fatal-infos` → no issues found.
- `dart run api_summary --check` → passed after regeneration.
- `dart test -j 2` → **1,519 tests passed**, exit 0 (`/tmp/zci-151-test.log`).
- Committed-tree `bash scripts/local_ci.sh --job analyze --job test` with `ZURAFFA_CI_PACKAGE` selecting this checkout at `747e5d4` → **PASS**: analyze PASS, test PASS, total 13m15s; coverage **93.83% >= 92.96%** (`/tmp/zci-151-committed-gate-final.log`).

test-after waiver: 2026-12-20 — release-only `engineVersion` constant bump in `lib/src/version.dart`; no new behavior, and the existing `test/version_test.dart` lockstep test plus the full 1,519-test suite passed after the change.

Assessment: `.specify/chores/release-1.5.1/assessment.md`
Implementation: `.specify/chores/release-1.5.1/implement.md`

Manual publication on MacbookBro-i9 follows pool review, fixes and merge. A fresh clean merged-master checkout must pass staging before production; verify the pub.dev version, `v1.5.1` remote tag and `zci release-audit` afterward.

Closes #171
