---
detected_at: 413aef1
ecosystems: [dart]
default: dart
stacks:
  dart:
    cwd: .
    runner: package:test
    single: 'dart test {file} -n "{name}"'
    file: dart test {file}
    suite: dart test -j 2
    watch: null
    coverage: 'dart test --coverage=.dart_tool/zci_coverage {file} && dart run coverage:format_coverage --lcov --in=.dart_tool/zci_coverage --out=.dart_tool/zci_coverage/lcov.info'
    mutation: null
    acceptance: null
    property: null
    approval: 'dart run api_summary --check'
    contract: null
    test_glob: "test/**/*_test.dart"
    exemplar:
      unit: test/glob_test.dart
      command: test/coverage_command_test.dart
      process: test/cli_process_test.dart
    helpers:
      - test/help_texts.dart
      - test/janitor_fakes.dart
verified: [single, file, suite, coverage, approval]
suite_baseline: red
suite_seconds: 1561
---

# TDD Stack Profile

## Conventions to match

- Tests live in `test/` as `<subject>_test.dart`, importing `package:test/test.dart`
  and the public surface through `package:zuraffa_ci/zuraffa_ci.dart`.
- Command tests build a real fixture tree on disk and drive the command with a
  recorded `ProcessStep` (see the `Harness` in `test/coverage_command_test.dart`);
  they never spawn a real suite or touch the network. Follow that exemplar.
- Pure unit tests are small and table-free where possible: `test/glob_test.dart`.
- Process-level tests spawn the real CLI: `test/cli_process_test.dart`.
- Shared helpers: `test/help_texts.dart` (pinned `--help` goldens) and
  `test/janitor_fakes.dart` (janitor doubles). Reuse them instead of hand-rolling
  a second fake.
- A command's human report goes to the injected `report`/`emitError` sink (stderr
  in production); the machine report goes to `emit` (stdout). Tests assert both
  separately.

## Notes and constraints

- **Red baseline**: `dart test -j 2` at `413aef1` ran 26m01s: 974 passed, 57 failed,
  exit 1. The failures are dominated by 30-second per-test timeouts in
  process-spawning tests under host load (this machine also runs the forklift
  pool), plus help-golden / workflow-loader assertion failures that reproduce
  identically in the main checkout. The loop must not treat the whole suite as
  the red/green signal: run the touched test files per cycle and the full suite
  before the final push, reporting the pre-existing failures separately.
- **Single-test command**: `dart test {file} -n "{name}"`. A non-matching name exits
  `79` with "No tests ran.", never 0, so a red is never silently green.
- **Coverage**: the scoped composite above was verified (lcov produced). The
  repository-wide gate is `bash scripts/check_coverage.sh --floor-file
  coverage-floor.txt`; it drives the whole suite and is the multi-hour run this
  feature is about, so it was not run at setup.
- **Mutation**: the gate exists (`zuraffa_mutation_gate` dev dependency; CI runs 32
  shards of `dart run zuraffa_mutation_gate:zmutation_gate --run mutation-scope.xml
  --shard N/32 --weights mutation-weights.txt`). Every mutant re-runs the whole
  suite, so a local sweep is hours: the audit uses deliberate mutants and records
  which behaviors were sampled.
- **Watch mode**: `dart test --watch` exists but was not run (it never exits by
  design); recorded as null.
- **Property based**: no property library is in the lockfile (`glados` is the
  ecosystem default if added later).
- The constitution is still the unfilled template, so the proposed TDD principle
  was not applied; it is reported in the setup output for the user to paste.
