# Tasks: `zci run` — any command, observable by an agent

Legend: `[x]` done · `[ ]` open · `(behaviour)` tasks were driven test-first.

## Phase 1 — profiles (US2, FR-004/FR-005)

- [x] T001 `CommandProfile` for `dart test`, `flutter test`, `dart analyze`,
      `flutter analyze`, `build_runner`, `pub`, `generic` — phase, terminal
      verdict, counter grammar. (behaviour)
- [x] T002 `profileFor(argv)` matches flag-first commands
      (`dart --enable-asserts test`). (behaviour)
- [x] T003 `CommandCounter` ends a record at `\r` **or** `\n`, so `dart test`'s
      counters advance mid-suite; a partial record keeps its text and counts
      bytes. (behaviour)
- [x] T004 Failing counts (`-N`) are reported as `failed` alongside `completed`.
      (behaviour)

## Phase 2 — the run loop (US1, FR-001/002/003/006/007/008/010/011)

- [x] T005 `RunHandle`/`SpawnFn` seam + `LocalRunHandle`/`spawnLocal`.
- [x] T006 Stream stdout+stderr into `--log`, flush per chunk, echo unless
      `--quiet`. (behaviour: "the log receives the bytes the command wrote")
- [x] T007 Publish the document atomically at start, per progress observation,
      per heartbeat, and at exit. (behaviour: "the document is published before
      the command ends")
- [x] T008 Heartbeat with a 1 s CPU sample; `aliveProgressing` when output is
      fresh, `aliveQuiet` when a sample is unreadable, `suspectedHang` only on
      silence **and** flat CPU. (behaviour, 3 tests)
- [x] T009 Never overwrite progress that arrived during a sample. (behaviour,
      regression for the defect found in T008)
- [x] T010 Exit code passthrough; a signal exit is `128 + signal`; a command
      that cannot start publishes `127` with the reason. (behaviour, 2 tests)
- [x] T011 `--max-seconds`/`--kill-after`: SIGTERM then SIGKILL, `timedOut`.
      (behaviour: "a bound command is killed and leaves a timed-out document")
- [x] T012 Usage errors (no argv after `--`, a malformed number) exit 2 and
      print the usage. (behaviour, 3 tests)

## Phase 3 — one reader (US3, FR-009)

- [x] T013 `zci status --status-file <path>` prints a document `zci run` wrote,
      human or `--json`; missing/unparseable is exit 2 with the reason.
      (behaviour, 3 tests)
- [x] T014 `renderStatusDocument` treats a non-alive document as `finished`.
- [x] T015 `zci run` in the flat help text, pinned by `help_text_test.dart`.

## Phase 4 — gate inventory (repo rules 11/13)

- [x] T016 `lib/src/command_progress.dart` in `mutation-scope.xml`.
- [x] T017 Re-census `mutation-weights.txt` (`--measure-weights`): 160 mutants
      for the new source, table total 4969 across 57 files.

## Follow-up (not this PR)

- [ ] T018 Teach `forklift/scripts/bounded-command.sh` to call
      `zci run --status` so pool runners read a document instead of a log.
- [ ] T019 Sweep `command_progress.dart` through the mutation gate and kill any
      survivor (its census is 160 mutants).
