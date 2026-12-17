# Implementation Plan: Observable Progress, Status and ETA for Long-Running Operations

**Branch**: `001-run-progress-reporting` | **Date**: 2026-12-17 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/001-run-progress-reporting/spec.md`

## Summary

`zci coverage` (and the other long-running subcommands) block on child processes through
`Process.run`, which buffers every byte until the child exits: the operator sees nothing
for the whole run and cannot estimate how long is left. This feature adds one shared
progress mechanism (events, human/plain rendering, JSON lines, an atomically-replaced
snapshot file, throttling, heartbeats, ETA) and adopts it in the long-running commands.
Child output is streamed line by line through an extended `ProcessStep`, so the coverage
gate can relay the test runner's own counters, estimate an ETA from the known test-file
count (falling back to the previous run's duration), stop a doomed red suite at its first
failure, and optionally reuse a previous measurement when every input is unchanged.

## Technical Context

**Language/Version**: Dart `^3.8.0` (`zuraffa_ci` package; SDK supplied by Flutter's Dart)

**Primary Dependencies**: runtime floor unchanged: `args`, `path`, `yaml`, `pub_semver`, `http`.
Dev: `test`, `mutation_test`, `zuraffa_mutation_gate`, `api_summary`, `lints`.

**Storage**: filesystem only. Progress history and the optional coverage-reuse cache live
under `.dart_tool/zci/` (git-ignored); an optional snapshot file is written wherever
`--progress-file` points. No database, no server.

**Testing**: `package:test`; suite command `dart test -j 2`; CI gate
`bash scripts/check_coverage.sh --floor-file coverage-floor.txt`; public-API golden via
`dart run api_summary --check`.

**Target Platform**: the `zci` / `local_ci` CLI on macOS, Linux and Windows (Dart).

**Project Type**: library + CLI (`bin/zci.dart`, `bin/local_ci.dart` → `runLocalCi`).

**Performance Goals**: a progress line at least every 10 s and within 5 s of a phase change;
fewer than 200 lines for a 10-minute run; no measurable slowdown of the child process
(progress is rendering, not extra work).

**Constraints**: no new runtime dependency (the dependency floor); zero `package:analyzer`;
progress is best-effort and can never change a verdict or exit code; the result stream and
the exit-code contract stay byte-compatible; the mutation gate stays at 100 % for every
hand-written `lib/src/` file.

**Scale/Scope**: this repository's own suite (49 test files); the shared mechanism applies
to `coverage`, `workspace`, `app-gate`, `publish-check` and `janitor`.

## Constitution Check

*GATE: Must pass before Phase 0 research. Re-check after Phase 1 design.*

`.specify/memory/constitution.md` is still the unfilled template (no ratified principles),
so the repository's `AGENTS.md` non-negotiables are applied as the gate:

- English only in code, comments, output and docs. **PASS**.
- TDD: each behavior lands with a failing test first. **PASS by construction** (the
  feature runs through `/speckit.tdd.run`).
- Dependency floor: no new runtime dependency; the design uses `dart:io`, `dart:async`,
  `dart:convert` and the existing `sha256.dart`. **PASS**.
- `dart analyze --fatal-infos`, `dart format --set-exit-if-changed`, `dart test -j 2`
  green. **PASS** (enforced at the end of the loop; the pre-existing help-golden failures
  observed on master are recorded in the TDD profile).
- No generated code is edited. **PASS**.
- 100 % mutation kill rate for every scoped `lib/src/` file. **PASS in scope**: new files
  are added to `mutation-scope.xml` with their tests; the full sweep is a CI job.

Post-design re-check: the design adds no dependency, no generated code and no analyzer
use; the only public-API change is the extended `ProcessStep` typedef, which is a reviewed
`api.txt` diff.

## Project Structure

### Documentation (this feature)

```text
specs/001-run-progress-reporting/
├── spec.md
├── plan.md              # this file
├── research.md          # Phase 0 decisions
├── data-model.md        # Phase 1 entities
├── quickstart.md        # Phase 1 run guide
├── contracts/
│   └── progress-events.md
├── checklists/
│   └── requirements.md
├── tdd/                 # written by tdd.plan / tdd.run / tdd.verify
└── tasks.md             # written by /speckit.tasks
```

### Source Code (repository root)

```text
lib/src/
├── progress.dart            # NEW: ProgressEvent, ProgressMode, ProgressReporter,
│                            #      plain/JSON renderers, snapshot sink, ETA, history
├── process.dart             # processRun gains an optional line sink (streaming)
├── workspace_command.dart   # ProcessStep typedef extended; workspace progress
├── coverage/
│   └── command.dart         # progress flags, suite line parsing, fail-fast, reuse, summary
├── app_gate.dart            # per-step progress through the shared reporter
├── janitor/
│   └── command.dart         # phase-level progress
├── publish_check.dart       # phase/heartbeat progress while polling a registry
└── cli/
    └── options.dart         # shared --progress / --progress-file option registration

test/
├── progress_test.dart           # NEW: events, throttle, heartbeat, ETA, renderers, snapshot
├── process_stream_test.dart     # NEW: line buffering, partial lines, collected output
├── coverage_progress_test.dart  # NEW: counters, ETA, fail-fast, reuse, none-mode parity
├── coverage_command_test.dart   # existing gate behavior stays green
├── workspace_progress_test.dart # NEW: package/step progress
└── app_gate_test.dart           # existing gates + step progress
```

**Structure Decision**: single Dart package. The shared mechanism is one new library file
(`lib/src/progress.dart`) so every command renders through the same event vocabulary; the
process streaming lives in the existing `process.dart` instead of a parallel runner, so
there is exactly one way this package spawns a subprocess.

## Complexity Tracking

No constitution violations. The one public-API change (`ProcessStep` accepting an optional
line sink) is required to stream a child's output at all; the alternative (a second,
parallel process abstraction) would create two production paths where tests exercise one
and production the other.
