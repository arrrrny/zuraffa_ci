# Bug Verification: Scope the coverage resolver to the measured package

- **Slug**: coverage-resolver-package-config
- **Tested**: 2026-12-20T12:34:59Z
- **Assessment**: ./assessment.md
- **Fix**: ./fix.md
- **Result**: verified
- **TDD verification**: `zfa tdd verify --branch --base origin/master --no-tasks` with dev.52 -> PASS, 1/1 TEST_FIRST

## Summary

The original resolver-enumeration path no longer reaches the formatter. The formatter receives a generated one-package map, unrelated dependencies are absent, and `zuraffa_ci` does not parse the consumer JSON to construct it. Real default and symlinked coverage runs remain correct and package-local.

## Checks Performed

| Check | Command / Action | Result | Notes |
| --- | --- | --- | --- |
| Original reproduction | Formatter argv before fix | pass (fixed) | Baseline used `--package=.`; RED log `/tmp/zci-165-resolver-red.log`. |
| No full-config read | `consumer package JSON is not parsed to build the scoped map` | pass | RED before direct generation, GREEN after; logs `/tmp/zci-165-no-full-read-red.log`, `/tmp/zci-165-no-full-read-green.log`. |
| Existing dependency filter | `dart test -j 2 test/coverage_command_test.dart` | pass | All #160 raw hit-map and bootstrap regressions remain green. |
| Focused regressions | `dart test -j 2 test/coverage_command_test.dart test/cli_process_test.dart` on `b00e62b` | pass | 198/198; log `/tmp/zci-165-rebased-focused.log`. |
| Full regression suite | `dart test -j 2` | pass | 1,519/1,519; log `/tmp/zci-165-full-suite-final.log`. |
| Lint / type-check | `dart analyze --fatal-infos` | pass | No issues. |
| Format | `dart format --output=none --set-exit-if-changed .` | pass | 130 files, 0 changed. |
| Branch TDD audit | `zfa tdd verify --branch --base origin/master --no-tasks` with dev.52 | pass | 1/1 TEST_FIRST; log `/tmp/zci-165-branch-audit-dev52.log`. |
| Real coverage | `zci coverage --min 100` on resolved fixture | pass | 2/2 lines, target `lib/` only. |
| Symlinked coverage | Same command through symlinked root | pass | 2/2 lines, target `lib/` only. |
| Formatter compatibility/timing | Full versus scoped `format_coverage` on 6,000 entries | pass | Byte-identical lcov; median 0.34s vs 0.31s over three runs. |

## Output Excerpts

- `zfa tdd verify --branch: PASS (1/1 lib file(s) test-first, base origin/master, head b00e62b)`
- `04:16 +1519: All tests passed!`
- `coverage: demo 2 / 2 executable lines covered (100.00%)`
- Real lcov sources: `lib/demo.dart`, `lib/src/a.dart` only.

## Residual Risks

- Nonstandard package-uri layouts are outside this direct-generation fix and need an explicit metadata input if required.
- The SDK still reads valid consumer metadata for its own `dart test`/`dart run` resolution. The fix scopes `zuraffa_ci` and formatter resolver behavior, not SDK package resolution.
- Timing improvement on the small real fixture was modest; no fleet-wide performance claim is made.
- The required mutation score has not been measured locally; the pool merge gate remains authoritative.
- Dev.51 produced a false `NO_TEST`; dev.52 passes. This is recorded, not hidden.

## Recommendation

Open the fix PR for pool review. The issue's resolver-enumeration symptom is verified fixed for the existing standard `lib/` package layout.
