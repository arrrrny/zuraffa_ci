# zuraffa_ci

Reproduce a repository's GitHub Actions **pull-request** CI locally: parse the
workflows, expand the job graph, run the same commands in the same working
directories, and report a per-job verdict with timings.

The fleet's CI is a queue we do not control. This answers the one question a
pushed commit cannot: *would this merge go green, and how long does that take?*

## Usage

```bash
# from a repository root
dart run zuraffa_ci:local_ci                 # every pull_request job except the sweeps
dart run zuraffa_ci:local_ci --dry-run       # the plan, with a cost hint per job
dart run zuraffa_ci:local_ci --list          # workflows and job ids
dart run zuraffa_ci:local_ci --job test --job analyze
dart run zuraffa_ci:local_ci --merge-with origin/master   # grade the merge result
dart run zuraffa_ci:local_ci --mutation      # the whole mutation chain, graded
dart run zuraffa_ci:local_ci --mutation --diff-only   # only the pushed range
dart run zuraffa_ci:local_ci --json          # machine-readable report
dart run zuraffa_ci:local_ci --optimal       # pick --parallel from this machine
dart run zuraffa_ci:local_ci --parallel 6    # run up to six jobs at once
dart run zuraffa_ci:local_ci --jobs 6        # alias of --parallel
dart run zuraffa_ci:local_ci --test-concurrency 2  # cap `dart test` / `flutter test`
dart run zuraffa_ci:local_ci --idle-timeout 5m     # kill a step silent for 5m
dart run zuraffa_ci:local_ci --step-timeout 45m    # hard ceiling per step
dart run zuraffa_ci:local_ci --min-free-mb 256     # abort below this free space
dart run zuraffa_ci:local_ci --allow-clean  # let `flutter clean` actually run
dart run zuraffa_ci:local_ci --timeout 1800  # kill any step past 30 minutes
```

Secrets reach a local run through the environment: `LOCAL_CI_SECRET_<NAME>`
(or a JSON map in `LOCAL_CI_SECRETS`) is `secrets.<NAME>`. An unset secret is
`''`, which makes a step whose `if:` depends on it a neutral
`SKIPPED-SECRET-UNSET`, never a `PARTIAL`. Every active secret is masked in
output as raw text, base64, URL-encoded and per line.

Each repo wraps it in `scripts/local_ci.sh`, so the adapter is one line and the
behaviour cannot drift per repository.

## What it does not do

- It treats `actions/cache` and `Swatinem/rust-cache` as no-ops, and emulates
  checkout, the SDK setup actions (probing the local toolchain), and the two
  artifact actions. A step it had to skip is a `gap`, and a job carrying a gap
  is `PARTIAL` — never `PASS`.
- It does not supply contexts a local run has no source for (the event fields
  beyond the ones it can fill). `secrets.*` does resolve, from the environment
  (see above), and a step carrying an expression it still cannot resolve is
  skipped, with the expression named in the reason.
- It expands matrix `include` / `exclude`, cascades `defaults.run` from
  workflow to job to step, evaluates job- and step-level `if:`, and honours
  `continue-on-error`. An `if:` outside the supported subset is run and
  recorded as a gap rather than guessed.
- It runs repo-local composite actions (`uses: ./.github/actions/...`) and
  repo-local reusable workflows (`uses: ./.github/workflows/...`), with
  `inputs.*` and `github.action_path` bound. Nesting is capped at 5: a cycle or
  a deeper chain exits `2`. Remote actions and workflows are never fetched.
- It runs jobs in dependency order. `--parallel N` (or `--jobs N`) runs up to N
  at once, and `--optimal` derives N from the machine (one job per core, one
  core left free, capped by memory at an assumed 2 GB per job and divided by
  `--test-concurrency`). Each concurrent job gets its own `git worktree`,
  because the mutation shards each write `shard-config.xml` and `shard-out/`
  beside themselves: without the separation shard 3 would sweep shard 7's
  partition and the union check would still pass, with the wrong numbers. A
  parallel run needs a committed tree, since a worktree is checked out at
  `HEAD`.
- Every step runs in its own process group. A step that emits no output for
  `--idle-timeout` (default 15m) is killed group-wide and the run exits `4`
  (`INCONCLUSIVE_HUNG`), so no `flutter_tester` / `dartvm` child survives it.
  `--step-timeout` (default 45m, the old `--timeout`) is the hard ceiling and
  fails the job. The run also aborts with exit `4` when the volume has less
  than `--min-free-mb` free.
- A standalone `flutter clean` / `dart pub cache clean` line is skipped (the
  cache belongs to the host) with a `SKIPPED-DESTRUCTIVE-CACHE-CMD` line; the
  rest of the step still runs and the job is not downgraded. `--allow-clean`
  runs it.

## Verdicts

| verdict | meaning |
|---|---|
| `PASS` | every runnable step exited 0 |
| `FAIL` | a step exited non-zero; the job stopped there and the plan stopped with it |
| `PARTIAL` | the job finished, but a step could not be reproduced locally (named in the notes) |
| `SKIPPED` | every step was skipped (an `if:` that is false, or only setup steps) |
| `INCONCLUSIVE-OFF-PLATFORM` | `runs-on:` targets another OS, so nothing was run or graded; exit `3` when every matching job is off-platform |
| `INCONCLUSIVE-HUNG` | a step stopped emitting output and was killed with its process group; the run exits `4` |
