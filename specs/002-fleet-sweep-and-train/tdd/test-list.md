# Test list — Fleet Sweep and Train Operations, Observable by Agents

Derived from `spec.md` (US1/US2/US3, FR-001..FR-012) and `plan.md`. Every
behavior below has one asserting test; the id is the one `tasks.md` tracks.

`dart test` is the suite. The measured commands are recorded in
`.specify/memory/tdd-profile.md`.

## Outer acceptance

| Id | Behavior | Test |
| --- | --- | --- |
| A1 | A mixed measure directory through `run()` prints a monotonic total and names each shard's state | `test/sweep_progress_test.dart` → *A1: a mixed directory reports every shard and a monotonic total* |
| A2 | One `run()` call answers alive / how far / how long, in one place | `test/status_test.dart` → *A2: one probe answers all three questions* |
| A3 | A three-repo train publishes in order, skips the published one and asserts a tag per repo | `test/train_runner_test.dart` → *A3 acceptance* |

## Inner behaviors

### US1 — `zci sweep-progress` (FR-001..FR-004)

| Id | Behavior | Test |
| --- | --- | --- |
| U1 | A live shard's log yields `cur/max` and the ETA it printed | *U1: a live log yields cur/max and an ETA* |
| U2 | A finished shard reports DONE from its written report, with its mutation and undetected counts | *U2: a finished shard reads its report* |
| U3 | One live and one finished shard aggregate without lowering the total | *U3: a finished shard never lowers the total* |
| U4 | A log older than the heartbeat reports its quiet duration | *U4: a quiet log is named with its age* |
| U5 | `--json` emits per-shard and aggregate fields | *U5: --json carries shard and aggregate fields* |

### US3 — `zci status` (FR-008..FR-011)

| Id | Behavior | Test |
| --- | --- | --- |
| U6 | Alive pid + fresh log → `alive-progressing` | *U6* |
| U7 | Alive + stale log + advancing CPU → `alive-quiet` | *U7* |
| U8 | Alive + stale log + no CPU → `suspected-hang` | *U8* |
| U9 | Dead pid → `done` / `failed` with the recorded exit code | *U9* |
| U10 | `--json` carries alive, phase, elapsed, cpu, lastOutputAge, done/total, eta, verdict | *U10* |
| U6b | A missing log is a null age, and is not evidence of progress | *a missing log file reports a null age rather than crashing* |

### US2 — `zci train` (FR-005..FR-007, FR-012)

| Id | Behavior | Test |
| --- | --- | --- |
| U11 | Discovery finds a root-pubspec repo and a `packages/*`-only repo; orders by tier; leaves out private/own-line/scratch names with the reason | *U11 discovery* (4 tests) |
| U12 | Release-kind classification: guarded publish, env release, workspace, pub, none | *U12 release kind* (4 tests) |
| U13 | The version plan bumps the 8.0.0 line, leaves an own-line repo alone, honours `--version-for` | *U13 version plan* (4 tests) |
| U14 | A federated bump moves every member **and** the members' constraints on each other, and nothing else | *U14 federated bump* (2 tests) |
| U15 | Untracked files and `.dart_tool` are not dirt; version-only dirt is committed; other dirt skips the repo | *U15 dirt* (4 tests) |
| U16 | A version already on the registry is skipped | *U16 registry dedupe* |
| U17 | A dependent repo's publish waits until the earlier version resolves | *U17 resolvability wait* |
| U18 | Workspace members publish in rounds while a round makes progress; "already exists" is success; a member on the registry is not republished | *U18 workspace rounds* (3 tests) |
| U19 | A missing tag on the remote fails that repo only | *U19 tag assertion* |
| U20 | The summary records per-repo outcomes; `--resume` skips the ones already `ok` | *U20 summary and resume* (2 tests) |
| U21 | A dry run writes, commits and publishes nothing, and prints the plan | *U21 preview* |

### Wiring (FR-012)

| Id | Behavior | Test |
| --- | --- | --- |
| C1 | `sweep-progress` without a directory is a usage error; `--help` alone is not | *the command* (3 tests) |
| C2 | `train` rejects a malformed `--version-for`, prints usage for `--help`, lists the fleet for `--list`, and exits 1 when a repo fails | *the command* (5 tests) |
| C3 | The flat `--help` pins the three new subcommands | `test/help_text_test.dart` → *the flat command --help is pinned* |
