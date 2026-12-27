# zuraffa_ci Example

Self-verifying, offline, pub.dev-compliant example covering all 98 public
exports of `package:zuraffa_ci/zuraffa_ci.dart` (the 94 scanned primary symbols
plus `evaluateCondition`, `freeDiskMb`, `parseDurationSeconds`, and
`totalMemoryBytes`) and all three CLI executables (`bin/zci.dart`,
`bin/local_ci.dart`, and vendored `bin/api_summary.dart`).

Verified against `zuraffa_ci@1.5.11` (`ba6ef42`).

## Setup & Run Commands

```bash
cd example

# 1. Resolve local path dependencies (path: ../)
dart pub get

# 2. Format & static analysis
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos

# 3. Run the self-verifying example (100% offline & deterministic)
dart run bin/zuraffa_ci_example.dart
```

To avoid recompiling the three CLI entrypoints on every subprocess check,
`example/bin/src/harness.dart` compiles `bin/zci.dart`, `bin/local_ci.dart`, and
`bin/api_summary.dart` once into temporary kernel snapshots (`.dill`) and deletes
them when the run finishes. All filesystem, git, and HTTP interactions use
temporary directories, fake transports, fake `zfa` scripts, or loopback
`HttpServer.bind(InternetAddress.loopbackIPv4, 0)`.

## Coverage Matrix (`REQ-01` – `REQ-18`)

| ID | Feature Area | Public Surface | Core Assertions | Status |
| -- | ------------ | -------------- | --------------- | ------ |
| REQ-01 | Version, Engine Identity & Tuning | `packageName`, `packageVersion`, `engineVersionLine`, `optimalParallelism`, `freeDiskMb`, `parseDurationSeconds`, `totalMemoryBytes` | Matches `../pubspec.yaml`; clamps parallelism (`testConcurrency: 0`, tiny cores/mem); parses `5m`/`30s`/invalid durations | PASS |
| REQ-02 | Workflow Model & Expression Context | `CiStep`, `CiJob`, `CiWorkflow`, `CiConfigError`, `UnsupportedExpression`, `ExpressionContext`, `evaluateCondition` | Expands known contexts; unset secret resolves to `''`; unknown context throws `UnsupportedExpression` / returns `null` | PASS |
| REQ-03 | Workflow Loading & Plan Expansion | `WorkflowLoader`, `PlanBuilder`, `WorkflowPlan`, `PlannedJob`, `MutationScope`, `mutationScopeOf` | Matrix `include`/`exclude`, local reusable workflow inlining, secret isolation, remote skip, mutation scope, cycle & depth `> 5` | PASS |
| REQ-04 | Secrets Resolution & Output Masking | `SecretMasker`, `resolveSecrets` | Prefix overrides JSON map; malformed JSON ignored per contract; masks raw, base64, URL-encoded, and multi-line fragments | PASS |
| REQ-05 | Job Execution, Artifacts & Cleanup | `LocalCiRunner`, `JobResult`, `StepResult`, `LocalArtifactStore`, `CleanupRegistry`, `JobWorkspace`, `JobWorktrees` | Secret masking, `flutter clean` interception, upload/download artifacts, fail-fast dependent skip, worktree lifecycle, LIFO cleanup | PASS |
| REQ-06 | Progress Events & Reporting | `ProgressKind`, `ProgressEvent`, `RunProgress`, `renderPlan`, `renderResults`, `renderJson`, `formatSeconds`, `renderScopeNotice` | All `ProgressKind` events, atomic snapshot (no `.tmp` sidecars), JSON `engine` field, human reports & scope notice | PASS |
| REQ-07 | Coverage — LCOV Parsing & Model | `LcovLine`, `LcovRecord`, `LcovFormatException`, `LcovReport`, `FileCoverage` | Parses `SF:`/`DA:`/`end_of_record`, merges duplicate records, handles empty input, throws on malformed lcov | PASS |
| REQ-08 | Coverage — Exemptions & Command | `CoverageCommand`, `ExemptRange`, `ExemptionException`, `ExemptionPolicy`, `maskNonCode` | Strips comments/strings before `^\$` match; unbalanced braces throw; exits `0`/`1`/`2`; bootstrap imports unimported `lib/` file | PASS |
| REQ-09 | Janitor — Runs, Client & Transport | `WorkflowRun`, `isoSeconds`, `GitHubRequest`, `GitHubReply`, `GitHubTransport`, `HttpGitHubTransport`, `RateSnapshot`, `RateFloorReached`, `TransportFailure`, `GitHubFailure`, `GitHubClient`, `resolveGithubToken` | Paginated listing, rate-floor stop, malformed rate header tolerance, capped `retry-after`, loopback HTTP round trip, token lookup | PASS |
| REQ-10 | Janitor — Planner, Executor, Reports & Command | `JanitorActionKind`, `JanitorAction`, `JanitorRepoPlan`, `JanitorPlan`, `planJanitor`, `forEachBounded`, `executeJanitorPlan`, `JanitorFailure`, `RepoOutcome`, `JanitorOutcome`, `renderJanitorPlan`, `renderJanitorSummary`, `renderJanitorJson`, `JanitorCommand` | Cancels only same-workflow superseded runs; keeps branch heads; bounded concurrency; cancel-before-delete; CLI `--dry-run`/`--yes`/`--json` | PASS |
| REQ-11 | Git Hooks Management | `HookDefinition`, `HooksCommand` | Relative `core.hooksPath`, sentinel check, foreign preservation without `--force`, uninstall cleanup, non-git probe | WORKAROUND(#270) |
| REQ-12 | Proof Gate & Allowlist | `ProofAllowlist`, `ExitProtocol`, `ProofCheck`, `ProofResult`, `ProofCheckCommand` | Valid/missing-field/malformed JSON allowlist, `ExitProtocol` codes, fake `zfa` subprocess (`--app .`, fail), past-expiry probe | WORKAROUND(#271) |
| REQ-13 | Manifest Check & File Length Check | `ManifestCheck`, `ManifestViolation`, `FileLengthCheck`, `FileLengthKind`, `FileLengthIssue`, `FileLengthReport` | Untracked vs tracked overrides, dual-host drift, reverse-registry leakage, app legacy deps, federated endorsements, POSIX `wc -l`, ratchet allowlist | PASS |
| REQ-14 | Publish Check & Init Scaffolding | `PublishCheck`, `ZciInit` | Loopback registry live/404/500 checks; `--ref` & `--mutation-ref` enforcement, `--dry-run`, `--force`, `cancel-in-progress: true` | PASS |
| REQ-15 | Workspace Orchestration & App Gate | `WorkspacePackage`, `WorkspaceCommand`, `ProcessStep`, `StreamingProcessStep`, `AppGateStep`, `AppGate` | Discovery, topological order, `format`/`analyze`/`test`/`all`/`pub-get`, exit propagation, `AppGate` stop-on-fail & `--skip` | PASS |
| REQ-16 | API Golden Diff & Normalization | `ApiGoldenCommand`, `normalizeApiGolden`, `apiGoldenDiff` | Drops `environment:`/`dependencies:`, normalizes version pins, isolates renamed symbols, `--strict`, rejects `--allow-non-public-types` | PASS |
| REQ-17 | Dispatcher & CLI Subprocesses (`zci`, `local_ci`) | `runLocalCi`, `bin/zci.dart`, `bin/local_ci.dart` | Version checks, executable mapping, `--list`/`--dry-run`/`--json`, subcommands, `ZCI_MIN_VERSION`, full-scope refusal, `api-golden` | WORKAROUND(#273) |
| REQ-18 | Vendored `api_summary` CLI Subprocess | `bin/api_summary.dart` | `--help`, `--write`, `--check`, drift (`1`), `--format json`/`yaml`, `--omit-constant-values`, `--omit-dependency-constraints`, usage errors (`64`) | PASS |

## Known Gaps & Workarounds

This PR also modifies `lib/src/cli.dart` (fixes #272). All remaining gaps
are filed in `arrrrny/zuraffa_ci` and isolated inside `example/` with
`WORKAROUND(...)` comments:

- **[arrrrny/zuraffa_ci#270](https://github.com/arrrrny/zuraffa_ci/issues/270)** (`REQ-11`):
  `HooksCommand` (`install`, `uninstall`, `status`) returns exit `1` instead of
  `2` outside a git repository, diverging from the `AGENTS.md` exit-code
  contract (`2` = not a git repository).
  - Workaround in `bin/src/req_07_12.dart`: accepts exit `1` and reports
    `[WORKAROUND arrrrny/zuraffa_ci#270]`.
- **[arrrrny/zuraffa_ci#271](https://github.com/arrrrny/zuraffa_ci/issues/271)** (`REQ-12`):
  `ProofAllowlist.read()` only checks that `expires` is a non-empty string and
  does not reject past or invalid date strings (such as `"2020-01-01"`).
  - Workaround in `bin/src/req_07_12.dart`: probes a past-expiry allowlist entry
    and reports `[WORKAROUND arrrrny/zuraffa_ci#271]` when accepted.
- **[arrrrny/zuraffa_ci#272](https://github.com/arrrrny/zuraffa_ci/issues/272)** (`REQ-17`): FIXED in this PR —
  `lib/src/cli.dart` now suppresses runner narration, per-event output and the
  engine header on stdout when `--json` is passed. The old workaround (probe
  raw `--json`, re-run with `--json --quiet`) was removed from
  `example/bin/src/req_13_18.dart`, which now parses raw `--json` directly.
- **[arrrrny/zuraffa_ci#273](https://github.com/arrrrny/zuraffa_ci/issues/273)** (`REQ-17`):
  `ApiGoldenCommand` invokes `dart run api_summary` instead of the vendored
  `zuraffa_ci:api_summary` executable (`Could not find package "api_summary"`).
  - Workaround in `bin/src/req_13_18.dart`: probes `zci api-golden write`, then
    exercises `ApiGoldenCommand` with a `runProcess` wrapper forwarding
    `dart run api_summary` to the compiled vendored binary.

## Notes on Intentional Contracts Confirmed During Verification

- `resolveSecrets` intentionally ignores malformed `LOCAL_CI_SECRETS` JSON
  (pinned by `test/secrets_test.dart`).
- `SecretMasker` intentionally enforces a 4-character minimum floor on
  multi-line secret fragments (pinned by `test/secrets_test.dart`).
- `ZciInit --dry-run` checks for existing target files and exits `2` without
  `--force`, matching non-dry-run behavior.
