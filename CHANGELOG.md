## [0.1.1] - 2026-12-10

### Fixed

- **The sweeps are recognised under both id spellings.** `isMutationSweep`
  matched only `mutation_gate_shards`, which is how `zuraffa_core` and `zorphy`
  spell it. `zuraffa_codegen` spells the same job `mutation-scope-shards`, so on
  that repository the "fast" default plan silently included six mutation sweeps
  — hours of work presented as an ordinary run. The test is now on the two
  words, normalised, so the grader that needs a sweep is skipped with it.

### Added

- **`--job` and `--workflow` are genuinely repeatable.** Both were documented as
  repeatable, but `package:args` keeps only the last value of a non-multi option:
  `--job format --job analyze` silently ran `analyze` alone.

## [0.1.0] - 2026-12-10

### Added

- **`local_ci` — a repository's pull-request CI, on the machine you are on.**
  It parses `.github/workflows/*.y(a)ml`, keeps the workflows a
  `pull_request` event triggers, expands the job graph (matrix combinations
  included), and runs each job's `run:` steps in the working directory the
  workflow names. Verdicts are per job — `PASS`, `FAIL`, `PARTIAL` — with the
  duration of every step, so a gate that costs twenty minutes says so before
  it is pushed.

- **The parts that cannot be reproduced locally are named, never silently
  dropped.** A `uses:` step outside `actions/checkout` and
  `dart-lang/setup-dart` is recorded as a note; a `${{ ... }}` expression the
  runner cannot supply (`github.event.*`, `steps.*.outputs.*`,
  `secrets.*`) makes that step skip with the expression in the reason, and the
  job reports `PARTIAL` instead of a green it did not earn.

- **`--merge-with <ref>`** creates a throwaway worktree, merges the ref there
  and runs the plan against the merge result, which is the tree CI grades. A
  conflict is reported as "the PR is not mergeable" and exits 2.

- **Mutation sweeps are excluded by default.** They are the only jobs measured
  in hours; `--include-mutation` runs them, and `--dry-run` prints the plan
  with a cost hint per job, so the cheap run is always one flag away.
