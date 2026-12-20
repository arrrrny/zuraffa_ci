# Chore Assessment: Publish zuraffa_ci 1.5.1

- **Slug**: release-1.5.1
- **Created**: 2026-12-20T14:49:10Z
- **Source**: pasted text
- **Verdict**: in scope
- **Size**: small

## Report

Prepare and publish `zuraffa_ci` 1.5.1 from merged master `11e9611`. Package the already merged fixes #157, #159, #160, #164, #165 and #167. Update `pubspec.yaml`, `lib/src/version.dart`, `CHANGELOG.md` and `api.txt`; run the repository release gates; open a PR for pool review/fix/merge; publish manually on MacbookBro-i9 only after merge.

## Summary

This is a bounded release-preparation chore. It packages behavior already implemented, tested, reviewed and merged on `master`; it does not introduce a new feature or repair a newly discovered defect in this branch.

## Constitution Check

`.specify/memory/constitution.md` is an unconfigured template. The operative repository contracts are `AGENTS.md` and `PUBLISH.md`: preserve the lightweight dependency floor, keep formatting and fatal-info analysis clean, pass `dart test -j 2`, keep the committed lockfile resolvable with `--enforce-lockfile`, maintain the API golden, and prove the release from a clean checkout. The release branch changes no runtime dependency or behavior and retains those contracts.

## Affected Paths

- `pubspec.yaml` — package version 1.5.1.
- `lib/src/version.dart` — engine version lockstep with the pubspec.
- `CHANGELOG.md` — release notes for the merged fixes since v1.5.0.
- `api.txt` — regenerated public API golden containing the two version constants.
- `.specify/chores/release-1.5.1/` — assessment, implementation and verification record.

## Proposed Approach

**Preferred**: Use the existing `chore/release-1.5.1` branch based on merged master `11e9611`. Set both version sources to 1.5.1, prepend the 1.5.1 changelog, regenerate only the required API golden differences, and run the documented checks. Commit and push the release branch, open its PR, and let the pool complete review, fixes and merge. Publish only from a fresh clean merged-master checkout on MacbookBro-i9 using `scripts/release.sh staging` followed by `scripts/release.sh production`.

**Paths likely to change**:
- `pubspec.yaml`
- `lib/src/version.dart`
- `CHANGELOG.md`
- `api.txt`
- `.specify/chores/release-1.5.1/`

**Verification to run**:
- `dart pub get --enforce-lockfile`
- `dart format --output=none --set-exit-if-changed .`
- `dart analyze --fatal-infos`
- `dart run api_summary --check`
- `dart test -j 2`
- `bash scripts/local_ci.sh --job analyze --job test` with this checkout selected explicitly
- `dart pub publish --dry-run` from the committed clean tree

## Risks & Considerations

- Publishing before the pool merge would make the registry artifact differ from the reviewed default-branch content.
- A hand-edited API golden could hide an unintended public API change; regenerate it and inspect the diff.
- Core #469 pins `^1.5.1`; publication must include the scoped coverage resolver from #165/#167, not merely the older published 1.5.0.

## Open Questions

- None for release preparation. The exact publication time remains after pool merge and a clean-checkout staging pass.
