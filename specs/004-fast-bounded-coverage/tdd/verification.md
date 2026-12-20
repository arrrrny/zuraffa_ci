# TDD Verification — `004-fast-bounded-coverage`

**Verdict**: `PASS`

## Acceptance Criteria Traceability

- **AC-1 / AC-2** (`--package=.` and `--report-on=<lib>` on `coverage:format_coverage`): PASS (`fast and bounded coverage (#149) format_coverage receives --package=. and --report-on=<lib>`).
- **AC-3 / AC-4 / AC-5** (`--exclude-tags`, `--tags`, blank-tag exit `2`, reuse cache key): PASS (`forwards --exclude-tags and --tags to dart and flutter test`, `rejects blank entries in --exclude-tags and --tags with exit 2`, `--reuse-coverage cache key varies with --exclude-tags and --tags`).
- **AC-6 / AC-8 / AC-9** (`--batch-size` validation, chunked execution, isolated bootstrap batch, per-batch raw deletion, Flutter checkout fallback cleanup, red batch exit `3`, single-run preserved when omitted): PASS.
- **AC-7** (`LcovReport.merge` + `LcovReport.toLcov()`): PASS (`test/coverage_lcov_test.dart`, `+23: All tests passed!`).
- **AC-10 / AC-11** (`--lcov-input` direct grading, missing file / `--batch-size` conflict exit `2`): PASS.
- **AC-12** (`test/help_texts.dart` and `api.txt`): PASS (`dart run api_summary --check`, `test/help_text_test.dart`).

## Test-First Evidence

- Cycle 1 (B1, B2): RED confirmed (`Member not found: 'LcovReport.merge'`, `The method 'toLcov' isn't defined`) → GREEN (`+23: All tests passed!`).
- Cycle 2 (B3–B6): RED confirmed (`+3 -7: Some tests failed` across format args, unknown options `--exclude-tags`, `--tags`, `--lcov-input`, `--batch-size`) → GREEN (`+196: All tests passed!` across all 4 coverage suites).

## Static Gates

- `dart format --output=none --set-exit-if-changed lib/src/coverage/lcov.dart lib/src/coverage/command.dart test/coverage_lcov_test.dart test/coverage_command_test.dart test/help_texts.dart` → `0 changed`
- `dart run api_summary --check` → exit `0`
- `dart analyze --fatal-infos` → `No issues found!`

## Residual Notes

- Existing `mutation-scope.xml` files (`lib/src/coverage/lcov.dart`, `lib/src/coverage/command.dart`) are unchanged in membership; zero new `lib/src/` files were added.
- Full-repo mutation sweep is hours locally per `.specify/memory/tdd-profile.md`, so CI/pool verification covers the full sweep.
