# Cycle Log: Preserve Flutter's requested lcov output

Append only. Newest last.

## Baseline

- commit: `11e9611` (`origin/master` at task claim).
- confirmed source path: `CoverageCommand.run` passes the requested `--lcov` as Flutter's `--coverage-path`; `runOneBatch` copies `<root>/coverage/lcov.info` onto the same destination; outer cleanup recursively deletes a newly created `<root>/coverage`.
- issue acceptance: preserve the report or refuse up front; this implementation chooses preservation.

## Cycle 1: A1 Flutter requested report survives

- test: `test/coverage_command_test.dart` (`a Flutter --lcov aliases its checkout report and keeps the requested output`).
- red: on unmodified production code, relative output resolved against the process directory and `produced.copySync` raised `PathNotFoundException`; exit 1. Log `/tmp/zci-169-alias-red.log`.
- red: after resolving relative output against `root`, the requested report was deleted and the command returned the issue's exact exit 2, `coverage/lcov.info was not produced`. Log `/tmp/zci-169-alias-path-red.log`.
- green: temporary Flutter output and protected final delivery made the focused test pass; log `/tmp/zci-169-alias-green-1.log`.

## Cycle 2: A2 checkout-output alias regression is decisive

- test: `test/coverage_command_test.dart` (`a Flutter --lcov aliases its checkout report and keeps the requested output`), exercising the exact path in AC-2.
- red: test-only commit `cc83385` with original production failed at original `command.dart:783` with `PathNotFoundException`; log `/tmp/zci-169-test-only-commit-red.log`.
- green: production commit `1dbb9f1` made the same committed test pass; log `/tmp/zci-169-production-commit-green.log`.

## Cycle 3: A3 aliases, pre-existing files, and failure cleanup

- test: `test/coverage_command_test.dart` (`normalized Flutter --lcov aliases preserve the report and existing files`; `cleanup preserves unrelated files beside the requested report`; `a stale checkout report is not accepted as new Flutter output`; `a red Flutter suite removes an undelivered requested report`).
- red: recursive cleanup deleted `coverage/other.tmp`; log `/tmp/zci-169-preserve-unrelated-red.log`.
- green: cleanup removed only the known `coverage/lcov.info`, never recursive user content; log `/tmp/zci-169-preserve-unrelated-green.log`.
- red: a pre-existing report was accepted when Flutter wrote nothing and produced exit 0; log `/tmp/zci-169-stale-report-red.log`.
- green: `_FileStamp` records size, modification time, and SHA-256 before each batch, so unchanged stale content is not new output; log `/tmp/zci-169-stale-report-green.log`.
- test-double correction: removed an earlier Flutter branch that returned before the configurable writer, so the initial dual-writer evidence was invalid. Re-ran with one branch that explicitly selects legacy checkout versus direct output. The corrected fake initially lacked a parent directory for its extra temporary file in direct mode; fixed the fixture, not production behavior.

## Cycle 4: A4 batched Flutter output and per-batch freshness

- test: `test/coverage_command_test.dart` (`--batch-size merges flutter batches including coverage/lcov.info fallback`; `a later Flutter batch cannot reuse the previous batch report`; `a red Flutter suite removes an undelivered requested report`).
- red: against original production from `cc83385`, the merged collision report did not exist (`Expected: true`, `Actual: false`); log `/tmp/zci-169-a4-original-red.log`.
- red: against the same original production, the later-batch freshness test returned exit 0 from stale output instead of the required exit 2; log `/tmp/zci-169-a4-freshness-original-red.log`.
- red: the first implementation preserved an undelivered requested report after exit 3; the test expected the original tree and failed. Log `/tmp/zci-169-red-suite-red.log`.
- green: the mixed old/new Flutter batch test requested `--lcov coverage/lcov.info` and asserted the merged report exists and contains the second batch's hit; log `/tmp/zci-169-batch-collision.log`.
- green: moving the stamp inside `runOneBatch` prevented batch two from reusing batch one's report; the two-batch regression with a pre-existing directory passes; log `/tmp/zci-169-batch-stale-green.log`.
- green: tracking `finalReportDelivered` made the red-suite cleanup regression pass; log `/tmp/zci-169-red-suite-green.log`.

## Committed test-first evidence

- test commit `cc83385` contains the regression tests and workflow artifacts with original production code. The decisive collision test fails at original `command.dart:783` (`PathNotFoundException`); log `/tmp/zci-169-test-only-commit-red.log`.
- production commit `1dbb9f1` follows separately. Against the committed tests, all 167 coverage-command tests pass; log `/tmp/zci-169-production-commit-green.log`.

## Static and real Flutter verification

- `dart analyze --fatal-infos` -> no issues; log `/tmp/zci-169-analyze-frozen.log`.
- `dart format --output=none --set-exit-if-changed .` -> 130 files, 0 changed; log `/tmp/zci-169-format-frozen.log`.
- `dart run api_summary --check` -> exit 0; log `/tmp/zci-169-api-frozen.log`.
- Real Flutter 3.50.1 fixture `/tmp/zci-169-flutter-repro.kRBPjj`: `flutter pub get`, then the fixed CLI with `--lcov coverage/lcov.info` -> 2/2 executable lines, 100%, exit 0. The report survives with `SF:lib/demo.dart`, `LF:2`, `LH:2`; log `/tmp/zci-169-real-flutter-e2e.log`.
- Full `dart test -j 2`: pending serialization behind the active zorphy suite; hosted CI remains authoritative.
- Branch TDD audit: `zfa tdd verify --branch --base origin/master --no-tasks` -> PASS, 1/1 lib file test-first; log `/tmp/zci-169-branch-audit-final.log`.
- No full local mutation sweep will be run.

## Cycle 5: PR #174 review diagnostic and help text

- test: `the overwrite diagnostic requires a changed Flutter checkout report` exercises a pre-existing checkout report with legacy and direct Flutter writers. On unfixed production, the direct writer emitted the false overwrite warning (`Expected: false`, `Actual: true`); log `/tmp/zci-174-review-red-diagnostic.log`.
- test: `--lcov help names the package-root resolution for relative paths` failed on unfixed production because the usage omitted package-root resolution; log `/tmp/zci-174-review-red-help.log`.
- green: gating the warning on `checkoutReportChanged` and documenting relative `--lcov` resolution made all 169 coverage-command tests pass; log `/tmp/zci-174-review-green-final.log`.
- static: `dart analyze --fatal-infos`, `dart run api_summary --check`, and `dart format --output=none --set-exit-if-changed .` pass after the final edit; logs `/tmp/zci-174-review-analyze.log`, `/tmp/zci-174-review-api.log`, and `/tmp/zci-174-review-format-final.log`.
- the branch was merged with current `origin/master` before delivery; no force-push was used. The complete repository suite and mutation certification remain owned by hosted CI.
