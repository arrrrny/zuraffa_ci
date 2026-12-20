---
feature: off-platform-env-nested-coverage
verdict: PASS_WITH_GAPS
standard: tdd-test-quality-rubric.md
verified_at: 0187a18
behaviors: 4
proven: 3
likely: 0
test_after: 0
no_test: 0
high_smells: 0
criteria_total: 4
criteria_covered: 4
mutation_score: unmeasured
mutants_survived: 0
suite: not run (auditor does not run the suite)
---

# TDD Verification: off-platform-env-nested-coverage

**Verdict: PASS_WITH_GAPS.** no blocking findings; some evidence is weak.

## Test-first evidence

| Behavior | Class | Evidence |
| -------- | ----- | -------- |
| A1 | PROVEN | A direct command without an explicit target stays on-platform under ambient `ZCI_OFF_PLATFORM=linux` in a real nested process (`ambient off-platform env does not change a direct command`) |
| A2 | PROVEN | The outer `zci coverage` process resolves ambient `ZCI_OFF_PLATFORM` and preserves calibrated-floor behavior (`coverage resolves the outer off-platform environment`) |
| A3 | PROVEN | The outer `zci app-gate` process forwards its resolved target to the coverage step (`app-gate forwards the outer off-platform environment`) |
| A4 | NOT_APPLICABLE | An explicit constructor target retains normalized off-platform calibration (`a bare number warns when the run is off-platform`; `the off-platform target is the calibrated entry when known`) |

## Findings

| # | Severity | Finding | Evidence |
| - | -------- | ------- | -------- |
| - | - | none | - |

## Mutation results

Scope: skipped (quick).
Measured: false.

No mutants recorded.

## Traceability

Criteria total: 4. Covered: 4.

## What was not audited

Mutation was scoped to the feature's files, not the whole repository.
Performance and load behavior: not assessed.
The suite was not executed; the audit reads evidence, it does not grade a pass.
