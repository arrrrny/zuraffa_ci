## Summary

Fix `zci coverage --lcov coverage/lcov.info` for Flutter packages.

- Resolve relative output paths against the package root.
- Write Flutter batch reports to temporary paths, then deliver successful output to the requested destination without self-copying.
- Support both direct `--coverage-path` output and older Flutter's `coverage/lcov.info` fallback.
- Fingerprint the checkout report before every batch so stale or earlier-batch content is never accepted as new evidence.
- Preserve a successfully delivered report while removing only the known Flutter artifact during cleanup; unrelated user files are never recursively deleted.

## Acceptance

- [x] `--lcov coverage/lcov.info` with no pre-existing `coverage/` keeps the report and returns the measurement verdict.
- [x] A regression test covers a Flutter package whose `--lcov` path equals Flutter's checkout coverage path.
- [x] Legacy and direct Flutter writer models, normalized aliases, pre-existing files, red suites, and batched output are covered.

## Verification

- Test-only commit `cc83385` with original production: collision regression RED at original `command.dart:783`; `/tmp/zci-169-test-only-commit-red.log`.
- Production commit `1dbb9f1`: `dart test -j 2 test/coverage_command_test.dart` -> **167 passed**; `/tmp/zci-169-production-commit-green.log`.
- `dart analyze --fatal-infos` -> no issues; `/tmp/zci-169-analyze-frozen.log`.
- `dart format --output=none --set-exit-if-changed .` -> 130 files, 0 changed; `/tmp/zci-169-format-frozen.log`.
- `dart run api_summary --check` -> exit 0; `/tmp/zci-169-api-frozen.log`.
- `zfa tdd verify .specify/bugs/flutter-lcov-output-collision --no-tasks quick` -> **PASS_WITH_GAPS**, no blocking findings; `/tmp/zci-169-feature-audit-final.log`.
- `zfa tdd verify --branch --base origin/master --no-tasks` -> **PASS (1/1 lib file test-first)**; `/tmp/zci-169-branch-audit-after-red.log`.
- Real Flutter 3.50.1 fixture `/tmp/zci-169-flutter-repro.kRBPjj`: **2/2 executable lines (100%)**, exit 0, and `coverage/lcov.info` survives with `SF:lib/demo.dart`, `LF:2`, `LH:2`; `/tmp/zci-169-real-flutter-e2e.log`.

- PR #174 review follow-up: test commit pins the false overwrite diagnostic and relative `--lcov` help before the production commit. Both failed for the intended reason; logs `/tmp/zci-174-review-red-diagnostic.log` and `/tmp/zci-174-review-red-help.log`.
- Review-fix production: the overwrite warning now requires `checkoutReportChanged`; relative `--lcov` help names package-root resolution. All **169** coverage-command tests pass after formatting; `/tmp/zci-174-review-green-final.log`. Analyze, API golden, and format checks pass.

## Verification limits

- The complete repository `dart test -j 2` suite was not run locally while the shared host serialized the active zorphy suite. Hosted CI must certify it before merge.
- No full local mutation sweep was run. Full local automation remains an explicit opt-in; this PR does not claim hosted or mutation certification that has not run.

Closes #169
