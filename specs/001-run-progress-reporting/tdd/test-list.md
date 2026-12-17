# Test List: Observable Progress, Status and ETA for Long-Running Operations

## Outer loop: acceptance behaviors

One per acceptance criterion group in `spec.md` (the acceptance scenarios are traced by
story: US1-1..5, US2-1..5, US3-1..4). Each is exercised through the command's real public
entry point (`CoverageCommand.run`, `WorkspaceCommand.run`, `AppGate.run`, ...) with a
recorded process step; the profile has no separate end-to-end acceptance runner.

| id  | behavior                                                                                                       | traces                                | kind    | state   | test |
| --- | -------------------------------------------------------------------------------------------------------------- | ------------------------------------- | ------- | ------- | ---- |
| A1  | A coverage run streams suite progress (counts, elapsed, rate, ETA or unknown) before the child process exits     | FR-003, FR-004, FR-011, US1-1, US1-2   | example | DONE | `test/coverage_command_test.dart::acceptance a coverage run streams suite progress before the verdict` |
| A2  | A coverage run ends with a summary naming the verdict and phase durations; `--progress none` restores the old output | FR-010, FR-015, US1-4, US1-5       | example | DONE | `test/coverage_command_test.dart::acceptance the summary names the verdict and phases` |
| A3  | `--progress json` yields start/progress/end events with the shared schema, and the snapshot equals the last event | FR-007, FR-008, US2-1, US2-2           | example | DONE | `test/coverage_command_test.dart::acceptance JSON progress events end in the snapshot` |
| A4  | A red suite stops early by default yet keeps exit 3; `--reuse-coverage` reuses an unchanged measurement          | FR-012, FR-016, US3-1, US3-2           | example | DONE | `test/coverage_command_test.dart::acceptance a red suite keeps exit 3 and reuse labels a cached run` |

## Inner loop: unit behaviors

### `lib/src/progress.dart`

| id  | behavior                                                                                         | traces               | kind    | state   | test |
| --- | ------------------------------------------------------------------------------------------------ | -------------------- | ------- | ------- | ---- |
| U1  | A progress event encodes as one JSON object with the contract field names and omits unknown fields | FR-002, FR-007       | example | DONE    | `test/progress_test.dart::a progress event encodes as one JSON object with the contract fields` |
| U2  | A reporter emits its start event immediately, before any update                                   | FR-003               | example | DONE    | `test/progress_test.dart::ProgressReporter a reporter emits its start event immediately, before any update` |
| U3  | Repeated updates inside the throttle window print once, and a later update prints again            | FR-004, FR-014       | example | DONE    | `test/progress_test.dart::ProgressReporter repeated updates inside the throttle window print once` |
| U4  | A phase change always prints and resets the phase's counters                                      | FR-004               | example | DONE    | `test/progress_test.dart::ProgressReporter a phase change always prints and resets the counters` |
| U5  | A heartbeat prints after the heartbeat interval with no new information, naming the silence       | FR-006               | example | DONE | `test/progress_test.dart::heartbeat a heartbeat prints after the interval with no new information` |
| U6  | ETA is derived from elapsed and completed against a known total                                   | FR-005               | example | DONE    | `test/progress_test.dart::ProgressReporter ETA is derived from elapsed and completed against a known total` |
| U7  | ETA falls back to the previous run's recorded duration when no total exists                        | FR-005               | example | DONE    | `test/progress_test.dart::ProgressReporter ETA falls back to the previous run when no total exists` |
| U8  | ETA is null when neither a total nor a history entry exists, and the plain line says "ETA unknown" | FR-005, SC-002       | example | DONE    | `test/progress_test.dart::ProgressReporter ETA is unknown without a total or a history entry` |
| U9  | The plain renderer prints the documented progress and summary grammar                             | FR-004, FR-015       | example | DONE    | `test/progress_test.dart::ProgressReporter the plain renderer prints the documented grammar` |
| U10 | The snapshot sink always leaves one complete latest-event document (atomic replace)              | FR-008, US2-2        | example | DONE    | `test/progress_test.dart::SnapshotSink the snapshot sink always leaves one complete latest-event document` |
| U11 | A throwing sink neither propagates nor changes the operation's exit code                           | FR-018, SC-005       | example | DONE    | `test/progress_test.dart::sink isolation a throwing sink neither propagates nor changes the exit code` |
| U12 | A run shorter than the display threshold prints only its summary                                  | FR-014, SC-006       | example | DONE | `test/progress_test.dart::short runs a run shorter than the threshold prints only its summary` |
| U13 | A corrupt history file is ignored, and a completed run records its duration                       | FR-005               | example | DONE | `test/progress_test.dart::ProgressHistory a corrupt file is ignored and a completed run records its duration` |

### `lib/src/process.dart`

| id  | behavior                                                                                   | traces         | kind    | state   | test |
| --- | ------------------------------------------------------------------------------------------ | -------------- | ------- | ------- | ---- |
| U14 | Complete child lines reach the line sink while the full output is still returned            | FR-003         | example | DONE    | `test/process_stream_test.dart::processRun complete lines reach the sink while the full output is returned` |
| U15 | A partial line is held until its newline, and flushed at stream end                         | FR-003         | example | DONE    | `test/process_stream_test.dart::processRun a partial line is held until its newline, and flushed at the end` |
| U16 | stderr lines are forwarded too, and the child's exit code is preserved                      | FR-003         | example | DONE    | `test/process_stream_test.dart::processRun stderr lines are forwarded too, and the exit code is preserved` |

### `lib/src/coverage/command.dart`

| id  | behavior                                                                                       | traces         | kind    | state   | test |
| --- | ---------------------------------------------------------------------------------------------- | -------------- | ------- | ------- | ---- |
| U17 | A coverage run emits start plus prepare/suite/format/measure phase events                       | FR-002, US1-1  | example | DONE | `test/coverage_command_test.dart::progress a coverage run emits start and one event per phase` |
| U18 | Compact reporter lines update the passed/failed/skipped counts and the current test file        | FR-011, US1-2  | example | DONE | `test/coverage_command_test.dart::progress compact reporter lines update the counts and the current file` |
| U19 | ETA uses the test-file denominator once a file completed, and is unknown before that            | FR-005, US1-2  | example | DONE | `test/coverage_command_test.dart::progress ETA uses the test-file denominator once a file completed` |
| U20 | A malformed runner line is ignored and the gate continues                                      | FR-017, US3-3  | example | DONE | `test/coverage_command_test.dart::progress a malformed runner line is ignored and the gate continues` |
| U21 | `--progress none` produces the same report and exit code as before the feature                  | FR-010, US1-5  | example | DONE | `test/coverage_command_test.dart::progress --progress none produces the old report and exit code` |
| U22 | `--progress json --json` keeps the result document alone on stdout while progress goes to stderr | FR-009, US2-1  | example | DONE | `test/coverage_command_test.dart::progress --progress json --json keeps the report alone on stdout` |
| U23 | The run ends with a terminal event and a summary naming the verdict and phase durations         | FR-015, US1-4  | example | DONE | `test/coverage_command_test.dart::acceptance the summary names the verdict and phases` |
| U24 | The suite invocation carries `--fail-fast` by default and not with `--no-fail-fast`             | FR-012, US3-1  | example | DONE | `test/coverage_command_test.dart::progress the suite carries --fail-fast by default` |
| U25 | A red suite still ends with a terminal progress event and exit code 3                           | FR-012, US3-1  | example | DONE | `test/coverage_command_test.dart::progress a red suite ends with a terminal event and exit 3` |
| U26 | `--reuse-coverage` reuses and labels a matching measurement, and re-runs on any changed input    | FR-016, US3-2  | example | DONE | `test/coverage_command_test.dart::reuse --reuse-coverage reuses an unchanged measurement and re-runs on change` |

### `lib/src/workspace_command.dart`

| id  | behavior                                                                          | traces         | kind    | state   | test |
| --- | --------------------------------------------------------------------------------- | -------------- | ------- | ------- | ---- |
| U27 | Workspace reports package/step progress against the overall package total          | FR-013, US2-5  | example | DONE | `test/workspace_command_test.dart::progress reports each package step against the total` |

### `lib/src/app_gate.dart`

| id  | behavior                                                                                       | traces        | kind    | state   | test |
| --- | ---------------------------------------------------------------------------------------------- | ------------- | ------- | ------- | ---- |
| U28 | App-gate reports one phase per gate step with the step total and an ETA from the average step    | FR-013        | example | DONE | `test/app_gate_test.dart::progress narrates every step and ends with a summary` |

### `lib/src/publish_check.dart` and `lib/src/janitor/command.dart`

| id  | behavior                                                                       | traces        | kind    | state   | test |
| --- | ------------------------------------------------------------------------------ | ------------- | ------- | ------- | ---- |
| U29 | Publish-check reports a phase per package and heartbeats while polling          | FR-013        | example | DONE | `test/publish_check_test.dart::progress narrates the wait for a version to go live` |
| U30 | Janitor reports discovery, then per-repository progress against the planned total | FR-013      | example | DONE | `test/janitor_cli_test.dart::progress reports the plan phase through the shared reporter` |

## Invariants and edge cases still to place

- Interleaved child chunks never turn a partial line into an event (covered by U15).
- Two concurrent runs never share a snapshot path; the default is per-process or explicit
  (covered by U10's explicit path and the CLI default of none).
- A monotonic clock: elapsed never goes backwards (asserted inside U2/U6 with the fake clock).

## Out of scope

- Terminal animation / cursor control: text-only rendering, no terminal capability beyond
  plain lines (spec Assumptions).
- Mutation-sweep progress: the sweep is an external tool; relaying its output is enough.
- A progress server or TUI: a snapshot file and a JSON stream answer "status on demand".
- Re-running the repository-wide coverage gate at setup: it is the multi-hour run this
  feature exists to make observable.

## Verification commands

Copied verbatim from `.specify/memory/tdd-profile.md` at planning time:

- Single test: `dart test {file} -n "{name}"`
- One file: `dart test {file}`
- Full suite: `dart test -j 2`
- Coverage (scoped): `dart test --coverage=.dart_tool/zci_coverage {file} && dart run coverage:format_coverage --lcov --in=.dart_tool/zci_coverage --out=.dart_tool/zci_coverage/lcov.info`
- Public-API golden: `dart run api_summary --check`
- Mutation: CI only (`zuraffa_mutation_gate`, 32 shards; a local sweep re-runs the suite per mutant)
