# Chore Implementation: Publish zuraffa_ci 1.5.1

- **Slug**: release-1.5.1
- **Implemented**: 2026-12-20T14:49:43Z
- **Assessment**: ./assessment.md
- **Issue**: https://github.com/arrrrny/zuraffa_ci/issues/171
- **Status**: applied

## Summary

Prepared the 1.5.1 patch release on the existing `chore/release-1.5.1` branch. The branch packages the coverage and macOS-gate fixes already merged on master; it changes release metadata only.

## Changes

| File | Change | Notes |
|------|--------|-------|
| `pubspec.yaml` | modified | Package version set to 1.5.1; dependencies unchanged. |
| `lib/src/version.dart` | modified | `engineVersion` synchronized to 1.5.1. |
| `CHANGELOG.md` | modified | Added the 1.5.1 section for #157, #159, #160, #164, #165 and #167. |
| `api.txt` | modified | Regenerated; only `engineVersionLine` and `packageVersion` changed to 1.5.1. |
| `.specify/chores/release-1.5.1/` | added | Assessment, issue and implementation evidence. |

## Verification

- `dart pub get --enforce-lockfile` → passed; committed lockfile required no changes.
- `dart format --output=none --set-exit-if-changed .` → 130 files, 0 changed.
- `dart analyze --fatal-infos` → no issues found.
- `dart run api_summary --write && dart run api_summary --check` → passed; diff contains only the two release constants.
- `dart test -j 2` → **1,519 tests passed**, exit 0; log `/tmp/zci-151-test.log`.
- `git diff --check` → passed.
- Committed-tree `env -u ZCI_OFF_PLATFORM ZURAFFA_CI_PACKAGE=/tmp/zci-release-1.5.1-BSi8JM bash scripts/local_ci.sh --job analyze --job test` at `747e5d4` → **PASS**: analyze PASS, test PASS, total 13m15s; coverage **93.83% >= 92.96%**; log `/tmp/zci-151-committed-gate-final.log`.

## Deviations from Assessment

- The existing branch is named `chore/release-1.5.1`, so no second branch was created.
- The issue was filed explicitly as #171 with the repository's `chore` label.
- No runtime source, test behavior, dependency constraint, or lockfile content changed in this release branch.

## Follow-ups

- Commit the release metadata and this record, then run `bash scripts/local_ci.sh --job analyze --job test` with this checkout selected explicitly.
- Push `chore/release-1.5.1`, open the PR closing #171, and let the pool complete review, fixes and merge.
- After merge, use a fresh clean merged-master checkout on MacbookBro-i9 for staging and production publication; verify the registry, `v1.5.1` tag and `zci release-audit`.
