# Cycle Log: Scope the coverage resolver to the measured package

Append only. Newest last.

## Baseline

- commit: `6358e0a29ec9e148547985b523c52aa17706df31`.
- confirmed source path: `CoverageCommand` passes `--package=.`; `coverage` 1.16.2 `Resolver.create` enumerates the full package config for hit-map parsing and lcov emission.
- existing #160 characterization: dependency raw hit maps are removed before the formatter receives them; final core lcov has 167 unique `SF:` records, all under core `lib/`.

## Cycle 1: A2 scoped formatter package config

- test added: `test/coverage_command_test.dart::the formatter receives only the measured package config`.
- test harness: captures each `--packages=` JSON document while the formatter invocation is active, before workdir cleanup.
- behavioral RED: `dart test -j 2 test/coverage_command_test.dart --plain-name "the formatter receives only the measured package config"` -> exit 1; actual formatter argv contains `--package=.`; log `/tmp/zci-165-resolver-red.log`.
- green: focused scoped-config regression passed after passing the absolute measured root and one-package `--packages` file; log `/tmp/zci-165-resolver-green.log`.

## Cycle 2: A2 eliminate the consumer JSON read

- initial implementation selected the target entry by parsing the consumer JSON. Review correctly rejected that as still reading the full dependency config.
- decisive test: `consumer package JSON is not parsed to build the scoped map` writes malformed consumer JSON and requires the command to succeed with a one-package map.
- red: expected exit 0, actual exit 2; log `/tmp/zci-165-no-full-read-red.log`.
- implementation: removed `_measuredPackage`; generate the entry directly from package name, absolute measured root, and the existing standard `lib/` package URI.
- green: resolver group passed; log `/tmp/zci-165-no-full-read-green.log`.
- scope limit: nonstandard package-uri layouts are not preserved by direct generation. They need a separately specified metadata input; no silent full-config fallback was added.

## Regression integration

- Existing mocked fixtures lacked normal package metadata. The shared fixture now models a resolved package; no production check was weakened to accommodate it.
- App-gate's fake formatter now proves it receives `app_env` only and not `unrelated_dependency`; its original off-platform assertion passes; log `/tmp/zci-165-app-gate-green.log`.
- Focused coverage and CLI process files: 198/198 passed; log `/tmp/zci-165-focused-final.log`.
- Full suite: 1,519/1,519 passed; analyze no issues; format 130 files, 0 changed; log `/tmp/zci-165-full-suite-final.log`.

## Real formatter and end-to-end compatibility

- Fixture: `/tmp/zci-formatter-probe.MkPPJH`, `coverage` 1.16.2, 49 configured packages versus 1 scoped package.
- Full and scoped formatter lcov were byte-identical for target `package:demo/src/a.dart` and `file:` target records; dependency record was excluded by `--report-on=lib`.
- Large graph: 6,000 raw entries; full and scoped outputs byte-identical. Median of three runs: full 0.34s, scoped 0.31s. This small fixture does not support a dramatic speedup claim. Logs `/tmp/zci-165-timing-full-*.log` and `/tmp/zci-165-timing-scoped-*.log`.
- Real `zci coverage` with executed tests: 2/2 lines, 100%, only `lib/demo.dart` and `lib/src/a.dart`; log `/tmp/zci-165-final-e2e.log`.
- Real symlinked-root run: same 100% result and target-only sources; log `/tmp/zci-165-final-symlink.log`.
- Malformed consumer JSON makes the SDK's own `dart test` fail before formatting. That is SDK resolution, not a `zuraffa_ci` metadata read; the mocked command-boundary regression proves the latter independently.

## Committed branch audit

- History: test commit `7ecce50`, behavior commit `b00e62b`, base `2b6c132`.
- `zfa tdd verify --branch --base origin/master --no-tasks` with `zuraffa_codegen` 8.0.0-dev.52 -> PASS, 1/1 TEST_FIRST; log `/tmp/zci-165-branch-audit-dev52.log`.
- The same command with dev.51 reported false `NO_TEST` and expected `test/coverage/command_test.dart`; log `/tmp/zci-165-branch-audit-2.log`. Dev.52 was restored globally and is the authoritative result for this PR.
- Final fix and verification reports: `fix.md`, `test.md`; PR body: `pr-body.md`.
