# Cycle Log: Scope off-platform calibration to the outer CI command

Append only. Newest last.

## Baseline

- commit: `0187a18`
- focused reproduction: `ZCI_OFF_PLATFORM=linux dart test -j 2 test/coverage_command_test.dart --plain-name "a bare number stays the calibrated default"` -> FAIL, unexpected `coverage-floor: no entry for darwin; grading against the calibrated default 92.0`.
- full suite: `dart test -j 2` -> 1502 passed, 0 failed in 3m42s (local).
- recorded: before any production-code change.

## Cycle 1: A1 direct construction ignores ambient off-platform environment

- test: `test/coverage_command_test.dart::ambient off-platform env does not change a direct command` (new, real child process)
- red: `dart test -j 2 test/coverage_command_test.dart --plain-name "ambient off-platform env does not change a direct command"` -> `Expected: 'on-platform' Actual: 'linux'` (1 failed); log `/tmp/zci-159-a1-red.log`.
- compile correction before valid red: added the missing `dart:isolate` import; the first compile-error run was not counted as behavioral evidence.
- green: `lib/src/coverage/command.dart` now normalizes only the explicit constructor argument. Focused A1, the original bare-floor reproduction under ambient `ZCI_OFF_PLATFORM=linux`, and the explicit off-platform warning test all pass.
- refactor: renamed the private normalizer to describe its explicit-input contract; no further structural change needed.
- commit: none (`--no-commit`).

## Cycle 2: A2 outer coverage CLI resolves the environment

- test: `test/cli_process_test.dart::coverage resolves the outer off-platform environment` (new, real CLI process with an existing lcov fixture)
- red: after A1 removed constructor environment reads but before A2 added outer forwarding, `dart test -j 2 test/cli_process_test.dart --plain-name "coverage resolves the outer off-platform environment"` -> `Expected: contains 'zci-off-platform-inconclusive'` but actual report ends at `coverage: FAIL — 0.00% < required 100.0%` (1 failed); log `/tmp/zci-159-a2-red.log`. This is an intermediate-cycle RED, not a failure on the original baseline: the original constructor also honors ambient environment at the outer CLI.
- fixture corrections before valid red: replaced expression-body and macOS `/var` absolute-path fixtures that produced a vacuous measurement; final fixture uses supported `SF:lib/demo.dart` with one uncovered line. Those setup runs were not behavioral evidence.
- green: `runLocalCi` resolves `ZCI_OFF_PLATFORM` once at the outer boundary and passes it explicitly to `CoverageCommand`. The A2 process regression and A1 nested-process regression both pass; `dart analyze --fatal-infos` is clean.
- refactor: no additional structure needed; environment resolution has one small boundary helper.
- commit: none (`--no-commit`).

## Discipline correction before A3

- A3 app-gate forwarding was initially wired with A2 before its own test. That portion was reverted before the A3 RED cycle and reapplied only after the new regression failed. A2 coverage CLI forwarding remains green and is unaffected.

## Cycle 3: A3 app-gate forwards the outer target

- test: `test/cli_process_test.dart::app-gate forwards the outer off-platform environment` (new, real app-gate CLI and coverage command with fake suite/formatter executables)
- red: after A1 removed constructor environment reads but before A3 restored explicit app-gate forwarding, `dart test -j 2 test/cli_process_test.dart --plain-name "app-gate forwards the outer off-platform environment"` -> `Expected: contains 'zci-off-platform-inconclusive'` but actual report ends at `coverage: FAIL — 0.00% < required 100.0%` and `app-gate: coverage failed (exit 1)` (1 failed); log `/tmp/zci-159-a3-red.log`. This is an intermediate-cycle RED, not a failure on the original baseline.
- green: explicit `offPlatformOs` forwarding was reapplied through `AppGate` after the RED. A3 and A2 process regressions pass, and the combined coverage/CLI/app-gate files passed 200 tests.
- refactor: `dart format` normalized the two edited test files; analysis and repository-wide format check are clean. Full suite `dart test -j 2` -> 1507 passed in 4m15s (local), log `/tmp/zci-159-full-suite.log`.
- commit: none (`--no-commit`).

## Cycle 4: A4 explicit-target calibration remains unchanged

- test: `test/coverage_command_test.dart` (`a bare number warns when the run is off-platform`; `the off-platform target is the calibrated entry when known`)
- baseline: both existing characterization tests pass against untouched explicit-target behavior; no new RED is claimed for this characterization row.
- green: both pass after the constructor and CLI boundary changes; the original bare-floor test also passes under ambient `ZCI_OFF_PLATFORM=linux`.
- refactor: none.
- commit: none (`--no-commit`).

## Evidence artifact corrections

- The first audit rejected `path::test name` references because this repository's deterministic auditor requires repository-relative `.dart` paths in the test column. The final list uses those paths and keeps test names in the behavior text.
- Duplicate inner rows initially added beneath the outer-only plan were removed rather than represented as independent behaviors with shared RED evidence. The final list contains only A1–A4.
- Acceptance criteria were rewritten to the auditor's `- [x] AC-N:` grammar; no criterion or test outcome changed.
- A later isolated test-commit check confirmed A1 RED on the unfixed library. A2/A3 passed there because the original outer CLI inherits and honors ambient environment; their recorded REDs belong to the intermediate state after A1 removed constructor reads and before outer forwarding was added. The final tests protect that forwarding contract.
- The same investigation found that the new child entrypoint used mutable `Directory.current`. It now resolves `package:zuraffa_ci/zuraffa_ci.dart` to its own package root, preventing a sibling test's working directory from selecting another checkout.
- Baseline reconciliation: the Baseline full-suite figure (1502 passed) was measured on an earlier tree than the branch head and does not reconcile with it. The head measures 1507 passed and this PR adds exactly three test blocks, which implies 1504 at the merge base `0187a18`; the figure is kept as historical evidence, not a reconciled count, and was not re-measured at the merge base.
