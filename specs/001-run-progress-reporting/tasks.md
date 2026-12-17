# Tasks: Observable Progress, Status and ETA for Long-Running Operations

**Input**: Design documents from `/specs/001-run-progress-reporting/`

**Prerequisites**: plan.md, spec.md, research.md, data-model.md, contracts/progress-events.md, quickstart.md

**Tests**: Mandatory for this repository (AGENTS.md: TDD; the `tdd` extension is installed).
Every behavior below has its failing test task BEFORE its implementation task, and the
behavior id in brackets is what `/skill:speckit-tdd-run` reads to tick the task.

**Organization**: Tasks are grouped by user story so each story is independently testable.

## Format: `[ID] [P?] [Story] [Behavior] Description`

- **[P]**: Can run in parallel (different files, no dependency on an incomplete task)
- **[Story]**: US1, US2, US3
- **[Behavior]**: the test-list id (`A1`..`A4`, `U1`..`U31`) this task covers

## Path Conventions

Single Dart package: sources under `lib/src/`, tests under `test/`, specs under
`specs/001-run-progress-reporting/`.

---

## Phase 1: Setup

- [ ] T001 Write `.specify/memory/tdd-profile.md` from the verified stack (dart, `dart test {file} -n "{name}"`, `dart test -j 2`, scoped coverage composite, CI-only mutation)

---

## Phase 2: Foundational (Blocking Prerequisites)

**Purpose**: the shared progress mechanism and the streaming process layer every story uses.

- [x] T002 [P] [U1] Test: a progress event encodes as one JSON object with the contract fields and omits unknowns in `test/progress_test.dart`
- [x] T003 [U1] Implement `ProgressMode`, `ProgressKind`, `ProgressEvent` and its JSON encoding in `lib/src/progress.dart`
- [x] T004 [P] [U2] [U3] [U4] Test: start is immediate, repeats are throttled, a phase change always prints and resets counters (fake clock) in `test/progress_test.dart`
- [x] T005 [U2] [U3] [U4] Implement `ProgressReporter` (clock injection, throttle, phase bookkeeping) in `lib/src/progress.dart`
- [ ] T006 [P] [U6] [U7] [U8] [U13] Test: ETA from a denominator, from history, or null; a corrupt history file is ignored in `test/progress_test.dart`
- [ ] T007 [U6] [U7] [U8] [U13] Implement the ETA calculation and the best-effort history file in `lib/src/progress.dart`
- [x] T008 [P] [U9] Test: the plain renderer prints the documented progress and summary grammar in `test/progress_test.dart`
- [x] T009 [U9] Implement the plain and JSON renderers in `lib/src/progress.dart`
- [x] T010 [P] [U10] [U11] Test: the snapshot is always one complete latest document, and a throwing sink never propagates in `test/progress_test.dart`
- [x] T011 [U10] [U11] Implement the atomic snapshot sink and the error-swallowing sink wrapper in `lib/src/progress.dart`
- [x] T012 [P] [U14] [U15] [U16] Test: complete lines stream live, a partial line is held and flushed, stderr is forwarded, the full output and exit code are returned in `test/process_stream_test.dart`
- [x] T013 [U14] [U15] [U16] Implement the streaming `processRun` (`Process.start` + line pump) in `lib/src/process.dart`
- [ ] T014 Extend `ProcessStep` with the optional line sink and update every implementer and test double in `lib/src/workspace_command.dart`, `lib/src/app_gate.dart`, `lib/src/coverage/command.dart` and `test/`
- [ ] T015 [P] [U21] [U22] Test: the shared `--progress` / `--progress-file` options parse and `auto` resolves to plain in `test/cli_progress_options_test.dart`
- [ ] T016 [U21] [U22] Implement the shared option registration and mode resolution in `lib/src/cli/options.dart`

**Checkpoint**: the shared mechanism exists and is proven; any command can adopt it.

---

## Phase 3: User Story 1 - Live progress and ETA for the coverage gate (Priority: P1) 🎯 MVP

**Goal**: `zci coverage` streams the suite's counters with elapsed, rate, ETA (or explicit
unknown), a heartbeat during silence, and a final summary.

**Independent Test**: drive `CoverageCommand` with a recorded process step and a captured
report sink; progress must appear before the suite result is consumed, and `--progress none`
must reproduce the old output.

- [ ] T017 [US1] [A1] Acceptance test: a coverage run streams suite progress (counts, elapsed, rate, ETA or unknown) before the child exits in `test/coverage_progress_test.dart`
- [x] T018 [US1] [U17] Test: a coverage run emits start plus prepare/suite/format/measure phase events in `test/coverage_progress_test.dart`
- [ ] T019 [US1] [U21] Test: `--progress none` produces the same report and exit code as before the feature in `test/coverage_progress_test.dart`
- [ ] T020 [US1] [U22] Test: `--progress json --json` keeps the result document alone on stdout in `test/coverage_progress_test.dart`
- [ ] T021 [US1] [U17] [U21] [U22] Implement the reporter wiring, `--progress` / `--progress-file` flags and phase events in `lib/src/coverage/command.dart`
- [x] T022 [US1] [U18] Test: compact reporter lines update passed/failed/skipped and the current file in `test/coverage_progress_test.dart`
- [x] T023 [US1] [U18] Implement compact reporter line parsing in `lib/src/coverage/command.dart`
- [x] T024 [US1] [U19] Test: ETA uses the test-file denominator once a file completed, and is unknown before in `test/coverage_progress_test.dart`
- [x] T025 [US1] [U19] Implement test-file counting and completed-file tracking in `lib/src/coverage/command.dart`
- [ ] T026 [US1] [U5] Test: a silent suite produces a heartbeat naming the silence in `test/coverage_progress_test.dart`
- [ ] T027 [US1] [U5] Implement heartbeat driving during suite silence in `lib/src/coverage/command.dart`
- [ ] T028 [US1] [U23] Test: the run ends with a terminal event and a summary naming the verdict and phase durations in `test/coverage_progress_test.dart`
- [ ] T029 [US1] [U23] Implement the terminal event and summary in `lib/src/coverage/command.dart`
- [ ] T030 [US1] [A2] Acceptance test: the summary and `--progress none` parity hold end to end in `test/coverage_progress_test.dart`

**Checkpoint**: the reported 80-minute pain is observable; the MVP stands alone.

---

## Phase 4: User Story 2 - One uniform mechanism across every long-running command (Priority: P2)

**Goal**: the same event vocabulary in workspace, app-gate, publish-check and janitor, plus
the pollable snapshot.

**Independent Test**: each command with JSON progress yields a start, a phase and an end
event with the shared schema.

- [ ] T031 [US2] [A3] Acceptance test: JSON events share the schema and the snapshot equals the last event in `test/progress_acceptance_test.dart`
- [ ] T032 [US2] [U27] Test: workspace reports package/step progress against the package total in `test/workspace_progress_test.dart`
- [ ] T033 [US2] [U27] Implement reporter adoption in `WorkspaceCommand` in `lib/src/workspace_command.dart`
- [ ] T034 [US2] [U28] Test: app-gate reports one phase per step with the step total and an average-step ETA in `test/app_gate_progress_test.dart`
- [ ] T035 [US2] [U28] Implement reporter adoption in `AppGate` in `lib/src/app_gate.dart`
- [ ] T036 [US2] [U29] Test: publish-check reports a phase per package and heartbeats while polling in `test/publish_check_progress_test.dart`
- [ ] T037 [US2] [U29] Implement reporter adoption in `PublishCheck` in `lib/src/publish_check.dart`
- [ ] T038 [US2] [U30] Test: janitor reports discovery and per-repository progress against the planned total in `test/janitor_progress_test.dart`
- [ ] T039 [US2] [U30] Implement reporter adoption in `JanitorCommand` in `lib/src/janitor/command.dart`

**Checkpoint**: one format everywhere; status is readable on demand.

---

## Phase 5: User Story 3 - Shortcuts and run polish (Priority: P3)

**Goal**: a doomed red suite stops early by default, an unchanged run can be reused, and
degraded inputs never crash the gate.

**Independent Test**: a fixture with an early failure stops after it yet keeps exit 3; an
unchanged rerun with reuse requested reports the reused measurement; a malformed runner
line is ignored.

- [ ] T040 [US3] [A4] Acceptance test: the red-suite early stop keeps exit 3 and reuse labels an unchanged measurement in `test/coverage_progress_test.dart`
- [x] T041 [US3] [U24] Test: the suite invocation carries `--fail-fast` by default and not with `--no-fail-fast` in `test/coverage_progress_test.dart`
- [ ] T042 [US3] [U25] Test: a red suite still ends with a terminal event and exit 3 in `test/coverage_progress_test.dart`
- [ ] T043 [US3] [U24] [U25] Implement `--fail-fast` (default) / `--no-fail-fast` and the red-suite terminal event in `lib/src/coverage/command.dart`
- [ ] T044 [US3] [U26] Test: `--reuse-coverage` reuses and labels a matching measurement, and re-runs on any changed input in `test/coverage_reuse_test.dart`
- [ ] T045 [US3] [U26] Implement the opt-in reuse cache keyed by `sha256` of manifests, `lib/**` and `test/**` in `lib/src/coverage/command.dart`
- [x] T046 [US3] [U20] Test: a malformed runner line is ignored and the gate continues in `test/coverage_progress_test.dart`
- [ ] T047 [US3] [U12] Test: a run shorter than the display threshold prints only its summary in `test/progress_test.dart`
- [x] T048 [US3] [U20] [U12] Implement tolerant parsing and short-run suppression in `lib/src/coverage/command.dart` and `lib/src/progress.dart`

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
- **US1 (T017-T030)** is the MVP and depends only on the foundation.
- **US2 (T031-T039)** depends on the foundation.
- **US3 (T040-T048)** depends on US1 (it modifies the coverage suite path).
- **Polish (T049-T054)** depends on all desired stories.

### Within each story

The test task for a behavior is written and proven failing before its implementation task.
A behavior is not started before its test is red.

## Parallel Opportunities

- T002/T004/T006/T008/T010/T012/T015 are independent test tasks across distinct behaviors.
- T032/T034/T036/T038 touch four different test files and can run in parallel.
- T041/T042/T044/T046/T047 touch three test files and can run in parallel.

## Implementation Strategy

### MVP first

1. Foundation (T002-T016).
2. US1 (T017-T030) → validate the quickstart coverage scenario.
3. Stop and demonstrate that the reported pain is observable.

### Incremental delivery

US2 then US3, each validated independently; the final polish runs the repository gate and
opens the PR.

---

## Phase 7: TDD remediation

The audit (`tdd/verification.md`) returned **FAIL**: the feature is not done until the
blocking findings are cleared. Ordered by severity.

- [ ] T055 [R1] Re-open `A1-A4` as red-first acceptance cycles in `test/coverage_command_test.dart`: record a real failing output in `tdd/cycle-log.md` before accepting each. Proven by `dart test test/coverage_command_test.dart -n "acceptance"` plus the log entries.
- [ ] T056 [R2] Give `U15`, `U16`, `U21`, `U22`, `U25` recorded red evidence, or reclassify them explicitly as mutant-validated in `tdd/test-list.md`. Proven by `dart test test/progress_test.dart test/process_stream_test.dart test/coverage_command_test.dart`.
- [ ] T057 [R3] Fill the `test` column of every DONE behavior in `tdd/test-list.md` with its `file::name` from the cycle log. Proven by a list with no DONE row missing a test.
- [ ] T058 [R4] Run the mutation gate on the changed files (`dart run zuraffa_mutation_gate:zmutation_gate --run mutation-scope.xml --changed-only --base origin/master`) in CI or overnight and triage every survivor. Proven by a mutation report attached to the PR.
- [ ] T059 [R5] Split the multi-assertion acceptance tests into one test per property in `test/coverage_command_test.dart`. Proven by `dart test test/coverage_command_test.dart -n "acceptance"`.
- [ ] T060 [R6] Replace the exact rendered-string pins that are not contract with targeted matchers in `test/progress_test.dart`. Proven by `dart test test/progress_test.dart`.
