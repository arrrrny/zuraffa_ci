---
feature: off-platform-env-nested-coverage
loop: outside-in
profile: .specify/memory/tdd-profile.md
spec_criteria: 4
planned_at: 0187a18
updated_at: 0187a18
suite_baseline: green
---

# Test List: Scope off-platform calibration to the outer CI command

## Outer loop: acceptance behaviors

| id | behavior | traces | kind | state | test |
| --- | --- | --- | --- | --- | --- |
| A1 | A direct command without an explicit target stays on-platform under ambient `ZCI_OFF_PLATFORM=linux` in a real nested process (`ambient off-platform env does not change a direct command`) | AC-1 | example | GREEN | test/coverage_command_test.dart |
| A2 | The outer `zci coverage` process resolves ambient `ZCI_OFF_PLATFORM` and preserves calibrated-floor behavior (`coverage resolves the outer off-platform environment`) | AC-2 | example | GREEN | test/cli_process_test.dart |
| A3 | The outer `zci app-gate` process forwards its resolved target to the coverage step (`app-gate forwards the outer off-platform environment`) | AC-3 | example | GREEN | test/cli_process_test.dart |
| A4 | An explicit constructor target retains normalized off-platform calibration (`a bare number warns when the run is off-platform`; `the off-platform target is the calibrated entry when known`) | AC-4 | characterization | BASELINE | test/coverage_command_test.dart |

## Out of scope

- Dependency raw hit-map filtering: tracked separately by `zuraffa_ci#160`.
- Floor values and explicit-target calibration semantics: unchanged.
- Separate unit rows duplicating A1–A3: this bug fix was planned outer-only; each acceptance behavior is exercised through its real public entry point.

## Verification commands

- Single test: `dart test {file} -n "{name}"`
- File: `dart test {file}`
- Full suite: `dart test -j 2`
- Analyze: `dart analyze --fatal-infos`
- Format: `dart format --set-exit-if-changed .`
