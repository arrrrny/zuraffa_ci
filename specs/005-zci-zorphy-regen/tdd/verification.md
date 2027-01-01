# TDD Verification — `005-zci-zorphy-regen`

**Verdict: PASS**

Feature: `zci zorphy regen` (issue #436). Branch `feat/issue-436`,
base `origin/master` (`7fd00cc`).

## Gates (all run on the branch HEAD)

| Gate | Result |
|---|---|
| `dart analyze --fatal-infos` | clean, no issues |
| `dart format --set-exit-if-changed .` | clean, 219 files |
| Full suite + coverage floor (`scripts/check_coverage.sh --floor-file coverage-floor.txt --exempt-file 'api_summary/**'`) | pass — suite green, coverage **94.63% >= 92.96%** required; `lib/src/zorphy.dart` 43/45 covered (the 2 uncovered lines are the constructor's default `emit`/`emitError` assignments) |
| `dart run zuraffa_ci:api_summary --check` | pass (api.txt regenerated) |
| `zfa tdd verify --branch` | **PASS (4/4 lib files test-first)** — test commit `f3f3764` precedes behavior commit `a2aaeea` |
| Mutation sweep, `lib/src/zorphy.dart` (16 mutants) | **16/16 detected, killRate 1.0, rating A** — focused sweep with the paired test as the command; working tree verified clean after each sweep |

## Test-first evidence

- RED: `dart test -j 2 test/zorphy_test.dart` → `00:00 +0 -1: Some tests failed.` (`'ZorphyCommand' isn't a type`)
- GREEN: `dart test -j 2 test/zorphy_test.dart` → `00:00 +11: All tests passed!`
- Help pins (real CLI through the dispatcher): `dart test -j 2 test/help_text_test.dart` → `01:43 +20: All tests passed!`

## Mutation survivor cycle

The first focused sweep killed 14/16; the 2 survivors shared one untested
cell — the >10-line output tail truncation (`tail.sublist(tail.length -
10)`), which the two-line failure-path test never executed. A discriminating
test (16-line output, asserts only the last ten lines are quoted) was added;
it is red against the `+ 10` mutant (RangeError) and green on the original.
The re-sweep killed 16/16. Census rows (per-line + span) are recorded in
`mutation-weights.txt`; `test/mutation_scope_inventory_test.dart` passes 6/6.

## Acceptance parity

Every acceptance criterion in `spec.md` (AC-1..AC-9) maps to a DONE behavior
in `tdd/test-list.md` (B1..B6). No waiver was needed: the paired test
`test/zorphy_test.dart` exactly mirrors `lib/src/zorphy.dart`.
