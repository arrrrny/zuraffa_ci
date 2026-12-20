# Chore Issue: Publish zuraffa_ci release carrying merged fixes

- **Slug**: issue-148-release
- **Fetched**: 2026-12-20T09:41:46Z
- **Issue**: 148
- **URL**: https://github.com/arrrrny/zuraffa_ci/issues/148
- **State**: open
- **Author**: arrrrny
- **Labels**: chore

## Body

The latest published `zuraffa_ci` release on both `pub.dev` and `pub.zuzu.dev` is **1.4.0** (2026-12-18), and `forklift/scripts/local_ci.sh` pins `ZURAFFA_CI_VERSION:=^1.4.0`.

`master` has merged fixes for local CI hangs, false kills, unreadable failure logs, faster bounded coverage, Flutter federated-plugin setup, and the pub.zuzu.dev DWS registry classification that no agent is receiving yet.

## Scope

1. Update `CHANGELOG.md` and bump `version` in `pubspec.yaml` and `lib/src/version.dart`.
2. Replace `mutation_test` with `zuraffa_mutation_test` 2.0.0 and update `zuraffa_mutation_gate` to 0.18.0.
3. Verify `api.txt` golden and the full local CI gate are green.
4. Publish to `pub.dev` / `pub.zuzu.dev`, tag the release, and confirm `zci release-audit` passes.

## Acceptance Criteria

- New `zuraffa_ci` version is published and resolvable from the registry.
- Fleet adapters (`^1.4.0`) automatically pick up the new release without further config edits (or specify the new pin if minor/major).
- The idle watchdog no longer kills silent CPU-busy coverage runs as exit 4 in released `zci`.
- The release carries PR #153's DWS registry-classification fix required by open issues #154 and #155.

Depends on: arrrrny/zuraffa_mutation_gate#66[artifactPublished:zuraffa_mutation_gate@0.18.0]

## Comments

**arrrrny** (2026-12-20T05:22:15Z): Forklift task `56a35abd-1af4-41da-9b2d-940b7db674f3` was previously claimed on `MacbookBro-i7`; the current pool row is requeued and unowned after the upstream artifact was published.
