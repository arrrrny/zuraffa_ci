# The line-coverage gate, fleet-wide

One published implementation, a one-line adapter per repository, and a committed
floor that only ever moves up.

The implementation is `zuraffa_ci`'s `zci coverage`
(`dart pub global run zuraffa_ci:zci coverage --min <pct>`). Each repository
carries a `scripts/check_coverage.sh` that says why the engine is `zuraffa_ci`
and then hands off — it measures nothing itself. `zuraffa_core`'s copy is the
reference adapter; every other copy has the same body. The engine's properties,
none of which an adapter re-implements:

- it measures **only the package's own `lib/`** — the lcov also carries every
  pub-cache dependency and the test files themselves, so a gate that sums the
  whole report measures nothing;
- it closes the **completeness** hole: `dart test --coverage` records only the
  files that were COMPILED, so a lib source no test imports is absent from the
  report and passes vacuously. A throwaway bootstrap test importing every
  non-generated, non-`part of` lib source joins the same run, in a temp
  directory, never in the checkout;
- it **names every uncovered line**, and **prints every exempted line** as
  `exempt: <file>:<line> (<symbol>)`;
- **a red suite is not a verdict** (exit 3): coverage of a suite that stopped
  early measures the stop, not the tests.

## The record

| repository | measured | floor | `scripts/check_coverage.sh` | gate step | read |
|---|---|---|---|---|---|
| `zuraffa_core` | **4,560 / 4,560 = 100.00 %** | `100` — a literal `--min 100`, no floor file: it is already at the destination | yes (reference adapter) | `ci.yaml` → `coverage` job | `--min 100` |
| `zorphy` (`zorphy/` package) | **9,577 / 9,991 = 95.86 %** (fleet-recorded; see the note) | **95.85** (`zorphy/coverage-floor.txt`) | yes | `ci.yaml` → `test` job | floor file |
| `zuraffa_codegen` | **not measured yet — red suite, see the note** | none yet | yes (ready on the branch) | not wired yet | blocked |
| `zuraffa` | **1,480 / 2,468 = 59.97 %** on macOS, **1,478 / 2,468 = 59.89 %** on `linux_x64` — both measured through the gate, see the note | **58.87** committed; **59.88** raises it in `zuraffa#2451` | yes | `ci.yaml` → `verify` job, on `ubuntu-latest` | floor file |
| `zuraffa_flutter` | **700 / 1,156 = 60.55 %** on macOS, on `ubuntu-latest` (hosted runs 50764183892 and 50810021501) and on `linux_x64` (local re-run), 2026-12-21 — see the note | **60.0** committed; **60.55** pinned in `arrrrny/zuraffa_flutter#107` (merged) | yes | `ci.yaml` → `verify` job, on `ubuntu-latest` | floor file |
| `zuraffa_ci` | **3,274 / 3,507 = 93.36 %** on `linux_x64` (re-measured through the gate after the duration-formatter dedupe; see the note) | **92.96** | yes (it runs its own `bin/zci.dart`) | `ci.yml` → `test` job | floor file |

Every percentage above comes from a `zci coverage --json` run — `covered`,
`lines` and `percent` as printed, not arithmetic on a test count. A floor is the
measured percentage truncated to two decimals, so it passes the engine's
`(percent * 100).floor() >= (min * 100).floor()` comparison on the run that
produced it. **Set a floor from a run on the platform that enforces it**
(`ubuntu-latest`), never from a laptop run that happens to be higher: `zuraffa`'s
two-line OS spread is `ProcessIdempotencyOwnerProvider._bootId()`, which reads
`/proc/sys/kernel/random/boot_id` on Linux and falls back to a timestamp
otherwise, leaving one branch of it uncovered on each OS. And **measure** that
run rather than deriving it — a platform figure computed as `macOS − 2` is
arithmetic, not a measurement (see `zuraffa`'s note).

### `zuraffa_ci`'s note

The 90.26 floor this replaces was measured on macOS, and a Linux PR run measured
90.20 and failed; the ratchet forbids lowering the floor, so the fix was tests,
not a smaller number (a later `linux_x64` run measured 90.60). This PR's quality
refactor re-measured **3,262 / 3,509 = 92.96 %** on `linux_x64` with Dart 3.14.0
through the gate. After deduping the step-duration formatter, the same gate
reads **3,274 / 3,507 = 93.36 %**, so the committed floor stays at 92.96 and
keeps a 0.40-point margin instead of sitting on the measurement. CI still
enforces on `ubuntu-latest` with the runner's stable SDK; the platform fork in
`lib/src/tuning.dart` (`sysctl` on macOS, `/proc/meminfo` on Linux) remains the
only known source of a two-line spread between the two.

### `zorphy`'s note

95.86 % is the fleet's recorded measurement of the `zorphy` package
(9,577 / 9,991), and the floor committed is its truncation. It has **not** been
re-measured through the gate, because `zorphy`'s suite is red on the machine
that wired it — 11 failures in `test/emission` and `test/emitters`, reproduced
with plain `dart test`, without coverage, on a clean `master`, and again after a
full `build_runner` rebuild. `zci coverage` refuses a verdict for a red suite
(exit 3), so the number stands on the recorded measurement until the first green
run confirms or raises it. It cannot fall: the ratchet refuses a lower floor.

### `zuraffa`'s note

Two runs of the same tree (`master` `83bbd89a5`), both through
`scripts/check_coverage.sh` — the gate, not arithmetic on a test count:

| platform | command | what it printed |
|---|---|---|
| macOS (Dart 3.14.3) | `bash scripts/check_coverage.sh --floor-file coverage-floor.txt` | `coverage: zuraffa 1480 / 2468 executable lines covered (59.97%)` → `coverage: pass — 59.97% >= required 58.87%` |
| `linux_x64` (Docker `dart:stable`, Dart 3.14.3) | `bash scripts/check_coverage.sh --min 59.88` | `coverage: zuraffa 1478 / 2468 executable lines covered (59.89%)` → `coverage: pass — 59.89% >= required 59.88%` |

The Linux run exists because the number CI enforces has to come from the
platform CI runs, and on the day the floor moved the Actions queue was jammed:
both `master` runs (`49107940172`, `49108078594`) sat `queued` for hours with
nothing completing. A `linux_x64` container reports the same
`Platform.operatingSystem` as `ubuntu-latest`, resolves the same stable Dart
(`setup-dart@v1` with `sdk: stable` → 3.14.3), and satisfies the one
OS-dependent file the same way: `/proc/sys/kernel/random/boot_id` reads as
Linux, which is the branch `ProcessIdempotencyOwnerProvider._bootId()` takes
there.

The two-line spread is that method and only that method: on Linux the `boot_id`
read is covered and the timestamp fallback is not; on macOS the reverse. Same
denominator (2,468), so the difference is those two lines.

**The floor is the Linux figure truncated — `trunc(59.8865) = 59.88` — and not
rounded to 59.89.** `zci coverage` compares hundredths by flooring both sides
(`(percent * 100).floor() >= (min * 100).floor()`), so `--min 59.89` would demand
a 1,479th covered line that does not exist and the gate would be red on a tree
nothing changed. That is why a floor is a truncation everywhere in this fleet.

Recorded because this file's job is to be checkable: this row used to read
**1,453 / 2,468 = 58.87 %** on `ubuntu-latest`. That was not a run — it was
`macOS − 2` arithmetic, and one real ubuntu CI run had printed 58.79 % on an
older tree, so it was both unverified and, on today's tree, two lines wrong. The
row now carries measurements, and its Ubuntu figure is the Linux run above.

### `zuraffa_codegen`'s note

No floor is committed and no gate step is wired, because there is no measured
number to commit: `zuraffa_codegen`'s suite is red here too —
`test/dda/durable_task_compiles_clean_test.dart` and three
`test/plugins/usecase/usecase_compiles_clean_test.dart` cases fail their
"analyzes clean against the kernel" assertion on `master`, without coverage and
without this change. The adapter, the ratchet and the CI step are written and
waiting on the branch; they land together with the first green run's number.
Committing a floor for this repository today would be a guess, and a guessed
floor is exactly what this record exists to make visible.

## Why shipped test doubles are in the denominator

`zuraffa`'s `lib/src/testing/**` — the four fault-injecting storages and the
proof harness — is emitted into `lib/` and exported from
`lib/zuraffa_testing.dart`, so a consumer imports it as
`package:zuraffa/zuraffa_testing.dart`. It is published surface with a public
name, not test-only code that happens to live under `lib/`, so it is measured
and it owes tests like any other shipped source. That decision was taken in
`zuraffa` PR #2450, where the gate went red at 42.71 % after the dev.37 re-emit
moved the denominator under the floor: the floor was **not** lowered; the four
doubles were given `test/testing/fault_injecting_storages_test.dart` (every
operation, in all three branches, against `zuraffa_core`'s in-memory
implementations) plus `test/testing/layer3_testing_artifacts_test.dart`, and the
floor rose 42.86 → 58.87. A re-emit that adds shipped code raises the
denominator; the response is tests, then a higher floor.

## How a floor moves

A floor **never goes down, and it only ever moves up toward 100.** That is the
same rule this fleet's mutation backlog lives by (`zuraffa_codegen`'s
`mutationBacklogBudget`, read in
`test/release/mutation_scope_inventory_test.dart`).

- Raising it is a one-line commit: `coverage-floor.txt`, plus the
  `recordedFloor` constant in that repository's
  `test/release/coverage_floor_ratchet_test.dart` (or
  `test/coverage_floor_ratchet_test.dart`, in this repository), in the same
  commit — and this table moves in that PR too.
- Lowering it fails the ratchet with *"A floor never goes down … a lowered floor
  buys a green run by measuring less"*. "The branch would otherwise be red" is
  not a reason: if a change really did remove coverage, the fix is the missing
  test.
- The ratchet also asserts that the floor file parses (a bare number, or
  `<os> <number>` entries, each 0–100), that every floor is ≤ 100, that **some
  workflow actually passes the floor to the gate** (a number nothing checks is
  a comment with a decimal point), and that the adapter stays an adapter (no
  `format_coverage` in the shim — a shim that formats its own report has forked
  the engine).

CI reads the floor the same way everywhere:

```bash
bash scripts/check_coverage.sh --floor-file coverage-floor.txt
```

The file may carry per-OS entries (`linux 61.0`, `darwin 55.2`) because a
suite's reachable line count differs by platform; `zci coverage` grades against
the host's entry, warns when the host has none, and under
`--run-off-platform` reports a floor-only shortfall as `INCONCLUSIVE
(off-platform)` instead of a code failure.

## Exemptions

Two rules, both mechanical:

1. **No `// ignore:` and no coverage-exclusion pragma.** A line that cannot be
   covered is either a missing test or a named exemption.
2. **A repository's exemption list is the engine's output, copied.** The engine
   prints one `exempt: <file>:<line> (<symbol>)` line per exempted line; the PR
   that declares an exemption quotes that output. A line dropped for any other
   reason does not exist.

**No repository's coverage rests on an exclusion today.** Every run behind this
record that produced a verdict reports `exempted: {lines: 0, files: []}` —
`zuraffa` on both macOS and `linux_x64`, `zuraffa_flutter` on macOS, `ubuntu-latest` and `linux_x64`, and `zuraffa_ci` itself — so every
executable line in their `lib/` counts. The engine does carry one default
exemption, generator-input `$`-archetypes (build-time vocabulary whose
hand-written bodies never execute, zuraffa_core#94), which it prints as
`exempt: <file>:<line> (<symbol>)` when it fires; none fired in the runs recorded
here. `zorphy` and `zuraffa_codegen` have no exemption list to quote yet: their
runs so far are a red suite, and a red suite is not a verdict (exit 3) — it
prints neither exemptions nor a percentage.

### `zuraffa_flutter`'s note

`arrrrny/zuraffa_flutter#105` merged the gate onto master (`e2da03c`,
2026-12-21): the `verify` job in `.github/workflows/ci.yaml` runs
`bash scripts/check_coverage.sh --floor-file coverage-floor.txt`, and master
carries `coverage-floor.txt` and the adapter. A branch run measured
**700 / 1,156 executable lines = 60.55 %** on 2026-12-21 (`zuraffa_ci 1.5.1`,
macOS host), and the enforcing platform measured the same
**700 / 1,156 = 60.55 %** on `ubuntu-latest` (CI run 50764183892 at head
`bec2f77`). The first master `ci.yaml` run after the merge (`50810021501`)
passed the coverage step on `ubuntu-latest`:

```
coverage: zuraffa_flutter 700 / 1156 executable lines covered (60.55%)
coverage: pass — 60.55% >= required 60.0%
```

The number is not macOS-specific: an independent `linux_x64` re-run of the
same tree through `bash scripts/check_coverage.sh --floor-file
coverage-floor.txt` (`zuraffa_ci 1.5.2`, this host) printed the same
**700 / 1,156 = 60.55 %**. Unlike `zuraffa`, this package shows no per-OS
spread. `arrrrny/zuraffa_flutter#107` (merged 2026-12-21) pins the floor at
**60.55** (the ubuntu measurement truncated to two decimals). The root
package carries an emitted `test/` tree, and the engine's Flutter runner
(`--runner auto` → `flutter test --coverage`) measures its relative lcov
`SF:` paths since arrrrny/zuraffa_ci#64 closed.

`test/coverage_floor_ratchet_test.dart` in this repository fails if
`zuraffa_flutter` — or any other row — disappears from this file.

## Reading this file

"is 100 % enforced everywhere?" → six rows. Five carry a measured percentage and
a floor enforced by a workflow step; one is blocked and says so instead of
guessing: `zuraffa_codegen` on a pre-existing red suite. A row that grows a
floor without a measured percentage, or a floor that moves down, is the failure
this file exists to make visible.
