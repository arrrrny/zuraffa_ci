# Tasks: Observable Progress, Status and ETA for Long-Running Operations

**Input**: Design documents from `/specs/001-run-progress-reporting/`

**Prerequisites**: plan.md, spec.md, research.md, data-model.md, contracts/progress-events.md, quickstart.md

**Tests**: Mandatory for this repository (AGENTS.md: TDD). Every behavior task below is
preceded by its failing test task; the TDD loop drives them in order.

**Organization**: Tasks are grouped by user story so each story is independently testable.

## Format: `[ID] [P?] [Story] Description`

- **[P]**: Can run in parallel (different files, no dependency on an incomplete task)
- **[Story]**: Which user story the task belongs to (US1, US2, US3)

## Path Conventions

Single Dart package: sources under `lib/src/`, tests under `test/`, specs under
`specs/001-run-progress-reporting/`.

---

## Phase 1: Setup

**Purpose**: Nothing to scaffold: the package, its test runner and its gate already exist.
The setup is the TDD profile.

- [ ] T001 Write `.specify/memory/tdd-profile.md` from the verified stack (dart, `dart test {file} -n "{name}"`, `dart test -j 2`, scoped coverage composite, no local mutation sweep)

---

## Phase 2: Foundational (Blocking Prerequisites)

**Purpose**: The shared progress mechanism and the streaming process layer every story uses.

- [ ] T002 [P] Test: `ProgressEvent` carries the contract fields and encodes one JSON object with omitted unknowns in `test/progress_test.dart`
- [ ] T003 Implement `ProgressMode`, `ProgressKind`, `ProgressEvent` and its JSON encoding in `lib/src/progress.dart`
- [ ] T004 [P] Test: a reporter emits start immediately, throttles repeated updates, always prints a phase change, and keeps elapsed monotonic with a fake clock in `test/progress_test.dart`
- [ ] T005 Implement `ProgressReporter` (clock injection, throttle, phase bookkeeping) in `lib/src/progress.dart`
- [ ] T006 [P] Test: ETA comes from a denominator when one exists, from the recorded previous run otherwise, and is null when neither exists in `test/progress_test.dart`
- [ ] T007 Implement the ETA calculation and the best-effort history file (`.dart_tool/zci/progress-history.json`) in `lib/src/progress.dart`
- [ ] T008 [P] Test: the plain renderer prints the documented line grammar and the JSON renderer prints exactly one object per line in `test/progress_test.dart`
- [ ] T009 Implement the plain and JSON renderers in `lib/src/progress.dart`
- [ ] T010 [P] Test: the snapshot sink replaces the file atomically (never a partial document) and a throwing sink never propagates in `test/progress_test.dart`
- [ ] T011 Implement the snapshot sink and the swallow-errors sink wrapper in `lib/src/progress.dart`
- [ ] T012 [P] Test: `processRun` forwards complete lines as they arrive, holds partial lines, forwards stderr, and still returns the full collected output in `test/process_stream_test.dart`
- [ ] T013 Implement the streaming `processRun` (`Process.start` + line pump) in `lib/src/process.dart`
- [ ] T014 Extend `ProcessStep` with the optional line sink and update every implementer and test double in `lib/src/workspace_command.dart`, `lib/src/app_gate.dart`, `lib/src/coverage/command.dart` and `test/`
- [ ] T015 [P] Test: the shared `--progress` / `--progress-file` options parse and resolve `auto` to plain in `test/cli_progress_options_test.dart`
- [ ] T016 Implement the shared option registration and mode resolution in `lib/src/cli/options.dart`

**Checkpoint**: the shared mechanism exists and is proven; any command can adopt it.

---

## Phase 3: User Story 1 - Live progress and ETA for the coverage gate (Priority: P1) 🎯 MVP

**Goal**: `zci coverage` streams the suite's own counters with elapsed, rate, ETA (or the
literal `ETA unknown`), a heartbeat during silence, and a final summary.

**Independent Test**: run the gate on a slow fixture with a captured diagnostic stream; the
progress lines must appear before the child exits, and `--progress none` must reproduce the
old output.

### Tests for User Story 1

- [ ] T017 [P] [US1] Test: coverage emits a start event and phase events for prepare/suite/format/measure in `test/coverage_progress_test.dart`
- [ ] T018 [P] [US1] Test: compact reporter lines update passed/failed/skipped counts and the current test file in `test/coverage_progress_test.dart`
- [ ] T019 [P] [US1] Test: ETA uses the test-file denominator once one file completed and says unknown before that in `test/coverage_progress_test.dart`
- [ ] T020 [P] [US1] Test: a silent suite produces a heartbeat line naming the silence length in `test/coverage_progress_test.dart`
- [ ] T021 [P] [US1] Test: the run ends with a summary naming the verdict and every phase duration in `test/coverage_progress_test.dart`
- [ ] T022 [P] [US1] Test: `--progress none` produces the same report and exit code as before the feature in `test/coverage_progress_test.dart`
- [ ] T023 [P] [US1] Test: `--progress json --json` keeps the coverage report alone on stdout while progress lines go to the diagnostic stream in `test/coverage_progress_test.dart`

### Implementation for User Story 1

- [ ] T024 [US1] Wire a `ProgressReporter` into `CoverageCommand.run` with `--progress` / `--progress-file` in `lib/src/coverage/command.dart`
- [ ] T025 [US1] Parse the compact reporter's counters and current file from streamed suite lines in `lib/src/coverage/command.dart`
- [ ] T026 [US1] Count the suite's test files for the ETA denominator and track completed files in `lib/src/coverage/command.dart`
- [ ] T027 [US1] Emit the heartbeat during suite silence and the final summary with per-phase durations in `lib/src/coverage/command.dart`

**Checkpoint**: the reported 80-minute pain is observable; the MVP stands alone.

---

## Phase 4: User Story 2 - One uniform mechanism across every long-running command (Priority: P2)

**Goal**: the same event vocabulary and renderings in workspace, app-gate, publish-check and
janitor, plus the pollable snapshot and the non-interactive plain mode.

**Independent Test**: each command with `--progress json` produces a start, a phase and an
end event with the shared schema; the snapshot read mid-run matches the last event.

### Tests for User Story 2

- [ ] T028 [P] [US2] Test: workspace reports package/step progress with the overall package total in `test/workspace_progress_test.dart`
- [ ] T029 [P] [US2] Test: app-gate reports one phase per gate step with the step total and an ETA from the average step time in `test/app_gate_progress_test.dart`
- [ ] T030 [P] [US2] Test: publish-check reports a phase per package and heartbeats while polling the registry in `test/publish_check_progress_test.dart`
- [ ] T031 [P] [US2] Test: janitor reports discovery and per-repository progress against the planned total in `test/janitor_progress_test.dart`
- [ ] T032 [P] [US2] Test: the snapshot file read mid-run equals the last emitted event in `test/progress_test.dart`
- [ ] T033 [P] [US2] Test: a captured (non-terminal) plain run contains no terminal control sequences in `test/progress_test.dart`

### Implementation for User Story 2

- [ ] T034 [US2] Adopt the reporter in `WorkspaceCommand` (`--progress` options, phase per package/operation) in `lib/src/workspace_command.dart`
- [ ] T035 [US2] Adopt the reporter in `AppGate` (phase per step, ETA from average step time) in `lib/src/app_gate.dart`
- [ ] T036 [US2] Adopt the reporter in `PublishCheck` (phase per package, heartbeat while polling) in `lib/src/publish_check.dart`
- [ ] T037 [US2] Adopt the reporter in `JanitorCommand` (discovery + per-repository phases) in `lib/src/janitor/command.dart`
- [ ] T038 [US2] Wire the snapshot sink and the plain fallback for non-terminal streams in `lib/src/progress.dart` and `lib/src/cli/options.dart`

**Checkpoint**: one format everywhere; status is readable on demand.

---

## Phase 5: User Story 3 - Shortcuts and run polish (Priority: P3)

**Goal**: a doomed red suite stops early by default, an unchanged run can be reused, and
degraded inputs never crash the gate.

**Independent Test**: a fixture with an early failure stops after it yet keeps exit 3; an
unchanged rerun with reuse requested reports the reused measurement; a malformed runner
line is ignored.

### Tests for User Story 3

- [ ] T039 [P] [US3] Test: the suite invocation carries `--fail-fast` by default and not with `--no-fail-fast` in `test/coverage_progress_test.dart`
- [ ] T040 [P] [US3] Test: a red suite still ends with the terminal progress event and exit code 3 in `test/coverage_progress_test.dart`
- [ ] T041 [P] [US3] Test: `--reuse-coverage` reuses a matching cached lcov and labels it, while a changed input forces a run in `test/coverage_reuse_test.dart`
- [ ] T042 [P] [US3] Test: a malformed runner line is ignored while the gate continues in `test/coverage_progress_test.dart`
- [ ] T043 [P] [US3] Test: a run shorter than the display threshold prints only its summary in `test/progress_test.dart`
- [ ] T044 [P] [US3] Test: a throwing sink cannot change the verdict or the exit code in `test/progress_test.dart`

### Implementation for User Story 3

- [ ] T045 [US3] Add `--fail-fast` (default on) / `--no-fail-fast` to the suite invocation in `lib/src/coverage/command.dart`
- [ ] T046 [US3] Implement the opt-in coverage reuse cache keyed by `sha256` of manifests, `lib/**` and `test/**` in `lib/src/coverage/command.dart`
- [ ] T047 [US3] Make runner-line parsing tolerant and suppress intermediate lines for short runs in `lib/src/coverage/command.dart` and `lib/src/progress.dart`
- [ ] T048 [US3] Isolate sink failures so they never reach the verdict path in `lib/src/progress.dart`

**Checkpoint**: all three stories are independently green.

---

## Phase 6: Polish & Cross-Cutting Concerns

- [ ] T049 [P] Document progress modes, JSON schema and shortcuts in `README.md` and `doc/coverage-fleet.md` where applicable
- [ ] T050 Regenerate the public API golden with `dart run api_summary --write` and review `api.txt`
- [ ] T051 Add `lib/src/progress.dart` to `mutation-scope.xml` and record its mutant mass in `mutation-weights.txt` (measured on CI)
- [ ] T052 Run `dart format --set-exit-if-changed .`, `dart analyze --fatal-infos` and `dart test -j 2`
- [ ] T053 Validate the quickstart scenarios from `specs/001-run-progress-reporting/quickstart.md`
- [ ] T054 Commit the branch, push it and open the pull request

---

## Dependencies & Execution Order

- **Setup (T001)** → **Foundational (T002-T016)** → stories.
- **US1 (T017-T027)** is the MVP and depends only on the foundation.
- **US2 (T028-T038)** depends on the foundation; its coverage of the snapshot sink is
  shared with US1's renderer work.
- **US3 (T039-T048)** depends on US1 (it modifies the coverage suite path).
- **Polish (T049-T054)** depends on all desired stories.

### Within each story

Test tasks are written and proven failing before their implementation task. A behavior is
not started before its test is red.

## Parallel Opportunities

- T002/T004/T006/T008/T010/T012/T015 are independent test tasks across distinct files.
- T017-T023 are independent tests in the same new file and can be written together.
- T028-T033 touch four different test files and can run in parallel.
- T039-T044 touch three test files and can run in parallel.

## Implementation Strategy

### MVP first

1. Foundation (T002-T016).
2. US1 (T017-T027) → validate the quickstart coverage scenario.
3. Stop and demonstrate the reported pain is observable.

### Incremental delivery

US2 then US3, each validated independently; the final polish runs the repository gate and
opens the PR.
