## [1.0.0] - 2026-12-13

First stable release. `zuraffa_ci` is the fleet's local CI gate: it parses a
repository's GitHub Actions workflows, expands the job graph, runs the same
commands in the same working directories, and reports a per-job verdict.

### Added

- **`AGENTS.md`** documenting the lightweight dependency floor (`args`,
  `path`, `yaml`, `pub_semver`, `http`; zero `package:analyzer`), the
  `0..4` exit-code contract, the `zci` subcommands, and the 100% mutation
  gate rule.
- **The 100% mutation gate**: `mutation-scope.xml` covers every hand-written
  file under `lib/src/`, `mutation-weights.txt` carries the measured mutant
  mass, and `zuraffa_mutation_gate` + `mutation_test` are dev dependencies.
  A surviving mutant fails the gate.
- **`.github/workflows/ci.yml`** (analyze, test, self-dogfooding and the
  sharded mutation gate) and the one-line **`scripts/local_ci.sh`** adapter
  that dogfoods `zci` on `zuraffa_ci` itself.

## [0.3.0] - 2026-12-10

### Added

- **`--parallel N` runs up to N jobs at once, each in its own `git worktree`.**
  The isolation is the feature, not a detail: the mutation shards each write
  `shard-config.xml` and `shard-out/` into their working directory, so a shared
  tree would have shard 3 sweeping shard 7's partition and then writing its
  report over shard 9's — the file names line up, so the union check would pass
  with the wrong numbers. A worktree shares the object database and keeps
  `.dart_tool` and every working file private, which is what GitHub's per-job
  checkout gives each shard for free. A parallel run requires a committed tree,
  because a worktree is checked out at `HEAD` and would otherwise grade a tree
  the caller never asked about.
- **`--optimal` derives the parallelism from the machine** — one job per core,
  one core left free, capped by memory at a stated 2 GB per job. Measured here:
  `--optimal chose --parallel 11 (12 cores, 32GB RAM)`.
- **`--timeout SECONDS` bounds every step.** GitHub's `timeout-minutes` has no
  local equivalent, so a hung step previously ran until interrupted. A step that
  exceeds the bound is killed along with the processes it spawned (`pkill -P`)
  and graded as a failure naming the timeout — a timeout is never a pass.
- **A job's steps can now read `${{ steps.<id>.outputs.<name> }}`.**

### Fixed

- **The step timeout actually preempts.** The first version awaited the step's
  drained output before arming the timer, so the bound could only be checked
  after the step had already finished — measured by a `sleep 30` step with
  `--timeout 1` running the full 32 seconds.
- **`--optimal` reports its choice under `--plan`**, because the choice is
  resolved before the plan is printed rather than on the way into a run.

## [0.2.1] - 2026-12-10

### Fixed

- **`${{ steps.<id>.outputs.<name> }}` resolves.** A shard emits its sweep
  config in one step and reads the scope from it in the next; without per-step
  outputs that second step was skipped, no `shard-config.xml` existed, and the
  sweep failed on a missing file before a single mutant ran. Measured on
  `zuraffa_core`: the first real `--mutation` run died in 7 seconds, and after
  this fix shard 0 emits its config and sweeps 121 mutants. Outputs are scoped
  to their job, and an output nobody wrote stays unsupported instead of
  expanding to an empty string that reads as "skip".
- **A step's `if:` is evaluated** for `&&`-joined comparisons of one expression
  against a quoted literal, with `always()` / `success()` as true. A condition
  outside that subset is *unknown*: the step runs and the job records a gap.
  Returning false there would silently drop work CI performs.

## [0.2.0] - 2026-12-10

### Added

- **`--mutation` runs the whole mutation chain locally and grades it.** It sits
  on top of the artifact emulation below: `mutation_scope` decides whether the
  diff reaches the sweep, `mutation_shard_plan` partitions, each
  `mutation_gate_shards` slice sweeps, and `mutation_gate` restores every shard
  report and holds the union to the set it judged. On `zuraffa_core` this is
  15 job runs from one command.
- **`actions/upload-artifact` and `actions/download-artifact` are emulated, not
  skipped.** A sweep's report only reaches its grader through an artifact, so
  skipping the handoff meant a local grade could never find its input. Uploads
  follow GitHub's least-common-ancestor path semantics and `download-artifact`
  supports both `name:` (extract into `path:`) and `pattern:` (one subdirectory
  per artifact), including `*` and `**` globs. Where an artifact genuinely does
  not exist the step now fails honestly rather than passing on absent evidence.
- **`--diff-only` grades the pushed range instead of the whole scope.** Each
  workflow branches on `github.base_ref`: present means the whole
  `mutation-scope.xml`, empty means `--emit-changed-config` over the pushed
  range. Measured on a branch touching one scoped file: 70 files versus 1.
- **`github.event.before` resolves**, from `--before` or the merge base with
  `--base`. It was the one expression that made `mutation_scope` always report
  `PARTIAL`; `zuraffa_core`'s scope decision now runs and passes locally.

### Fixed

- **`github.base_ref` carries the branch name, not the git ref.** The workflows
  build `origin/${{ github.base_ref }}` themselves, so passing `origin/master`
  produced `origin/origin/master` and every scope decision exited 2.
- **An informational note no longer degrades a job's verdict.** `JobResult`
  separates `gaps` (something could not be reproduced) from `notes` (what
  happened), so staging a sweep report is recorded without turning a clean job
  `PARTIAL`. The `--json` report carries both.
## [0.1.2] - 2026-12-10

### Added

- **Workflow-level and job-level `env:` are honoured.** A step's
  `${{ env.X }}` and its process environment both see `env:` declared on the
  workflow or on the job. Measured on `zuraffa_codegen`, whose census job reads
  the scope file through a workflow-level `env.scope`; without this the whole
  job reported `PARTIAL` for a value the workflow had already given it.
- **`${{ github.event_name }}` resolves** to the event being simulated
  (`--event pull_request|push`).

### Known gap

`${{ github.event.before }}` and the rest of the push payload still do not
resolve — a step that needs one is skipped and names the expression, so the job
reports `PARTIAL` rather than a verdict it did not earn.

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
