# TDD cycle log: `zci run`

| When | Behaviour | Red | Green | Refactor |
| --- | --- | --- | --- | --- |
| 1 | `CommandProfile` + `profileFor` (U1, U2) | profile list printed the wrong phase for `build_runner` | all profiles named | profile table extracted to one const list |
| 2 | `CommandCounter` on `\r` (U3, U4) | a `dart test` stream that only ever wrote `\r` left `done` at 0 | record splitter ends at CR **or** LF | one `_emit` path for both terminators |
| 3 | terminal verdicts (U5, U6) | `build_runner`'s `Succeeded after` was not matched | per-profile matcher | matchers kept data, not code |
| 4 | usage errors (U7–U9) | `zci run` with no `--` exited 0 with an empty document | exit 2 + usage | one `_usage` helper |
| 5 | exit-code passthrough (U10, U11) | a failing child returned 0; an unstartable one threw | child's code; `127` + `detail` | `runCommand` returns the code, never throws |
| 6 | heartbeat verdict (U12, U13) | silence alone said `suspectedHang`; an unreadable sample said the same | flat-CPU proof; unreadable ⇒ `aliveQuiet` | verdict helper shared with `status.dart`'s rule |
| 7 | heartbeat vs progress race (U14) | a step write during the 1 s sample was overwritten by `suspectedHang` | progresses republished after sample | `silentAt` captured before sampling |
| 8 | log fidelity (U15) | `StreamSink is bound to a stream` on the second chunk | append per chunk, flush | one write site |
| 9 | `--json` (U16) | printed the human form | wire document | reuse the same map |
| 10 | `--status-file` (U17, A4) | a missing file printed an empty success | exit 2 with the reason | one reader path |

## Verification

- `dart analyze lib test` → No issues found.
- `dart format --set-exit-if-changed lib test` → 0 changed.
- `dart test test/command_progress_test.dart test/status_test.dart test/help_text_test.dart`
  → 43 tests, all passing.
- Full suite run under the feature itself:
  `zci run --status /tmp/zci-suite.json --log /tmp/zci-suite.log -- dart test -j 2`
  (the dogfood case: the suite's own progress is read from the document).
- `test/mutation_scope_inventory_test.dart` → 6 tests green after the scope
  entry and the re-censused weights table.
