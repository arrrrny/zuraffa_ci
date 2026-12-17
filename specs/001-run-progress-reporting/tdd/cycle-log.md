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
