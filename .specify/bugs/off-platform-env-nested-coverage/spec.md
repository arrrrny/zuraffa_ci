# Specification: Scope off-platform calibration to the outer CI command

## Background

`zuraffa_ci` runs workflow jobs written for another operating system and exports `ZCI_OFF_PLATFORM` so the outer coverage gate can select the calibrated floor. Nested test processes inherit the same environment and must not reinterpret it as their own explicit target.

## Acceptance criteria

- [x] AC-1: Given ambient `ZCI_OFF_PLATFORM=linux`, a directly constructed `CoverageCommand` without `offPlatformOs` behaves as an on-platform command and does not emit an off-platform floor warning.
- [x] AC-2: The outer `zci coverage` command resolves ambient `ZCI_OFF_PLATFORM` and passes that target to `CoverageCommand`, preserving calibrated-floor behavior.
- [x] AC-3: The outer `zci app-gate` coverage step receives the same explicit target rather than relying on a nested environment read.
- [x] AC-4: An explicit `offPlatformOs` constructor argument retains its existing normalized calibration behavior, including the existing explicit-target tests.

## Functional requirements

- **FR-1:** `CoverageCommand` must not read `ZCI_OFF_PLATFORM` from `Platform.environment`.
- **FR-2:** Only outer CLI/app-gate composition boundaries may resolve the ambient variable.
- **FR-3:** Nested-process regression coverage must use a real child process environment rather than mutating process-global state.

## Out of scope

- Dependency raw hit-map filtering tracked by `zuraffa_ci#160`.
- Changing floor values, test expectations for explicit off-platform runs, or the pool review/merge process.
