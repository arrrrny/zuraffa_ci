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
dart run zuraffa_ci:local_ci --include-mutation           # the sweeps too (hours)
dart run zuraffa_ci:local_ci --json          # machine-readable report
```

Each repo wraps it in `scripts/local_ci.sh`, so the adapter is one line and the
behaviour cannot drift per repository.

## What it does not do

- It does not emulate `actions/upload-artifact`, caches, or any other GitHub
  action. Those steps are reported as notes, and a job that had to skip one is
  `PARTIAL` — never `PASS`.
- It does not supply contexts a local run has no source for (`github.event.*`,
  `secrets.*`, `steps.<id>.outputs.*`). The step carrying such an expression is
  skipped, with the expression named in the reason.
- It does not expand matrix `include` / `exclude`, nor `if:` conditions. A job
  with an `if:` is run; the plan says nothing about the condition it would have
  evaluated.
- It runs jobs sequentially in dependency order, not in parallel.

## Verdicts

| verdict | meaning |
|---|---|
| `PASS` | every runnable step exited 0 |
| `FAIL` | a step exited non-zero; the job stopped there and the plan stopped with it |
| `PARTIAL` | the job finished, but a step could not be reproduced locally (named in the notes) |
