# TDD Test List — `004-fast-bounded-coverage`

| ID | Level | AC | Behavior | Test file | Status |
|---|---|---|---|---|---|
| B1 | unit | AC-7 | `LcovReport.merge` merges disjoint records and sums hits for overlapping `SF:`/`DA:` lines, sorted deterministically | `test/coverage_lcov_test.dart` | DONE |
| B2 | unit | AC-7 | `LcovReport.toLcov()` emits valid lcov that round-trips through `LcovReport.parse` (including empty report) | `test/coverage_lcov_test.dart` | DONE |
| B3 | acceptance | AC-1, AC-2 | `zci coverage` passes `--package=.` and `--report-on=<lib>` (default `lib` and custom `--lib`) to `coverage:format_coverage` | `test/coverage_command_test.dart` | DONE |
| B4 | acceptance | AC-3, AC-4, AC-5 | `--exclude-tags` / `--tags` accept repeatable & comma-separated tags, forward to `dart`/`flutter test`, exit `2` on blank tag, and vary `--reuse-coverage` cache key | `test/coverage_command_test.dart` | DONE |
| B5 | acceptance | AC-10, AC-11 | `--lcov-input` grades an existing lcov without invoking test/format processes, exits `2` on missing file or combined with `--batch-size` | `test/coverage_command_test.dart` | DONE |
| B6 | acceptance | AC-6, AC-8, AC-9 | `--batch-size` rejects `<1`/non-int with exit `2`, chunks test files + isolated bootstrap batch, deletes raw `.vm.json` per batch, merges lcov, handles Flutter batch fallback, exits `3` on red batch | `test/coverage_command_test.dart` | DONE |
