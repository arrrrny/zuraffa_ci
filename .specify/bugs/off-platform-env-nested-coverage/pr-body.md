## Summary

`CoverageCommand` no longer reads ambient `ZCI_OFF_PLATFORM`, so nested test processes cannot accidentally inherit an outer workflow job's calibration target. `runLocalCi` resolves that variable once at the outer CLI boundary and passes it explicitly to both `zci coverage` and `zci app-gate`.

This fixes the macOS release-gate failure where the nested coverage test expected on-platform behavior but inherited `ZCI_OFF_PLATFORM=linux`.

## Changes

- `lib/src/coverage/command.dart`: normalize only an explicit `offPlatformOs`; an omitted target stays on-platform.
- `lib/src/cli.dart`: resolve the outer environment once and forward it to coverage and app-gate.
- `lib/src/app_gate.dart`: accept and forward the explicit target to its coverage command.
- `test/coverage_command_test.dart`: add a real child-process regression for direct construction.
- `test/cli_process_test.dart`: add real outer CLI regressions for coverage and app-gate; resolve the child entrypoint from the test package URI so sibling working-directory changes cannot select another checkout.
- `.specify/bugs/off-platform-env-nested-coverage/`: issue, assessment, plan, fix/test reports, and TDD evidence.

## Verification

All results below are local; no GitHub Actions result is claimed.

- Baseline before the change: `dart test -j 2` -> 1,502 passed (measured on an earlier tree; the head measures 1,507 with three added test blocks, so this is approximate and was not re-measured at the merge base).
- Final suite after the package-URI helper correction and evidence clarifications: `dart test -j 2` -> 1,507 passed in 4m33s; log `/tmp/zci-159-final-suite.log`.
- Original reproduction after the fix: `ZCI_OFF_PLATFORM=linux dart test -j 2 test/coverage_command_test.dart --plain-name "a bare number stays the calibrated default"` -> pass.
- Focused files: `dart test -j 2 test/coverage_command_test.dart test/cli_process_test.dart test/app_gate_test.dart` -> 200 passed.
- `dart analyze --fatal-infos` -> no issues.
- `dart format --set-exit-if-changed .` -> 130 files, 0 changed.
- Feature audit: `zfa tdd verify .specify/bugs/off-platform-env-nested-coverage --no-tasks quick` -> `PASS_WITH_GAPS`; three behaviors proven, all four criteria covered, no blocking findings; quick mode skipped mutation measurement.
- Final branch audit with `zuraffa_codegen` 8.0.0-dev.52: `zfa tdd verify --branch --base origin/master --no-tasks` -> `PASS`, 3/3 changed lib files TEST_FIRST.
- `dart analyze --fatal-infos` and `dart format --set-exit-if-changed .` were rerun with that final suite and passed.

## TDD evidence notes

- A1 is the original regression: a real child process observed `Expected: on-platform`, `Actual: linux` before the constructor fix.
- A2/A3 protect outer CLI forwarding. Their missing-marker REDs occurred in the intermediate state after A1 removed constructor reads and before outer forwarding was added. They pass on the original baseline because the original outer CLI honors ambient environment; this distinction is recorded in `tdd/cycle-log.md`.
- The commit sequence is test -> behavior -> evidence, with the final tree preserved byte-for-byte during the split. The test-helper isolation correction is folded into the test commit and the clarified reports into the evidence commit before push.
- The branch audit proves commit order; it is not a mutation-score sweep.

Assessment: `.specify/bugs/off-platform-env-nested-coverage/assessment.md`
Fix report: `.specify/bugs/off-platform-env-nested-coverage/fix.md`
Verification: `.specify/bugs/off-platform-env-nested-coverage/test.md`

Closes #159.
