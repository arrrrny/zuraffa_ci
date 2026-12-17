# Research: Observable Progress, Status and ETA

Every unknown from the Technical Context is resolved here. Decisions are grounded in the
existing code, not in new dependencies.

## R1. How to stream a child's output without a second runner

**Decision**: extend the existing `processRun` in `lib/src/process.dart` with an optional
`onLine` sink, implemented with `Process.start` plus a line-buffered pump over
`stdout`/`stderr` (the same shape `StepProcess` already uses in `runner/step_process.dart`),
collecting the full output so `ProcessResult.stdout/stderr` stay available for diagnostics.
`ProcessStep` (`lib/src/workspace_command.dart`) gains the same optional named parameter.

**Rationale**: there is exactly one way this package spawns a subprocess; a parallel
streaming abstraction would mean tests exercise one path and production the other. The
collect-and-forward pump keeps every existing caller and diagnostic unchanged.

**Alternatives considered**: a separate `StreamingProcessStep` field on each command (two
production paths, rejected); reading the child's output only in the coverage command with
raw `Process.start` (duplicates the pump, rejected).

## R2. Where progress lives and what an event carries

**Decision**: one new library file `lib/src/progress.dart` defines `ProgressMode`
(`auto|plain|json|none`), `ProgressKind` (`start|progress|end`), `ProgressEvent`
(operation, phase, completed, total, unit, elapsed, eta, detail, outcome, exitCode), and
`ProgressReporter` (clock, throttle, heartbeat, phase bookkeeping, summary). Renderers are
plain text, one JSON object per line, a snapshot file, or nothing.

**Rationale**: the spec requires one shared mechanism; a single event type is what makes the
human rendering, the JSON rendering and the snapshot agree by construction.

**Alternatives considered**: per-command ad-hoc prints (forbidden by FR-001); a third-party
logging package (violates the dependency floor).

## R3. Progress denominators and ETA

**Decision**: an ETA is emitted only when a denominator exists.
1. When `total` is known and `completed > 0`: `eta = elapsed * (total - completed) / completed`.
2. Otherwise, if a previous run of the same operation was recorded in
   `.dart_tool/zci/progress-history.json`: `eta = previousDuration - elapsed`, clamped at
   zero, labelled as a previous-run estimate.
3. Otherwise no ETA: the renderer prints the literal `ETA unknown`.

For `coverage`, the test-file count (recursive `*_test.dart` under `--test-dir`, plus the
bootstrap) is the known total; completed files are counted as the runner's current file
advances. Per-test counters (passed/failed/skipped) come from the compact reporter line
(`00:12 +34 -0 ~2: ...`).

**Rationale**: the test runner never announces its total test count, so a fabricated
denominator would violate FR-005. File-level totals are honest, and the history fallback
covers the long compile phase where no file has completed yet.

**Alternatives considered**: extrapolating from a fixed tests/second constant (fabricated,
rejected); requiring the runner's JSON reporter (would buffer the stream and change the
child's behavior, rejected).

## R4. Machine-readable stream and snapshot

**Decision**: `--progress json` writes one JSON object per event to the diagnostic stream;
`--progress-file <path>` writes the latest event as one JSON document, replaced atomically
(write `path.tmp`, then rename). Default snapshot path: none (the stream is the status);
when a path is given it is the operator's choice, and per-process uniqueness is the
caller's responsibility only in as much as the path is.

**Rationale**: an observer (agent/tool) needs to read the current status without consuming
the stream; rename is atomic on every supported OS.

**Alternatives considered**: appending to a log file (not "current status"), writing a fixed
shared name (two concurrent runs clobber each other, rejected by the spec's edge case).

## R5. Throttling, heartbeat and defaults

**Decision**: progress lines are throttled to one per 5 s (phase changes always print); a
heartbeat is printed when nothing new was emitted for 30 s; runs shorter than 10 s print only
the summary. All three values are constructor parameters so tests use a fake clock and
zero-cost intervals; the CLI keeps the defaults.

**Rationale**: bounded logs (SC-006) without hiding liveness (SC-001). A fake clock keeps the
tests deterministic.

## R6. Early-exit shortcut and reuse

**Decision**: the coverage gate adds `--fail-fast` (default on) to the suite runner when the
runner supports it (`dart test`; feature-detected for `flutter test`), because a red suite is
exit 3 with no coverage verdict. `--no-fail-fast` restores the full run. An opt-in
`--reuse-coverage` reuses a previous lcov report when a content hash of `pubspec.yaml`,
`pubspec.lock`, `lib/**` and `test/**` (plus the runner choice) matches a cache entry under
`.dart_tool/zci/coverage-cache/`, using the existing `sha256` helper; any mismatch runs the
suite.

**Rationale**: fail-fast is the only shortcut that cannot change a trustworthy verdict. The
reuse key covers every input that can change the measurement; it is opt-in because a stale
cache is worse than a slow run.

**Alternatives when `flutter test` lacks `--fail-fast`**: the flag is not passed; the run
stays complete and the summary says so.

## R7. Adoption across commands

**Decision**: every long-running command constructs one `ProgressReporter` from the shared
`--progress` / `--progress-file` options and emits:
- `coverage`: phases `prepare`, `suite`, `format`, `measure`; suite counters and ETA.
- `workspace`: phase per package/operation, total = packages × steps.
- `app-gate`: phase per gate step, total = steps.
- `publish-check`: phase per package, heartbeat while polling.
- `janitor`: phase `discover`, then per-repository progress with the plan's total.

**Rationale**: FR-013 names exactly these; phase-level progress is honest where no unit
count exists. `--progress none` restores today's exact output.

## R8. Compatibility and failure isolation

**Decision**: progress goes to the diagnostic stream only; the `--json` coverage report
stays alone on the result stream. The reporter swallows sink errors (a closed pipe cannot
fail a gate), and `--progress none` installs no sink at all.

**Rationale**: FR-009/FR-018 and SC-005. The existing golden help tests are updated only
where a new flag legitimately changes the usage text, as a reviewed diff.
