# Feature Specification: Fleet Sweep and Train Operations, Observable by Agents

**Feature Branch**: `002-fleet-sweep-and-train`

**Created**: 2026-12-18

**Status**: Draft

**Input**: User description: "yes sweep progress and fleet train add to zci … zci should have great progress tools that agents can use."

The second clause is a reported pain, quoted verbatim from an operator agent
driving a long gate, which had no way to learn anything except by reading the
growing log:

> "Log hasn't grown in 28s. Checking whether the test process is still making
> progress (CPU/children), not hung." … "The test runner is alive and burning CPU
> (44.8% + frontend server 10.9% on a host at load 8) — the flat log is output
> buffering, not a hang." … "Gate still in the test-compile phase (2m20s in, CPU
> advancing, 0 failures). Waiting." … "Log quiet for 190s (likely compiling the
> next suite with buffered output). Verifying the runner is still burning CPU
> before continuing to wait."

Six turns of the same question — *is it alive, how far along, when will it end* —
each answered by shelling out to `ps` and counting bytes. Two operational scripts
written during that work (`sweep_progress.sh`, `fleet_train.sh`) live outside the
fleet's tooling, in a developer's `~/sweep-logs`, so nothing else can use them and
nothing tests them.

## User Scenarios & Testing *(mandatory)*

### User Story 1 - Sweep progress that survives a shard finishing (Priority: P1)

An operator runs a mutation sweep as N shards, each writing its own log, and wants
one command that answers "how far along is the whole sweep". Today the counting
script parses only the live log line: when a shard finishes, `mutation-test` ends
its log on `(571) ~0s` — no `(cur/max)` pair — so that shard reports `?/?` and its
mutants vanish from *both* sides of the total. A sweep at 2101/2908 read
1696/2337 the moment a shard completed: work that had been counted disappeared,
and the only way to recover it was to read the shard's written report by hand.

**Why this priority**: it is a correctness bug in the observed number, it cost a
real investigation, and it is the smallest slice that is useful on its own.

**Independent Test**: point the command at a measure directory holding one live
shard and one finished shard (report on disk, no `(cur/max)` line). The finished
shard must report its full mutant count and its verdict, and the total must never
decrease as shards complete.

**Acceptance Scenarios**:

1. **Given** a shard whose log has a live `Total [(cur/max)]` line, **When** the
   command runs, **Then** it reports that shard's `cur/max` and its ETA.
2. **Given** a shard that has finished (its `shard-out-<n>/mutation-test-report.md`
   exists and its log has no live counter), **When** the command runs, **Then** it
   reports `DONE`, the mutation count, and the undetected count from the report.
3. **Given** a mix of live and finished shards, **When** one more shard finishes
   between two invocations, **Then** the printed total is greater than or equal to
   the previous total, never smaller.
4. **Given** a shard whose log has not grown for longer than a heartbeat window,
   **When** the command runs, **Then** it says how long the log has been quiet and
   that the shard is most likely inside a single long mutant, rather than showing
   a frozen number with no explanation.
5. **Given** `--json`, **When** the command runs, **Then** it prints one machine-
   readable document: per shard `{shard, state, done, total, etaSeconds|null,
   undetected|null, logQuietSeconds}`, plus the aggregate.

### User Story 2 - One fleet release train, in the fleet's own tool (Priority: P2)

A release has to move a fleet of packages in dependency order, at one version,
with each repo's own release path, skipping local gates while the development line
moves. Today that lives in a shell script outside the fleet: it has no tests, its
version plan is heuristic, and every addition was discovered by breaking a real
release. It must become a `zci` command that does what the fleet needs, and fails
the way the fleet needs it to fail.

**Why this priority**: it is the difference between a release taking a supervised
hour and an unsupervised one, and the script's accumulated knowledge (release
contracts, federated publishing order, registry staleness) is worth keeping.

**Independent Test**: against a fixture tree of three fake repos (one with a
guarded publish script, one with a workspace of two packages, one with neither),
the train plans and publishes in dependency order, skips an already-published
version, and asserts a tag per repo — all against a fake registry and fake git.

**Acceptance Scenarios**:

1. **Given** a repo whose `scripts/publish.sh` honours `--skip`, **When** the train
   runs with skip, **Then** it invokes that script with `--skip` and prints the
   steps it skipped.
2. **Given** a repo whose release script has no skip flag, **When** the train runs
   with skip, **Then** it publishes through the generic path instead of dropping
   the repo, and says so.
3. **Given** a federated repo with no publishable root pubspec, **When** the train
   publishes it, **Then** it sets the same version on every publishable member,
   moves the members' constraints on each other, and publishes in dependency order
   (retrying until no progress), tagging the repo once.
4. **Given** a version already on the registry, **When** the train reaches that
   repo, **Then** it records the repo as skipped instead of failing the run.
5. **Given** a published version that is not yet resolvable, **When** the next
   repo in the train depends on it, **Then** the train waits for resolvability
   rather than failing on a stale solve — the staleness that cost this session two
   false failures.
6. **Given** a dirty working tree with untracked example scaffolding, **When** the
   train runs, **Then** untracked files and `.dart_tool` do not count as dirt, and
   a tree whose only tracked change is version files is committed, not refused.
7. **Given** an interrupted train, **When** it is re-run with `--resume`, **Then**
   repos recorded `ok` are skipped and the rest continue.

### User Story 3 - An agent can ask "is it alive, how far, how long" (Priority: P3)

An agent driving a long command must be able to answer three questions with one
short call: is the process alive, how far along is it, and how long will it take.
Today the answer is a `ps` inspection plus byte-counting a buffered log, repeated
turn after turn. The fleet's spec `001-run-progress-reporting` gives long-running
commands a progress mechanism; this story extends it to the operations that run
*other* processes and to polling, so an agent never has to read the log.

**Why this priority**: it is the reported experience problem, but it is only
worth building once there is something honest to report (US1, US2).

**Independent Test**: run a wrapped command that writes nothing for longer than
the heartbeat window, then poll the status command: it must report alive, the
phase, the wall and CPU time consumed, the last-output age, and an explicit
liveness verdict — without reading the wrapped command's log.

**Acceptance Scenarios**:

1. **Given** a running operation, **When** an agent polls `--json` status, **Then**
   one call returns `{alive, phase, elapsedSeconds, cpuSeconds, lastOutputAgeSeconds,
   done, total, etaSeconds|null, verdict}`.
2. **Given** an operation whose child is silent but consuming CPU, **When** it is
   polled, **Then** the verdict is `alive-quiet` (not `hung`) and names how long it
   has been quiet.
3. **Given** an operation whose child is silent and consuming no CPU, **When** it is
   polled, **Then** the verdict is `suspected-hang`.
4. **Given** a finished operation, **When** it is polled, **Then** the verdict is
   `done` or `failed` with the exit code, and the snapshot outlives the process.

### Edge Cases

- A shard log that is being written while read (partial line, CR-separated progress).
- A measure directory with no shards, or a shard whose report exists but is truncated.
- A repo whose package is `publish_to: none` at the root and publishable only inside
  `packages/`.
- A registry that answers 429 during a publish wave (back off, retry, never drop).
- A repo on a branch other than `master`/`main` (skip with the reason).
- A version with build metadata (`0.9.0+zuraffa.1`) and one with a prerelease.

## Requirements *(mandatory)*

### Functional Requirements

- **FR-001**: `zci sweep-progress` MUST report per-shard progress from a live log and
  from a finished shard's report, and MUST NOT report a total that decreases between
  invocations of the same sweep.
- **FR-002**: `zci sweep-progress` MUST distinguish live, finished, and quiet shards,
  and MUST report a quiet shard's silence duration.
- **FR-003**: `zci sweep-progress --json` MUST emit the per-shard and aggregate fields
  named in US1 scenario 5.
- **FR-004**: `zci train` MUST discover publishable fleet checkouts (a root pubspec, or
  `packages/*/pubspec.yaml`), classify each release path, and order the run by
  dependency tier.
- **FR-005**: `zci train` MUST set one version across a federated repo's publishable
  members and move those members' constraints on each other in the same pass.
- **FR-006**: `zci train` MUST publish in dependency order, retrying while a round
  makes progress, and MUST treat "already published" as success.
- **FR-007**: `zci train` MUST wait for a just-published version to become resolvable
  before publishing a package that depends on it.
- **FR-008**: `zci train` MUST skip a repo whose working tree holds uncommitted work
  it did not write, and MUST commit version-only changes itself.
- **FR-009**: `zci train` MUST assert every published version's tag on the remote and
  MUST record a per-repo outcome, so `--resume` can continue an interrupted run.
- **FR-010**: `zci status` MUST answer alive/phase/elapsed/CPU/last-output/ETA/verdict
  in one `--json` call for a wrapped operation, distinguishing `alive-quiet` from
  `suspected-hang`.
- **FR-011**: Every new command MUST honour `--json`, `--help` and the repo's exit-code
  convention, and MUST emit progress through the shared mechanism `001` defines.
- **FR-012**: The shell scripts these commands replace (`sweep_progress.sh`,
  `fleet_train.sh`) MUST be removed from the developer's home directory once the
  commands land; the fleet keeps one implementation.

### Key Entities

- **Shard**: one slice of a mutation sweep — a log, an optional written report, a
  mutant count, an undetected count, a last-write time.
- **Sweep**: the set of shards under one measure directory, plus the aggregate.
- **ReleasePlan**: an ordered list of repo stops; each stop carries the repo, its
  release path, its packages and their target version.
- **StopOutcome**: `ok` / `failed` / `skipped` with a reason, appended to a summary
  file so a resumed run can skip what already succeeded.
- **OperationStatus**: the polled snapshot — alive, phase, elapsed, CPU, last-output
  age, counts, ETA, verdict.

## Success Criteria *(mandatory)*

- **SC-001**: A finished shard no longer disappears from a sweep total: the reported
  total is monotonic across a full sweep (verified against the 4-shard
  `zuraffa_core` measure directory, where the old script lost 571 mutants).
- **SC-002**: Any agent question of the form "is it alive / how far / how long" is
  answered by one command invocation, with no log read and no `ps`.
- **SC-003**: A full fleet release runs from one invocation, in dependency order,
  with a machine-checkable per-repo outcome line, and can be resumed after an
  interruption without re-publishing anything.
- **SC-004**: 100% line coverage of the new sources, and every new source listed in
  `mutation-scope.xml` with a measured `mutation-weights.txt` row.

## Assumptions

- The mutation engine (`mutation_test`) keeps writing `mutation-test-report.md` and
  a CR-separated `Total [...]` progress line; the sweep command reads only those.
- Fleet registry credentials are already on the machine that runs a train; the train
  never prompts (a non-TTY stdin is the signal to publish unattended).
- `001-run-progress-reporting` lands the shared progress/snapshot mechanism this spec
  extends; where it has not landed, US3 may carry its own minimal snapshot writer and
  be reconciled with `001` at implementation time.
