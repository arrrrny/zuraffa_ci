# Bug Fix: Refresh the AppGate API golden for macOS release acceptance

- **Slug**: acceptance-follow-up-for-pr-162
- **Fixed**: 2026-12-20T12:00:56Z
- **Assessment**: ./assessment.md
- **Status**: applied
- **TDD artifacts**: ./tdd/test-list.md, ./tdd/cycle-log.md

## Summary

Regenerated `api.txt` for the public `AppGate.offPlatformOs` API added by merged PR #162. The API diff contains only the new constructor parameter and getter; no library source or test expectation changed.

## Changes

| File | Change | Notes |
| --- | --- | --- |
| `api.txt` | modified | Regenerated with `dart run api_summary --write`; adds only `AppGate.offPlatformOs` constructor/getter contract rows. |
| `.specify/bugs/acceptance-follow-up-for-pr-162/` | added | Issue, assessment, plan, tasks, fix report, and TDD evidence. |

## Tests Added or Updated

- No new Dart test: the existing `dart run api_summary --check` contract supplied the original RED and corrected GREEN for this generated-golden fix.
- The complete macOS staging gate is the end-to-end acceptance check for the original issue.

## Local Verification

- `dart run api_summary --check` -> pass after regeneration; log `/tmp/zci-164-api-golden-green.log`.
- `env -u ZCI_OFF_PLATFORM -u ZURAFFA_CI_PACKAGE ./scripts/release.sh staging` from committed clean `97b1eea` -> exit 0; analyze PASS; format PASS; API check PASS; test/coverage PASS; publish dry-run PASS with 0 warnings; log `/tmp/zci-164-macos-staging-gate-clean.log`.
- Coverage -> 7075/7541 executable lines, 93.82% >= required 92.96%; local CI passed in 5m09s.
- The earlier fixed-tree staging wrapper exited 65 at `dart pub publish --dry-run` solely because `api.txt` was uncommitted. The committed clean rerun resolved that packaging-state failure without skipping any check.

## Deviations from Assessment

- The assessment expected the complete staging gate might expose another macOS failure. It did not: every code gate passed. The remaining exit 65 was the publish dry-run's dirty-tree warning caused by the intentionally uncommitted fix, so the remediation now includes committing before the final clean rerun.
- TDD mode is represented by the existing API approval contract and real release acceptance command. No production behavior changed and no redundant unit test was introduced.

## Follow-ups

- Clean staging rerun passed and `test.md` records the result.
- Open a PR containing `Closes #164` and merge it as explicitly requested.
- Publish 1.5.1 only from a fresh clean checkout of the merged release commit.
