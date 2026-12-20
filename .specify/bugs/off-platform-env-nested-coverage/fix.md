# Bug Fix: Off-platform env leaks into nested coverage tests

- **Slug**: off-platform-env-nested-coverage
- **Fixed**: 2026-12-20T10:59:50Z
- **Assessment**: ./assessment.md
- **Status**: applied
- **TDD artifacts**: ./tdd/test-list.md, ./tdd/cycle-log.md, ./tdd/verification.md

## Summary

`CoverageCommand` no longer reads ambient `ZCI_OFF_PLATFORM`, so nested test processes cannot accidentally inherit an outer job's calibration target. `runLocalCi` resolves that variable once at the outer CLI boundary and passes it explicitly to both `zci coverage` and `zci app-gate`.

## Changes

| File | Change | Notes |
| --- | --- | --- |
| `lib/src/coverage/command.dart` | modified | Normalize only an explicit `offPlatformOs`; omitted means on-platform. |
| `lib/src/cli.dart` | modified | Resolve the outer environment once and forward it to coverage and app-gate. |
| `lib/src/app_gate.dart` | modified | Accept and forward the explicit target to its coverage command. |
| `test/coverage_command_test.dart` | modified | Add a real child-process regression for direct construction. |
| `test/cli_process_test.dart` | modified | Add real outer CLI regressions for coverage and app-gate. |
| `.specify/bugs/off-platform-env-nested-coverage/` | added | Issue, assessment, plan, tasks, fix/test reports, and TDD evidence. |

## Tests Added or Updated

- `test/coverage_command_test.dart::ambient off-platform env does not change a direct command` — real child process proves ambient environment cannot change an omitted constructor target.
- `test/cli_process_test.dart::coverage resolves the outer off-platform environment` — real outer CLI retains calibrated-floor behavior.
- `test/cli_process_test.dart::app-gate forwards the outer off-platform environment` — real app-gate coverage step receives the same explicit target.

## Local Verification

- `dart test -j 2` -> 1507 passed, 0 failed in 4m33s (local), final log `/tmp/zci-159-final-suite.log`.
- `dart test -j 2 test/coverage_command_test.dart test/cli_process_test.dart test/app_gate_test.dart` -> 200 passed (local), log `/tmp/zci-159-focused-files.log`.
- `ZCI_OFF_PLATFORM=linux dart test -j 2 test/coverage_command_test.dart --plain-name "a bare number stays the calibrated default"` -> pass.
- `dart analyze --fatal-infos` -> no issues.
- `dart format --set-exit-if-changed .` -> 130 files, 0 changed.
- `zfa tdd verify .specify/bugs/off-platform-env-nested-coverage --no-tasks quick` -> `PASS_WITH_GAPS`; three behaviors proven, all four criteria covered, no blocking findings; quick mode skipped mutation measurement.
- `zfa tdd verify --branch --base origin/master --no-tasks` with zuraffa_codegen 8.0.0-dev.52 -> `PASS`, 3/3 changed lib files TEST_FIRST.

## Deviations from Assessment

- App-gate forwarding was initially included with A2 before its own test. It was reverted, A3 was observed RED, and only then reapplied. This is recorded in `tdd/cycle-log.md`.
- The deterministic auditor required repository-relative `.dart` paths, one behavior ID per cycle heading, and checkbox acceptance-criterion syntax. Evidence artifacts were corrected without changing test outcomes.
- Duplicate inner behavior rows were removed; the final plan contains only the four outer acceptance behaviors.
- Issue #160 is excluded because its pool task is claimed by another worker.

## Follow-ups

- Run the clean production release gate after pool review and merge.
- Publish the fixed release as 1.5.1, as selected by the release owner; do not publish the known-broken 1.5.0 commit.
- Run the repository's scoped mutation gate if required by the release owner; the branch TDD audit proves commit order, not mutation score.
