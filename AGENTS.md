<!-- fleet-agents-pointer:begin -->
# ⚠️ FLEET RULES — LOAD ~/.agents/AGENTS.md FIRST

Before applying any rule in this file, load and follow `~/.agents/AGENTS.md`
— the fleet-level rules file every machine carries (synced from
`arrrrny/skills`, the single source of truth, by `sync-skills` inside
`kimi-code-update`, 3x/day). It owns the fleet-wide HARD RULES: the
skills-sync rule (every merge-PR task must check the repo's exposed skills —
create or update them on exported-behavior changes — and auto-PR them to
`arrrrny/skills`), the English-only response rule, the GitHub account
spelling (`arrrrny` = a + exactly 4 r's + ny), and the machine bootstrap
contract (`arrrrny/scripts` + `arrrrny/skills`). Future fleet-wide rule
changes are made ONCE in that file — never by editing every repo. Where this
file and the fleet file disagree, the fleet file wins unless this file is
MORE restrictive for this repo.
<!-- fleet-agents-pointer:end -->

<!-- misfire-rule:begin -->
## ZURAFFA MISFIRE RULE (HARD, NON-NEGOTIABLE — HARDCODED TOP RULE)

**On ANY misfire (test failure, compilation error, runtime crash, unexpected output) related to zuraffa:**

1. **STOP IMMEDIATELY** on the first misfire.
2. **Report the issue** to zuraffa GitHub (`arrrrny/zuraffa`) with: the command that failed, expected vs actual output, and root cause.
3. **Continue with a workaround** to make the task pass (e.g., skip the failing test, use an alternative approach, or mock the failing component).
4. **Track the workaround rigidly** in the git-tracked `.workarounds/<slug>/workaround.md` folder (prefer `/skill:speckit-workaround-record`) with **why** (the misfire + root cause), **what** (exact files, lines, symbols, or skipped tests changed), the **opened GitHub issue link**, the **proper implementation plan**, and **exit criteria** — AND add an inline `WORKAROUND(<slug>): <issue-url> — .workarounds/<slug>/workaround.md` comment at every workaround site in the code.

**On ANY misfire related to the repo itself (not zuraffa):**

1. **STOP IMMEDIATELY** on the first misfire.
2. **Report the issue** to the repo's GitHub with full details.
3. **Continue with a workaround** to make the task pass.
4. **Track the workaround rigidly** in the git-tracked `.workarounds/<slug>/workaround.md` folder (prefer `/skill:speckit-workaround-record`) with **why**, **what**, the **opened GitHub issue link**, the **proper implementation plan**, and **exit criteria** — AND add an inline `WORKAROUND(<slug>): <issue-url> — .workarounds/<slug>/workaround.md` comment at every workaround site in the code.

When the upstream/tracking issue is resolved, remove the workaround and land the proper implementation with `/skill:workaround-whole <slug>`.

This rule takes precedence over all other rules. Never skip a misfire, rationalize it away, or leave an untracked workaround in code.
<!-- misfire-rule:end -->

# AGENTS.md — zuraffa_ci

Reproduce a repository's GitHub Actions pull-request CI locally: parse the
workflows, expand the job graph, run the same commands in the same working
directories, and report a per-job verdict with timings.

## The fleet CI contract

Hosted GitHub Actions is the certification path; a local run is a fast,
changed-scope pre-check.

- **Local mutation automation is changed-scope.** `zci` refuses a full-scope
  mutation sweep (a shard fan-out or a full manifest run) before it starts;
  pass `--allow-local-full` only for an explicit operator-requested run. A
  changed slice (`--changed-only`, `--changed-since`) stays available, and
  `app-gate`'s mutation step is always the changed slice. The test and
  coverage jobs are unchanged.
- **Coverage is package-scoped.** The coverage resolver only lists the
  measured package's sources; it never enumerates dependency packages from
  `.dart_tool/package_config.json`.
- **`check_coverage.sh` exempts `api_summary/**` by default.** The vendored
  `api_summary` (temporary, while dart-lang/tools#3009 awaits release) is
  never gate-critical, and the default covers both the measurement and the
  completeness bootstrap, so a bare `bash scripts/check_coverage.sh
  --floor-file coverage-floor.txt` stays under the CI job's time ceiling on
  loaded hosts (issue #255). Callers add exemptions with `--exempt-file`; the
  default is not removable by flag — drop it when the vendoring is removed.
- **Hosted callers are latest-run.** A `zci init` caller is triggered by
  `pull_request` and the default-branch `push`, with one ref-scoped
  concurrency group and `cancel-in-progress: true`, so the newest run
  certifies the cumulative HEAD; release/publish/deploy workflows keep
  non-canceling groups.
- **Certification is hosted and exact-HEAD.** With `--mutation`, `zci init`
  writes the PR changed-slice caller and the post-merge/daily caller of
  `zuraffa_mutation_gate`'s shared certification workflow; its skip decision
  requires a successful full-scope grade for the exact HEAD less than 24
  hours old.
- **A private repository with unavailable Actions is a migration blocker.**
  Running parked `workflow_dispatch` workflows locally is a stopgap and says
  `MIGRATION-BLOCKED`; a full-scope mutation sweep is refused there (it is
  not the fallback for hosted certification).

## Non-negotiables

1. **English only.** Every response, comment, commit message and document is
   written in English.
2. **TDD.** A behaviour change starts with a failing test. Add the test first,
   keep the red output, then write the smallest change that makes it pass.
3. **The lightweight dependency floor.** Runtime dependencies normally stay at
   `args`, `path`, `yaml`, `pub_semver` and `http` with zero
   `package:analyzer`: `zci` reads workflow YAML and the repository's manifests
   as data, so it stays fast to install and can run in a checkout that has no
   analyzer snapshot. **Temporary exception:** while upstream
   [dart-lang/tools#3009](https://github.com/dart-lang/tools/pull/3009) awaits
   release, `api_summary` is vendored under `lib/api_summary/` and
   `bin/api_summary.dart` (adding `analyzer`, `cli_util`, `collection`, and
   `yaml_edit` to `dependencies`). Remove it once upstream publishes. The
   coverage floor exempts this directory the same way — `check_coverage.sh`
   defaults to `--exempt-file 'api_summary/**'` (the engine matches globs
   against paths relative to `lib/`, so it cannot reach any other source) and
   the CI coverage job passes it explicitly — and both are removed together
   with the vendor when dart-lang/tools#3009 publishes, after which the floor
   measures `lib/api_summary/**` like any other source. A new dependency must
   otherwise justify why the floor cannot express the need.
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
| `3` | inconclusive: the run was off-platform (automatic when no planned job targets this OS, or forced with `--run-off-platform`) and its only failures were calibration: a coverage floor calibrated for another OS, or a per-test timeout. The notes name the calibrated platform; real failures keep exit `1` |
| `4` | inconclusive: the run stopped without a verdict. `zci` itself returns it when a step is killed by the idle watchdog (`--idle-timeout`: a silent step may be hung or waiting on something the local runner cannot supply) or when the disk guard aborts before running jobs (`--min-free-mb`). A `--timeout` kill is not 4: a timeout is a failure, reported as `1` |

## Subcommands

`bin/local_ci.dart` and `bin/zci.dart` are the shared dispatcher
entrypoints (both call `runLocalCi`), installed as `local_ci` and `zci`:

```
zci version [--satisfies <constraint>]        # exit 0 satisfied, 1 not, 2 usage
zci workspace <format|analyze|test|all|pub-get|pub-upgrade|task> [--packages <glob>]
              [--test-concurrency <N>] [--parallel <N>]
zci manifest-check --profile <kernel|ecosystem-dart|ecosystem-flutter|federated-plugin|app>
zci publish-check --package <name[@version]> [--package …] [--registry <url>]
                  [--enforce-lockfile] [--wait-live] [--wait-seconds 180]
zci deps <check|latest> [--package <name>]... [--registry <url>] [--dry-run] [--json]
zci janitor [--dry-run] [--yes] [--owner <login>] [--repos <glob>]
            [--older-than <days>] [--max-age-hours <hours>] [--cap <n>]
zci coverage [--min <percent>] [--lcov <path>] [--runner auto|dart|flutter]
             [--exempt-file <glob>] [--exempt-marker <text>] [--json]
zci hooks <install|uninstall|status|run> [--force] [--profile <profile>]
zci app-gate [--skip <step>]... [--coverage-min <percent>] [--matrix]
zci init --profile <kernel|ecosystem-dart|ecosystem-flutter|federated-plugin|app>
         [--dir <path>] [--ref <sha|tag>] [--force] [--dry-run] [--mutation]
zci api-golden <check|write> [--package-path <path>] [--normalize|--strict]
zci file-length-check [--max-lines <int>] [--roots <csv>] [--exclude <glob>] [--allowlist <path>] [--format <text|json>]
zci proof-check [--app <path>]
zci sweep-progress <measure-dir> [--json]
zci status --pid <pid> [--phase <phase>] [--log <path>] [--done <n>] [--total <n>] [--exit-code <code>] [--status-file <path>] [--json]
zci run <command> [--status <path>] [--log <path>] [--profile <profile>] [--cwd <dir>] [--heartbeat-seconds <n>] [--max-seconds <n>] [--kill-after <n>] [--quiet] [--json]
zci train [--version <v>] [--version-for <repo>=<v>]... [--root <dir>] [--log-dir <dir>] [--registry <url>] [--only <prefixes>] [--skip] [--dry-run] [--resume] [--list]
zci release-audit [--root <path>] [--branch <name>] [--only <prefixes>]
                  [--skip <prefixes>] [--no-fetch] [--json]
zci zorphy regen [--package-path <path>] [--no-delete-conflicting-outputs] [--dry-run]
                  # regenerate *.zorphy.dart classes via build_runner
```

`app-gate` is the strict v8 app chain (format, analyze, the app manifest profile,
`zfa audit`, `zfa tdd verify --branch`, the ZFA020 X-Ray guard, Flutter-aware coverage,
the headless X-Ray E2E, optional `zfa test --matrix`, the changed-only mutation
sweep). `init` scaffolds the caller workflow, the local-gate adapter and the
hooksman hooks for a profile; its caller is pinned to `--ref` (or
`ZCI_WORKFLOW_REF`) and refused without one.

The reusable `workflow_call` providers are `.github/workflows/reusable-dart.yml`,
`reusable-flutter.yml`, `reusable-federated-plugin.yml` and
`reusable-zuraffa-app.yml`; `test/reusable_workflows_test.dart` pins their
`workflow_call`-only trigger, least-privilege permissions, SHA-pinned actions
and the caller expansion.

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

The engine names itself (`zci version`, the `zci <version>` run header, the
`engine` JSON field) and `ZCI_MIN_VERSION` makes it refuse to run when it is
older than the workflow requires. An adapter that runs a globally activated
engine sources `scripts/zci_engine.sh` and calls `zci_engine_guard` first:
it activates `ZURAFFA_CI_VERSION` (default `^1.0.0`) when the activated
engine does not satisfy the pin.
