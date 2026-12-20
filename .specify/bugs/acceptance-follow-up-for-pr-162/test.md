# Bug Verification: Refresh the AppGate API golden for macOS release acceptance

- **Slug**: acceptance-follow-up-for-pr-162
- **Tested**: 2026-12-20T12:07:23Z
- **Assessment**: ./assessment.md
- **Fix**: ./fix.md
- **Result**: verified
- **TDD verification**: existing API approval contract plus real release acceptance; no separate auditor verdict claimed

## Summary

The original stale-golden failure no longer reproduces. A committed clean macOS checkout completed the entire staging release command with exit 0, including analyze, format, API check, test/coverage, and publish dry-run. No check was skipped and no test expectation changed.

## Checks Performed

| Check | Command / Action | Result | Notes |
| --- | --- | --- | --- |
| Original reproduction | `env -u ZCI_OFF_PLATFORM -u ZURAFFA_CI_PACKAGE ./scripts/release.sh staging` at `6358e0a` | pass (fix verified) | Baseline failed at `api_summary --check`; fixed committed `97b1eea` passes. |
| API contract | `dart run api_summary --check` | pass | Golden contains only the intended `AppGate.offPlatformOs` addition. |
| Full staging gate | Same staging command at committed clean `97b1eea` | pass | Exit 0; log `/tmp/zci-164-macos-staging-gate-clean.log`. |
| Regression suite | `bash scripts/local_ci.sh --job analyze --job test`, invoked by release script | pass | Analyze and test jobs PASS in 5m09s. |
| Coverage | Same test job | pass | 7075/7541 lines, 93.82% >= required 92.96%. |
| Lint / type-check | `dart analyze --fatal-infos` | pass | No issues. |
| Format | `dart format --set-exit-if-changed .` | pass | 130 files, 0 changed. |
| Publish dry-run | `dart pub publish --dry-run` | pass | Package has 0 warnings. |

## Output Excerpts

- `[local_ci] summary: pass (exit 0) after 5m09s`
- `coverage: pass — 93.82% >= required 92.96%`
- `Package has 0 warnings.`
- `done: 1.5.0 -> staging`

## Residual Risks

- This is local macOS evidence, not a GitHub Actions result.
- The package version remains 1.5.0 in this bug-fix branch; the separate 1.5.1 release must be cut from a fresh clean checkout after merge.
- Resolver package-config enumeration remains tracked separately in #165; this verification does not claim that issue is fixed.

## Recommendation

Close #164 through the fix PR. The macOS acceptance item is verified end-to-end.
