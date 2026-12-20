# Chore Assessment: Publish zuraffa_ci 1.5.0

- **Slug**: issue-148-release
- **Created**: 2026-12-20T09:41:46Z
- **Source**: https://github.com/arrrrny/zuraffa_ci/issues/148
- **Verdict**: in scope
- **Size**: small release-preparation change on top of already merged features and fixes

## Report

Publish the accumulated `master` changes as the next `zuraffa_ci` release. The user additionally requires the drop-in `zuraffa_mutation_test` 2.0.0 dependency. Open issues #154 and #155 require the already merged PR #153 registry-classification fix in this release.

## Summary

Prepare version 1.5.0 with the two mutation-package updates, regenerate the lockfile, and run the repository's release gates before the manual publish.

## Constitution Check

No `.specify/constitution.md` exists in this checkout. The repository `AGENTS.md` requires a lightweight runtime dependency floor, formatting and fatal-info analysis clean, `dart test -j 2` green, and a 100% mutation gate for scoped source. This release changes only development dependencies, the version constants, the lockfile, and release notes; runtime behavior comes from commits already merged on `master`.

## Affected Paths

- `pubspec.yaml`
- `pubspec.lock`
- `lib/src/version.dart`
- `CHANGELOG.md`
- `.specify/chores/issue-148-release/`

## Proposed Approach

Use a minor release because `master` contains the new coverage feature from #149. Set both version sources to 1.5.0, replace `mutation_test: ^1.8.1` with `zuraffa_mutation_test: ^2.0.0`, update `zuraffa_mutation_gate` to `^0.18.0`, resolve the committed lockfile, and run format, analyze, API golden, and the full test suite. Publish manually from a clean checkout after pool review and merge.

## Risks & Considerations

- The existing `mutation_test` executable remains available in `zuraffa_mutation_test` 2.0.0, so current engine command lines and process detection remain compatible.
- The repository release script publishes to one registry selected by `RELEASE_REGISTRY`; issue #148 names both pub.dev and pub.zuzu.dev, so both registry results must be verified explicitly.
- The final fleet-wide `^1.4.0` constraint admits 1.5.0, but exact `1.4.0` pins such as the one in `zik_zak` require the separate downstream follow-up tracked by #154.

## Open Questions

- None for the CI package preparation. Manual publication remains after pool review and merge, as explicitly required by the user.
