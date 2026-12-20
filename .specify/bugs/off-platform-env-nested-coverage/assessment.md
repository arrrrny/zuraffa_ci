# Bug Assessment: Off-platform env leaks into nested coverage tests and blocks release

- **Slug**: off-platform-env-nested-coverage
- **Created**: 2026-12-20T10:45:44Z
- **Source**: https://github.com/arrrrny/zuraffa_ci/issues/159
- **Verdict**: valid, reproduced on commit 0187a18
- **Severity**: release blocker

## Report

An outer off-platform workflow exports `ZCI_OFF_PLATFORM=linux`. Its nested `dart test` inherits that value, and direct `CoverageCommand` construction reads it even when no off-platform target was requested. This changes on-platform coverage-floor tests and blocks publication.

## Symptom

`a bare number stays the calibrated default` passes normally but fails under ambient `ZCI_OFF_PLATFORM=linux` because the report unexpectedly contains `no entry for`.

## Reproduction

1. Check out `0187a1824ec561d6b0c2df27f13fe10d2cdcd987` and run `dart pub get --enforce-lockfile`.
2. Run `dart test -j 2 test/coverage_command_test.dart --plain-name "a bare number stays the calibrated default"`; it passes.
3. Run `ZCI_OFF_PLATFORM=linux dart test -j 2 test/coverage_command_test.dart --plain-name "a bare number stays the calibrated default"`; it fails on the unexpected `no entry for` report.

## Suspected Code Paths

- `lib/src/coverage/command.dart`: `_resolveOffPlatform` reads the process environment in the constructor.
- `lib/src/cli.dart`: the `coverage` and `app-gate` entry points construct the command.
- `lib/src/app_gate.dart`: `_coverageGate` constructs the nested command.
- `test/coverage_command_test.dart`: the affected floor-calibration tests and process-level regression location.

## Root Cause

Environment resolution occurs at the reusable command boundary instead of the outer CLI boundary. The environment is process-global and is inherited by nested test processes, so it cannot distinguish an explicit outer job target from an arbitrary nested construction.

## Proposed Remediation

Make `CoverageCommand` normalize only its explicit `offPlatformOs` argument and default an omitted argument to null. Resolve `ZCI_OFF_PLATFORM` once at the `zci coverage` CLI boundary and pass it explicitly. Make `AppGate` accept an explicit off-platform target from its CLI boundary and forward it to its coverage command. Add a real nested-process regression that sets the ambient variable and exercises a direct command with no explicit target, plus coverage that the outer CLI still honors the target.

## Tests to Add or Update

- A process-level regression proving direct construction ignores ambient `ZCI_OFF_PLATFORM` when no target is supplied.
- A process-level CLI regression proving the outer `zci coverage` path still receives the ambient target.
- Existing explicit `Harness(offPlatformOs: 'linux')` tests remain unchanged and green.

## Risks & Considerations

- Do not remove off-platform calibration; only move where the environment is read.
- Preserve explicit constructor arguments, including normalization and blank handling.
- Test child environments explicitly; mutating `Platform.environment` in-process is not supported.
- Issue #160 dependency hit-map filtering is separate scope.

## Open Questions

- None for the root cause. The release version after this post-merge fix remains a release-owner decision.
