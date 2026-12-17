---
feature: 001-run-progress-reporting
verdict: FAIL
standard: .specify/extensions/tdd/templates/tdd-test-quality-rubric.md
verified_at: ef756db
behaviors: 34
proven: 25
likely: 0
test_after: 9
no_test: 0
high_smells: 0
criteria_total: 14
criteria_covered: 14
mutation_score: null # unmeasured locally: each mutant re-runs the whole suite
mutants_survived: 0 # 7 deliberate mutants sampled, all caught after U4's test was strengthened
suite: baseline 974 passed, 57 failed at 413aef1; touched files green
---

# TDD Verification: Observable Progress, Status and ETA

**Verdict: FAIL.** Nine behaviors have no recorded red: five units that passed
first-run and were validated by deliberate mutants instead (`U15`, `U16`, `U21`,
`U22`, `U25`) and all four acceptance behaviors (`A1-A4`), which were written
after their units. Everything else is in good shape: 25 behaviors carry a red in
the cycle log, no HIGH smell was found, and every acceptance criterion has at
least one test.

Note: this audit was run by the same session that wrote the tests, so it is not
independent. Every file was re-read from disk before judging.

## Test-first evidence

| Behavior | Class | Evidence |
| --- | --- | --- |
| U1-U13 | PROVEN | cycles 1-16 in the cycle log record the red output; each commit adds test and source together |
| U14 | PROVEN | red `Expected: ['one', 'two'] Actual: []`; commit `708fe62` |
| U15, U16 | TEST_AFTER | passed first-run; validated by a deliberate mutant (`['ab']` / `['out']`), not by a red |
| U17-U20 | PROVEN | reds recorded (`no progress line`, `<null>`, `0 unit`, `Expected: true`) |
| U21, U22 | TEST_AFTER | passed first-run; validated by deliberate mutants |
| U23 | PROVEN | red `Expected: 'prepare 4.0s...' Actual: <null>`; `1422b6d` |
| U24 | PROVEN | red `Expected: contains '--fail-fast'`; `2d74755` |
| U25 | TEST_AFTER | passed first-run; validated by a deliberate mutant |
| U26 | PROVEN | red `Expected: empty Actual: [...]`; `3fbae94` |
| U27-U30 | PROVEN | reds recorded (unknown flag / no progress lines) in the late loop record |
| A1-A4 | TEST_AFTER | acceptance compositions written after their units; no red was ever recorded |

## Findings

| # | Severity | Finding | Evidence |
| --- | --- | --- | --- |
| 1 | HIGH | No red was recorded for `A1-A4`: the outer loop was closed after the units, so the acceptance tests cannot show they would have failed. | `specs/001-run-progress-reporting/tdd/cycle-log.md` |
| 2 | HIGH | `U15`, `U16`, `U21`, `U22`, `U25` have no red either; the mutant check is good evidence but not the class the rubric asks for. | `test/process_stream_test.dart`, `test/coverage_command_test.dart` |
| 3 | MED | The test list's `test` column is empty for most DONE rows; the names live in the cycle log only, so traceability is manual. | `tdd/test-list.md` |
| 4 | MED | Mutation is unmeasured: a local sweep re-runs the whole suite per mutant (hours). | `tdd-profile.md` |
| 5 | MED | `A1-A4` bundle several assertions each (eager tests): one failure does not say which property broke. | `test/coverage_command_test.dart` |
| 6 | LOW | Exact rendered strings are pinned in a few renderer tests, so a wording change breaks several tests at once. | `test/progress_test.dart` |

## Mutation results

The repository's mutation gate (`zuraffa_mutation_gate`) exists but a scoped run is
hours locally, so only deliberate mutants were used, on 7 behaviors:

| Mutant | Behavior | Caught | Judgment |
| --- | --- | --- | --- |
| phase reset removed | U4 | No at first | Test was weak; strengthened, then caught (`Expected: <10> Actual: <null>`) |
| final line flush removed | U15 | Yes | `Expected: ['ab', 'tail'] Actual: ['ab']` |
| stderr not pumped | U16 | Yes | `Expected: contains all of ['out', 'err'] Actual: ['out']` |
| non-matching line throws | U20 | Yes | run failed |
| progress forced on under `none` | U21 | Yes | `Expected: empty Actual: [...]` |
| JSON rendering bypassed | U22 | Yes | `Expected: non-empty Actual: []` |
| terminal event skipped on red | U25 | Yes | `Expected: non-empty Actual: []` |

## Traceability

| Criterion | Tests | End to end |
| --- | --- | --- |
| US1-1, US1-2 | A1, U17, U18, U19 | Yes for A1 |
| US1-3 | U5 | No (unit only) |
| US1-4, US1-5 | A2, U21, U23 | Yes for A2 |
| US2-1, US2-2 | A3, U22, U10 | Yes for A3 |
| US2-3, US2-4, US2-5 | U9, U4, U27 | No (units only) |
| US3-1, US3-2 | A4, U24, U25, U26 | Yes for A4 |
| US3-3, US3-4 | U20, U12 | No (units only) |

Untested criteria: none. Tests tracing to nothing: none. Criteria without an
end-to-end test: 6.

## What was not audited

- The full suite was not re-run: it takes 26 minutes and is red on master for
  pre-existing reasons (57 failures, dominated by 30 s timeouts under host load).
  Only the touched test files were run, and they are green.
- Mutation testing was not run (hours locally); the deliberate-mutant sample above
  is not exhaustive.
- Performance of the progress rendering itself was not measured.
- The other commands' adoption (`U27-U30`) was graded from their own test files,
  not from a real long-running invocation.
