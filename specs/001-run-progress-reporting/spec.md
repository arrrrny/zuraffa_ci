# Feature Specification: Observable Progress, Status and ETA for Long-Running Operations

**Feature Branch**: `001-run-progress-reporting`

**Created**: 2026-12-17

**Status**: Draft

**Input**: User description: "zci coverage just drives dart test -j 2 --coverage with no progress output and no shortcut, so the only way to its verdict is time. The run was ~80 min CPU at the 1h cut and still working. Make sure all methods have useful progress checks available to easily track the status and allow it to estimate ETA; add it to all methods applicable, plus any other useful status or shortcut improvements."

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Live progress and ETA for the coverage gate (Priority: P1)

A developer or agent runs the coverage gate on a package whose suite takes a long time. Today nothing is printed until the child test run exits, so the only way to learn anything is to wait for the verdict, and a run can burn an hour of CPU with no sign of life. While the run is in progress the operator should see, at a bounded cadence, which phase is running (preparing, running the suite, formatting the report, measuring), how many tests have passed / failed / been skipped, how long the run has taken, how fast it is going, and a best-effort ETA (or an explicit "ETA unknown" when there is no honest denominator).

**Why this priority**: This is the reported pain: an unobservable multi-hour run. It is the smallest slice that already delivers value (the operator can decide to wait, kill, or investigate) and it exercises the shared mechanism end to end.

**Independent Test**: Run the coverage gate against a package with a deliberately slow suite. Capture the diagnostic stream while the child is still running: it must already contain progress lines (not only the final verdict), each carrying the operation name, phase, counts, elapsed time and either an ETA or an explicit unknown marker. With progress disabled the output must be byte-identical to today's.

**Acceptance Scenarios**:

1. **Given** a package with a running suite, **When** the coverage gate starts the suite, **Then** a start event is printed immediately naming the operation and the phase, and further progress lines follow while the suite is still running.
2. **Given** a running suite that has completed some tests, **When** a progress line is printed, **Then** it shows passed / failed / skipped counts, elapsed time, a throughput figure and an ETA whenever a denominator is known, and the explicit text "ETA unknown" otherwise.
3. **Given** a suite that produces no output for a long stretch (for example while compiling), **When** the silence exceeds the heartbeat interval, **Then** a heartbeat line still proves the run is alive and names how long it has been silent.
4. **Given** a run that finishes, **When** the verdict is printed, **Then** a final summary names the total duration and the duration of each phase.
5. **Given** `--progress none`, **When** the gate runs, **Then** no progress lines are emitted and the verdict output and exit code are unchanged from today.

---

### User Story 2 - One uniform progress mechanism across every long-running command (Priority: P2)

Every long-running subcommand reports progress through the same mechanism and the same event vocabulary: the coverage gate, the workspace operations (test, analyze, pub get / upgrade), the app gate, the publish check and the janitor. An operator learns the format once. Tooling and agents can request a machine-readable stream (one JSON object per line) on the diagnostic stream, and can poll a snapshot file that always holds the latest status, so "what is it doing right now?" is answerable on demand without consuming the stream.

**Why this priority**: The reported pain is coverage, but the same unobservability exists wherever a child process runs for a long time. A shared mechanism prevents a different ad-hoc format per command, and the machine-readable stream is what lets an agent track status and estimate ETA instead of scraping human text.

**Independent Test**: For each adopting command, run it with machine-readable progress and assert every line parses as one JSON event with the shared schema; assert start, at least one progress event and a terminal event with the outcome; assert the snapshot file, read mid-run, matches the last emitted event. Assert the human rendering of the same events and the JSON rendering agree on phase and counts.

**Acceptance Scenarios**:

1. **Given** any adopting command, **When** it runs with `--progress json`, **Then** every progress line is one JSON object carrying the shared fields (operation, phase, completed, total, unit, elapsed, ETA, detail) and the result payload on the result stream is untouched.
2. **Given** a run with `--progress-file <path>`, **When** an observer reads that file mid-run, **Then** it holds the latest status snapshot, written atomically, and is never a partial document.
3. **Given** a run on a non-interactive diagnostic stream (CI log, agent capture), **When** progress is in `auto` mode, **Then** plain progress lines are still emitted (no terminal control sequences), so a captured log remains readable.
4. **Given** a command that spawns several child processes, **When** one child ends and the next starts, **Then** the phase changes in the stream and the counts reset to the new phase's units rather than silently mixing.
5. **Given** the workspace command running over several packages, **When** it processes them, **Then** progress shows which package and which step is current plus the overall package count.

---

### User Story 3 - Shortcuts and run polish that end doomed work early (Priority: P3)

When a coverage run's suite goes red, the coverage verdict is already void (coverage of a red suite cannot be trusted), so the suite should stop at the first failure by default instead of running every remaining test. An unchanged re-run may reuse the previous measurement when the operator explicitly asks for it. Skipped tests are counted as completed, malformed runner lines are ignored rather than crashing the gate, and a very short run prints only its summary instead of a burst of progress lines.

**Why this priority**: It is what turns the observability work into saved time, but it is an optimization on top of the honest progress and can land last without blocking them.

**Independent Test**: Run a fixture suite with a failing test followed by a slow passing test: with fail-fast (the default) the run must stop after the failure and preserve the red-suite exit code; with `--no-fail-fast` the slow test must still run. Re-run the gate on unchanged inputs with reuse requested: the previous measurement is reported as reused. A run shorter than the progress threshold emits only the summary.

**Acceptance Scenarios**:

1. **Given** a suite with an early failure, **When** the coverage gate runs with the default settings, **Then** the suite stops after the first failing test, the failing test is named, and the red-suite exit code is preserved; `--no-fail-fast` runs the whole suite instead.
2. **Given** a completed coverage run and unchanged package sources, tests and relevant options, **When** the gate runs again with reuse requested, **Then** the previous measurement is reused and clearly labelled as reused; with any changed input it re-runs.
3. **Given** a runner line that does not match any known progress shape, **When** it is parsed, **Then** it is ignored (optionally shown as raw detail) and the gate continues.
4. **Given** a run shorter than the display threshold, **When** it completes, **Then** only the final summary is shown, not intermediate lines.

### Edge Cases

- The suite is empty or every test is skipped: counts are zero, ETA is reported as unknown, and the terminal event still fires.
- The child runner exits non-zero before printing any test line: the progress stream still ends with a terminal event carrying the failure, then the existing diagnostics are printed.
- The suite output is interleaved / chunked mid-line: events are emitted per complete line only; a partial line never becomes an event.
- Two runs of the same command at once: their snapshot files (when a path is given) or their streams stay separate; a default snapshot path must be per-process.
- The clock jumps (wall clock adjustment): elapsed time and ETA are computed from a monotonic clock and never go backwards.
- `--progress json` combined with the coverage gate's existing `--json`: progress stays on the diagnostic stream, the report stays alone on the result stream, and both parse.
- A progress sink that throws (closed pipe, full disk): progress is best-effort and never changes the verdict or exit code.
- Fail-fast stops the suite: the lcov may be absent or partial; the red-suite path (exit 3) must run before any measurement is attempted.
- Reuse requested but the cached measurement is corrupt or from an incompatible version: fall back to a real run with a one-line warning.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: Every long-running operation MUST report progress through one shared event mechanism; commands MUST NOT invent their own progress formats.
- **FR-002**: A progress event MUST carry: operation name, phase, completed count, total count when known, unit label, elapsed time, ETA when computable, a free-form detail, and the event kind (start / progress / end).
- **FR-003**: Progress MUST stream while a child process is running (line-buffered from the child's output), never only after it exits.
- **FR-004**: The human rendering MUST be emitted at a bounded cadence and MUST include phase, counts, elapsed time, throughput and either an ETA or the explicit text "ETA unknown"; phase changes always print.
- **FR-005**: ETA MUST be computed from the current run's measured rate against the best available denominator (known totals such as packages, files, mutants or test files; the runner's own test totals when it reports them), and MUST be omitted as a number when no denominator exists. A previous run's duration for the same operation and package MAY be used as a labelled fallback when nothing better exists.
- **FR-006**: A heartbeat MUST be emitted when the operation produces no new information for the heartbeat interval, stating that it is alive and how long it has been silent, so an operator can distinguish "slow" from "stuck".
- **FR-007**: A machine-readable mode MUST emit exactly one JSON object per line with a stable schema, and a terminal event MUST carry the outcome and the exit code.
- **FR-008**: When a snapshot path is supplied, the latest status MUST be readable on demand from that file, replaced atomically at every tick; the path MUST default to a per-process location or be explicit, never a shared fixed name.
- **FR-009**: Progress goes only to the diagnostic stream. The result stream, the human report and the existing exit-code contract MUST be unchanged in every mode.
- **FR-010**: Progress MUST be selectable (`auto`, `plain`, `json`, `none`): `auto` renders a human line on a terminal and plain lines otherwise; `none` restores today's exact output.
- **FR-011**: The coverage gate MUST relay the test runner's own counters (passed, failed, skipped, current test) as they arrive and MUST surface them in every progress rendering.
- **FR-012**: The coverage gate MUST stop the suite at the first failing test by default (a red suite has no trustworthy verdict), preserving the existing red-suite exit code; an explicit opt-out MUST run the suite to completion.
- **FR-013**: The shared mechanism MUST be adopted by: coverage, workspace test / analyze / pub get / pub upgrade, app gate, publish check and janitor. An operation with no meaningful unit count reports phase-level progress only.
- **FR-014**: Progress rendering MUST be throttled and suppressed for runs shorter than the display threshold, which then show only the final summary.
- **FR-015**: Every operation MUST end with a summary naming the verdict, the total duration and the per-phase durations, including when the operation was interrupted.
- **FR-016**: An opt-in reuse of a previous coverage measurement MUST be available, keyed on everything that can change the measurement (package sources, tests, manifest and lockfile, relevant options); any mismatch MUST force a real run.
- **FR-017**: Progress parsing MUST be tolerant: unknown or malformed child lines are ignored (or kept as raw detail), never fatal.
- **FR-018**: Progress MUST be best-effort: a failing sink cannot fail the operation, change its exit code, or suppress the verdict.

### Key Entities

- **Progress event**: one observation of an operation at a moment in time; kind (start / progress / end), operation, phase, completed, total, unit, elapsed, ETA, detail, outcome and exit code on the terminal event.
- **Progress sink**: the consumer of events; renders human text, plain text, JSON lines, a snapshot file, or nothing. Several sinks may be active at once.
- **Phase**: a named segment of an operation with its own unit (for example "suite" counting tests, "measure" counting files, "format" with no unit).
- **Run summary**: the terminal record of an operation: verdict, exit code, total duration, per-phase durations, counts.

## Success Criteria *(mandatory)*

### Measurable Outcomes

- **SC-001**: During a long run, a new status line appears at least every 10 seconds and within 5 seconds of any phase change, so an operator can always tell within one screen what the run is doing.
- **SC-002**: An ETA is shown whenever a denominator is known, and the literal "ETA unknown" is shown when it is not; no run ever shows a fabricated numeric ETA.
- **SC-003**: Machine-readable progress parses as one event per line for 100% of lines, and every run produces a start event and exactly one terminal event.
- **SC-004**: A doomed red-suite coverage run stops within one test of the first failure by default, cutting the wall time of an already-void run.
- **SC-005**: The result-stream payload and exit codes are identical to today's for every command in every progress mode (pinned by the existing suites plus new golden comparisons).
- **SC-006**: A ten-minute run stays under 200 progress lines (bounded, readable logs), and a run shorter than the display threshold prints only its summary.
- **SC-007**: Every adopting command emits progress: a run of each command produces at least a start event, a phase event and a terminal event with the same shared schema.

## Assumptions

- Text-only terminals: no animation, no cursor control; progress lines are plain and append-only.
- The established stream contract stays: the human report and progress go to the diagnostic stream, the machine report goes to the result stream.
- The Dart test runner's compact reporter output is the available source of per-test counters; when it is not parseable the gate degrades to phase-level progress rather than failing.
- The mutation sweep is an external tool; relaying its output through the shared mechanism is enough, it is not reimplemented here.
- Test suites and packages are the unit of ETA denominators; nothing requires a persistent database or a server.
- `--progress none` is the compatibility escape hatch, so the default may add output but never removes or reorders the result payload.
