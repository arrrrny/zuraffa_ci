# Bug Assessment: Acceptance follow-up for PR #162

- **Slug**: acceptance-follow-up-for-pr-162
- **Created**: 2026-12-20T11:49:22Z
- **Source**: https://github.com/arrrrny/zuraffa_ci/issues/164
- **Verdict**: valid, reproduced on macOS
- **Severity**: unknown

## Report

The clean release gate must run on macOS after PR #162 without changing test expectations or hiding a real failure. The issue is tracked at https://github.com/arrrrny/zuraffa_ci/issues/164.

## Symptom

On MacbookBro-i9 (macOS 26.7.3), `./scripts/release.sh staging` from clean merged-master commit `6358e0a29ec9e148547985b523c52aa17706df31` exits 1 in the analyze job. The public API golden does not contain the `AppGate.offPlatformOs` constructor parameter and getter added by PR #162.

## Reproduction

```bash
git checkout --detach 6358e0a29ec9e148547985b523c52aa17706df31
env -u ZCI_OFF_PLATFORM -u ZURAFFA_CI_PACKAGE ./scripts/release.sh staging
```

Actual: `dart run api_summary --check` exits 1. It reports the missing `String? offPlatformOs` constructor parameter and `offPlatformOs (getter: String?)`; log `/tmp/zci-164-macos-staging-gate.log`. Analysis and formatting pass before this failure.

Expected: the API golden describes the actual public API, and the complete staging release gate (analyze, test/coverage, and dry-run publish) passes on macOS without skipping checks or editing test expectations.

## Suspected Code Paths

- `lib/src/app_gate.dart`: public `AppGate` constructor and `offPlatformOs` getter added by #162.
- `api.txt`: stale public API golden; regenerate with the repository's documented `dart run api_summary --write` command.
- `.github/workflows/ci.yml`: the analyze job enforces `dart run api_summary --check` before the test job.

## Root Cause Hypothesis

PR #162 changed the public `AppGate` surface but did not regenerate `api.txt`; its review incorrectly stated that there was no public API change. The macOS run exposed the omission independently of the nested off-platform environment fix.

## Proposed Remediation

Regenerate `api.txt` using `dart run api_summary --write`, inspect that the diff contains only the intended `AppGate.offPlatformOs` API addition, and rerun the complete staging release gate on macOS. Record the before/after gate logs and the full test result in the bug verification report and PR body. Do not weaken or bypass the API check.

## Risks & Considerations

- The golden is a public contract; review every changed line rather than accepting generator output blindly.
- A staging run performs a dry-run publish only; it must not publish, tag, or push.
- The full test/coverage gate must run after the golden fix; the first reproduction stopped before tests, so #159's original nested-environment behavior still needs end-to-end confirmation on this Mac.

## Open Questions

- Does the complete gate expose any further macOS-specific failure after the API golden is corrected?
