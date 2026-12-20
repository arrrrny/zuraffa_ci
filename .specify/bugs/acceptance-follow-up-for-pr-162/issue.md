# Bug Issue: Acceptance follow-up for PR #162

- **Slug**: acceptance-follow-up-for-pr-162
- **Fetched**: 2026-12-20T11:49:22Z
- **Issue**: 164
- **URL**: https://github.com/arrrrny/zuraffa_ci/issues/164
- **State**: open
- **Severity**: unknown
- **Author**: arrrrny
- **Labels**: spec

## Body

Follow-up from https://github.com/arrrrny/zuraffa_ci/pull/162 (merge task bfd8393f-ade7-4cdf-bd04-85d3a4f1c571).

This PR does not cover this acceptance item from https://github.com/arrrrny/zuraffa_ci/issues/159:
- [ ] The clean release gate can run on macOS without changing test expectations or hiding a real failure. — the PR fixes the nested `ZCI_OFF_PLATFORM` leak and pins it with child-process regression tests, but no macOS gate run is included (the merge host is Linux); the production release gate is where this must be proven.

## Comments

**arrrrny** (2026-12-20T11:49:17Z): `<!-- forklift: task 97258ddf-b17b-4676-a876-119cfd8da786 -->` — Forklift marked the issue in flight when task `97258ddf-b17b-4676-a876-119cfd8da786` was claimed.
