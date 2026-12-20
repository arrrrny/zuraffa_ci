# Plan: Scope the coverage resolver to the measured package

## Components

- `lib/src/coverage/command.dart`: create the scoped package-spec JSON in the existing temp workdir and pass it via `--packages` to the Dart formatter.
- `test/coverage_command_test.dart`: capture formatter package-spec input and assert unrelated packages are absent; retain all #160 raw hit-map tests.
- Real formatter fixture: prove target `package:` and `file:` sources and final lcov behavior with `coverage` 1.16.2.

## Contract

The scoped config names only the measured package and preserves its package root and package URI. The consumer's full package config remains available to `dart run`, but is not supplied to the coverage resolver. Missing or malformed target metadata fails honestly rather than silently widening the resolver.

## Verification

1. Run the new formatter-boundary test RED against `--package=.`.
2. Implement the smallest scoped-config change and run it GREEN.
3. Run existing #160, symlink, custom-lib, bootstrap, batching, analyze, and format tests.
4. Exercise the real formatter with target and unrelated package records and compare final lcov.
5. Measure before/after formatting on a nontrivial raw hit map and record actual results.
