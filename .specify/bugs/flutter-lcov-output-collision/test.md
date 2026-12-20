# Bug Test: Preserve Flutter's requested lcov output

- **Slug**: flutter-lcov-output-collision
- **Verified**: 2026-12-20T15:52:00Z
- **Fix**: ./fix.md
- **Result**: verified for focused and real Flutter behavior; hosted full-suite certification pending
- **TDD verification**: ./tdd/verification.md (`PASS_WITH_GAPS`; no blocking findings, mutation unmeasured and full suite not run by the auditor)

## Acceptance Checklist

- [x] `--lcov coverage/lcov.info` with no pre-existing `coverage/` keeps the report instead of deleting it or reporting it missing.
- [x] Regression coverage includes a Flutter package whose `--lcov` equals Flutter's checkout report path.
- [x] Both legacy checkout and direct `--coverage-path` writer models pass.
- [x] Absolute/normalized aliases do not self-copy and unrelated files survive.
- [x] Red suites retain exit 3 and remove undelivered output.
- [x] Batched reports merge to the requested path and cannot reuse stale or earlier-batch output.

## Evidence

- RED without production: `/tmp/zci-169-test-only-commit-red.log`.
- GREEN focused suite: 167/167, `/tmp/zci-169-production-commit-green.log`.
- Static gates: analyze, format, and API check pass; `/tmp/zci-169-analyze-frozen.log`, `/tmp/zci-169-format-frozen.log`, `/tmp/zci-169-api-frozen.log`.
- TDD feature audit: `PASS_WITH_GAPS`, no blocking findings; `/tmp/zci-169-feature-audit-final.log` and `./tdd/verification.md`.
- TDD branch audit: PASS 1/1, `/tmp/zci-169-branch-audit-after-red.log`.
- Real Flutter 3.50.1 end-to-end: 100%, report retained, `/tmp/zci-169-real-flutter-e2e.log`.

## Verification Limits

The complete repository `dart test -j 2` suite was not run locally while the shared host serialized the active zorphy suite. No full local mutation sweep was run. Hosted CI must provide those checks before merge; this report does not claim them as locally verified.
