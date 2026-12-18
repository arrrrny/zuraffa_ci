# Test list: `zci run` — any command, observable by an agent

Every behaviour below was written **before** the code that satisfies it, and
each names the test that pins it. `test/command_progress_test.dart` is the new
file; the rest are existing suites that gained cases.

## Acceptance (outer)

| # | Behaviour | Test | Req |
| --- | --- | --- | --- |
| A1 | a command runs to completion; the document goes `aliveProgressing` → `done` with the exit code | `command_progress_test.dart` › "a finished command leaves a done document with its exit code" | FR-003/008, A1 |
| A2 | counters advance **before** the command ends, read from the document alone | › "the document is published before the command ends" | FR-005, A2 |
| A3 | a bounded command is killed and the document says `timedOut` | › "a bound command is killed and leaves a timed-out document" | FR-010, A3 |
| A4 | `zci status --status-file` prints the numbers `zci run` wrote | `status_test.dart` › the three `--status-file` cases | FR-009, A4 |

## Inner (unit)

| # | Behaviour | Test |
| --- | --- | --- |
| U1 | the profiles cover the commands the fleet runs | › "names the commands the fleet runs" |
| U2 | a flag-first command (`dart --enable-asserts test`) is still recognised | › "a flag-first command is still recognised" |
| U3 | `dart test` counters advance on `\r` alone | › "advances dart test counters on carriage returns alone" |
| U4 | a partial record keeps its text and still counts | › "a partial record still counts bytes and keeps the last text" |
| U5 | each profile's terminal verdict is read from its own summary line | › "reads the terminal verdict of each profile" |
| U6 | a generic command reports bytes and nothing it does not know | › "a generic command reports bytes and nothing it does not know" |
| U7 | no argv after `--` is a usage error | › "a command with no argv after -- is a usage error" |
| U8 | a malformed number is a usage error | › "a malformed number is a usage error" |
| U9 | `--help` prints the usage | › "--help prints the usage" |
| U10 | a failing command leaves a failed document and returns its code | › "a failing command leaves a failed document, and returns its code" |
| U11 | a command that cannot start is a `127` document with the reason | › "a command that cannot start is a 127 document with the reason" |
| U12 | silent + CPU-flat over a heartbeat is `suspectedHang` | › "a heartbeat over a silent, CPU-flat command says suspected-hang" |
| U13 | an unreadable CPU sample is `aliveQuiet`, never `suspectedHang` | › "an unreadable CPU sample is quiet, never a suspected hang" |
| U14 | a heartbeat never overwrites progress that arrived while sampling | › "a heartbeat never overwrites progress that arrived while sampling" |
| U15 | the log receives the exact bytes the command wrote | › "the log receives the bytes the command wrote" |
| U16 | `--json` prints the final document | › "--json prints the final document" |
| U17 | a missing or unparseable document reads as null, never an empty success | › "a missing or unparseable document is null, never an empty success" |
| U18 | `run` is in the flat help text | `help_text_test.dart` › the `run` block |

## Defects the tests caught (kept as regression cases)

1. **Heartbeat overwrote fresh progress.** The verdict was computed, then a 1 s
   CPU sample ran, then the document was written — so a progress write that
   landed inside the sample was replaced by `suspectedHang`. Fixed by capturing
   `silentAt = lastOutputAt` before sampling and re-publishing
   `aliveProgressing` if output moved. Pinned by U14.
2. **`StreamSink is bound to a stream`.** The log used `openWrite()` with an
   unawaited `flush()`; the file is now appended per chunk with
   `writeAsBytesSync(..., mode: FileMode.append, flush: true)`. Pinned by U15.
