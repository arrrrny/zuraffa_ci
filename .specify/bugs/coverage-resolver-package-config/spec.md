# Specification: Scope the coverage resolver to the measured package

## Background

Raw dependency hit maps are filtered before formatting, but `format_coverage --package=.` still discovers every package in the consumer's package config for both hit-map resolution and lcov emission.

## Acceptance criteria

- [x] AC-1: Dependency raw hit maps remain excluded before parsing and merging.
- [x] AC-2: Formatter resolver creation receives only the measured package and does not enumerate unrelated dependency packages.
- [x] AC-3: Target `package:` and `file:` sources, symlinked checkouts, custom lib paths, and the completeness bootstrap resolve correctly for the existing standard `lib/` package layout.
- [x] AC-4: Final lcov remains restricted to the measured `lib/`, with before/after timing recorded on a nontrivial dependency graph.

## Functional requirements

- **FR-1:** Supply `format_coverage` an explicit temporary package-spec file containing only the measured package.
- **FR-2:** Generate that entry directly from the measured package name, absolute root, and the existing standard `lib/` package URI; do not parse the consumer's full package config in `zuraffa_ci`.
- **FR-3:** Keep `dart run coverage:format_coverage` resolving from the consumer root so the SDK can locate the development dependency; scope only the formatter resolver input.
- **FR-4:** Add no runtime dependency and preserve existing cleanup and error contracts.

## Out of scope

- Changing coverage floors, test expectations, or the #163 raw hit-map filter.
- Flutter's direct lcov path, which does not invoke `format_coverage`.
- Replacing the upstream `coverage` package.
- Preserving nonstandard package-uri layouts that differ from the package's existing `lib/` bootstrap contract. Supporting those without reading the consumer config requires a separately specified metadata input; this fix does not silently claim them.
