## Summary

Generates a temporary one-package config directly from the measured package name, absolute root, and standard `lib/` package URI. `format_coverage` receives it through `--packages` plus the absolute root through `--package`, so resolver creation no longer enumerates unrelated dependencies. `zuraffa_ci` does not parse the consumer's full package config to build the map.

## Changes

- `lib/src/coverage/command.dart`: write the scoped map in the existing temp workdir and pass it to the formatter.
- `test/coverage_command_test.dart`: prove unrelated packages are excluded and malformed consumer JSON is not parsed by `zuraffa_ci`.
- `test/cli_process_test.dart`: prove the real app-gate formatter receives only the measured package.
- Existing #160 dependency hit-map filtering remains unchanged and green.

## Verification

- Focused rebased tests: 198/198 passed (`/tmp/zci-165-rebased-focused.log`).
- Full suite: 1,519/1,519 passed; analyze clean; format 130 files, 0 changed (`/tmp/zci-165-full-suite-final.log`).
- `zfa tdd verify --branch --base origin/master --no-tasks` with `zuraffa_codegen` 8.0.0-dev.52: PASS, 1/1 TEST_FIRST. Test commit `7ecce50` precedes behavior commit `b00e62b` (`/tmp/zci-165-branch-audit-dev52.log`).
- Real `zci coverage` with executed tests: 2/2 lines, 100%, only target `lib/` sources (`/tmp/zci-165-final-e2e.log`).
- Real symlinked-root coverage: same result (`/tmp/zci-165-final-symlink.log`).
- Real formatter comparison on 6,000 entries: byte-identical full/scoped lcov; median of three runs 0.34s full vs 0.31s scoped. No dramatic speedup claimed.

## Scope and limitations

- The SDK still requires valid consumer metadata for its own `dart test`/`dart run` resolution. This fix scopes `zuraffa_ci` metadata generation and formatter resolver enumeration, not SDK resolution.
- Nonstandard package-uri layouts are not preserved by direct generation. They need a separately specified metadata input; this PR does not reintroduce a full-config read or claim those layouts are supported.
- Dev.51 reported a false `NO_TEST` for the established flat suite; dev.52 recognizes the import graph and passes. Both audit logs are retained in the bug evidence.
- Mutation score was not measured locally; the pool merge gate remains authoritative.

Assessment: `.specify/bugs/coverage-resolver-package-config/assessment.md`
Fix: `.specify/bugs/coverage-resolver-package-config/fix.md`
Verification: `.specify/bugs/coverage-resolver-package-config/test.md`

Closes #165
