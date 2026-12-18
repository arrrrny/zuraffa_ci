# Implementation Plan: Fleet Sweep and Train Operations, Observable by Agents

**Branch**: `002-fleet-sweep-and-train` | **Date**: 2026-12-18 | **Spec**: [spec.md](./spec.md)

**Input**: Feature specification from `/specs/002-fleet-sweep-and-train/spec.md`

## Summary

Two operational tools written during release work live outside the fleet, untested
(`~/sweep-logs/sweep_progress.sh`, `fleet_train.sh`), and the operator agent driving
a long gate had no way to ask "is it alive, how far, how long" except `ps` and log
byte-counts. This feature brings both into `zci` as three subcommands sharing one
shape — injectable process/git/HTTP seams, `--json`, the repo's exit-code
convention:

- `zci sweep-progress <measure-dir>` — per-shard and aggregate progress that survives
  a shard finishing (the bug: a finished shard's log ends on `(571) ~0s` with no
  `(cur/max)` pair, so the old script dropped 571 mutants from both sides of the
  total).
- `zci train` — the fleet release train: discovery, dependency tiers, one version
  across a federated repo's members, per-repo release contracts, registry dedupe with
  a resolvability wait, dependency-ordered publishing, tag assertion, resumable
  summary.
- `zci status` — one call answering alive / phase / elapsed / CPU / last-output age /
  ETA / verdict for any running step, distinguishing `alive-quiet` from
  `suspected-hang`.

## Technical Context

**Language/Version**: Dart `^3.8.0` (`zuraffa_ci`; SDK from Flutter's Dart)

**Primary Dependencies**: unchanged — `args`, `path`, `yaml`, `pub_semver`, `http`.
Operations use `Process` through the existing `ProcessStep` seam.

**Storage**: filesystem only — the measure directory's shard logs and reports, the
train's summary file, and the status snapshot. No database, no server.

**Testing**: `package:test`; `dart test -j 2`; the 100% coverage gate
(`zci coverage`) and the mutation gate (`mutation-scope.xml` + `mutation-weights.txt`)
both cover the new sources.

**Target Platform**: macOS / Linux operator hosts (the fleet's release machines).

**Project Type**: single Dart package, `lib/src/` sources with a paired test each.

**Constraints**:
- Deterministic output: identical inputs → identical bytes (no clock in the report
  body; elapsed/quiet values are the only time-derived fields and are injectable).
- No network in unit tests: registry and git are injected.
- A command must never mutate a working tree it cannot name in its own output.

**Scale/Scope**: 3 subcommands, ~1.2k lines of source, 3 paired test files, ~20
behaviors.

## Constitution Check

- **Rule 9 (analyze/test green)**: every task ends with `dart analyze lib test` and
  `dart test`, run before the task is ticked.
- **Rule 11 (paired tests)**: `sweep_progress.dart`, `status.dart`, `train_plan.dart`
  and `train_runner.dart` each get `test/<same path>_test.dart`.
- **Rule 12 (generated artifacts)**: not applicable — nothing here is zorphy output.
- **Coverage/mutation**: each new source is added to `mutation-scope.xml` with a
  measured `mutation-weights.txt` row (`mutation_test -d -b` for the count).

## Project Structure

### Documentation (this feature)

```
specs/002-fleet-sweep-and-train/
├── spec.md
├── plan.md
├── tasks.md
└── tdd/
    ├── test-list.md
    ├── cycle-log.md
    └── verification.md
```

### Source Code

```
lib/src/
├── sweep_progress.dart      # `zci sweep-progress`
├── status.dart              # `zci status`
├── train_plan.dart          # discovery, tiers, release kind, version plan
└── train_runner.dart        # publish rounds, registry dedupe/wait, tags, summary
test/
├── sweep_progress_test.dart
├── status_test.dart
├── train_plan_test.dart
└── train_runner_test.dart
```

**Structure Decision**: `train` splits plan from execution — the plan is pure (given
a directory tree and each repo's version), so it is testable without touching git;
the runner owns every side effect and takes its git/publish/registry seams injected.

## Phase 1 (US1): sweep progress

Read `shard-*.log` (CR-separated progress lines) and `shard-out-<n>/mutation-test-report.md`.
A shard is *finished* when its report exists and its log carries no live counter; it
then contributes its report's `Mutations` total. A live shard contributes its
`(cur/max)`. A third state, *quiet*, annotates a live shard whose log has not been
written for longer than the heartbeat. Aggregate = sum; monotonic because a finished
shard's contribution equals the maximum its live counter reached.

## Phase 2 (US3): status

`OperationStatus` snapshots: pid liveness (`kill -0`), wall time from the process
start, CPU from `ps -o time=`, last-output age from the log's mtime. Verdicts:
`alive-progressing` (output within the heartbeat), `alive-quiet` (silent, CPU
advancing), `suspected-hang` (silent, no CPU), `done`, `failed`, `unknown`. Every
time value comes from an injected clock so tests are deterministic.

## Phase 3 (US2): train

`TrainPlan.discover(root)` → stops in dependency order. Each stop:
`TrainRelease` (guarded publish / env release / workspace / pub / none) and
`TrainPackages` (publishable members). `TrainRunner` executes: pull, version plan,
commit version-only dirt, registry dedupe, resolvability wait, publish (workspace
rounds), push, tag + assert, record. `--resume` reads the summary.

## Risks

- Repo-shape variance is the real risk (federated vs single, guarded vs unguarded
  scripts). Mitigation: the plan classifies and the runner falls back to the generic
  publisher rather than dropping a repo, and every fallback is printed.
- Registry staleness produced two false failures in the session. Mitigation: the
  resolvability wait is a first-class step (FR-007), not a retry of the publish.
