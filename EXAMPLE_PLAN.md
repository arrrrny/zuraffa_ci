---
schema_version: 1
repo: arrrrny/zuraffa_ci
layout: cli-dart
primary_package: zuraffa_ci@1.5.10
generated_from_commit: a54fbe0
existing_example_status: missing
packages:
  - name: zuraffa_ci
    path: .
    kind: cli
    example_dir: example
    entrypoint: example/bin/zuraffa_ci_example.dart
total_requirements: 18
---

# Example Plan — zuraffa_ci

## 1. Package Mission, Ecosystem Role & Repo Rules

- **Mission**: Reproduce a repository's GitHub Actions pull-request CI locally by parsing workflows, expanding the job graph, running the same commands in isolated working directories, and reporting per-job verdicts with timings; also provides fleet-wide operational gates (`coverage`, `hooks`, `janitor`, `proof-check`, `manifest-check`, `file-length-check`, `publish-check`, `api-golden`, `app-gate`, `init`, `workspace`, `release-audit`).
- **Ecosystem role**: Shared CI engine and CLI tooling layer for the Zuraffa v8 ecosystem (`arrrrny/zuraffa*`, `arrrrny/zorphy*`). Depends on `zuraffa_mutation_gate` (`^0.19.0`) and `zuraffa_mutation_test` (`^2.0.7`) as dev dependencies for self-gating; runtime dependencies are `args`, `http`, `path`, `pub_semver`, `yaml`, plus temporary vendored `api_summary` dependencies (`analyzer`, `cli_util`, `collection`, `yaml_edit`) while upstream `dart-lang/tools#3009` awaits release.
- **Package & barrel inventory**:
  - Package name: `zuraffa_ci` (`1.5.10`, Dart SDK `^3.14.0`, publishable)
  - Public barrel: `lib/zuraffa_ci.dart` (`94` primary symbols in scanner inventory; also re-exports 4 additional helper functions `evaluateCondition`, `freeDiskMb`, `parseDurationSeconds`, `totalMemoryBytes` noted in Section 5)
  - CLI executables (`executables:` / `bin/`):
    - `zci` (`bin/zci.dart` locally; `pubspec.yaml` maps globally activated `zci` to `bin/local_ci.dart`)
    - `local_ci` (`bin/local_ci.dart`)
    - `api_summary` (`bin/api_summary.dart` — vendored public-API golden generator/checker)
- **Mandatory repo rules** (from `AGENTS.md` and `~/.agents/AGENTS.md`):
  - **Local mutation automation is changed-scope only**: `zci` must refuse a full-scope mutation sweep unless `--allow-local-full` is passed explicitly; examples and tests must never invoke unguarded full-scope sweeps.
  - **Coverage is package-scoped** and `check_coverage.sh` exempts `api_summary/**` by default (until `dart-lang/tools#3009` releases).
  - **Exit-code contract**: `0` pass, `1` step/gate failure (including `--timeout`), `2` configuration/usage error, `3` inconclusive off-platform calibration failure, `4` inconclusive hung/idle-watchdog or disk-guard abort. (`api_summary` uses `0` clean, `1` verification mismatch, `64` usage error.)
  - **Deterministic, clean-tree checks**: `dart analyze --fatal-infos`, `dart format --output=none --set-exit-if-changed .`, and `dart test -j 2` (mandatory concurrency cap).
  - **Zero generated-code edits** and **100% mutation gate** on hand-written `lib/src/` files.
  - **English only** in all code, docs, and output.
  - Spelling rule: GitHub owner is `arrrrny` (exactly four `r`s).

## 2. Current Example Audit & Pub.dev Compliance Gap

No `example/` directory exists anywhere in the repository today (`0 / 94` primary symbols covered).

| Check | Current State | Required Target | Gap? |
| ----- | ------------- | --------------- | ---- |
| Example directory location | Missing (`example/` does not exist) | Pub.dev-discoverable `example/` at repo root | Yes |
| `example/pubspec.yaml` | Missing | `publish_to: none` + `path: ../` dependency on `zuraffa_ci` | Yes |
| `example/README.md` | Missing | Full feature × surface × assertion table + offline run commands | Yes |
| Entrypoint (`example/bin/zuraffa_ci_example.dart`) | Missing (0 lines) | Self-verifying runnable demo exiting non-zero on failure | Yes |
| Headless verification test | Not applicable (pure Dart CLI; optional companion `dart test` allowed) | Clean `dart run` verification covering all 18 REQs | Yes |
| Primary API coverage | `0 / 94` primary symbols covered | `94 / 94` primary symbols + all 3 CLI executables (`zci`, `local_ci`, `api_summary`) | Yes |

## 3. Execution & Verification Harness

Exact commands `package-example-build` must run to resolve, format, analyze, and verify the example offline and deterministically:

```bash
cd example
# 1. Resolve local path dependencies
dart pub get

# 2. Format & static analysis
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos

# 3. Run self-verifying example (exercises programmatic API + all 3 CLIs offline)
dart run bin/zuraffa_ci_example.dart
```

- **Exit-code & output contract**: Prints `[PASS] REQ-XX: <title>` for each requirement, `[WORKAROUND arrrrny/zuraffa_ci#N]` or `[BLOCKED arrrrny/zuraffa_ci#N]` if an issue was filed, and ends with `ALL CHECKS PASSED` (exit `0`). Any unexpected assertion failure throws/exits non-zero.
- **Offline determinism strategy**:
  - **Filesystem & git fixtures**: All workflow, manifest, file-length, coverage, hooks, init, workspace, and CLI subprocess tests operate inside isolated `Directory.systemTemp.createTempSync(...)` directories (initializing a local `git init` repo with local commits when needed) and clean up in `finally` blocks.
  - **GitHub API / janitor**: Uses an in-memory fake implementing `GitHubTransport` (returning canned `GitHubReply` payloads with `RateSnapshot` headers and simulated `RateFloorReached` / `TransportFailure` / `GitHubFailure` cases) instead of live GitHub network calls; `HttpGitHubTransport` is exercised against a loopback `HttpServer.bind(InternetAddress.loopbackIPv4, 0)` server.
  - **Process / CLI execution**: Invokes `bin/zci.dart`, `bin/local_ci.dart`, and `bin/api_summary.dart` via `Platform.resolvedExecutable` (`Process.run`) with minimal temp fixture repositories, `LOCAL_CI_SECRET_*` test secrets, and zero external network access.
  - **Registry / `publish-check`**: Uses a loopback `HttpServer` returning deterministic `/api/packages/<name>` JSON responses (or offline `--registry` YAML files for `manifest-check`) instead of pub.dev / pub.zuzu.dev.
  - **Proof check**: Supplies a temp fake `zfa` binary on `PATH` (or local fixture) so `ProofCheck` and `ProofCheckCommand` execute deterministically without a globally installed `zuraffa_codegen`.

## 4. Exhaustive Requirements Matrix

| ID | Package / Barrel | Feature Area | Public Surface | Core Assertions | Status |
| -- | ---------------- | ------------ | -------------- | --------------- | ------ |
| REQ-01 | `zuraffa_ci` / `zuraffa_ci.dart` | Version, Engine Identity & Tuning | `packageName`, `packageVersion`, `engineVersionLine`, `optimalParallelism` (+ `freeDiskMb`, `parseDurationSeconds`, `totalMemoryBytes`) | Version line matches `pubspec.yaml`; parallelism respects core/memory/concurrency caps | PASS |
| REQ-02 | `zuraffa_ci` / `zuraffa_ci.dart` | Workflow Model & Expression Context | `CiStep`, `CiJob`, `CiWorkflow`, `CiConfigError`, `UnsupportedExpression`, `ExpressionContext` (+ `evaluateCondition`) | Expressions expand deterministically; unsupported refs throw `UnsupportedExpression` | PASS |
| REQ-03 | `zuraffa_ci` / `zuraffa_ci.dart` | Workflow Loading & Plan Expansion | `WorkflowLoader`, `PlanBuilder`, `WorkflowPlan`, `PlannedJob`, `MutationScope`, `mutationScopeOf` | Local reusable workflow & matrix expansion works; local full mutation scope classified accurately | PASS |
| REQ-04 | `zuraffa_ci` / `zuraffa_ci.dart` | Secrets Resolution & Output Masking | `SecretMasker`, `resolveSecrets` | Masks raw, base64, URL-encoded, and per-line secret forms without leaking plaintext | PASS |
| REQ-05 | `zuraffa_ci` / `zuraffa_ci.dart` | Job Execution, Artifacts & Cleanup | `LocalCiRunner`, `JobResult`, `StepResult`, `LocalArtifactStore`, `CleanupRegistry`, `JobWorkspace`, `JobWorktrees` | Runs temp workflow steps, stores/restores artifacts, tracks worktrees & cleans up deterministically | PASS |
| REQ-06 | `zuraffa_ci` / `zuraffa_ci.dart` | Progress Events & Reporting | `ProgressKind`, `ProgressEvent`, `RunProgress`, `renderPlan`, `renderResults`, `renderJson`, `formatSeconds`, `renderScopeNotice` | JSON report parses cleanly with `engine` field; human plan/results/scope notice match verdicts | PASS |
| REQ-07 | `zuraffa_ci` / `zuraffa_ci.dart` | Coverage — LCOV Parsing & Model | `LcovLine`, `LcovRecord`, `LcovFormatException`, `LcovReport`, `FileCoverage` | Parses valid lcov with line hit counts; rejects malformed records with `LcovFormatException` | PASS |
| REQ-08 | `zuraffa_ci` / `zuraffa_ci.dart` | Coverage — Exemptions & Command | `CoverageCommand`, `ExemptRange`, `ExemptionException`, `ExemptionPolicy`, `maskNonCode` | Masks comments/strings before `^\$` matching; rejects unbounded ranges; runs temp package coverage | PASS |
| REQ-09 | `zuraffa_ci` / `zuraffa_ci.dart` | Janitor — Runs, Client & Transport | `WorkflowRun`, `isoSeconds`, `GitHubRequest`, `GitHubReply`, `GitHubTransport`, `HttpGitHubTransport`, `RateSnapshot`, `RateFloorReached`, `TransportFailure`, `GitHubFailure`, `GitHubClient`, `resolveGithubToken` | Parses workflow runs, stops at rate floor, exercises loopback `HttpGitHubTransport` & token errors | PASS |
| REQ-10 | `zuraffa_ci` / `zuraffa_ci.dart` | Janitor — Planner, Executor, Reports & Command | `JanitorActionKind`, `JanitorAction`, `JanitorRepoPlan`, `JanitorPlan`, `planJanitor`, `forEachBounded`, `executeJanitorPlan`, `JanitorFailure`, `RepoOutcome`, `JanitorOutcome`, `renderJanitorPlan`, `renderJanitorSummary`, `renderJanitorJson`, `JanitorCommand` | Cancels only superseded same-workflow runs, deletes completed runs past age while keeping head, renders JSON | PASS |
| REQ-11 | `zuraffa_ci` / `zuraffa_ci.dart` | Git Hooks Management | `HookDefinition`, `HooksCommand` | Installs/status/uninstalls managed hooks honoring sentinel lines; never overwrites foreign hook without `--force` | WORKAROUND(#270) |
| REQ-12 | `zuraffa_ci` / `zuraffa_ci.dart` | Proof Gate & Allowlist | `ProofAllowlist`, `ExitProtocol`, `ProofCheck`, `ProofResult`, `ProofCheckCommand` | Validates allowlist entries (reason+issue+expires); maps `zfa` exit codes cleanly via `ExitProtocol` | WORKAROUND(#271) |
| REQ-13 | `zuraffa_ci` / `zuraffa_ci.dart` | Manifest Check & File Length Check | `ManifestCheck`, `ManifestViolation`, `FileLengthCheck`, `FileLengthKind`, `FileLengthIssue`, `FileLengthReport` | Catches dual-host/override violations offline; enforces ratchet allowlist (over-baseline, stale, shrunk) | PASS |
| REQ-14 | `zuraffa_ci` / `zuraffa_ci.dart` | Publish Check & Init Scaffolding | `PublishCheck`, `ZciInit` | Probes loopback registry for publish-check; scaffolds pinned caller workflow & rejects moving-branch/unpinned init | PASS |
| REQ-15 | `zuraffa_ci` / `zuraffa_ci.dart` | Workspace Orchestration & App Gate | `WorkspacePackage`, `WorkspaceCommand`, `ProcessStep`, `StreamingProcessStep`, `AppGateStep`, `AppGate` | Discovers workspace packages and runs step callbacks; `AppGate` stops on first failing step and honors `--skip` | PASS |
| REQ-16 | `zuraffa_ci` / `zuraffa_ci.dart` | API Golden Diff & Normalization | `ApiGoldenCommand`, `normalizeApiGolden`, `apiGoldenDiff` | Drops `environment:`/`dependencies:` blocks & normalizes version pins; still catches renamed/removed declarations | PASS |
| REQ-17 | `zuraffa_ci` / `zuraffa_ci.dart` | Dispatcher & CLI Subprocesses (`zci`, `local_ci`) | `runLocalCi`, `bin/zci.dart`, `bin/local_ci.dart` | Programmatic `runLocalCi` + subprocess invocations of both `zci` and `local_ci` in temp git fixture repos | WORKAROUND(#273) |
| REQ-18 | `zuraffa_ci` / `bin/api_summary.dart` | Vendored `api_summary` CLI Subprocess | `bin/api_summary.dart` (`--write`, `--check`, `--output`, `--format`, `--omit-constant-values`, `--omit-dependency-constraints`, `--help`) | Generates & checks `api.txt`/`api.json`/`api.yaml` offline on a temp Dart package; detects drift (exit `1`) and bad args (exit `64`) | PASS |

### REQ-01: Version, Engine Identity & Tuning

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `packageName`, `packageVersion`, `engineVersionLine`, `optimalParallelism` (plus extra exported helpers `freeDiskMb`, `parseDurationSeconds`, `totalMemoryBytes`)
- **Scenario to Implement**: Assert the engine identity constants match `../pubspec.yaml` (`zuraffa_ci` and `1.5.10`), compute `optimalParallelism` across explicit core counts, memory ceilings, and `testConcurrency` dividers (including edge cases where cores=1 or memory is tight), and parse durations (`5m`, `30s`, invalid strings) and inspect disk/memory probes.
- **Assertions Required**:
  - `packageName == 'zuraffa_ci'` and `packageVersion` matches `../pubspec.yaml` version.
  - `engineVersionLine` includes both `packageName` and `packageVersion`.
  - `optimalParallelism(cores: 12, memoryBytes: 16 * 1024 * 1024 * 1024, testConcurrency: 2)` returns a value bounded by `(cores - 1) ~/ 2` and memory budget, and `optimalParallelism(cores: 1, memoryBytes: 1)` never returns `< 1`.
  - `parseDurationSeconds('5m') == 300`, `freeDiskMb(tempDir.path)` returns a positive int or null gracefully, and `totalMemoryBytes()` returns a positive int or null gracefully.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Verify `packageVersion` constant has not drifted from `pubspec.yaml` (`1.5.10`).
  - Probe `optimalParallelism(testConcurrency: 0)` to ensure it clamps to `1` instead of throwing integer division by zero.
  - Probe `parseDurationSeconds` on malformed input to confirm it fails cleanly rather than returning `0`.

### REQ-02: Workflow Model & Expression Context

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `CiStep`, `CiJob`, `CiWorkflow`, `CiConfigError`, `UnsupportedExpression`, `ExpressionContext` (plus extra exported helper `evaluateCondition`)
- **Scenario to Implement**: Construct `CiStep`, `CiJob`, and `CiWorkflow` objects mirroring a matrix CI workflow with `env`, `secrets`, `inputs`, `vars`, `needsOutputs`, and `stepsOutputs`, instantiate `ExpressionContext` rooted in a temp directory, expand expressions and evaluate `if:` conditions (`true`, `false`, comparisons, secret presence), and trigger both `UnsupportedExpression` and `CiConfigError`.
- **Assertions Required**:
  - `ExpressionContext` expands known `matrix.*`, `env.*`, `secrets.*`, `inputs.*`, `vars.*`, `github.event_name`, and `needs.*.outputs.*` expressions accurately.
  - Referring to an unknown expression context throws `UnsupportedExpression` rather than silently expanding to `''`.
  - `evaluateCondition` evaluates boolean `if:` conditions consistently for truthy, falsy, and secret-gated steps.
  - `CiConfigError` preserves its diagnostic message when thrown on invalid configuration.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe an unset `secrets.MISSING` reference to confirm it resolves to `''` rather than throwing `UnsupportedExpression`.
  - Probe unsupported `github.event.pull_request.unknown_field` expressions to verify strict failure instead of silent empty string.

### REQ-03: Workflow Loading & Plan Expansion

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `WorkflowLoader`, `PlanBuilder`, `WorkflowPlan`, `PlannedJob`, `MutationScope`, `mutationScopeOf`
- **Scenario to Implement**: Write a temp git repository containing `.github/workflows/ci.yml` with matrix `include`/`exclude`, `needs:` dependencies, a local reusable workflow (`uses: ./.github/workflows/reusable.yml`), and a job running a full-scope vs `--changed-only` mutation command. Load via `WorkflowLoader`, expand via `PlanBuilder` into `WorkflowPlan`/`PlannedJob`, and inspect `mutationScopeOf` for `MutationScope` classification.
- **Assertions Required**:
  - `WorkflowLoader` parses the workflow YAML and local reusable workflow without network access.
  - `PlanBuilder` expands matrix combinations, applies `exclude`, preserves `needs:` ordering, and inlines reusable workflow jobs.
  - `mutationScopeOf` distinguishes full-scope mutation commands from changed-slice commands (`--changed-only`, `--changed-since`) and non-mutation commands.
  - A workflow cycle or nesting depth `> 5` raises `CiConfigError` instead of recursing infinitely.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe caller `secrets:` isolation (no `secrets:` passed must not leak parent secrets into callee).
  - Probe a remote `uses: owner/repo/.github/workflows/missing.yml@sha` reference offline to confirm it surfaces cleanly as a skipped job rather than crashing the loader.

### REQ-04: Secrets Resolution & Output Masking

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `SecretMasker`, `resolveSecrets`
- **Scenario to Implement**: Resolve secrets from a synthetic environment map combining `LOCAL_CI_SECRET_API_TOKEN` and a JSON `LOCAL_CI_SECRETS` map (including a multi-line secret and a URL/base64-sensitive token), then pass output containing raw, base64-encoded, URL-encoded, and line-split occurrences through `SecretMasker`.
- **Assertions Required**:
  - `resolveSecrets` extracts both `LOCAL_CI_SECRET_*` keys and `LOCAL_CI_SECRETS` JSON entries deterministically.
  - `SecretMasker` redacts the raw value, its base64 encoding, its URL encoding, and each individual line of a multi-line secret.
  - Non-secret text surrounding a masked secret remains intact.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe malformed `LOCAL_CI_SECRETS` JSON to confirm it fails cleanly with a typed config error (`CiConfigError` / `FormatException`) rather than swallowing secrets.
  - Probe empty/whitespace-only secret values to confirm `SecretMasker` does not replace every empty boundary with `***`.

### REQ-05: Job Execution, Artifacts & Cleanup

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `LocalCiRunner`, `JobResult`, `StepResult`, `LocalArtifactStore`, `CleanupRegistry`, `JobWorkspace`, `JobWorktrees`
- **Scenario to Implement**: Create a temp git repo with an initial commit, execute a multi-step passing workflow AND a failing workflow (plus a step emitting a `LOCAL_CI_SECRET_*` token and an `actions/upload-artifact` + `download-artifact` pair) using `LocalCiRunner` backed by `LocalArtifactStore`. Also test `JobWorkspace`/`JobWorktrees` creation and teardown, and register/run a cleanup callback in `CleanupRegistry`.
- **Assertions Required**:
  - `LocalCiRunner` produces `JobResult` and `StepResult` entries with accurate exit codes, timings, and secret-masked output.
  - A failing step halts subsequent dependent steps cleanly and records the failure verdict.
  - `LocalArtifactStore` persists and restores uploaded artifact files across steps inside the temp root.
  - `JobWorktrees` creates an isolated git worktree (`JobWorkspace`) at `HEAD` and cleanly removes it on dispose.
  - `CleanupRegistry` executes registered cleanup hooks deterministically without leaving stale subscriptions open.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe parallel worktree creation on a dirty/uncommitted temp repo to confirm it fails loudly rather than silently testing stale `HEAD`.
  - Probe `LocalCiRunner` with an idle/destructive cache command (`flutter clean`) to verify `SKIPPED-DESTRUCTIVE-CACHE-CMD` behavior without `--allow-clean`.

### REQ-06: Progress Events & Reporting

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `ProgressKind`, `ProgressEvent`, `RunProgress`, `renderPlan`, `renderResults`, `renderJson`, `formatSeconds`, `renderScopeNotice`
- **Scenario to Implement**: Record lifecycle `ProgressEvent`s across all `ProgressKind` values into a `RunProgress` file in a temp directory, then render the `WorkflowPlan` and `List<JobResult>` using `renderPlan`, `renderResults`, `renderJson`, `formatSeconds`, and `renderScopeNotice` (for both local changed-scope and full-scope refusal notices).
- **Assertions Required**:
  - `RunProgress` writes valid readable progress JSON reflecting job/step transitions and `ProgressKind` values.
  - `renderJson` outputs valid JSON containing `engine` matching `packageVersion` and accurate per-job verdicts.
  - `renderPlan`, `renderResults`, and `renderScopeNotice` return non-empty, deterministic human-readable text naming job IDs and durations.
  - `formatSeconds` formats sub-minute, minute, and multi-minute durations consistently.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Verify `renderJson` handles empty notes and off-platform/hung verdicts without omitting verdict fields.
  - Confirm `RunProgress` leaves no temporary `.tmp` sidecar files behind after atomic writes.

### REQ-07: Coverage — LCOV Parsing & Model

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `LcovLine`, `LcovRecord`, `LcovFormatException`, `LcovReport`, `FileCoverage`
- **Scenario to Implement**: Parse a multi-file lcov string containing `SF:`, `DA:` (both hit and zero-hit lines), and `end_of_record` entries into `LcovReport`, inspect `FileCoverage`, `LcovRecord`, and `LcovLine` hit counts and coverage percentages, and parse invalid/malformed lcov inputs to trigger `LcovFormatException`.
- **Assertions Required**:
  - `LcovReport` computes exact covered/total lines and uncovered line lists per `FileCoverage`.
  - Duplicate `DA:` entries or multiple records for the same file aggregate deterministically.
  - Malformed `DA:` lines (non-integer line/hit counts) throw `LcovFormatException`.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe an empty lcov string and confirm it parses to an empty `LcovReport` without crashing.
  - Probe absolute vs relative `SF:` paths containing repo-root prefixes to verify accurate package-scoped filtering.

### REQ-08: Coverage — Exemptions & Command

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `CoverageCommand`, `ExemptRange`, `ExemptionException`, `ExemptionPolicy`, `maskNonCode`
- **Scenario to Implement**: Run `maskNonCode` on Dart source containing `$` inside doc comments and string literals alongside a `$`-prefixed Zorphy-style declaration class, apply `ExemptionPolicy` with default `^\$` pattern to verify `ExemptRange` boundaries, trigger `ExemptionException` on malformed/unbounded input, and execute `CoverageCommand` against a tiny temp Dart package (both 100% covered pass and missing-coverage fail cases).
- **Assertions Required**:
  - `maskNonCode` masks comments and strings so a `$` inside documentation or quotes never triggers an exemption.
  - `ExemptionPolicy` returns accurate `ExemptRange` spans for `^\$` declarations and throws `ExemptionException` on invalid regex or unbounded declarations.
  - `CoverageCommand` exits `0` on a 100% covered temp package, exits `1` when an uncovered line exists, exits `2` on conflicting `--runner`/`--sdk` flags, and leaves the temp package tree byte-identical afterwards.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Verify `CoverageCommand` detects an unimported `lib/` file via its temp bootstrap rather than passing vacuously.
  - Probe `--runner dart --sdk flutter` conflict to verify exit code `2`.

### REQ-09: Janitor — Runs, Client & Transport

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `WorkflowRun`, `isoSeconds`, `GitHubRequest`, `GitHubReply`, `GitHubTransport`, `HttpGitHubTransport`, `RateSnapshot`, `RateFloorReached`, `TransportFailure`, `GitHubFailure`, `GitHubClient`, `resolveGithubToken`
- **Scenario to Implement**: Construct `WorkflowRun` records and format timestamps with `isoSeconds`. Implement an in-memory `GitHubTransport` returning paginated `GitHubReply` responses with `RateSnapshot` headers and drive `GitHubClient` through normal listing, `RateFloorReached` stop, `TransportFailure`, and `GitHubFailure` (non-2xx). Spin up a loopback `HttpServer` to exercise the real `HttpGitHubTransport` with `GitHubRequest`. Test `resolveGithubToken` with an explicit env map containing `GITHUB_TOKEN` and an empty map.
- **Assertions Required**:
  - `isoSeconds` outputs UTC ISO-8601 timestamps truncated to seconds with `Z`.
  - `GitHubClient` parses paginated `WorkflowRun` lists and throws `RateFloorReached` once remaining quota hits the floor.
  - `HttpGitHubTransport` completes a real loopback HTTP GET/POST/DELETE round trip and reports `RateSnapshot` accurately.
  - `TransportFailure` and `GitHubFailure` surface clear status/context messages without swallowing errors.
  - `resolveGithubToken` returns `GITHUB_TOKEN` when present and handles missing tokens deterministically.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe HTTP 429/403 rate-limit replies carrying `retry-after` headers to confirm backoff caps cleanly (no hang or raw exception).
  - Probe malformed `X-RateLimit-Remaining` header values in `RateSnapshot`.

### REQ-10: Janitor — Planner, Executor, Reports & Command

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `JanitorActionKind`, `JanitorAction`, `JanitorRepoPlan`, `JanitorPlan`, `planJanitor`, `forEachBounded`, `executeJanitorPlan`, `JanitorFailure`, `RepoOutcome`, `JanitorOutcome`, `renderJanitorPlan`, `renderJanitorSummary`, `renderJanitorJson`, `JanitorCommand`
- **Scenario to Implement**: Build synthetic `WorkflowRun` histories across two repos including: (a) two active runs of the same workflow on one branch (older cancelled, newer kept), (b) an active run of a *different* workflow on the same branch (must NOT be cancelled), (c) completed runs older than 30 days (head kept, older deleted). Plan via `planJanitor`, execute via `executeJanitorPlan` (with one simulated failure producing `JanitorFailure` in `RepoOutcome`/`JanitorOutcome`) and verify `forEachBounded` concurrency limit. Render output with `renderJanitorPlan`, `renderJanitorSummary`, and `renderJanitorJson`, and invoke `JanitorCommand` with `--dry-run`, missing `--yes` (exit `2`), and `--yes --json` against the fake transport.
- **Assertions Required**:
  - `planJanitor` marks only same-workflow superseded runs as `JanitorActionKind.cancel` and never cancels/deletes the newest run of a branch.
  - `forEachBounded` processes all items without exceeding the configured concurrency cap.
  - `executeJanitorPlan` orders cancellations before deletions and records failures as `JanitorFailure` entries inside `RepoOutcome`/`JanitorOutcome`.
  - `renderJanitorJson` outputs valid JSON containing `cancelled`, `deleted`, `kept`, `failed`, `repos`, and `rateLimit`.
  - `JanitorCommand` exits `2` when run without `--yes` (outside `--dry-run`) and `0` on clean `--dry-run` / `--yes` plan.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe a branch whose newest completed run is older than `--older-than` to confirm it is still kept.
  - Probe `--cap 0` / negative `--older-than` values on `JanitorCommand` to verify exit code `2`.

### REQ-11: Git Hooks Management

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `HookDefinition`, `HooksCommand`
- **Scenario to Implement**: In a temp `git init` repository, exercise `HooksCommand` across `install`, `status`, and `uninstall`, inspecting `HookDefinition` metadata. Write a foreign `pre-commit` hook lacking the zci sentinel line, verify `status` reports `foreign`, verify `install` refuses to overwrite it without `--force`, verify `uninstall` refuses to delete it, and verify `--force` replaces it cleanly.
- **Assertions Required**:
  - `HooksCommand` resolves the real hooks directory via `git rev-parse --git-path hooks` (verify with a custom `core.hooksPath` too).
  - Managed hooks include the sentinel line and are marked executable.
  - Foreign hooks are preserved during `install` (without `--force`) and `uninstall`.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe `core.hooksPath` pointing to a relative subdirectory to ensure hooks land there and not inside `.git/hooks`.
  - Probe `HooksCommand` outside a git repository to confirm clean exit `2`.

### REQ-12: Proof Gate & Allowlist

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `ProofAllowlist`, `ExitProtocol`, `ProofCheck`, `ProofResult`, `ProofCheckCommand`
- **Scenario to Implement**: Exercise `ProofAllowlist` validation against both a valid `.zfa/proof_allowlist.json` fixture (with `reason`, `issue`, `expires`) and an invalid/expired/missing-field fixture. Inspect `ExitProtocol` mappings. Run `ProofCheck` and `ProofCheckCommand` against a temp repo (both with a fake `zfa` script returning `0` and `1` with JSON output, and with `--app .`).
- **Assertions Required**:
  - `ProofAllowlist` accepts valid entries and rejects entries missing `reason`, `issue`, or `expires`, or past expiry.
  - `ExitProtocol` distinguishes pass, failure, and protocol skew/conflict consistently.
  - `ProofCheck` returns a `ProofResult` whose `passesJob` and `summary` reflect both the `zfa` exit status and allowlist validation.
  - `ProofCheckCommand` exits `0` on pass, `1` on finding/invalid allowlist, and `2` on invalid flags.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe an allowlist JSON containing malformed syntax to verify it fails closed (exit `1`) instead of ignoring the file.
  - Probe `--help` on `ProofCheckCommand` to verify exit `0`.

### REQ-13: Manifest Check & File Length Check

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `ManifestCheck`, `ManifestViolation`, `FileLengthCheck`, `FileLengthKind`, `FileLengthIssue`, `FileLengthReport`
- **Scenario to Implement**:
  - Build temp package trees exercising `ManifestCheck` across `kernel`, `ecosystem-dart`, `federated-plugin`, and `app` profiles (including offline `--registry` YAML fixture): verify clean pass AND trigger `ManifestViolation` cases (committed `dependency_overrides`, `dual-host-drift`, `reverse-registry-leakage`, legacy v7 dep in `app` profile, missing endorsement in `federated-plugin`).
  - Build temp Dart source trees exercising `FileLengthCheck` with generated exclusions (`*.zorphy.dart`, `*.g.dart`), a ratchet allowlist with clean, stale, shrunk (`<= maxLines`), and over-baseline entries, inspecting `FileLengthReport`, `FileLengthIssue`, and `FileLengthKind`.
- **Assertions Required**:
  - `ManifestCheck` detects each seeded rule violation and passes cleanly on a compliant fixture; untracked `pubspec_overrides.yaml` is ignored while tracked `pubspec_overrides.yaml` is checked.
  - `FileLengthCheck` enforces POSIX `wc -l` newline semantics (file without trailing newline counts one fewer line than visual lines).
  - `FileLengthCheck` reports all applicable `FileLengthKind` values (over-ceiling, stale allowlist, shrunk allowlist, over-baseline) and sorts output deterministically with repo-relative paths.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe `FileLengthCheck` on a root matching zero non-excluded `.dart` files to verify it fails closed (exit `2`) rather than silently passing.
  - Probe `FileLengthCheck` with `--max-lines 0` to verify config error handling.

### REQ-14: Publish Check & Init Scaffolding

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `PublishCheck`, `ZciInit`
- **Scenario to Implement**:
  - Start a loopback `HttpServer` mimicking `/api/packages/<name>` JSON responses (published version present vs 404 vs HTTP 500 error) and run `PublishCheck` offline against it, verifying pass, missing version, and unreadable server cases.
  - Run `ZciInit` in a temp directory for `kernel` and `app` profiles with `--ref <40-hex-sha>` (plus `--dry-run`, `--mutation --mutation-ref <sha>`, and refusing overwrite without `--force`), and assert generated `.github/workflows/ci.yml`, `scripts/local_ci.sh`, `scripts/zci_engine.sh`, and `hooks/` files.
- **Assertions Required**:
  - `PublishCheck` reports success when the version is served on the loopback registry and fails when absent or unreachable.
  - `ZciInit` refuses invocation without `--ref` (no moving-branch default), refuses `--mutation` without `--mutation-ref`, refuses overwriting existing files without `--force`, and scaffolds `pull_request` + default-branch `push` triggers with `cancel-in-progress: true`.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe `ZciInit` with `--dry-run` to ensure zero files are written to disk.
  - Probe `ZciInit` with `--mutation` and no `--mutation-ref` to ensure it fails closed before writing partial files.

### REQ-15: Workspace Orchestration & App Gate

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `WorkspacePackage`, `WorkspaceCommand`, `ProcessStep`, `StreamingProcessStep`, `AppGateStep`, `AppGate`
- **Scenario to Implement**: Create a temp workspace with two minimal pure-Dart packages under `packages/pkg_a` and `packages/pkg_b`, exercise `WorkspacePackage` and `WorkspaceCommand` with injected fake `ProcessStep` / `StreamingProcessStep` callbacks for `format`, `analyze`, `test`, `all`, and `pub-get` (capturing package order and parallel execution), and run `AppGate` with injected step callbacks representing `AppGateStep` entries (testing full pass, early stop on first failure, and `--skip`).
- **Assertions Required**:
  - `WorkspaceCommand` discovers both `packages/*` members and passes correct working directories and args to `ProcessStep` / `StreamingProcessStep`.
  - `WorkspaceCommand` propagates a non-zero exit code from a failing package.
  - `AppGate` runs `AppGateStep` entries in deterministic order, halts immediately on first failing step, and skips named steps without running them.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe `WorkspaceCommand` matching zero packages to verify it fails closed (exit `2`) rather than reporting green.
  - Probe `AppGate` with an unknown `--skip` step name to confirm strict validation.

### REQ-16: API Golden Diff & Normalization

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `ApiGoldenCommand`, `normalizeApiGolden`, `apiGoldenDiff`
- **Scenario to Implement**: Run `normalizeApiGolden` on two golden texts whose only difference is `environment:`/`dependencies:` blocks and ` (^3.9.1)` vs ` (^3.10.0)` annotations, confirm `apiGoldenDiff` reports empty diff after normalization and non-empty diff before normalization (`--strict`). Introduce a renamed/removed public declaration and confirm `apiGoldenDiff` isolates the `-`/`+` lines. Run `ApiGoldenCommand` with `write`, `check`, and `check --strict` on a temp Dart package.
- **Assertions Required**:
  - `normalizeApiGolden` strips `environment:`/`dependencies:` blocks and normalizes ` (^<version>)` pins to a single placeholder.
  - `apiGoldenDiff` ignores version-only churn on normalized text but catches removed/renamed/retyped symbols.
  - `ApiGoldenCommand` exits `0` on matching golden, `1` on drift (or version drift under `--strict`), and `2` on invalid arguments.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe `ApiGoldenCommand check` with `--allow-non-public-types` to verify it is rejected as an unsupported option (per README contract).
  - Probe a golden lacking an `environment:` block to ensure `normalizeApiGolden` preserves declarations intact.

### REQ-17: Dispatcher & CLI Subprocesses (`zci`, `local_ci`)

- **Package & Barrel(s)**: `zuraffa_ci` — `package:zuraffa_ci/zuraffa_ci.dart`, `bin/zci.dart`, `bin/local_ci.dart`
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `runLocalCi`, `bin/zci.dart` (`zci`), `bin/local_ci.dart` (`local_ci`)
- **Scenario to Implement**: Call `runLocalCi` programmatically with `['version']`, `['version', '--satisfies', '^1.0.0']`, and `['version', '--satisfies', '^99.0.0']`. Then spawn BOTH `dart ../bin/zci.dart` and `dart ../bin/local_ci.dart` as subprocesses inside a temp git fixture repository (with a tiny passing `.github/workflows/ci.yml` and a minimal Dart file) exercising: `--version`, `--list`, `--dry-run`, `--json`, `file-length-check`, `manifest-check --profile ecosystem-dart`, `init --dry-run --profile kernel --ref <sha>`, `api-golden write/check`, `release-audit --root <temp> --no-fetch`, and invalid usage (exit `2`).
- **Assertions Required**:
  - Both `bin/zci.dart` and `bin/local_ci.dart` share identical version output and exit codes (`0` pass, `1` unsatisfied version / failing check, `2` usage error).
  - Running `local_ci --json` in the temp git repo produces valid JSON with `"engine": "1.5.10"` (matching `pubspec.yaml`) and job verdict `PASS`.
  - Setting `ZCI_MIN_VERSION=99.0.0` causes the CLI to refuse execution with exit `2` and name the activation remedy.
  - Passing an unrequested full-scope mutation workflow in local mode is refused before executing.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Verify `pubspec.yaml` executable mapping (`zci: local_ci`, `local_ci: local_ci`) stays aligned with `bin/zci.dart` calling `runLocalCi`.
  - Verify CLI exits immediately after finishing (no leaked `CleanupRegistry` signal subscription keeping the Dart event loop alive).

### REQ-18: Vendored `api_summary` CLI Subprocess

- **Package & Barrel(s)**: `zuraffa_ci` — `bin/api_summary.dart` (`api_summary`)
- **Target Example File(s)**: `example/bin/zuraffa_ci_example.dart`
- **Public Surface Covered**: `bin/api_summary.dart` (`api_summary`)
- **Scenario to Implement**: Create a minimal temp Dart package with `pubspec.yaml`, `lib/sample.dart` (exporting a constant, a class, and a function), and run `dart ../bin/api_summary.dart` as a subprocess offline testing: `--help`, `--write`, `--check` (pass), mutating `lib/sample.dart` and running `--check` (drift -> exit `1`), `--output <file> --format json`, `--format yaml`, `--omit-constant-values`, `--omit-dependency-constraints`, and mutually exclusive flag errors (`--write --check` -> exit `64`).
- **Assertions Required**:
  - `--help` exits `0` and prints usage.
  - `--write` creates `api.txt` and `--check` exits `0`; adding a public method causes `--check` to exit `1`.
  - `--output` writes valid JSON/YAML summaries for `--format json` and `--format yaml`.
  - `--write --check`, positional args, and `--allow-non-public-types` without `--check` all exit `64`.
- **Battle-Test Probes (Likely Real Gaps)**:
  - Probe `api_summary --omit-constant-values` to confirm constant values are omitted from generated output without breaking `--check` syntax.
  - Note: confirm `api_summary` runs cleanly without network access inside the temp fixture (using `package_config.json` resolved offline).

## 5. Public API Coverage Accounting

Per-package, per-barrel accounting proving 100% coverage of the scanner's public surface (`94 / 94` primary symbols + all 3 CLI executables).

| Package | Barrel / Entrypoint | Total Symbols | Primary Symbols | Zorphy Companions (Parents) | Covered by REQs | Unaccounted |
| ------- | ------------------- | ------------- | --------------- | --------------------------- | --------------- | ----------- |
| `zuraffa_ci` | `zuraffa_ci.dart` (`coverage`: 10) | 10 | 10 | 0 (0) | `REQ-07..REQ-08` | `0` |
| `zuraffa_ci` | `zuraffa_ci.dart` (`hooks`: 2) | 2 | 2 | 0 (0) | `REQ-11` | `0` |
| `zuraffa_ci` | `zuraffa_ci.dart` (`janitor`: 26) | 26 | 26 | 0 (0) | `REQ-09..REQ-10` | `0` |
| `zuraffa_ci` | `zuraffa_ci.dart` (`proof`: 5) | 5 | 5 | 0 (0) | `REQ-12` | `0` |
| `zuraffa_ci` | `zuraffa_ci.dart` (`runner`: 2) | 2 | 2 | 0 (0) | `REQ-05` | `0` |
| `zuraffa_ci` | `zuraffa_ci.dart` (`src`: 49) | 49 | 49 | 0 (0) | `REQ-01..REQ-06`, `REQ-13..REQ-17` | `0` |
| `zuraffa_ci` | **Barrel subtotal (`zuraffa_ci.dart`)** | **94** | **94** | **0 (0)** | `REQ-01..REQ-17` | **`0`** |
| `zuraffa_ci` | `bin/zci.dart` (`zci`), `bin/local_ci.dart` (`local_ci`) | 2 CLIs | 2 CLIs | 0 (0) | `REQ-17` | `0` |
| `zuraffa_ci` | `bin/api_summary.dart` (`api_summary`) | 1 CLI | 1 CLI | 0 (0) | `REQ-18` | `0` |

> **Scanner discrepancy note**: Inspecting `lib/zuraffa_ci.dart` directly shows 4 additional re-exported top-level functions (`evaluateCondition` from `src/expression.dart`; `freeDiskMb`, `parseDurationSeconds`, `totalMemoryBytes` from `src/tuning.dart`) not listed in the 94-symbol scan JSON. All 4 are additionally covered in `REQ-01` and `REQ-02`.

## 6. Gap & Workaround Log

Appended in real time by `package-example-build` whenever a real package or ecosystem misfire is discovered and filed via `/oracle-create-issue`.

| Req ID | Owning Repo | Misfire Summary | Issue (`/oracle-create-issue`) | Workaround / Status |
| ------ | ----------- | --------------- | ------------------------------ | ------------------- |
| REQ-11 | `arrrrny/zuraffa_ci` | `HooksCommand` (`install`, `uninstall`, `status`) returns exit `1` instead of `2` outside a git repository (diverging from `AGENTS.md` exit-code contract). | https://github.com/arrrrny/zuraffa_ci/issues/270 | `WORKAROUND(#270)` in `example/bin/src/req_07_12.dart`: accepts exit `1` until aligned with exit `2`. |
| REQ-12 | `arrrrny/zuraffa_ci` | `ProofAllowlist.read()` only checks non-empty string presence for `expires` and does not reject past/malformed dates. | https://github.com/arrrrny/zuraffa_ci/issues/271 | `WORKAROUND(#271)` in `example/bin/src/req_07_12.dart`: probes `expires: "2020-01-01"` and logs workaround when accepted. |
| REQ-17 | `arrrrny/zuraffa_ci` | `local_ci --json` writes runner narration (`▶ ci.yml :: quick`, step output) to `stdout` unless `--quiet` is also passed. | https://github.com/arrrrny/zuraffa_ci/issues/272 | FIXED in #274 (this PR) via `lib/src/cli.dart` (no narration or engine header on `--json`); the `req_13_18.dart` retry workaround was removed — it parses raw `--json` directly. |
| REQ-17 | `arrrrny/zuraffa_ci` | `ApiGoldenCommand` invokes `dart run api_summary` instead of the vendored `zuraffa_ci:api_summary` executable (`exit 255`: package not found). | https://github.com/arrrrny/zuraffa_ci/issues/273 | `WORKAROUND(#273)` in `example/bin/src/req_13_18.dart`: probes `zci api-golden write`, then runs `ApiGoldenCommand` forwarding `api_summary` to the compiled vendored binary. |
