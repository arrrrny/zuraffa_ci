# Cycle Log: Observable Progress, Status and ETA for Long-Running Operations

Append only. Newest last. Every entry's `red` block is the evidence that the test
existed and failed before the implementation.

## Baseline

- suite: `dart test -j 2` -> 974 passed, 57 failed (exit 1) in 26m01s
- commit: `413aef1` (the suite ran before the spec commit; HEAD at planning is `b8b4713`)
- recorded: cycle 0, before any change
- note: the 57 failures are pre-existing on master under host load -- dominated by
  30 s per-test timeouts in process-spawning tests, plus help-golden and
  workflow-loader assertion failures that reproduce identically in the main checkout.
  They are not attributable to this feature.
- inner-loop policy: the full suite is too slow for a per-cycle run; each cycle runs
  the touched test file(s) and the full suite runs before the final push.

## Cycle 1: U1 a progress event encodes as one JSON object

- test: `test/progress_test.dart::ProgressEvent a progress event encodes as one JSON object with the contract fields` (new)
- red: `dart test test/progress_test.dart -n "a progress event encodes as one JSON object with the contract fields"`
  -> first run: compile error (`Method not found: 'ProgressEvent'`); after the minimal stub:
  `Expected: {...} Actual: {} Which: has different length and is missing map key 'event'`
- green: `ProgressEvent.toJson` emits the contract fields and omits the nulls.
  `dart test test/progress_test.dart` -> 1 passed (file-scoped per the fast-subset policy)
- refactor: none needed
- commit: `874ef24`

## Cycle 2: U2 a reporter emits its start event immediately

- test: `test/progress_test.dart::ProgressReporter a reporter emits its start event immediately, before any update` (new)
- red: `dart test test/progress_test.dart -n "a reporter emits its start event immediately, before any update"`
  -> first run: compile error (`Method not found: 'ProgressReporter'`); after the minimal stub:
  `Expected: an object with length of <1> Actual: [] Which: has length of <0>`
- green: `ProgressReporter.start` emits the start event with the operation, phase `prepare` and elapsed 0.
  `dart test test/progress_test.dart` -> 2 passed (file-scoped)
- refactor: none needed
- commit: `0ea01cf`

## Cycle 3: U3 repeated updates inside the throttle window print once

- test: `test/progress_test.dart::ProgressReporter repeated updates inside the throttle window print once` (new)
- red: `dart test test/progress_test.dart -n "repeated updates inside the throttle window print once"`
  -> `Expected: [0, 2, 4] Actual: []`
- green: `phase` emits immediately and stamps the throttle; `update` emits only past `minInterval`.
  `dart test test/progress_test.dart` -> 3 passed
- refactor: none needed
- commit: `1166812`

## Cycle 4: U4 a phase change always prints and resets the counters

- test: `test/progress_test.dart::ProgressReporter a phase change always prints and resets the counters` (new)
- first run: PASSED -> the deliberate-mutant check was required.
  Mutant (`phase` without `_total = total`): SURVIVED the first version of the test, because it
  only asserted the absence of leakage from the previous phase.
  The test was strengthened (the phase's own total must be carried into an update):
  `Expected: <10> Actual: <null>` against the mutant.
  Mutant re-applied: KILLED (`Expected: <10> Actual: <null>`), code restored, test green.
- green: no implementation change; the behavior already existed from U3's `phase` implementation.
- refactor: none needed
- commit: `1888d99`

## Cycle 5: U6 ETA from a known denominator

- test: `test/progress_test.dart::ProgressReporter ETA is derived from elapsed and completed against a known total` (new)
- red: `dart test test/progress_test.dart -n "ETA is derived from elapsed and completed against a known total"`
  -> `Expected: Duration:<0:00:30.000000> Actual: <null>`
- green: `update` carries `_eta(now)` (4 of 10 units after 20 s -> 30 s left).
  `dart test test/progress_test.dart` -> 5 passed
- refactor: none needed
- commit: `6ce03c6`

## Cycle 6: U7 previous-run ETA fallback

- test: `test/progress_test.dart::ProgressReporter ETA falls back to the previous run when no total exists` (new)
- red: `dart test test/progress_test.dart -n "ETA falls back to the previous run when no total exists"`
  -> `Expected: Duration:<0:01:30.000000> Actual: <null>`
- green: `_eta` falls back to `previousRun - elapsed` (clamped at zero) when no denominator
  exists. `dart test test/progress_test.dart` -> 6 passed
- refactor: none needed
- commit: `07ff279`

## Cycle 7: U8 the explicit unknown ETA

- test: `test/progress_test.dart::ProgressReporter ETA is unknown without a total or a history entry` (new)
- red: `dart test test/progress_test.dart -n "ETA is unknown without a total or a history entry"`
  -> `Expected: 'ETA unknown' Actual: '' Which: is different. ... missing ... ETA unknow ...`
- green: `etaLabel` renders `ETA unknown` for a null ETA and `ETA 1m32s` for a duration
  (reusing `formatSeconds`). `dart test test/progress_test.dart` -> 7 passed
- refactor: none needed
- commit: `fb0c3b3`

## Cycle 8: U9 the plain grammar

- test: `test/progress_test.dart::ProgressReporter the plain renderer prints the documented grammar` (new)
- red: `dart test test/progress_test.dart -n "the plain renderer prints the documented grammar"`
  -> `Expected: '[coverage] suite: 4/10 tests - 20.0s elapsed, ...' Actual: ''`
- green: `renderPlain` renders start (`... started`), progress (counts, elapsed, rate, ETA,
  detail) and the terminal summary line. `dart test test/progress_test.dart` -> 8 passed
- refactor: none needed
- commit: `7d2142e`

## Cycle 9: U10 the atomic snapshot

- test: `test/progress_test.dart::SnapshotSink the snapshot sink always leaves one complete latest-event document` (new)
- red: `dart test test/progress_test.dart -n "the snapshot sink always leaves one complete latest-event document"`
  -> `Expected: true Actual: <false>` (no snapshot file yet)
- green: `SnapshotSink.add` writes `path.tmp` then renames it over `path`; the test reads the
  latest event back and confirms no temp file remains. `dart test test/progress_test.dart` -> 9 passed
- refactor: none needed
- commit: `42977da`

## Cycle 10: U11 sink isolation

- test: `test/progress_test.dart::sink isolation a throwing sink neither propagates nor changes the exit code` (new)
- red: `dart test test/progress_test.dart -n "a throwing sink neither propagates nor changes the exit code"`
  -> `Expected: return normally Actual: <Closure: () => void> Which: threw FileSystemException:<FileSystemException: closed pipe, path = ''>`
- green: every reporter emit goes through `_safeEmit`, which swallows sink errors;
  `end(exitCode: 3)` still answers 3. `dart test test/progress_test.dart` -> 10 passed
- refactor: none needed
- commit: `10187d9`

## Cycle 11: U14 streaming child lines

- test: `test/process_stream_test.dart::processRun complete lines reach the sink while the full output is returned` (new)
- red: `dart test test/process_stream_test.dart` (after the parameter stub)
  -> `Expected: ['one', 'two'] Actual: []`
- green: `processRun` spawns with `Process.start`, pumps both streams line-buffered into
  `onLine`, and still returns the collected `ProcessResult`. `dart test test/process_stream_test.dart` -> 1 passed
- refactor: none needed
- commit: `708fe62`

## Cycle 12: U15 partial lines

- test: `test/process_stream_test.dart::processRun a partial line is held until its newline, and flushed at the end` (new)
- first run: PASSED -> deliberate-mutant check.
  Mutant (final flush removed): KILLED -> `Expected: ['ab', 'tail'] Actual: ['ab']`; code restored.
- green: the pending buffer already held and flushed correctly; no implementation change.
- refactor: none needed
- commit: `d09813c`

## Cycle 13: U16 stderr and exit code

- test: `test/process_stream_test.dart::processRun stderr lines are forwarded too, and the exit code is preserved` (new)
- first run: PASSED -> deliberate-mutant check.
  Mutant (stderr not pumped): KILLED -> `Expected: contains all of ['out', 'err'] Actual: ['out']`; code restored.
- green: no implementation change; the pump already forwarded stderr and preserved exit 7.
- refactor: none needed
- commit: `82175d5`

## Cycle 14: U17 coverage phase events

- test: `test/coverage_command_test.dart::progress a coverage run emits start and one event per phase` (new)
- red: `dart test test/coverage_command_test.dart -n "a coverage run emits start and one event per phase"`
  -> `Expected: true Actual: <false>` (no progress line was reported)
- green: `CoverageCommand` builds a `ProgressReporter` from `--progress` / `--progress-file`,
  emits start plus prepare/suite/format/measure, and every verdict path ends through
  `finish(code)`. The suite call goes through the streaming `streamProcess`.
- refactor: the test harness injects `clock` and `suiteLines`; a `runProcess` adapter keeps
  every existing double intercepting. The pinned coverage usage golden gained the two new
  option lines. A first attempt persisted run history under the package root and broke the
  byte-identical-tree tests: the gate writes nothing into the checkout, so history was
  dropped from the command (the class remains for embedders).
- suite: `dart test test/coverage_command_test.dart` -> green except the pre-existing
  30 s `--help` timeout that was red at baseline.
- commit: `cdb0bb9`

## Cycle 15: U18 runner counters

- test: `test/coverage_command_test.dart::progress compact reporter lines update the counts and the current file` (new)
- red: `dart test test/coverage_command_test.dart -n "compact reporter lines update the counts and the current file"`
  -> `Expected: true Actual: <false>` (the only suite line was `[coverage] suite: 2m00s elapsed, ETA unknown`)
- green: `_parseTestLine` reads `+passed -failed ~skipped: tail` and the file from the tail;
  `update` carries `3 passed, 1 failed, 2 skipped: test/a_test.dart` as detail.
  `dart test test/coverage_command_test.dart -n "compact reporter lines update the counts and the current file"` -> 1 passed
- refactor: none needed
- commit: `13f1bd2`

## Cycle 16: U19 the test-file denominator

- test: `test/coverage_command_test.dart::progress ETA uses the test-file denominator once a file completed` (new)
- red: `dart test test/coverage_command_test.dart -n "ETA uses the test-file denominator once a file completed"`
  -> `Expected: contains '0/2 test files' Actual: '[coverage] suite: 0 unit - 3m00s elapsed, 0.0 unit/s, ETA unknown - 1 passed, 0 failed, 0 skipped: test/a_test.dart'`
- green: the suite phase carries `unit: 'test files'` and `total = test files + the bootstrap`;
  updates carry the total and `completed = distinct files seen - the running one`.
  `dart test test/coverage_command_test.dart -n "progress"` -> 4 passed
- refactor: dropped a duplicate bare `phase('suite')` line left from U17
- commit: `4832068`

## Cycle 17: U20 tolerant runner lines

- test: `test/coverage_command_test.dart::progress a malformed runner line is ignored and the gate continues` (new)
- first run: PASSED -> deliberate-mutant check.
  Mutant (`return null` replaced by `throw FormatException(line)`): the run failed (no pass
  summary; the chain-stack-traces hint was printed); code restored and the test passes.
- green: no implementation change; `_parseTestLine` already ignores non-matching lines.
- refactor: none needed
- commit: `685d83f`

## Cycle 18: U24 fail-fast by default

- test: `test/coverage_command_test.dart::progress the suite carries --fail-fast by default` (new)
- red: `dart test test/coverage_command_test.dart -n "the suite carries --fail-fast by default"`
  -> `Expected: contains '--fail-fast' Actual: ['dart', 'test', ...]`
- green: a negatable `--fail-fast` flag (default true) adds `--fail-fast` to both the dart
  and flutter suite invocations (`flutter test` supports it); `--no-fail-fast` omits it.
- refactor: none needed
- commit: `2d74755`

## Notes and deviations

- The inner loop ran the touched test files per cycle, never the whole suite: the full
  suite is 26 minutes and already red at baseline (the profile records the policy).
- The final reconciliation flipped the completed rows of the test list to `DONE`; the
  exact test name of every cycle is recorded above, not in the list's `test` column.
- Formatting, `dart analyze --fatal-infos` and the public-API golden were re-run at the
  end of the session: clean, with `api.txt` regenerated for the new public surface.

## Cycle 19: U21 none-mode parity

- test: `test/coverage_command_test.dart::progress --progress none produces the old report and exit code` (new)
- first run: PASSED -> deliberate-mutant check.
  Mutant (`progressMode != 'none'` forced true): KILLED ->
  `Expected: empty Actual: WhereIterable<String>:[...]`; code restored and the test passes.
- green: no implementation change; `--progress none` already installs no reporter.
- refactor: none needed
- commit: `e832df1`

## Cycle 20: U22 JSON progress beside the JSON report

- test: `test/coverage_command_test.dart::progress --progress json --json keeps the report alone on stdout` (new)
- first run: PASSED -> deliberate-mutant check.
  Mutant (`progressMode == 'json'` never matches, so plain rendering is used): KILLED ->
  `Expected: non-empty Actual: []`; code restored and the test passes.
- green: no implementation change; the JSON progress sink writes to the diagnostic stream
  and the report stays the only stdout document.
- refactor: none needed
- commit: (recorded with this entry's bookkeeping commit)

## Late loop record (behaviors completed after Cycle 20)

Compact entries for the cycles whose evidence was not appended as they ran; each
line is the real observed output from this session.

### U23 per-phase summary
- red: `Expected: 'prepare 4.0s, suite 30.0s, measure 2.0s' Actual: <null>`
- green: the reporter closes each phase and the terminal event carries the joined durations; `dart test test/progress_test.dart` -> 14 passed.
- commit: `1422b6d`

### U25 the red-suite terminal event
- first run PASSED -> mutant (`return finish(3)` -> `return 3`): KILLED, `Expected: non-empty Actual: []`; restored.
- commit: `38bc78e`

### U26 opt-in reuse
- red: `Expected: empty Actual: [...]` (the second run re-ran the suite)
- green: a sha256 of manifests + lib/** + test/** + the runner keys a cache under the user cache dir (injectable; never inside the measured package); a hit copies the cached lcov and is labelled, a change re-runs. `dart test test/coverage_command_test.dart -n "reuses an unchanged measurement and re-runs on change"` -> 1 passed.
- commit: `3fbae94`

### U27 workspace progress
- red: `Expected: non-empty Actual: []`
- green: `--progress`/`--progress-file`, one phase for the package run, per-step updates with `packages x steps` total, terminal event on every return path; `dart test test/workspace_command_test.dart` -> 43 passed.
- commit: `e326ecc`

### U28 app-gate progress
- red: `Expected: <0> Actual: <2>` (unknown flag)
- green: per-step phases, per-step updates, terminal event on success and first failure; the app-gate help golden was regenerated from real output; `dart test test/app_gate_test.dart` -> 12 passed.
- commit: `98c66f9`

### U29 publish-check progress
- red: `Expected: <1> Actual: <2>` (unknown flag)
- green: wait-live phases, one update per poll, terminal event from `run()`; the publish-check golden (in `test/help_text_test.dart`) was regenerated; `dart test test/publish_check_test.dart` -> 29 passed.
- commit: `d964d49`

### U30 janitor progress
- red: `Expected: <0> Actual: <2>` (unknown flag)
- green: plan phase, execute phase counting audit lines against the planned actions, terminal event centrally in `run()`; the janitor help golden was regenerated; the janitor test file is green.
- commit: `981d468`

### A1-A4 acceptance behaviors
- A1: suite progress is reported before the verdict (ordering assertion). `64d4990`
- A2: the summary names the verdict and phases, and `--progress none` suppresses every progress line. `fe54703`
- A3: JSON progress lines and the snapshot agree; the snapshot holds the terminal event. `54265d6`
- A4: a red suite keeps exit 3 with `--fail-fast`, and a cached unchanged run is reused and labelled. `3fbae94`
- Each is a composition of unit behaviors that already carry their own red evidence; no additional mutant was needed.
