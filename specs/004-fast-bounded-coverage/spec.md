# Feature Specification: Fast and Bounded `zci coverage`

**Feature Branch**: `feat/issue-149`
**Issue**: https://github.com/arrrrny/zuraffa_ci/issues/149
**Status**: In Progress

## Problem

`zci coverage` is the primary bottleneck and OOM failure source on local PR CI runs across the fleet (`arrrrny/forklift#2199`: 77-minute kernel OOM kill vs 16m15s plain suite on `zuraffa_codegen#935`):

1. `coverage:format_coverage` runs without `--package` or `--report-on`, formatting every transitive pub-cache dependency and test file before `_measure()` discards them.
2. `zci coverage` has no `--exclude-tags` or `--tags` flags, so CLI-shelling meta tests (e.g. `proof-chain`) run under VM coverage instrumentation.
3. All test files and the throwaway bootstrap test (importing every non-generated `lib/` file) run inside one monolithic `dart test --coverage` invocation, accumulating raw `.vm.json` hit maps in RAM.
4. There is no way to grade an already-produced `lcov.info` (`--lcov-input`), forcing repos to run the full test suite twice per PR.

## User Scenarios & Acceptance Criteria

- **US1 (P1) — Format-time filtering**: As an operator running `zci coverage`, `coverage:format_coverage` receives `--package=.` and `--report-on=<lib>` so pub-cache dependencies and test files are never formatted into `lcov.info`.
  - **AC-1**: Dart `coverage:format_coverage` invocation passes `--package=.` and `--report-on=<libRelative>`.
  - **AC-2**: Existing `--lib` customization is forwarded to `--report-on`.

- **US2 (P1) — Tag filtering**: As an operator running `zci coverage`, I can pass `--exclude-tags` and `--tags` (repeatable or comma-separated) to exclude slow CLI-shelling tests from coverage runs.
  - **AC-3**: `--exclude-tags` and `--tags` are forwarded to both `dart test` and `flutter test`.
  - **AC-4**: Blank tag values fail with exit code `2`.
  - **AC-5**: `--reuse-coverage` cache key includes normalized `tags` and `excludeTags` so runs with different tag filters never collide.

- **US3 (P1) — Chunked coverage collection**: As an operator running `zci coverage --batch-size <N>`, test files execute in bounded batches, raw `.vm.json` files are formatted and deleted immediately after each batch, the bootstrap test runs in its own final batch, and all batch lcov files are merged into the final report.
  - **AC-6**: `--batch-size` validates integer `>= 1` (else exit `2`).
  - **AC-7**: `LcovReport.merge` sums line hits per unique `SF:` path deterministically (sorted by path, sorted by line number) and `LcovReport.toLcov()` emits valid lcov.
  - **AC-8**: In batch mode, raw `.vm.json` directories are deleted after each batch formats to lcov, the bootstrap test runs in its own isolated final batch (preserving completeness / zero vacuous passes), and any failing batch exits `3` immediately with failure diagnostics.
  - **AC-9**: When `--batch-size` is omitted, single-invocation behavior is preserved.

- **US4 (P1) — Grade existing lcov (`--lcov-input`)**: As an operator avoiding duplicate full-suite runs, I can pass `--lcov-input <path>` to grade an existing `lcov.info` with the exact same measurement, exemption, floor, JSON, and exit-code contract.
  - **AC-10**: `--lcov-input <path>` skips spawning the test runner and formatter, grades the supplied lcov file, and returns `0`/`1` per `--min` / `--floor-file`.
  - **AC-11**: Missing `--lcov-input` file or combining `--lcov-input` with `--batch-size` exits `2`.

- **US5 (P2) — Help & CLI contract**: `zci coverage --help` documents the new flags and preserves all existing options and exit codes (`0`/`1`/`2`/`3`).
  - **AC-12**: `test/help_texts.dart` and `api.txt` match the updated help and public API surface.

## Out of Scope

- Changing `CoverageCommand`'s default `--min`, `--floor-file`, exemption policies, or exit codes.
- Modifying downstream repositories (`zuraffa_core`, `zuraffa_mutation_gate`) — tracked in separate issues.
