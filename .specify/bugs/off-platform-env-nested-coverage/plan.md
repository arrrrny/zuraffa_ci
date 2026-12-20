# Plan: Scope off-platform calibration to the outer CI command

## Components

- `lib/src/coverage/command.dart`: owns explicit target normalization and all coverage measurement behavior. It receives `offPlatformOs` as data and never resolves process environment.
- `lib/src/cli.dart`: owns the `zci coverage` process boundary. It resolves `ZCI_OFF_PLATFORM` and supplies the normalized target to `CoverageCommand`.
- `lib/src/app_gate.dart`: owns the app-gate coverage composition. It receives an optional target and forwards it to `CoverageCommand`.
- `test/coverage_command_test.dart`: owns explicit constructor behavior and nested-process regression coverage.
- `test/cli_process_test.dart` or a focused CLI test: owns real outer-process environment forwarding evidence.

## Contract

`CoverageCommand(offPlatformOs: null)` means on-platform regardless of ambient environment. A non-null value is normalized exactly as before. `runLocalCi` resolves the environment only when dispatching `coverage` or `app-gate`; other commands and direct library consumers are unaffected.

## Verification

Run the focused new regression before and after the fix, the complete `test/coverage_command_test.dart`, relevant CLI/app-gate tests, `dart analyze --fatal-infos`, `dart format --set-exit-if-changed .`, and `dart test -j 2`. Record actual commands and outcomes in the TDD cycle log.
