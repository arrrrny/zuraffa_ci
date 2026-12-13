# AGENTS.md — zuraffa_ci

Reproduce a repository's GitHub Actions pull-request CI locally: parse the
workflows, expand the job graph, run the same commands in the same working
directories, and report a per-job verdict with timings.

## Non-negotiables

1. **English only.** Every response, comment, commit message and document is
   written in English.
2. **TDD.** A behaviour change starts with a failing test. Add the test first,
   keep the red output, then write the smallest change that makes it pass.
3. **The lightweight dependency floor.** Runtime dependencies stay at
   `args`, `path`, `yaml`, `pub_semver` and `http`. There is **zero
   `package:analyzer`** in this package: `zci` reads workflow YAML and the
   repository's manifests as data, so it stays fast to install and can run in
   a checkout that has no analyzer snapshot. A new dependency must justify why
   the floor cannot express the need.
4. **`dart analyze --fatal-infos` clean, `dart format --set-exit-if-changed`
   clean, `dart test -j 2` green on every commit.** The concurrency cap is
   mandatory: this package is developed on a host that also runs the forklift
   pool, and one un-capped suite has starved it before.
5. **Never edit generated code.** `.zorphy.dart`, `.g.dart` and other generator
   output are regenerated, never patched by hand.
6. **100% mutation gate.** Every hand-written file under `lib/src/` is listed
   in `mutation-scope.xml` and must keep a 100% kill rate under
   `zuraffa_mutation_gate`. A file enters the scope only when its sweep is
   clean; a file that cannot reach 100% is a test gap to close, not a scope
   entry to drop. `mutation-weights.txt` is the measured mutant mass used to
   balance the shards.

## Exit-code contract

`zci` / `local_ci` speak one exit-code contract:

| code | meaning |
|---|---|
| `0` | every runnable step passed (a job may still be `PARTIAL` when a step could not be reproduced locally) |
| `1` | a step failed, including a step killed by `--timeout` — a timeout is a failure, never a pass |
| `2` | configuration or usage error: bad arguments, not a git repository, no matching workflow, an empty plan |
| `3` | inconclusive: every matching job targeted another OS, so nothing was run or graded |
| `4` | a step stopped producing output and was killed by an idle watchdog; reserved by the fleet's `local_ci.sh` wrapper — `zci` itself reports a `--timeout` kill as `1`, because a timeout is a failure |

## Subcommands

`bin/local_ci.dart` is the single entrypoint, installed as both `zci` and
`local_ci`:

```
zci workspace <format|analyze|test|all> [--packages <glob>] [--test-concurrency <N>]
zci manifest-check --profile <kernel|ecosystem-dart|ecosystem-flutter|app>
zci publish-check --package <name> --version <semver> [--wait-live] [--wait-seconds 180]
zci janitor [--dry-run] [--yes] [--repos <glob>] [--older-than <days>] [--cap <n>]
zci coverage [--min <percent>] [--lcov <path>] [--exempt-file <glob>] [--json]
```

With no subcommand it gates the current repository's `pull_request` workflows
(`--event push` for the push workflow, `--job`/`--workflow` to slice,
`--mutation` for the mutation chain, `--dry-run` for the plan).

## Local gate

`scripts/local_ci.sh` is the one-line adapter: it runs `zci` over this
repository's own workflows, so the tool is dogfooded on every change. CI is
`.github/workflows/ci.yml`; run the same gate locally with:

```sh
./scripts/local_ci.sh
```
