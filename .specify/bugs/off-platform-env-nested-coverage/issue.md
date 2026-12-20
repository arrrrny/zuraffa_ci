# Bug Issue: Off-platform env leaks into nested coverage tests and blocks release

- **Slug**: off-platform-env-nested-coverage
- **Fetched**: 2026-12-20T10:45:44Z
- **Issue**: 159
- **URL**: https://github.com/arrrrny/zuraffa_ci/issues/159
- **State**: open
- **Severity**: unknown
- **Author**: arrrrny
- **Labels**: bug

## Body

The clean production release gate for merged PR #156 fails on macOS before publication. `scripts/local_ci.sh --job analyze --job test` runs Ubuntu jobs off-platform and exports `ZCI_OFF_PLATFORM=linux` to the coverage step. The nested `dart test` process inherits that variable, so `CoverageCommand._resolveOffPlatform` treats every test Harness as off-platform even when the test did not request it.

Reproduction on the exact release commit `0187a1824ec561d6b0c2df27f13fe10d2cdcd987`:

- `dart test -j 2 test/coverage_command_test.dart --plain-name "a bare number stays the calibrated default"` -> PASS.
- `ZCI_OFF_PLATFORM=linux dart test -j 2 test/coverage_command_test.dart --plain-name "a bare number stays the calibrated default"` -> FAIL: expected output not to contain `no entry for`, actual output contains `coverage-floor: no entry for darwin; grading against the calibrated default 92.0`.

The production log is `/tmp/zci-1.5.0-production-pubdev.log`; the focused reproduction is `/tmp/zci-1.5.0-bare-floor-offplatform-repro.log`. pub.dev remains at 1.4.0 and no v1.5.0 tag was created.

## Expected

The off-platform target belongs to the outer workflow job, not to arbitrary nested test processes. A test that constructs `CoverageCommand` without `offPlatformOs` must retain its on-platform behavior even when the outer CI job is off-platform. The outer coverage command itself must still receive and honor the target for calibration.

## Acceptance criteria

- The focused test passes both with and without ambient `ZCI_OFF_PLATFORM=linux`.
- The explicit `Harness(offPlatformOs: "linux")` tests still pass, proving the outer calibration behavior remains.
- The clean release gate can run on macOS without changing test expectations or hiding a real failure.
- Add a regression test that reproduces the nested-process environment shape.

## Scope note

This is separate from the requested coverage optimization. `format_coverage` already receives `--package=.` and `--report-on=lib`; emitted-lcov integration evidence should independently prove dependency packages and test files are absent.

## Comments

**arrrrny** (2026-12-20): Forklift task `27ad9ce9-7886-4632-a89e-86bc6d354816` is claimed by `MacbookBro-i9`; the pool owns review and merge.
