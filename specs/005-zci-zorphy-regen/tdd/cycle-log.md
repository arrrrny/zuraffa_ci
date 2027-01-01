# TDD Cycle Log — `005-zci-zorphy-regen`

## Baseline

- Branch: `feat/issue-436` (branched from `7fd00cc`, matches `origin/master`)
- Full suite baseline `dart test -j 2` on master before any edit: 2321
  passing, 3 skipped; the only 2 failures were caused by this branch's own
  in-flight edits landing mid-run (a transient help-text load error and the
  not-yet-added mutation-scope entry) — no pre-existing red on master.
- Targeted baseline: `test/zorphy_test.dart` did not exist — the RED phase
  starts from "member not found" compile errors.

## Cycle 1 — B1..B5 (`ZorphyCommand`)

- **RED evidence**
- `dart test -j 2 test/zorphy_test.dart` → `00:00 +0 -1: Some tests failed.` (`'ZorphyCommand' isn't a type` — the command does not exist yet)
- **GREEN**: implemented `ZorphyCommand` in `lib/src/zorphy.dart` plus the
  dispatcher, barrel and help wiring.
- `dart test -j 2 test/zorphy_test.dart` → `00:00 +10: All tests passed!`
- `dart test -j 2 test/help_text_test.dart` → `01:43 +20: All tests passed!`
  (includes the new `zorphy --help` pin, which drives the real CLI through
  the dispatcher)

## Cycle 2 — mutation survivors (tail-truncation branch)

- Focused sweep `dart run zuraffa_mutation_test -f all -o … --allow-local-full
  -j 2 <single-file manifest>` (command `dart test -j 2 test/zorphy_test.dart`):
  14/16 detected, 2 undetected — both on the >10-line output tail branch
  (`tail.sublist(tail.length - 10)`), which the two-line failure-path test
  never executed.
- **RED evidence** (mutant `tail.length - 10` → `tail.length + 10` applied
  temporarily): `dart test -j 2 test/zorphy_test.dart -n "last ten output
  lines"` → the new test fails (RangeError from `sublist` out of range).
- **GREEN**: added the 16-line truncation test; restored the source.
  `dart test -j 2 test/zorphy_test.dart` → `00:00 +11: All tests passed!`
- Re-sweep: **16/16 detected, killRate 1.0, rating A** (report graded from
  `mutation-test-report.json`; working tree verified clean afterwards).
