# Feature Specification: `zci run` — any command, observable by an agent

**Feature Branch**: `003-command-progress-tracker`
**Status**: Draft
**Depends on**: 002 (the `zci status` probe and its verdict vocabulary)

## The problem, in the words of the agent that hit it

A fork-lift runner agent had to grade a fix on a pristine tree. It knew the
suite takes longer than the tool call allows, so it backgrounded `dart test`
with a log file — the correct workaround — and then had nothing to read:

> `bash task started in background (Full dart test suite on fixed base tree)`
> … `the log file lets me see progress.`
> … `The background call hit the tool's 600s default limit, not the suite's.`

Two details make this a defect rather than a limitation. The suite writes its
counters with `\r`, so a log tail shows nothing until a line ends; and no
process tells the agent whether the run is *alive and working* or *hung* — the
same question `zci status` answers for one step, and the same one that cost
twenty minutes of polling in the sweep that produced feature 002.

`zci` already has the pieces: `ProgressReporter` (plain/json events),
`SnapshotSink` (one JSON document, replaced atomically), and `StatusProbe`
(alive, phase, elapsed, cpu, last-output age, ETA, verdict). They are wired into
`workspace`, `coverage`, `app-gate` and `publish-check` — the commands zci owns.
An agent running anything else, in any tree, gets none of it.

## User stories

### US1 — Wrap any command and get one document to poll (P1)

An agent runs `zci run --status /tmp/t.json -- <command…>` in the background.
At any moment it reads `/tmp/t.json` and learns: is the process alive, what
phase is it in, how long has it run, how much CPU has it burned, how long since
the last output, and — when the command's own output carries counters — how
many units are done, with a rate and an ETA. When the command ends the document
carries its exit code and a final verdict.

**Why it matters:** a document that is *replaced atomically at every update* is
readable at any instant, by any number of readers, with no partial-write race.
An agent polls one file instead of guessing from a buffered log, and the same
file answers the hang question (`suspected-hang`) that a log tail cannot.

### US2 — Recognise the commands the fleet actually runs (P2)

`dart test`, `flutter test`, `dart analyze`, `flutter analyze`, `dart run
build_runner build`, and `dart pub get` each print a different shape.
`dart test --reporter expanded` writes `+12 -1: some test name` and
terminates with `All tests passed!` or `Some tests failed.`; its counters
arrive on `\r`, so they must be parsed as they arrive, not by line. `dart
analyze` prints nothing until its summary. `build_runner` prints `[INFO] …
Succeeded after 1m 3s`. A generic command has only "bytes arrived", which
still answers alive/silent.

**Why it matters:** a wrapper that only counts bytes leaves the agent exactly
where it was for the two commands that matter most — the suite and the analyzer.

### US3 — Everything else zci reports keeps working (P3)

The document carries the same field names as `zci status --json`
(`alive`, `phase`, `elapsedMs`, `cpuMs`, `lastOutputAgeMs`, `done`, `total`,
`etaMs`, `verdict`, `exitCode`), so an agent that already reads one `zci`
surface reads this one with no new parser; and `zci status --status-file <path>`
prints a document that was written by `zci run`, so the reader is one code path.

## Functional requirements

- **FR-001** `zci run [flags] -- <command…>` spawns the command, streams its
  stdout and stderr to `--log <path>` **flushed per write** (so `tail -f` sees
  the counters), and echoes the same bytes to zci's own stderr unless `--quiet`.
- **FR-002** `--status <path>` receives the status document, replaced atomically
  (`<path>.<pid>.tmp` then rename), at every update: on start, on each progress
  observation, on a heartbeat, and once at exit. A reader never sees a partial
  document.
- **FR-003** The document carries `OperationStatus.toJson`'s fields with the
  same names — `pid`, `alive`, `verdict`, `phase`, `elapsedSeconds`,
  `cpuSeconds`, `lastOutputAgeSeconds`, `done`, `total`, `etaSeconds`,
  `exitCode` — plus `failed`, `timedOut`, `command` and `logPath`. No clock
  value appears except as a duration, so two runs of the same command produce
  identical documents up to those durations (this repo's determinism rule).
- **FR-004** Progress extraction is pluggable by **profile**, chosen from the
  command (`dart test`, `flutter test`, `dart analyze`, `flutter analyze`,
  `build_runner`, `pub`), overridable with `--profile <name>`, and falling back
  to `generic` when nothing matches. A profile reports `phase`, and
  `completed`/`total` when the output carries them.
- **FR-005** `dart test`'s counters are read from the raw byte stream (`\r` and
  `\n` both end a record), so `completed` advances while the test names scroll;
  a failing count (`-N`) is part of `completed` and is reported separately as
  `failed`.
- **FR-006** A heartbeat fires every `--heartbeat-seconds` (default 15) of
  silence, so a reader can distinguish "slow" from "dead" without waiting for
  output: `silence` on the event, `verdict: alive-quiet`.
- **FR-007** The verdict vocabulary is `zci status`'s: `alive-progressing`,
  `alive-quiet`, `suspected-hang`, `done`, `failed`, `unknown`. `suspected-hang`
  requires silence **and** a CPU sample that did not advance across the sample
  window — the same proof `zci status` requires, never silence alone.
- **FR-008** `zci run` exits with the **command's** exit code. Its own usage
  errors are 2; a command killed by a signal is 128 + the signal. It never
  invents a verdict the exit code contradicts.
- **FR-009** `zci status --status-file <path>` prints the document at `<path>`
  (human form, or `--json` for the wire form); a missing or unparseable
  document is exit 2 with the reason, never an empty success.
- **FR-010** `--max-seconds <n>` bounds the command: on expiry, SIGTERM, then
  SIGKILL after `--kill-after` (default 10 s), and the document records
  `verdict: failed` with `timedOut: true`. This is the timeout the agent's tool
  call cannot give it.
- **FR-011** The status document is written even when the command cannot start
  (`verdict: unknown`, `exitCode: 127`, the reason in `detail`), so a wrapper
  that fails is as visible as one that runs.

## Non-goals

- No server, no socket, no daemon: a file and an exit code.
- Not a CI runner — `zci` proper still runs workflows. `run` wraps one command.
- Not a log aggregator: it writes the bytes it saw, and nothing it did not.

## Acceptance

A1. `zci run --status t.json -- bash -c 'for i in $(seq 1 3); do echo step $i; sleep 1; done'`
    leaves a document whose `verdict` was `alive-progressing` while it ran and
    `done`/`exitCode: 0` after, with `elapsedMs` ≥ 3000.
A2. `zci run --status t.json -- dart test <a suite that prints counters>` advances
    `completed` before the suite ends, read from the document alone.
A3. `zci run --max-seconds 1 -- sleep 30` exits 124 (or 143 + signal), and the
    document says `timedOut: true`.
A4. `zci status --status-file t.json` prints the same numbers `zci run` wrote.
