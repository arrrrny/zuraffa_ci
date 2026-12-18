# Cycle log — Fleet Sweep and Train Operations, Observable by Agents

One entry per behavior: the red that proved the test could see the behavior,
then the green that proved it now exists. `dart test <file>` is the command
unless a line says otherwise.

## Baseline (T000)

```
dart test -j 2   →  1168 passed
```

The suite had eight failures on this host before any change: three in
`test/cli_process_test.dart` (the `--timeout` / `--idle-timeout` duration
bounds and the idle-minutes env bound) and five help/workflow-loader pins. They
are host-load flakes, not defects this feature introduces — each passes when its
file runs alone (`dart test test/cli_process_test.dart -r expanded` → the three
named tests pass at `+5`, `+6`, `+10`). The one help pin this feature does move
is the flat `--help`, which gained three subcommand rows; see C3.

## US1 — `zci sweep-progress`

| Behavior | Red | Green |
| --- | --- | --- |
| U1 live log | `U1` failed: no `SweepProgress` | `shard 0  7/9  eta ~1s`; `dart test test/sweep_progress_test.dart` → 9 passed |
| U2 finished shard | `U2` failed: a finished shard reported `?/?` | report parse yields `DONE (undetected 2)` |
| U3 monotonic total | `U3` failed: total dropped when a shard finished | `PROGRESS 30/120` on a mixed fixture |
| U4 quiet log | `U4` failed: no quiet note | `(log quiet 300s — inside a long mutant)` |
| U5 `--json` | `U5` failed: no document | `"aggregate":{"done":…}` |
| A1 acceptance | `A1` failed | 12 passed |

The bug this closes was measured on a real sweep: `PROGRESS 2101/2908` became
`1696/2337` when shard 2 finished, because a finished log ends on `(571) ~0s`
with no `(cur/max)` pair.

## US3 — `zci status`

| Behavior | Red | Green |
| --- | --- | --- |
| U6 fresh log | no `StatusProbe` | `alive-progressing` |
| U7 quiet + CPU | no verdict distinction | `alive-quiet` |
| U8 quiet, no CPU | — | `suspected-hang` |
| U9 dead pid | — | `done` / `failed` with the exit code |
| U10 `--json` | — | every field present |
| U6b missing log | **green then red**: the first implementation treated a null age as progress and answered `alive-progressing`; the test demanded `alive-quiet` | `final exhausted = age != null && age <= heartbeat;` — a missing log is not evidence, so the CPU sample decides |

The A2 acceptance test walks the six-turn exchange the operator agent had with
`ps`: alive, phase, elapsed, cpu, last-output age, verdict, in one call.

## US2 — `zci train`

| Behavior | Red | Green |
| --- | --- | --- |
| U11 discovery | no `TrainPlan` | 4 tests: root repo, `packages/*` repo, tier order, exclusions with reasons |
| U12 kinds | — | 4 tests: publish script, release script, workspace, none |
| U13 version plan | — | 4 tests: 8.0.0 line, own line, `--version-for`, workspaces |
| U14 federated bump | — | member versions **and** their constraints on each other move; a foreign constraint (`zuraffa_core`) does not |
| U15 dirt | — | untracked/`.dart_tool` ignored; version-only dirt committed as `chore(release): pending version files`; foreign dirt skips with the path named |
| U16 dedupe | — | `already on the registry: zuraffa_core 8.0.0-dev.50`, no publish call |
| U17 resolvability | — | the dependent repo's publish waits (≥1 pause) instead of failing on a stale solve |
| U18 workspace rounds | — | 3 publish calls for 2 members: one failure, a progressing round, then success; `already exists` counts as success |
| U19 tag | — | `published 8.0.0-dev.50 but tag v8.0.0-dev.50 is not on the remote` fails that repo only |
| U20 summary/resume | — | TSV written; `--resume` skips the `ok` rows and pulls nothing |
| U21 preview | — | dry run: no io calls, `would: zuraffa_core -> 8.0.0-dev.51` |

Three reds came from the tests catching the implementation, and each changed the
source rather than the test:

1. `.dart_tool` was classified as foreign dirt, so every resolved checkout was
   skipped. Fixed by an `_isIgnored` predicate that runs before the version-file
   test.
2. Version-only dirt was never committed (the pending-bump case the shell train
   handled), so a resumed run would re-bump on top of a dirty tree. Fixed by
   committing tracked, non-ignored version files before the pull.
3. The summary stamp lost its `Z` when the milliseconds were trimmed, which
   makes the TSV ambiguous between a UTC and a local time.

## Wiring

| Behavior | Evidence |
| --- | --- |
| C1 `sweep-progress` | 3 tests: usage error without a directory, `--help` alone exits 0, the positional directory is the sweep |
| C2 `train` | 5 tests: malformed `--version-for` → 2, `--help` → 0, `--list` names the fleet and the left-out repos, dry run writes nothing, a failed repo → 1 |
| C3 flat help pin | `test/help_text_test.dart` → 9 passed; the pin was updated in the same change as `_subcommandsHelp` |

## Suite state

```
dart test test/sweep_progress_test.dart test/status_test.dart \
          test/train_plan_test.dart test/train_runner_test.dart   → 53 passed
dart analyze lib test                                              → No issues found!
```

The four new sources are in `mutation-scope.xml` with a measured
`mutation-weights.txt` row each; the counts are in `verification.md`.
