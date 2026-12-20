# Cycle Log: Preserve Flutter's requested lcov output

Append only. Newest last.

## Baseline

- commit: `11e9611` (`origin/master` at task claim).
- confirmed source path: `CoverageCommand.run` passes the requested `--lcov` as Flutter's `--coverage-path`; `runOneBatch` copies `<root>/coverage/lcov.info` onto the same destination; outer cleanup recursively deletes a newly created `<root>/coverage`.
- issue acceptance: preserve the report or refuse up front; this implementation chooses preservation.

## Cycle 1: A1/A2 Flutter checkout-output alias

- test added: `test/coverage_command_test.dart::a Flutter --lcov aliases its checkout report and keeps the requested output`.
- initial RED on unmodified production code: relative output resolved against the process directory and `produced.copySync` raised `PathNotFoundException`; exit 1. Log `/tmp/zci-169-alias-red.log`.
- path-only intermediate RED: after resolving relative output against `root`, the requested report was deleted and the command returned the issue's exact exit 2, `coverage/lcov.info was not produced`. Log `/tmp/zci-169-alias-path-red.log`.
- GREEN after temporary Flutter output and protected final delivery: focused test passed; log `/tmp/zci-169-alias-green-1.log`.

## Cycle 2: A3 aliases, pre-existing files, and failure cleanup

- added normalized absolute/relative alias cases for both legacy checkout and direct `--coverage-path` writers, plus preservation of an existing `keep.txt`.
- red-suite RED: the first implementation preserved an undelivered requested report after exit 3; the test expected the original tree and failed. Log `/tmp/zci-169-red-suite-red.log`.
- implementation: track `finalReportDelivered`; only a successfully delivered final report survives cleanup. Failed runs remove the run-created checkout artifacts.
- GREEN: red-suite regression passed; log `/tmp/zci-169-red-suite-green.log`.
- test-double correction: removed an earlier Flutter branch that returned before the configurable writer, so the initial dual-writer evidence was invalid. Re-ran with one branch that explicitly selects legacy checkout versus direct output. The corrected fake initially lacked a parent directory for its extra temporary file in direct mode; fixed the fixture, not production behavior.
- final focused suite: 165/165 passed with both writer modes, aliases, pre-existing files, red-suite cleanup, and extra-artifact cleanup; log `/tmp/zci-169-coverage-final-focused.log`.

## Cycle 3: A4 batched Flutter output

- changed the existing mixed old/new Flutter batch test to request `--lcov coverage/lcov.info` and assert the merged report exists and contains the second batch's hit.
- focused batch regression passed; log `/tmp/zci-169-batch-collision.log`.
- the complete corrected coverage file also includes this case and passed 165/165; log `/tmp/zci-169-coverage-final-focused.log`.

## Cycle 4: stale evidence, unrelated files, and per-batch freshness

- unrelated-file RED: recursive cleanup deleted `coverage/other.tmp`; log `/tmp/zci-169-preserve-unrelated-red.log`. Implementation now removes only the known `coverage/lcov.info`, never recursive user content; GREEN `/tmp/zci-169-preserve-unrelated-green.log`.
- stale-report RED: a pre-existing report was accepted when Flutter wrote nothing and produced exit 0; log `/tmp/zci-169-stale-report-red.log`. `_FileStamp` records size, modification time, and SHA-256 before each batch, so unchanged stale content is not new output; GREEN `/tmp/zci-169-stale-report-green.log`.
- per-batch correction: moved the stamp inside `runOneBatch`; otherwise batch two could reuse batch one's report. The two-batch regression with a pre-existing directory passes; log `/tmp/zci-169-batch-stale-green.log`.

## Committed test-first evidence

- test commit `187202b` contains the regression tests and workflow artifacts with original production code. The decisive collision test fails at original `command.dart:783` (`PathNotFoundException`); log `/tmp/zci-169-test-only-commit-red.log`.
- production commit follows separately. Against the committed tests, all 167 coverage-command tests pass; log `/tmp/zci-169-production-commit-green.log`.

## Static and real Flutter verification

- `dart analyze --fatal-infos` -> no issues; log `/tmp/zci-169-analyze-frozen.log`.
- `dart format --output=none --set-exit-if-changed .` -> 130 files, 0 changed; log `/tmp/zci-169-format-frozen.log`.
- `dart run api_summary --check` -> exit 0; log `/tmp/zci-169-api-frozen.log`.
- Real Flutter 3.50.1 fixture `/tmp/zci-169-flutter-repro.kRBPjj`: `flutter pub get`, then the fixed CLI with `--lcov coverage/lcov.info` -> 2/2 executable lines, 100%, exit 0. The report survives with `SF:lib/demo.dart`, `LF:2`, `LH:2`; log `/tmp/zci-169-real-flutter-e2e.log`.
- Full `dart test -j 2`: pending serialization behind the active zorphy suite; hosted CI remains authoritative.
- Branch TDD audit: pending after the production commit.
- No full local mutation sweep will be run.
