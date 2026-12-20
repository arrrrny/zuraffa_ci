# Cycle Log: Refresh the AppGate API golden for macOS release acceptance

Append only. Newest last.

## Baseline

- commit: `6358e0a29ec9e148547985b523c52aa17706df31` (merged master).
- reproduction: `env -u ZCI_OFF_PLATFORM -u ZURAFFA_CI_PACKAGE ./scripts/release.sh staging` on macOS -> exit 1 in analyze at `dart run api_summary --check`; log `/tmp/zci-164-macos-staging-gate.log`.
- RED detail: the golden omitted `String? offPlatformOs` from the `AppGate` constructor and `offPlatformOs (getter: String?)`; log `/tmp/zci-164-api-golden-red.log`.
- This is a public-contract golden correction. No library behavior changed, so the existing API contract check is the RED/GREEN test rather than a newly written unit test.

## Cycle 1: A1 API golden describes AppGate.offPlatformOs

- test: existing `dart run api_summary --check` approval contract.
- red: missing constructor parameter and getter at baseline; log `/tmp/zci-164-api-golden-red.log`.
- fix: ran `dart run api_summary --write`; log `/tmp/zci-164-api-golden-write.log`.
- diff review: exactly the `String? offPlatformOs` constructor parameter and `offPlatformOs (getter: String?)`; diff `/tmp/zci-164-api-golden.diff`.
- green: `dart run api_summary --check` -> pass; log `/tmp/zci-164-api-golden-green.log`.
- refactor: none; generated golden only.

## Cycle 2: A2 complete macOS staging acceptance

- first fixed-tree run: `env -u ZCI_OFF_PLATFORM -u ZURAFFA_CI_PACKAGE ./scripts/release.sh staging`; log `/tmp/zci-164-macos-staging-gate-fixed.log`.
- analyze: PASS, including format and `dart run api_summary --check`.
- test/coverage: PASS; coverage 7075/7541 executable lines, 93.82% against required 92.96%; local CI summary exit 0 after 5m59s.
- publish dry-run: exit 65 because the intentionally uncommitted `api.txt` made the Git tree dirty. This occurred after the code gate passed and is not a test failure.
- clean committed rerun: commit `97b1eea`; identical staging command -> exit 0; local CI PASS in 5m09s; coverage 93.82%; publish dry-run 0 warnings; log `/tmp/zci-164-macos-staging-gate-clean.log`.
- green: A2 satisfied on macOS with no skipped checks and no test-expectation changes.
