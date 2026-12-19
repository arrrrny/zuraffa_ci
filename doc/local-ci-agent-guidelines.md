# Local CI & Progress-Tracking Guidelines for Fleet Packages

Every package in the Zuraffa fleet shares one CI engine (`zuraffa_ci`, invoked as
`zci` or `local_ci`) so local runs, agent lanes, and GitHub Actions execute the
exact same gates.

This document is the fleet-wide reference for:

1. **AI agents and operators** — how to run tests, coverage, workspace passes,
   and local CI **without** blind `ps` polling, buffered-log stalls, or
   false-hang kills.
2. **Package maintainers** — how to wire a Dart, Flutter, federated-plugin, or
   app repository so `scripts/local_ci.sh`, `scripts/check_coverage.sh`, hooks,
   and `AGENTS.md` stay current and uniform.

---

## 1. Why Agents Struggle (and the Exact Cure)

When an agent backgrounds `dart test`, `flutter test`, `scripts/check_coverage.sh`,
or `./scripts/local_ci.sh` with output redirected to a log file, three things go
wrong:

1. **`\r` progress lines disappear in log tails.** `dart test` and `flutter test`
   rewrite `+12 -1: test/foo_test.dart` using carriage returns (`\r`), so a
   line-buffered reader or `tail` shows nothing until a newline or suite end.
2. **Compilation and heavy suites look "silent" for minutes.** A Dart/Flutter
   test runner compiling snapshots or running integration tests burns >100% CPU
   with zero stdout/stderr bytes for minutes. Polling `wc -c step.log` or
   `ps` every turn wastes turns and misclassifies healthy work as a hang.
3. **Top-level `local_ci` vs. `zci` subcommands take different progress flags.**
   Passing `--progress` to bare `./scripts/local_ci.sh` (the workflow runner)
   exits `2` (`Could not find an option named "--progress"`).

Use the right observability surface for the command you are running:

| Command you are running | How to observe progress & liveness |
|---|---|
| `zci coverage`, `zci workspace`, `zci app-gate`, `zci publish-check`, `zci janitor` | Pass `--progress json --progress-file "$TMPDIR/zci-status.json"` (or `--progress plain`) directly. |
| Any direct test / analyzer / build command (`dart test`, `flutter test`, `dart analyze`, `build_runner`, `dart pub get`) | Wrap it with `zci run --status "$TMPDIR/run.json" --log "$TMPDIR/run.log" -- <cmd...>`, then read `--status` or run `zci status --status-file "$TMPDIR/run.json"`. |
| Any already-running background process (e.g. a child `dartvm` / `flutter_tester` inside `./scripts/local_ci.sh`) | Probe once with `zci status --pid <pid> --phase <name> --log <log> --json`. |
| Sharded `mutation_test` sweeps (`shard-*.log` + `shard-out-*/`) | Run `zci sweep-progress <measure-dir> [--json]`. |
| Full workflow gate (`./scripts/local_ci.sh` / `local_ci`) | Run it as a background task and let completion notify you (see below). Use `zci` flags (`--job`, `--idle-timeout`, `--step-timeout`, `--test-concurrency 2`, `--optimal`, `--json`) and inspect the child PID with `zci status --pid` if a step is quiet. |

> **Never pipe a gate (`| tail`, `| tee`, `| head`).** A shell pipe returns the
> last command's exit status and hides failures. Let `zci run --log` (or the
> runner's own log file) capture output while preserving the real exit code.

### Waiting without polling: background tasks + `WaitFor`

When the host exposes the `WaitFor` tool (kimi-code: `wait_for = true` under
`[experimental.cli]`), a long `zci` / `./scripts/local_ci.sh` run belongs in
the background instead of a foreground call the agent keeps checking:

1. Start it as a background task (`run_in_background: true` in the Bash tool)
   with a short `description`. The call returns a `task_id` and
   `automatic_notification: true`.
2. Do other work. When the task finishes, the host delivers the completion
   notification to the agent automatically — no polling, no `sleep`, no
   repeated `TaskOutput` checks.
3. Only when the next step cannot proceed without the result, call `WaitFor`
   with the `task_id`: it waits at most 90s, returns the tasks still running,
   and never stops the task. Repeat only if nothing else can move.
4. Read the outcome with `TaskOutput(task_id=...)` once it is done (or for a
   non-blocking snapshot while it runs).

The background default timeout is 10 minutes (kimi-code `[background]
bash_task_timeout_s`, `0` = none), so pass `timeout: 5400` (the forklift task
limit, up to 24h) or `disable_timeout: true` for gates that can run longer. `zci` exits only
after its steps are reaped, so the task settles exactly when the gate is over.
The progress documents below (`--progress-file`, `zci run --status`,
`zci status`) remain the right way to take a non-blocking snapshot or probe an
already-running PID — they are not a wait loop.

---

## 2. Tracking Long-Running `zci` Subcommands (`--progress` & `--progress-file`)

Five `zci` subcommands emit structured progress through the shared
`ProgressReporter` / `SnapshotSink`:

- `zci coverage`
- `zci workspace` (`format`, `analyze`, `test`, `all`, `pub-get`, `pub-upgrade`)
- `zci app-gate`
- `zci publish-check`
- `zci janitor`

### Recommended invocation for agents

```sh
STATUS_FILE="${TMPDIR:-/tmp}/zci-status-$$.json"
zci coverage --floor-file coverage-floor.txt \
  --progress json \
  --progress-file "$STATUS_FILE"
```

- `--progress <auto|plain|json|none>` writes progress to `stderr` only; `stdout`
  (including `--json` final reports) and exit codes are untouched.
- `--progress-file <path>` writes the latest `ProgressEvent` as a single JSON
  object, replaced atomically (`<path>.<pid>.tmp` → rename), so concurrent
  readers never see a partial write.
- Heartbeats fire automatically every 30s when a child is silent (e.g. during
  test compilation).

### `ProgressEvent` JSON schema

```json
{
  "event": "progress",
  "operation": "coverage",
  "phase": "suite",
  "completed": 14,
  "total": 42,
  "unit": "test files",
  "elapsedMs": 72000,
  "phaseElapsedMs": 68000,
  "etaMs": 136000,
  "detail": "120 passed, 0 failed, 1 skipped: test/foo_test.dart"
}
```

| Field | Presence | Meaning |
|---|---|---|
| `event` | always | `start`, `progress`, or `end` |
| `operation` | always | `coverage`, `workspace`, `app-gate`, `publish-check`, `janitor` |
| `phase` | always | Current phase (e.g. `prepare`, `suite`, `format`, `measure`, `packages`) |
| `elapsedMs` | always | Monotonic operation elapsed time in milliseconds |
| `phaseElapsedMs` | optional | Elapsed time in the current phase |
| `completed`, `total`, `unit` | optional | Progress counters when known |
| `etaMs` | optional | Best-effort remaining time (omitted when unknown; plain mode prints `ETA unknown`) |
| `silenceMs` | heartbeat only | Silence duration proving the process is still alive |
| `detail` | optional | Current test counts/file or active package/step |
| `outcome`, `exitCode` | `end` only | Terminal outcome (`pass`, `fail`, `inconclusive`, `interrupted`) and exit code |

### Coverage gate shortcuts & fail-fast defaults

- **Fail-fast is ON by default** in `zci coverage`: coverage of a red suite is
  invalid (exit `3`), so `zci coverage` stops on the first failing test rather
  than running the remaining suite. Pass `--no-fail-fast` only when you
  explicitly need every failure at once.
- **`--reuse-coverage`** caches the `lcov.info` in the user cache
  (`~/.cache/zuraffa_ci/coverage-cache`) keyed by a SHA-256 of `lib/`, `test/`,
  `pubspec.yaml`, `pubspec.lock`, and runner. Use it only when inputs are
  unchanged.
- **`--test-concurrency 2`** is the default on `zci coverage` and
  `zci workspace`, honoring the fleet shared-host cap.

---

## 3. Wrapping Arbitrary Commands with `zci run` & Polling with `zci status`

When a command is **not** one of the five subcommands above — for example
`dart test -j 2`, `flutter test --concurrency=2`, `dart analyze --fatal-infos`,
`dart run build_runner build`, `dart pub get`, or a repo script — wrap it with
`zci run`:

```sh
STATUS_FILE="${TMPDIR:-/tmp}/zci-run-$$.json"
LOG_FILE="${TMPDIR:-/tmp}/zci-run-$$.log"

zci run \
  --status "$STATUS_FILE" \
  --log "$LOG_FILE" \
  --heartbeat-seconds 15 \
  --max-seconds 2700 \
  -- dart test -j 2
```

### What `zci run` gives you

1. **Live `\r` counter parsing**: `CommandCounter` splits on both `\r` and `\n`,
   so `dart test` / `flutter test` `+N -M` counts update in `--status` as tests
   complete instead of waiting for newlines.
2. **Per-write flushed log**: `--log` is flushed on every chunk (`flush: true`),
   so `tail` always reflects bytes produced so far.
3. **Recognized command profiles** (`--profile` overrides auto-detection):
   `dartTest`, `flutterTest`, `dartAnalyze`, `flutterAnalyze`, `buildRunner`,
   `pub`, and `generic`.
4. **CPU-backed heartbeats**: after `--heartbeat-seconds` (default `15`) of
   silence, `zci run` samples CPU over 1s and updates `--status` with either
   `aliveQuiet` (silent, CPU advancing — **not hung**) or `suspectedHang`
   (silent, readable CPU flat). An unreadable CPU sample resolves to
   `aliveQuiet`, never a false hang.
5. **Bounded execution**: `--max-seconds` sends `SIGTERM`, then `SIGKILL` after
   `--kill-after` (default `10`s), recording `timedOut: true` and
   `verdict: "failed"`.

### Reading the status in one call (`zci status`)

Read a `zci run` status document in human or JSON form:

```sh
zci status --status-file "$STATUS_FILE"
zci status --status-file "$STATUS_FILE" --json
```

Or probe an existing PID directly (for example, a `dart` or `flutter_tester`
child spawned by `./scripts/local_ci.sh`):

```sh
zci status --pid "$CHILD_PID" --phase suite --log "$LOG_FILE" --json
```

> **Tip when wrapping shell scripts:** `zci run` samples CPU time of the direct
> spawned PID. If you wrap a shell script (`bash scripts/local_ci.sh`) that
> spawns a child (`dartvm`), the shell PID itself sits idle in `wait()` while
> the child burns CPU. Prefer wrapping the actual runner command (`dart test`,
> `flutter test`) with `zci run`, or pass the active child PID to
> `zci status --pid` when inspecting a multi-process script.

### `zci status` / `zci run` status schema & verdict rules

```json
{
  "command": "dart test -j 2",
  "profile": "dartTest",
  "pid": 12345,
  "alive": true,
  "verdict": "aliveQuiet",
  "phase": "test",
  "elapsedSeconds": 140,
  "cpuSeconds": 98,
  "lastOutputAgeSeconds": 45,
  "done": 18,
  "total": null,
  "failed": 0,
  "etaSeconds": null,
  "exitCode": null,
  "timedOut": false,
  "logPath": "/tmp/zci-run.log"
}
```

| Verdict | Meaning | Agent action |
|---|---|---|
| `aliveProgressing` | Process alive and writing output within heartbeat | Wait / poll on next check |
| `aliveQuiet` | Process alive, silent past heartbeat, CPU still advancing | **Healthy** (e.g. compiling); keep waiting |
| `suspectedHang` | Process alive, silent past heartbeat, CPU flat | Inspect log/children; terminate if wedged |
| `done` | Process exited `0` | Proceed; read log/artifacts |
| `failed` | Process exited non-zero or hit `--max-seconds` | Read failure details from `--log` |
| `unknown` | Process missing with no recorded exit code (or spawn failed with `127`) | Check `detail` / parent runner status |

**Rule for agents:** Never report `aliveQuiet` or an advancing heartbeat as a
failure or hang, and never settle a task as inconclusive while CPU or counters
are advancing.

> **Why `zci run` vs `--progress-file` JSON schemas differ:** `zci run` and
> `zci status` share `{alive, verdict, phase, elapsedSeconds, cpuSeconds,
> lastOutputAgeSeconds, done, total, etaSeconds, exitCode}`, whereas
> `coverage`/`workspace`/`app-gate`/`publish-check`/`janitor` `--progress-file`
> emit `ProgressEvent` `{event, operation, phase, elapsedMs, phaseElapsedMs,
> completed, total, unit, etaMs, silenceMs, detail, outcome, exitCode}`. Keep
> both schemas in mind, or poll `zci run` documents via `zci status --status-file`.

---

## 4. Tracking Sharded Mutation Sweeps (`zci sweep-progress`)

When running parallel `mutation_test` shards, **do not** parse `shard-*.log`
manually: finished shards stop printing `(cur/max)` and write
`shard-out-<n>/mutation-test-report.md` instead, causing naive log counters to
drop backward whenever a shard completes.

Use `zci sweep-progress`:

```sh
zci sweep-progress <measure-dir>
zci sweep-progress <measure-dir> --json
```

It merges live shard logs (`Total [(cur/max)]`) and finished shard reports
(`shard-out-<n>/mutation-test-report.md`), guaranteeing monotonic progress totals
and flagging quiet live shards (`log quiet Ns — inside a long mutant`).

---

## 5. Running Workflow CI Locally (`scripts/local_ci.sh` / `local_ci`)

Top-level `local_ci` (or `zci` with no subcommand) parses
`.github/workflows/*.y(a)ml` and reproduces the repository's `pull_request`
workflows (falling back to `workflow_dispatch` when a private repo parks its
workflows there).

### Essential flags for agents & shared hosts

```sh
./scripts/local_ci.sh --list                     # list workflows and job IDs
./scripts/local_ci.sh --dry-run                  # expand plan + cost hints, run nothing
./scripts/local_ci.sh --job analyze --job test   # run only selected jobs
./scripts/local_ci.sh --test-concurrency 2       # cap bare dart/flutter test (shared-host cap)
./scripts/local_ci.sh --idle-timeout 15m         # kill silent step group -> exit 4
./scripts/local_ci.sh --step-timeout 45m         # hard ceiling per step -> exit 1
./scripts/local_ci.sh --optimal                  # auto-size --parallel (sets test-concurrency=2)
./scripts/local_ci.sh --merge-with origin/master # test merge result in throwaway worktree
./scripts/local_ci.sh --run-off-platform         # force it for a mixed plan (automatic when no job targets this OS)
./scripts/local_ci.sh --json                     # machine-readable verdict report
```

### Key engine behaviors every operator must know

- **Remote reusable workflow expansion**: `local_ci` automatically resolves
  job-level `uses: owner/repo/.github/workflows/<file>@<ref>` references before
  planning (fetching raw public files first, then GitHub Contents API with
  `GITHUB_TOKEN` / `gh auth token` for private repos). Unfetchable workflows are
  named explicitly in the plan and in empty-plan errors.
- **Process-group isolation**: every step runs in its own process group (`setsid`
  on Linux, job-control wrapper on macOS) and cleans up worktrees/children on
  `SIGINT`, `SIGTERM`, `--idle-timeout`, or `--step-timeout`.
- **Destructive cache guard**: standalone `flutter clean`,
  `dart pub cache clean`, and `flutter pub cache clean` lines are skipped by
  default (`SKIPPED-DESTRUCTIVE-CACHE-CMD`) so one run cannot wipe the host's
  cache (`--allow-clean` overrides).
- **Secrets supply**: pass `LOCAL_CI_SECRET_<NAME>=…` or
  `LOCAL_CI_SECRETS='<json-map>'` to resolve `${{ secrets.<NAME> }}`. Values are
  redacted (`***`) across output, base64, URL-encoded, and multi-line forms;
  unset secrets skip dependent steps neutrally as `SKIPPED-SECRET-UNSET`.
- **Exit-code contract (`0..4`)**:
  - `0`: every runnable step passed (may be `PARTIAL` if an external action could
    not be emulated).
  - `1`: a real step failure **or** hard `--step-timeout` / `--timeout`.
  - `2`: usage or configuration error (bad flags, not a git repo, empty plan, or
    unmet `ZCI_MIN_VERSION`).
  - `3`: inconclusive — an off-platform run failed **only** on
    platform-calibrated checks (coverage floor shortfall or per-test timeout).
    A plan where every job targets another OS runs off-platform automatically
    instead of stopping here.
  - `4`: inconclusive — killed by `--idle-timeout` (`INCONCLUSIVE-HUNG`) or
    aborted by `--min-free-mb` disk guard (`DISK-FULL`). **Never treat exit `3`
    or `4` as a code regression.**

---

## 6. Fleet Package Adoption Guide

Every Dart, Flutter, federated-plugin, or Zuraffa v8 app repository in the fleet
should standardize on the same wiring.

### Step 1: Scaffold or update CI, adapter, and hooks

For a new repository, scaffold everything in one command (pin `--ref` to a
release tag or commit SHA of `arrrrny/zuraffa_ci`):

```sh
zci init --profile <kernel|ecosystem-dart|ecosystem-flutter|federated-plugin|app> \
  --ref <tag-or-sha> \
  [--mutation]
```

This creates:
- `.github/workflows/ci.yml` — minimal caller of `reusable-*.yml` at `--ref`
- `scripts/local_ci.sh` — local gate adapter
- `scripts/zci_engine.sh` — global-engine version guard
- `scripts/install_hooks.sh`, `hooks/pre_commit.sh`, `hooks/pre_push.sh`

### Step 2: Pin and enforce the engine version (`scripts/zci_engine.sh`)

Never let a machine run an older globally activated `zuraffa_ci` silently.
In any adapter script that invokes a globally activated `zci` / `local_ci`,
source `scripts/zci_engine.sh` and set `ZURAFFA_CI_VERSION`:

```sh
#!/usr/bin/env sh
set -eu
ZURAFFA_CI_VERSION="${ZURAFFA_CI_VERSION:-^1.3.0}"
export ZURAFFA_CI_VERSION
. "$(dirname "$0")/zci_engine.sh"
zci_engine_guard || exit 1
exec dart pub global run zuraffa_ci:local_ci --repo "$(cd "$(dirname "$0")/.." && pwd)" "$@"
```

- `zci_engine_guard` asks the activated engine `zci version --satisfies "$ZURAFFA_CI_VERSION"`
  and activates the pin if missing or older.
- Repositories that depend on `zuraffa_ci` in `dev_dependencies` can simply
  `exec dart run zuraffa_ci:local_ci "$@"` and optionally enforce a floor with
  `ZCI_MIN_VERSION=<semver>` in workflow `env:`.
- For slow repositories, declare `# gate-timeout: <seconds>` in
  `scripts/local_ci.sh` (e.g. `# gate-timeout: 5400`) so external gate runners
  never fall back to a guessed timeout.

### Step 3: Wire coverage, API golden, and manifest checks

- **Coverage (`scripts/check_coverage.sh` + `coverage-floor.txt`)**:
  Delegate to `zci coverage --floor-file coverage-floor.txt --lcov coverage/lcov.info`.
  Record floors measured on the enforcing OS (`linux_x64`), truncated to two
  decimals (see [`doc/coverage-fleet.md`](coverage-fleet.md)).
- **Public API golden (`zci api-golden`)**:
  Use `zci api-golden check` (normalized by default so sibling dependency
  version bumps do not redden unrelated PRs) and `zci api-golden write` to
  regenerate `api.txt`.
- **Manifest contract (`zci manifest-check --profile <profile>`)**:
  Enforces version lockstep, banned legacy symbols/dependencies, and the
  pub.dev vs. `pub.zuzu.dev` single-registry law while automatically ignoring
  untracked/git-ignored machine-local `pubspec_overrides.yaml` files.
- **Pre-push & release sanity**:
  - `zci hooks install --profile <profile>` installs `pre-commit` and
    stacked-PR-integrity `pre-push`.
  - `zci release-audit --root <fleet-dir>` verifies every published package
    version is reachable from `origin/<default-branch>`.
  - `zci publish-check --package <name[@version]> --enforce-lockfile [--wait-live]`
    verifies clean-worktree publishability in topological order.

### Step 4: Add this agent snippet to your repository's `AGENTS.md`

Every fleet repository can paste or adapt this block into its `AGENTS.md`:

```markdown
## Local CI & Progress Tracking (`zuraffa_ci`)

- Always cap test concurrency on shared hosts: `dart test -j 2` or
  `flutter test --concurrency=2`.
- Never poll long test/CI runs with ad-hoc `ps` + `wc -c` loops or pipe gates
  through `| tail` / `| tee`.
- For coverage, workspace, app-gate, publish-check, or janitor runs, pass
  `--progress json --progress-file "${TMPDIR:-/tmp}/zci-status.json"` and read
  the atomic JSON snapshot instead of waiting blind.
- For any other slow command (`dart test`, `flutter test`, `dart analyze`,
  `build_runner`), wrap it with:
  `zci run --status "${TMPDIR:-/tmp}/zci-run.json" --log "${TMPDIR:-/tmp}/zci-run.log" -- <cmd...>`
  and inspect it via `zci status --status-file "${TMPDIR:-/tmp}/zci-run.json"`.
- For an already-running PID, run `zci status --pid <pid> --log <log> --json`.
  `aliveQuiet` means silent with advancing CPU (healthy); only `suspectedHang`
  means silent with flat CPU.
- For sharded mutation sweeps, run `zci sweep-progress <measure-dir> [--json]`.
- On workflow CI (`./scripts/local_ci.sh`), exit `3` (calibration) and exit `4`
  (idle watchdog / disk guard) are **inconclusive**, not code failures. A plan
  where no job targets this OS now runs off-platform automatically.
- Run long gates as background tasks (`run_in_background`) and let the
  completion notification arrive; call `WaitFor` only when the next step needs
  the result in the same turn. Never poll with `sleep` + `TaskOutput` loops,
  and pass `timeout` / `disable_timeout` for runs over the 10-minute background
  default.
```

---

## 7. Related References

- Forklift adoption issue: `arrrrny/forklift#2249`
- Fleet coverage record: [`doc/coverage-fleet.md`](coverage-fleet.md)
- Main CLI & subcommand overview: [`README.md`](../README.md)
