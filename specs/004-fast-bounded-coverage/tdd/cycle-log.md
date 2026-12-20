# TDD Cycle Log — `004-fast-bounded-coverage`

## Baseline

- Branch: `feat/issue-149` (branched from `d12fff2`)
- Targeted baseline: `dart test -j 2 test/coverage_lcov_test.dart test/coverage_command_test.dart` → `+150: All tests passed!`

## Cycle 1 — B1 + B2 (`LcovReport.merge`, `LcovReport.toLcov`)

- **RED**: `dart test test/coverage_lcov_test.dart` → exit 1 (`Member not found: 'LcovReport.merge'`, `The method 'toLcov' isn't defined for the type 'LcovReport'`).
- **GREEN**: Added `LcovReport.merge` and `LcovReport.toLcov` in `lib/src/coverage/lcov.dart`. `dart test test/coverage_lcov_test.dart` → `+23: All tests passed!`

## Cycle 2 — B3 + B4 + B5 + B6 (`CoverageCommand`)

- **RED**: `dart test test/coverage_command_test.dart -n "fast and bounded coverage"` → `+3 -7: Some tests failed`:
  - `format_coverage` missing `--package=.` / `--report-on=lib`
  - unknown options `--exclude-tags`, `--tags`, `--lcov-input`, `--batch-size` (exit 2)
- **GREEN**: Implemented `--package=. --report-on=$libRelative`, `_parseTags` + `--tags`/`--exclude-tags` forwarding + reuse key inclusion, `--lcov-input` direct grading + validation, `--batch-size` chunked execution + isolated bootstrap batch + per-batch raw deletion + Flutter checkout fallback cleanup + `LcovReport.merge`.
  - First run caught `min ?? 100` promotion inside closure (`runOneBatch`).
  - Second run: `+9 -1` — test expectation in B5 had `4/5` instead of actual `5/6` (`a.dart` 2/3 + `b.dart` 2/2 + `anchors.dart` 1/1 after `$` exemption). Updated expectation to `5/6`.
