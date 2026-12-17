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
