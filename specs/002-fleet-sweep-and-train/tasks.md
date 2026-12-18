# Tasks: Fleet Sweep and Train Operations, Observable by Agents

**Input**: Design documents from `/specs/002-fleet-sweep-and-train/`

**Prerequisites**: plan.md, spec.md, `.specify/memory/tdd-profile.md`

**Tests**: Mandatory (AGENTS.md TDD). Every behavior task has its failing test task
before it; the bracketed id is what `tdd/test-list.md` tracks.

## Format: `[ID] [P?] [Story] [Behavior] Description`

---

## Phase 0: baseline (before any behavior)

- [ ] T000 Run the suite and record the baseline in `tdd/cycle-log.md`.

## Phase 1: US1 — sweep progress (P1)

- [ ] T101 [US1] [U1] Failing test: a live shard's log yields `cur/max` and an ETA.
- [ ] T102 [US1] [U1] Implement the live-log parse in `lib/src/sweep_progress.dart`.
- [ ] T103 [US1] [U2] Failing test: a finished shard (report on disk, no live counter)
      reports DONE, its mutation count and its undetected count.
- [ ] T104 [US1] [U2] Implement the written-report parse.
- [ ] T105 [US1] [U3] Failing test: with one live and one finished shard the aggregate
      counts both, so completing a shard never lowers the total.
- [ ] T106 [US1] [U3] Implement the aggregate over both states.
- [ ] T107 [US1] [U4] Failing test: a shard whose log is older than the heartbeat
      reports `logQuietSeconds` and the long-mutant note.
- [ ] T108 [US1] [U4] Implement quiet detection with an injected clock.
- [ ] T109 [US1] [U5] Failing test: `--json` emits per-shard and aggregate fields.
- [ ] T110 [US1] [U5] Implement the JSON document.
- [ ] T111 [US1] [A1] Acceptance test: a mixed fixture directory through `run()`
      prints a monotonic total and names each shard's state.

## Phase 2: US3 — status (P3, built second because US2 depends on it)

- [ ] T201 [US3] [U6] Failing test: alive pid + fresh log → `alive-progressing`.
- [ ] T202 [US3] [U7] Failing test: alive pid + stale log + CPU advancing →
      `alive-quiet`, reporting the quiet duration.
- [ ] T203 [US3] [U8] Failing test: alive pid + stale log + no CPU →
      `suspected-hang`.
- [ ] T204 [US3] [U9] Failing test: dead pid → `done`/`failed` with the recorded
      exit code.
- [ ] T205 [US3] [U10] Failing test: `--json` carries alive, phase, elapsed, cpu,
      lastOutputAge, done/total, etaSeconds, verdict.
- [ ] T206 [US3] [U6–U10] Implement `lib/src/status.dart` with injected clock,
      pid-liveness and CPU probes.
- [ ] T207 [US3] [A2] Acceptance test: one `run()` call answers all three questions.

## Phase 3: US2 — the fleet train (P2)

- [ ] T301 [US2] [U11] Failing test: discovery finds a root-pubspec repo and a
      `packages/*`-only repo, and excludes private/own-line names.
- [ ] T302 [US2] [U12] Failing test: release-kind classification (guarded publish,
      env release, workspace, pub, none).
- [ ] T303 [US2] [U13] Failing test: the version plan bumps the 8.0.0 line, leaves an
      own-line repo alone, and honours `--version-for`.
- [ ] T304 [US2] [U14] Failing test: a federated bump moves every member **and** the
      members' constraints on each other.
- [ ] T305 [US2] [U11–U14] Implement `lib/src/train_plan.dart`.
- [ ] T306 [US2] [U15] Failing test: untracked files and `.dart_tool` are not dirt;
      version-only dirt is committed; other dirt skips the repo.
- [ ] T307 [US2] [U16] Failing test: a version already on the registry is skipped.
- [ ] T308 [US2] [U17] Failing test: a dependent repo's publish waits until the
      earlier version resolves, instead of failing on a stale solve.
- [ ] T309 [US2] [U18] Failing test: workspace members publish in dependency order by
      retrying while a round makes progress; "already exists" counts as success.
- [ ] T310 [US2] [U19] Failing test: a missing tag on the remote fails that repo only.
- [ ] T311 [US2] [U20] Failing test: the summary records per-repo outcomes and
      `--resume` skips the ones already `ok`.
- [ ] T312 [US2] [U15–U20] Implement `lib/src/train_runner.dart`.
- [ ] T313 [US2] [A3] Acceptance test: a three-repo fixture train publishes in order,
      skips the published one, and asserts a tag per repo.

## Phase 4: wiring and gates

- [ ] T401 Wire `sweep-progress`, `status`, `train` into `lib/src/cli.dart`.
- [ ] T402 Add each new source to `mutation-scope.xml` and a measured row to
      `mutation-weights.txt`.
- [ ] T403 `dart analyze lib test` clean; paired tests green; coverage green.
- [ ] T404 Remove `~/sweep-logs/sweep_progress.sh` and `fleet_train.sh` (FR-012).
- [ ] T405 Write `tdd/verification.md` and open the PR.
