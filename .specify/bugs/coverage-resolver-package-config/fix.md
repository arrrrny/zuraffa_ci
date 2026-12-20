# Bug Fix: Scope the coverage resolver to the measured package

- **Slug**: coverage-resolver-package-config
- **Fixed**: 2026-12-20T12:34:59Z
- **Assessment**: ./assessment.md
- **Status**: applied
- **TDD artifacts**: ./tdd/test-list.md, ./tdd/cycle-log.md

## Summary

`CoverageCommand` now generates a temporary one-package config directly from the measured package name, absolute root, and standard `lib/` package URI. `format_coverage` receives that file through `--packages` plus the absolute measured root through `--package`, so its resolver no longer discovers and enumerates unrelated dependencies. `zuraffa_ci` does not parse the consumer's full package config to construct the scoped map.

## Changes

| File | Change | Notes |
| --- | --- | --- |
| `lib/src/coverage/command.dart` | modified | Generate one-package metadata in the existing temp workdir and pass it to the Dart formatter. |
| `test/coverage_command_test.dart` | modified | Capture formatter package maps; prove unrelated packages are excluded and consumer JSON is not parsed. Model normal resolved fixtures. |
| `test/cli_process_test.dart` | modified | Prove the real app-gate formatter boundary receives only the measured package. |
| `.specify/bugs/coverage-resolver-package-config/` | added | Issue, assessment, plan, tasks, fix/test reports, and TDD evidence. |

## Tests Added or Updated

- `test/coverage_command_test.dart::the formatter receives only the measured package config` — original RED on `--package=.`, then GREEN with a one-package map.
- `test/coverage_command_test.dart::consumer package JSON is not parsed to build the scoped map` — RED when target selection parsed malformed consumer JSON, GREEN after direct generation.
- `test/cli_process_test.dart::app-gate forwards the outer off-platform environment` — fake formatter now rejects unrelated package metadata while preserving the original off-platform assertion.
- Existing #160 dependency hit-map, symlink, custom measurement path, batching, and bootstrap tests remain green.

## Local Verification

- Focused coverage and CLI process files on rebased `b00e62b` -> 198/198 passed; log `/tmp/zci-165-rebased-focused.log`.
- Full suite -> 1,519/1,519 passed; `dart analyze --fatal-infos` no issues; format 130 files, 0 changed; log `/tmp/zci-165-full-suite-final.log`.
- `zfa tdd verify --branch --base origin/master --no-tasks` with `zuraffa_codegen` 8.0.0-dev.52 -> PASS, 1/1 TEST_FIRST; test commit `7ecce50` precedes behavior commit `b00e62b`; log `/tmp/zci-165-branch-audit-dev52.log`.
- Real `zci coverage` with executed tests -> 2/2 lines, 100%, only target `lib/` sources; log `/tmp/zci-165-final-e2e.log`.
- Real symlinked-root run -> same 100% and target-only sources; log `/tmp/zci-165-final-symlink.log`.
- Real formatter comparison on 6,000 raw entries -> byte-identical full/scoped lcov; median of three runs full 0.34s, scoped 0.31s. No dramatic speedup is claimed.

## Deviations from Assessment

- The first implementation selected target metadata by parsing the consumer JSON. A decisive RED test proved that still read the full file, so it was replaced with direct generation from the measured root and the existing standard `lib/` package-uri contract.
- Nonstandard package-uri layouts are not preserved by direct generation. They require a separately specified metadata input; this PR does not silently read the full config or claim those layouts are supported.
- Dev.51 reported a false `NO_TEST` for the established flat suite. The requested dev.52 auditor recognizes the import graph and passes TEST_FIRST; both logs are retained rather than hiding the toolchain difference.

## Follow-ups

- Let the pool complete review, fixes, and merge.
- If nonstandard package-uri layouts must be supported, specify an explicit metadata input in a follow-up rather than reintroducing a full dependency-config read.
- Run the repository's required mutation gate through the pool merge flow; the branch audit proves commit order, not mutation score.
