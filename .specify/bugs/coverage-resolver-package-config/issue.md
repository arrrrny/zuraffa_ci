# Bug Issue: Scope coverage resolver package config to the measured package

- **Slug**: coverage-resolver-package-config
- **Fetched**: 2026-12-20T12:06:04Z
- **Issue**: 165
- **URL**: https://github.com/arrrrny/zuraffa_ci/issues/165
- **State**: open
- **Severity**: unknown
- **Author**: arrrrny
- **Labels**: spec
- **Pool task**: `97573f7c-3395-469d-9ad2-489c461ad457`, claimed by `MacbookBro-i9`, priority 100

## Body

PR #163 / issue #160 filters raw VM hit-map entries before `HitMap.parseFiles`, and its regression test proves dependency entries never reach `format_coverage`. However, the formatter is still invoked as:

```bash
dart run coverage:format_coverage --package=. --report-on=lib ...
```

In `coverage` 1.16.2, both `HitMap.parseFiles` and the later `Resolver.create` call `_parsePackage(packagePath)`, which calls `findPackageConfig(Directory(packagePath))` and builds a map for **every** entry in `.dart_tool/package_config.json` (`lib/src/resolver.dart:167-172`). `format_coverage.dart:90-96` creates that resolver again for lcov emission.

Therefore #163 eliminates dependency hit-map parsing/merging, but not the full dependency package-metadata scan. The stronger statement "coverage does not search every dependency package" is not yet true.

## Evidence

- `zuraffa_ci` merged master `6358e0a29ec9e148547985b523c52aa17706df31`, `lib/src/coverage/command.dart:791-799` invokes `--package=.`.
- `coverage` 1.16.2 `lib/src/hitmap.dart:163-189` calls `Resolver.create` while parsing files.
- `coverage` 1.16.2 `bin/format_coverage.dart:90-96` calls it again for output.
- `coverage` 1.16.2 `lib/src/resolver.dart:167-172` reads the complete package config and returns every package URI.
- Core verification after #163: 167 unique `SF:` records, all in the target `lib/`; zero pub-cache/test paths. This proves report scope, not resolver scope.

## Requested change

Scope resolver creation to the measured package instead of passing the consumer root as `--package=.`. Options include a temporary package config containing only the target package (and required SDK/package mapping), a scoped resolver API in `coverage`, or another approach that preserves package: and file: URI resolution plus bootstrap completeness.

Add a regression that proves an unrelated package in `.dart_tool/package_config.json` is not read or inserted into the resolver map, not merely absent from final lcov. Preserve the existing #160 proof that dependency raw hit maps never reach `HitMap.parseFiles`.

## Acceptance criteria

- [ ] Dependency raw hit maps are still excluded before parsing/merging.
- [ ] Resolver creation does not enumerate unrelated dependency packages from the consumer's full package config.
- [ ] Target package `package:` and `file:` sources, symlinked checkouts, and the completeness bootstrap still resolve correctly.
- [ ] Final lcov remains restricted to the measured `lib/`, with before/after timing recorded on a nontrivial dependency graph.

## Comments

None at fetch time. Forklift marked the issue in flight when task `97573f7c-3395-469d-9ad2-489c461ad457` was claimed.
