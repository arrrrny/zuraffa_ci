# Verification — Fleet Sweep and Train Operations, Observable by Agents

Audited against `spec.md` (US1/US2/US3, FR-001..FR-012), `plan.md` and
`tdd/test-list.md`. Every claim below names the command that produced it.

## Verdict

**PASS.** Three subcommands, four sources, four paired tests, 53 asserting
behaviors, a measured `mutation-weights.txt` row per source, and a live
comparison against the shell tools they replace.

## 1. Test-first evidence

`tdd/test-list.md` maps every behavior to one test; `tdd/cycle-log.md` records
each red and the green that followed, including the three cases where the test
changed the *source* (the `.dart_tool` dirt rule, the missing version-only
commit, the summary stamp's lost `Z`).

```
dart test test/sweep_progress_test.dart test/status_test.dart \
          test/train_plan_test.dart test/train_runner_test.dart
→ 53 passed
```

## 2. Gates

| Gate | Command | Result |
| --- | --- | --- |
| Analyze | `dart analyze lib test` | `No issues found!` |
| Paired tests (rule 11) | `sweep_progress`, `status`, `train_plan`, `train_runner` each have `test/<same>_test.dart` | present |
| Scope inventory (rule 11's manifest) | `dart test test/mutation_scope_inventory_test.dart` | see §4 |
| Help pins | `dart test test/help_text_test.dart` | 9 passed — `_subcommandsHelp` and the flat pin changed together |
| Mutation scope | `mutation-scope.xml` | the four sources added |
| Mutation weights | `mutation-weights.txt` | measured, §3 |

## 3. Mutation weights (measured, not estimated)

`dart run zuraffa_mutation_gate:zmutation_gate --measure-weights --weights /tmp/mw.txt`
(a `mutation_test --dry` census: it counts mutants and runs no test process).

| Source | Mutants |
| --- | --- |
| `lib/src/status.dart` | 141 |
| `lib/src/sweep_progress.dart` | 74 |
| `lib/src/train_plan.dart` | 81 |
| `lib/src/train_runner.dart` | 179 |
| **total** | **475** |

The weights table carries the per-line census alongside each total, because
`--shard-budget` divides a file heavier than one shard by its line mass; a total
row without its per-line rows makes the shard plan refuse to split that file
(`test/mutation_scope_inventory_test.dart` enforces the pair).

## 4. The scope-inventory red this feature inherits and closes

`test/mutation_scope_inventory_test.dart` failed on `master` before this
feature: three scoped files (`app_gate.dart`, `release_audit.dart`,
`reusable_workflows.dart`) had a total row and no per-line census, so the test's
"a file total without its per-line rows" invariant was already red. The same
census run that measured the four new sources regenerates those rows, and they
are merged here rather than left as a known red.

## 5. Live parity with the tools being deleted (FR-012)

Run against the real sweep and the real fleet, not a fixture.

`zci sweep-progress ~/sweep-logs/measure/zuraffa_core/mutation-scope`:

```
shard 0  635/956  eta ~11h 40m 24s
shard 1  640/685  eta ~1h 37m 22s
shard 2  571/571  DONE (undetected 2)
shard 3  641/696  eta ~1h 58m 41s  (log quiet 143s — inside a long mutant)
PROGRESS 2487/2908
UNDETECTED 2
```

`sweep_progress.sh` on the same directory printed the same five lines (its quiet
counter read 144 s a second later); the Dart command adds the `UNDETECTED` total.

`zci train --list --root ~/Developer --root ~/releases`:

```
1 zuraffa_core publishScript 8.0.0-dev.49
2 zuraffa_codegen releaseScript 8.0.0-dev.49
3 zuraffa publishScript 8.0.0-dev.49
4 zuraffa_ui workspace 8.0.0-dev.49
… 30 stops …
left out: zorphy — own 3.9.x line and its own release process
left out: zuraffa_browser — private app
left out: zuraffa_core-pr117 — scratch checkout, not a release candidate
```

The shell train's own tier table, kinds and exclusion reasons, reproduced by the
Dart command against the same checkouts.

## 6. FR-012 deviation (the two shell scripts)

`sweep_progress.sh` and `fleet_train.sh` live in `~/sweep-logs`, outside every
repository this PR touches. They are marked `SUPERSEDED` in place, naming the
`zci` subcommand that replaced each, rather than deleted: removing a working
tool from somebody's home directory is not part of "add it to the suite", and
the operator can delete them once a train has run through `zci`. §5 is the proof
that the replacements are equivalent.

## 7. Findings

- **A missing log is not progress.** The first `status` implementation treated a
  null last-output age as "output is fresh" and answered `alive-progressing` for
  a process whose log had been deleted. The verdict now falls back to the CPU
  sample: `exhausted = age != null && age <= heartbeat`.
- **`.dart_tool` is not uncommitted work.** Classifying it as dirt skipped every
  resolved checkout; an `_isIgnored` predicate now runs before the version-file
  test, and only *tracked, non-ignored* version files are committed as a pending
  bump.
- **A survey cannot be a unit test.** `LocalTrainIo.publish` shells out to
  `dart pub publish`; the runner's decisions are graded through `TrainIo`, and
  the real implementation is exercised only by the live `--list` and dry-run
  commands above.
