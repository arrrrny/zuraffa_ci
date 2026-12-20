# Bug Assessment: Scope coverage resolver package config to the measured package

- **Slug**: coverage-resolver-package-config
- **Created**: 2026-12-20T12:06:04Z
- **Source**: https://github.com/arrrrny/zuraffa_ci/issues/165
- **Verdict**: valid, confirmed in coverage 1.16.2 source
- **Severity**: unknown

## Report

The final lcov is package-local and #163 filters dependency raw hit maps before parsing. The formatter still discovers and enumerates every package in the measured checkout's `.dart_tool/package_config.json`, so the broader dependency-scan complaint remains valid.

## Symptom

`zci coverage` invokes `coverage:format_coverage --package=.`; both hit-map parsing and lcov emission call `Resolver.create`, which loads every package entry from the consumer's full package config.

## Reproduction

Inspect a real formatter invocation from `CoverageCommand` and the `coverage` 1.16.2 resolver:

1. `lib/src/coverage/command.dart` passes `--package=.`.
2. `coverage/bin/format_coverage.dart:74-80,90-96` passes that path to `HitMap.parseFiles` and `Resolver.create`.
3. `coverage/lib/src/resolver.dart:167-172` calls `findPackageConfig` and builds a map entry for every configured package.

The regression must prove the formatter receives a scoped package map that excludes an unrelated configured package, then run the real formatter against target `package:` and `file:` records.

## Suspected Code Paths

- `lib/src/coverage/command.dart`: formatter argument construction and temporary workdir lifecycle.
- `test/coverage_command_test.dart`: formatter-boundary harness and existing #160 dependency hit-map regressions.
- `coverage` 1.16.2 `--packages=<file>`: explicit package-spec input that avoids `findPackageConfig` enumeration.

## Root Cause

Passing the consumer root as `--package=.` makes the upstream formatter discover the full package config. `--report-on=lib` only filters emitted records and cannot scope resolver creation.

## Proposed Remediation

Write a temporary package config in the existing coverage workdir containing only the measured package, preserving its configured root and `packageUri` (normally `lib/`). Pass that file through `format_coverage --packages=<path>` instead of `--package=.`. Keep the process working directory at the measured root so `dart run coverage:format_coverage` resolves the consumer's development dependency. Verify target `package:` and `file:` URI resolution, symlinked roots, custom lib paths, bootstrap folding, malformed-config failure behavior, and unchanged final lcov. Do not add a runtime dependency.

## Risks & Considerations

- A hand-written config must use absolute file URIs so its temp location cannot change package resolution.
- Omitting `--package` also omits that root from the resolver's known roots; test `file:` records and symlink canonicalization explicitly.
- The full consumer package config is still needed by `dart run` to locate `coverage`; only the formatter's resolver input should be scoped.
- Raw dependency hit maps must remain filtered by #163.
- Record real before/after timing on a nontrivial package graph; do not infer improvement from mocked tests.

## Open Questions

- Does the scoped map need any entry beyond the measured package for the retained target-only hit maps? Real `coverage` 1.16.2 comparison says no for the retained target `package:` and `file:` records; full and scoped lcov were byte-identical.

## Scope Clarification

The acceptance contract is that the **formatter resolver does not enumerate unrelated packages**. The final implementation generates the one-package map directly from the measured package name, absolute root, and standard `lib/` package URI. `zuraffa_ci` does not parse the consumer JSON; a regression with malformed consumer JSON proves that independence at the command boundary. The SDK still requires valid consumer metadata for its own `dart test`/`dart run` resolution, which is separate from this command's metadata read.

Nonstandard package-uri layouts are not preserved by this direct-generation approach. They need a separately specified metadata input rather than silently reading the full dependency config.
