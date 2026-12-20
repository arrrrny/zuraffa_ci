# Tasks: Fast and Bounded `zci coverage`

## Phase 1: Behavior (TDD loop)

- [x] T001 [B1] `LcovReport.merge` combines disjoint and overlapping records by summing hits per line number, sorted by path and line number (`lib/src/coverage/lcov.dart`, `test/coverage_lcov_test.dart`)
- [x] T002 [B2] `LcovReport.toLcov()` serializes `SF:`, sorted `DA:`, `LF:`, `LH:`, and `end_of_record` round-tripping cleanly through `LcovReport.parse` (`lib/src/coverage/lcov.dart`, `test/coverage_lcov_test.dart`)
- [x] T003 [B3] `coverage:format_coverage` receives `--package=.` and `--report-on=<lib>` (including custom `--lib`) (`lib/src/coverage/command.dart`, `test/coverage_command_test.dart`)
- [x] T004 [B4] `--exclude-tags` and `--tags` (repeatable and comma-separated) are forwarded to `dart test` and `flutter test`, reject blank entries with exit `2`, and scope `--reuse-coverage` key (`lib/src/coverage/command.dart`, `test/coverage_command_test.dart`)
- [x] T005 [B5] `--lcov-input <path>` grades an existing lcov without running tests or formatter, exits `2` on missing file or when combined with `--batch-size` (`lib/src/coverage/command.dart`, `test/coverage_command_test.dart`)
- [x] T006 [B6] `--batch-size <N>` validates `N >= 1` (exit `2`), splits test files into deterministic batches plus an isolated bootstrap batch, formats and deletes raw `.vm.json` per batch, merges lcov, and returns exit `3` on batch failure (`lib/src/coverage/command.dart`, `test/coverage_command_test.dart`)

## Phase 2: Non-behavior wiring & verification

- [x] T007 Update `test/help_texts.dart` `coverageHelp` golden to match new options
- [x] T008 Regenerate `api.txt` golden (`dart run api_summary --write`) and verify `--check`
- [x] T009 Run `dart analyze --fatal-infos`, `dart format --output=none --set-exit-if-changed`, and coverage test suite + `specs/004-fast-bounded-coverage/tdd/verification.md`
