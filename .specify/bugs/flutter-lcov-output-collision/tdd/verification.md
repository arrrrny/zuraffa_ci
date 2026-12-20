---
feature: flutter-lcov-output-collision
verdict: PASS_WITH_GAPS
standard: tdd-test-quality-rubric.md
verified_at: 1dbb9f1
behaviors: 4
proven: 4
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

# TDD Verification: flutter-lcov-output-collision

**Verdict: PASS_WITH_GAPS.** no blocking findings; some evidence is weak.

## Test-first evidence

| Behavior | Class | Evidence |
| -------- | ----- | -------- |
| A1 | PROVEN | A relative Flutter `--lcov coverage/lcov.info` keeps a valid requested report (`a Flutter --lcov aliases its checkout report and keeps the requested output`) |
| A2 | PROVEN | The Flutter checkout-output alias regression fails on the old implementation (`a Flutter --lcov aliases its checkout report and keeps the requested output`) |
| A3 | PROVEN | Absolute/normalized aliases never self-copy and pre-existing user files survive (`normalized Flutter --lcov aliases preserve the report and existing files`; `cleanup preserves unrelated files beside the requested report`; `a stale checkout report is not accepted as new Flutter output`) |
| A4 | PROVEN | Batched Flutter reports merge to the requested path and red suites keep exit 3 (`--batch-size merges flutter batches including coverage/lcov.info fallback`; `a later Flutter batch cannot reuse the previous batch report`; `a red Flutter suite removes an undelivered requested report`) |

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

## PR #174 review-fix addendum

- The earlier verdict above applies to the original four behaviors at `1dbb9f1`; it is not represented as a fresh audit of the review-fix commits.
- Review regression A5 has separate RED evidence in `/tmp/zci-174-review-red-diagnostic.log` and `/tmp/zci-174-review-red-help.log` before the production edit.
- After the fix, `dart test -j 2 test/coverage_command_test.dart` passed 169/169 (`/tmp/zci-174-review-green-final.log`). Analyze, API golden, and repository formatting also passed (`/tmp/zci-174-review-analyze.log`, `/tmp/zci-174-review-api.log`, `/tmp/zci-174-review-format-final.log`).
- The complete repository suite and mutation score remain unmeasured locally; hosted CI owns that certification.
