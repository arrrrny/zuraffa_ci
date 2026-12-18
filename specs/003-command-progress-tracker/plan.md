# Implementation Plan: `zci run` — any command, observable by an agent

**Feature**: 003-command-progress-tracker | **Depends on**: 002
**Sources**: `lib/src/command_progress.dart` (new), `lib/src/status.dart`,
`lib/src/cli.dart`, `lib/src/cli/options.dart`
**Tests**: `test/command_progress_test.dart` (new), `test/status_test.dart`,
`test/help_text_test.dart`

## Shape

One new module owns the whole surface; the rest of zci only gains a wiring line
and one reader.

```
lib/src/command_progress.dart
├── CommandProfile        enum-ish profile descriptors (phase, counters, terminal verdict)
├── profileFor(argv)      command → profile, generic last
├── CommandCounter        raw-byte record splitter (CR or LF ends a record)
├── RunHandle / SpawnFn   the seam: LocalRunHandle + spawnLocal in production,
│                         FakeHandle in tests, so no test spawns a process
└── runCommand(args)      the CLI verb: parse, spawn, stream, publish, exit
```

Three decisions worth recording:

1. **A seam at the process boundary, not a `Process` fake.** `runCommand` takes
   a `SpawnFn` and a `RunHandle`; the tests inject a handle whose stdout stream
   they push bytes into. Every behaviour (counter advance on `\r`, heartbeat,
   hang verdict, exit code, atomic publish) is therefore assertable in
   milliseconds without spawning anything, and the one real spawn is a
   `bash`/`dart` smoke test in the suite's own happy path.
2. **One document, replaced atomically.** The heartbeat, the progress observer
   and the exit path all write through the same `_writeAtomically`
   (`<path>.<pid>.tmp` then rename). A reader cannot see a half-written file,
   and `zci status --status-file` reads the exact document `zci run` wrote —
   one producer, one reader, one shape.
3. **The verdict is CPU-backed, never silence alone.** `suspectedHang` needs a
   1 s CPU sample that did not advance **and** stale output. This mirrors
   `status.dart` deliberately: a suite compiling tests writes nothing for
   minutes while burning a core, and calling that a hang is the false positive
   that made the old sweep poll by hand.

## Data flow

```
argv ──profileFor──▶ profile (phase/counters/terminal verdict)
     │
     └─spawn──▶ RunHandle ──stdout/stderr──▶ logFile (append, flush per chunk)
                              │                    │
                              └──CommandCounter────┴──▶ document (atomic rename)
                                       ▲                      │
                              heartbeat (CPU sample)          ▼
                                                     zci status --status-file
```

## Requirement → implementation map

| Req | Where |
| --- | --- |
| FR-001 stream + per-write flush | `_streamInto` in `command_progress.dart` (`writeAsBytesSync(..., mode: append, flush: true)`) |
| FR-002 atomic publish | `_writeAtomically` |
| FR-003 field names | `_document` builds `OperationStatus.toJson`'s names, durations only |
| FR-004 profile selection | `CommandProfile` + `profileFor` + `--profile` |
| FR-005 CR-terminated counters | `CommandCounter.add(bytes)` |
| FR-006 heartbeat | `_heartbeat` timer, `--heartbeat-seconds` |
| FR-007 verdict vocabulary | `_verdict` (silence **and** flat CPU) |
| FR-008 exit code passthrough | `runCommand` returns the child's code; `128 + signal` |
| FR-009 `--status-file` | `StatusProbe` in `status.dart` |
| FR-010 bound + kill | `--max-seconds` / `--kill-after`, `timedOut: true` |
| FR-011 unstartable command | `127` document with `detail` |

## Risks

- **Double publish race** (heartbeat vs. progress): the fix captures
  `silentAt = lastOutputAt` *before* sampling and re-publishes
  `aliveProgressing` if output moved during the sample. Pinned by
  "a heartbeat never overwrites progress that arrived while sampling".
- **Unreadable CPU sample**: reads `aliveQuiet`, never `suspectedHang` — the
  same rule `status.dart` follows.
