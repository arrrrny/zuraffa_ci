## 1.5.16

### Added

- `zci zorphy regen` (#436): regenerate a package's `*.zorphy.dart` classes by
  running `dart run build_runner build` in the package directory.
  `--delete-conflicting-outputs` defaults on (`--no-delete-conflicting-outputs`
  disables), `--package-path` selects the package (default: the current
  directory), `--dry-run` prints the command without running it, and a missing
  `pubspec.yaml` or `build.yaml` is a usage error (exit `2`). A failing
  build_runner exits `1` with the output tail — a regen that did not run is
  never reported as done. This is the per-repo capability the fleet's
  publish-prep zorphy class regeneration (the train script's `regen_zorphy`)
  calls per consumer repo.

### Fixed

- `scripts/release.sh`: make the production non-interactive publish decision
  explicit (`--force`/`--yes`, `CI`, `PUB_NONINTERACTIVE=1`, or non-TTY stdin)
  so TTY-allocating harnesses no longer hang at the prompt (#434).
- `manifest-check`: allow `zuraffa_browser_agent` as a dual-host package
  (#438).

### Changed

- `PUBLISH.md`: fold `example/` lock refresh into release-prep step 1 (#432).
- Tooling train dev dependencies updated: `zuraffa_mutation_gate: ^0.20.7`,
  `zuraffa_mutation_test: ^2.0.13`.

## 1.5.15

### Added

- `zci deps check|latest`: the fleet's follow-latest dependency gate (#429). A caret over a dev prerelease admits every later `dev.N`, so a consumer's stale `zuraffa_core: ^8.0.0-dev.51` resolves to whatever kernel published last on a fresh checkout. `check` holds every `zuraffa` / `zuraffa_*` caret in `pubspec.yaml` against the registry's latest (`--registry`, default pub.dev or `PUB_HOSTED_URL`; exit `0` current, `1` naming each `package current -> latest`, `2` usage or registry error); `latest` rewrites the stale carets there idempotently, preserving comments and key order, and reports a hand pin (`8.0.0-dev.72`, a range, a path) instead of overriding it. A dev-line caret never follows a stable or another prerelease line. `--package`, `--dry-run` and `--json` are shared by both modes.
- `reusable-dart.yml` input `enforce-latest` (default `false`): when `true`, the analyze job runs `zci deps check` after `dart pub get`, so a PR cannot merge carrying a stale fleet caret. Off keeps every existing caller byte-identical.

## 1.5.14

### Fixed

- `manifest-check` allows `flutter_test` in production dependencies for `zuraffa_flutter`: its testing barrel exports the flutter_test-backed widget driver from `lib/` (zuraffa_codegen#2001), so the ban stays for every other package (zuraffa_codegen#2079 tracks moving the backend out of `lib/`).

## 1.5.13

### Added

- `zci janitor` closed-PR/age cancel rules (`--max-age-hours`), 409/404 → skipped, and a daily full mutation sweep with reports (#330).
- `zci train` hardening: reject untracked files and publish from a clean checkout (#347), incremental `summary.tsv` persistence and local "already exists" handling (#345), worktree `.git`/declared-deps/scoped version rewrites in the plan (#343), post-publish commit ordering fixes (#348), and a bounded publish-check probe (#363).
- `zci init` validates refs/branches, makes scaffolds executable and fixes pre-commit/pre-push hooks (#370); `zci init` callers keep one latest-run concurrency group.
- Runner/step semantics: `GITHUB_STEP_SUMMARY`, hyphenated heredocs, `step.env` and local composite actions (#356), runner scheduling correctness (#366), `expression_condition` precedence and coercions (#349), ternary/nested expression expansion (#344), `--merge-with` run root and numeric idle-minute validation (#381), restart-safe `CleanupRegistry` (#371).
- `zci sweep-progress` anchors `shard-out-N`, passes `-ww` to `ps`, exits 0 on `--help` (#355, #396); `zci run` hardens command progress and JSON-without-status (#372), CPU is judged across the silence window (#352); `zci proof-check` keeps stdout pure JSON (#358); exported the train, status, sweep_progress and command_progress public APIs (#384); `mutationScopeOf` treats a package-name mention as a full sweep (#385); codegen pin bumped to 8.0.0-dev.70 (#378).

### Fixed

- Secrets and workflow loading: nested reusable workflows no longer inherit outer secrets (#340); malformed `LOCAL_CI_SECRETS` JSON fails closed (#350); reusable workflows decode UTF-8, reject traversal and bound fetches (#374); symlink-safe containment for local workflows, composite actions and working directories (#341, #353); `local_ci` honors `if-no-files-found` in artifact staging (#290).
- Exit codes and gates: a real blocking failure outranks a hung job (#351); `app-gate` validates `--coverage-min`, forwards the make-cache dir and preserves coverage exits (#359); `script_guard` distinguishes `<<` arithmetic from heredocs and caps chained test segments (#375); coverage reuse key covers OS/SDK/config/fixtures (#357); `zci file-length-check` accepts configurable roots (#346).
- Manifest/release checks: `manifest-check` strips comments before banned symbols (#277), exempts zuraffa umbrella deps (#286), resolves locks per check and fails closed on bare-null registry probes (#362); `release-audit` checks fetch status, recognizes worktrees, audits federated members and fixes the untagged HEAD fallback (#395); `zci api-golden` normalizes non-caret constraints, handles corrupt `package_config.json`, rejects extra positionals and preserves blank separators (#373).
- CI timeouts raised: analyze/test 30 → 60 (#288), `ci.yml` test 20 → 35 (#391); refreshed the example lock to 1.5.12 (#291) and regenerated `api.txt` (#284); split `train/io.dart` and `release_audit.dart` into parts (#394, #379).

### Changed

- `zci train` publishes from a clean checkout and records summary rows as they complete (#345, #347); `zci janitor` isolates per-request transport and honors `GH_TOKEN` (#364), and never auto-cancels active tag/release/deploy runs (#342).
- CI: cancel PR runs on close and key concurrency by PR number (#330).

## 1.5.12

### Added

- `#271` — `ProofAllowlist` rejects expired/invalid `expires` values.
- `#273` — the vendored `zuraffa_ci:api_summary` is invoked from `api-golden`.
- An offline self-verifying example covering `EXAMPLE_PLAN.md`.

### Fixed

- `#265` — root-package `proof.v2` self-headers resolve from the root `pubspec.yaml`.
- `#261` — red-fixture regression test for `zci run --log`.
- `#270` — `hooks`/`publish-check` outside a git repo exit 2 (usage error).
- `#272` — dropped the `--json --quiet` workaround; carries the CLI fix.
- Regenerated the `api.txt` golden for `ProofAllowlist.read`'s named param.
- Restored master green (format gate on `example/bin/src/req_13_18.dart`).
- Stabilized full-suite load flakes (#231).

### Changed

- `#272` — `local_ci`/`zci --json` emit a single JSON document on stdout.
- `#281` — removed the resolved `#270/#271/#273` example workarounds.

## 1.5.11

### Fixed

- `manifest_check` exempts `dualHostAllowedNames` (e.g. `zuraffa_browser_core`,
  hosted on https://pub.zuzu.dev) from the `zuzu-override-of-pubdev-package`
  rule (zuraffa_ci PR #234 / issue #233). Publishes the #234 exemption so
  `zuraffa_browser#1398` can clear its manifest-check registry violation.

## 1.5.10

### Fixed

- `api_summary` mixin flattening (zuraffa_ci PR #239): mixin-carried members
  are now emitted into the declaring class in the generated API surface, so a
  class like `HostWebViewAdapter` (103 members, not 12) survives
  `dart run zuraffa_ci:api_summary`. Published so zuraffa_webview#285 can
  refresh its `api.txt` golden faithfully instead of the lossy 12-member form.

## 1.5.9

### Changed

- Temporarily vendored `api_summary` under `lib/api_summary/` and
  `bin/api_summary.dart` (`dart run zuraffa_ci:api_summary`) carrying the
  [dart-lang/tools#3009](https://github.com/dart-lang/tools/pull/3009) fix for
  [dart-lang/tools#3008](https://github.com/dart-lang/tools/issues/3008)
  (library-private `extends`/`with`/`on` clauses and identity `typedef`
  aliases in primary-barrel checks) until upstream publishes.
- Upgraded `environment.sdk` to `^3.14.0`, updated `pubspec.lock`
  (`petitparser` 7.4.0, `xml` 7.4.0), applied Dart 3.14 initializing formals
  and formatting, and synced `lib/src/version.dart` with `pubspec.yaml`.
- Added direct `analyzer`, `cli_util`, `collection`, and `yaml_edit`
  dependencies required by the vendored `api_summary` copy.

## 1.5.8

### Changed

- Split the oversized `lib/src` files (`workspace_command.dart`,
  `command_progress.dart`, `step_executor.dart`, `status.dart`,
  `workflow_loader.dart`) into cohesive <=600-LOC part files and registered
  them in the mutation scope, weights and census (#203/#205/#209/#210/#211).
- Added the `file_length_check` (--max-lines 600) with its ratchet allowlist
  and wired it into the reusable workflows (#205).
- Removed the five accidental early returns in `train_runner_test.dart` and
  restored `analyze --fatal-infos` green (#201/#204).
- Dependency refresh: `zuraffa_mutation_gate` 0.19.0 and
  `zuraffa_mutation_test` 2.0.7.

## 1.5.7

### Changed

- Killed the mutation survivors across expression, sweep progress, the train
  runner, the GitHub janitor surface, artifacts, the coverage floor and the
  workspace, dropping the equivalent mutants instead of keeping them.

## 1.5.6

### Changed

- Dependency refresh: `zuraffa_mutation_gate` 0.18.7 and
  `zuraffa_mutation_test` 2.0.5.

## 1.5.5

### Changed

- Dependency refresh: `zuraffa_mutation_gate` 0.18.6 and
  `zuraffa_mutation_test` 2.0.4.

## 1.5.4

### Changed

- Dependency refresh: `zuraffa_mutation_gate` 0.18.5 and
  `zuraffa_mutation_test` 2.0.3.
- Train parsing reads a package's pubspec dependencies with `yaml`, and the
  1k-LOC runners are split into part modules (#194).

## 1.5.3

### Changed

- Dependency refresh: `args` 2.7.0, `http` 1.7.0, `path` 1.9.1, `pub_semver`
  2.2.1, `yaml` 3.1.4, `test` 1.34.0 and `zuraffa_mutation_gate` 0.18.4
  (`api_summary` 1.3.1, `lints` 6.1.0 and `zuraffa_mutation_test` 2.0.2 were
  already current).

## 1.5.2

- #182: the app-gate mutation step grades the repo's declared `mutation-scope.xml` (diff ∩ manifest, manifest commands) and only falls back to `--auto-scope` for repos without one.
- #181: the tdd step runs `zfa tdd verify --branch`.
- mutation_test 2.0.2, mutation_gate 0.18.2.

## [1.5.1] - 2026-12-20

### Changed

- Raise the development engine floors to `zuraffa_mutation_test ^2.0.1` and
  `zuraffa_mutation_gate ^0.18.1`, packaging the explicit local-scope behavior
  and its shared gate before fleet consumers adopt them.

### Fixed

- **Coverage bootstraps honor the exemption policy (#157)**: excluded files are
  no longer imported by the throwaway completeness bootstrap, so web-only
  sources cannot break an otherwise-green VM suite.
- **Off-platform coverage state stays at the outer CLI boundary (#159)**:
  nested coverage commands no longer inherit `ZCI_OFF_PLATFORM` accidentally.
- **Coverage scans only the measured package (#160/#165/#167)**: dependency hit
  maps are filtered before formatting, and package resolution is derived from
  the measured tree, including custom `--lib` locations. Pub-cache and other
  dependency sources are no longer enumerated by the formatter.
- **The AppGate API golden covers the macOS release gate (#164)**.

## [1.5.0] - 2026-12-20

### Added

- **`zci coverage` is faster and bounded in memory (#149)**: `--report-on`
  keeps the lcov to this package's `lib/` so pub-cache dependencies and test
  files are never formatted; `--tags` / `--exclude-tags` forward tag filters to
  `dart test` / `flutter test` and join the `--reuse-coverage` key;
  `--lcov-input <path>` grades an existing lcov report without running the
  suite or formatter; `--batch-size <N>` runs the suite in chunks, formatting
  and deleting raw VM JSON after each batch and merging the reports.
- **`--batch-size` refuses a custom `dart_test.yaml filename`**: batch mode
  enumerates test files itself, so a configured glob it cannot honor is a
  usage error (exit 2) instead of a silently smaller suite.
- **The local runner carries the merged reliability fixes (#133–#137)**:
  collision-free step temp files, SIGTERM grace before SIGKILL, bounded step
  output, `always()` / `failure()` steps after a failure, job timeouts, scoped
  worktrees and atomic artifact uploads, bounded `hashFiles` walks, complete
  durable failure records, and hardened process and HTTP timeouts.
- **The idle watchdog recognizes advancing CPU as activity (#131)**, so a
  silent but CPU-busy coverage suite is not killed as an inconclusive exit 4.
- **The federated-plugin gate sets up Flutter (#147)**.

### Fixed

- **DWS packages are classified as pub.zuzu.dev-hosted (#152/#153)**:
  `dws_contract`, `dart_web_scraper`, and `dws_testing` no longer produce false
  `zuzu-override-of-pubdev-package` violations in `zci manifest-check --profile app`.

### Changed

- Replaced the `mutation_test` development dependency with the drop-in
  `zuraffa_mutation_test` 2.0.0 and updated `zuraffa_mutation_gate` to 0.18.0.

## [1.4.0] - 2026-12-18

### Added

- **`zci run` tracks any long command**: it runs the command under a status
  document (`--status`) and a per-write flushed log (`--log`), writes a
  heartbeat while the child is silent, and prints the final document
  (`--json`); `zci status` reads the document back.
- **`zci status` answers what a long step is doing in one call**: alive,
  phase, elapsed, CPU, last-output age, ETA and a verdict
  (`alive-progressing`, `alive-quiet`, `suspected-hang`, `done`, `failed`)
  from a probed pid or a status document.
- **`zci sweep-progress` reads a sharded mutation sweep**: a live shard's log
  carries `Total [(cur/max)]`, while a finished shard's numbers live in
  `shard-out-<n>/mutation-test-report.md`; reading only the live shape made a
  finished shard vanish from both sides of the total, so the report is the
  authority and the total only grows.
- **`zci train` releases the fleet**: discovery and dependency tiers,
  release-kind classification, one version across a federated repo's
  members, registry dedupe, a resolvability wait, workspace publish rounds
  where "already exists" is success, tag assertion and a resumable summary.
- **`zci release-audit` joins the registry to the branch**: a published
  version must be reachable from its repository's default branch -- 1.3.0
  shipped from a release commit that sat on no remote branch while the
  registry gate passed.
- **`--progress` / `--progress-file`** on `coverage`, `workspace`, `app-gate`,
  `publish-check` and `janitor`: one JSON `ProgressEvent` per line (start,
  progress, end) with `completed`/`total`, elapsed and `etaMs`, rewritten
  atomically so a poller never sees a partial document; `\r` records are read
  as they arrive and CPU heartbeats keep a silent step observable.

### Fixed

- **A SHA-pinned reusable workflow caller builds a local plan**: `local_ci`
  resolves job-level `uses: owner/repo/.github/workflows/<file>@<ref>`
  references before planning, fetching the pinned workflow (the raw file,
  then the contents API with a GitHub token for a private repository) and
  inlining its jobs exactly as a repo-local call. An unfetchable reference is
  kept as a skipped job named in the plan and in the empty-plan error, which
  still points at `--job` / `--workflow` (issue #101).
- **`zci run` and `zci status --pid` see descendant CPU, not just the
  wrapper's**: the CPU sample sums the probed pid and every live non-zombie
  descendant, so a wrapper shell waiting on an active `dartvm` /
  `flutter_tester` child reads `aliveQuiet` instead of a false
  `suspectedHang`; a silent tree with no additional CPU still reads
  `suspectedHang` (issue #109).
- **`zci status --status-file` reads `ProgressEvent` snapshots**: a
  `--progress-file` document from `coverage`, `workspace`, `app-gate`,
  `publish-check` or `janitor` is normalized into the status vocabulary for
  both the human line and `--json` (issue #109).

## [1.2.0] - 2026-12-17

### Added

- **`release.sh --skip`**: the publish entrypoint can bypass the check steps
  (the release gate and the production `publish-check`) and still publish and
  tag. It is explicit only, prints every skipped check at its step and again
  in the summary, and never skips the production preflight (clean tree, unused
  tag) — a red gate never implies it (issue #81).
- **`zci api-golden check|write`**: grades a committed `api.txt` golden by
  the API contract it records, not the resolved graph it embeds. `check`
  regenerates the golden into a temp file and compares it after
  normalization (`environment:`/`dependencies:` dropped, ` (^<version>)`
  annotations placeholder-rewritten), so a family version bump is invisible
  while a renamed, added, removed or retyped declaration still fails with
  the isolated lines; `--strict` (or `--no-normalize`) pins the resolved
  graph too, and `write` regenerates the committed golden.
- **The engine knows its own version, and enforces a floor**: `zci version`
  prints it (`--satisfies <constraint>` answers a pin with exit `0`/`1` for a
  script), every run opens with `zci <version>`, the `--json` report carries
  it as `engine`, and `ZCI_MIN_VERSION` makes a too-old engine refuse to run
  (exit 2) with the activation remedy instead of failing an unrelated gate.
- **`scripts/zci_engine.sh`, the activation contract adapters share**:
  source it, call `zci_engine_guard`, then run the engine. It activates
  `ZURAFFA_CI_VERSION` (default `^1.0.0`) whenever the activated engine does
  not satisfy the pin -- not only when nothing is installed -- and fails with
  the remedy instead of running a stranger. Satisfaction is decided by the
  engine itself (`zci version --satisfies`); an engine too old to answer is
  judged by the pin's floor. `zci init` scaffolds it.

### Fixed

- **A per-test timeout is calibration under the GitHub reporter too**: a
  workflow step runs with `GITHUB_ACTIONS=true`, so `package:test` prints its
  failures as `::group::❌ … (failed)` blocks instead of `[E]` progress lines;
  the calibration scan now reads both shapes and ends a block at
  `::endgroup::`, so a timeout-only off-platform run settles
  `INCONCLUSIVE-OFF-PLATFORM` instead of `FAIL` (issue #72).
- **`manifest-check` scans only committed `pubspec_overrides.yaml`**: a
  machine-local overrides file that git does not track (untracked or
  git-ignored) no longer reports `remove committed dependency_overrides` or
  `zuzu-override-of-pubdev-package`, so the pre-commit hook passes on a fleet
  checkout that resolves sibling packages locally. A staged or committed file
  is still checked, and a directory without git keeps the strict check
  (issue #77).

## [1.1.0] - 2026-12-16

### Changed

- **One helper for each duplicated job**: a single glob-to-RegExp
  (`lib/src/glob.dart`, standard semantics: `?` never crosses a separator and
  `**/` spans zero or more directories), one path-containment check, one
  `firstLine`/`splitAll`, and one `Process.run` default. The three glob copies
  disagreed on `?` and `**/`.
- **The monoliths are decomposed**: `runner.dart` (1633 lines) is now the
  orchestration over `runner/step_process.dart` (process group, stream pump,
  watchdogs, signals) and `runner/job_state.dart`; `manifest_check.dart` is a
  facade over `manifest/{scan,lockstep,registry,sources,pubspec_rules}.dart`;
  `coverage/command.dart` over `coverage/{bootstrap,measurement}.dart`; and
  `cli.dart` over `cli/{options,settings,git}.dart`.
- **`evaluateCondition` moved to `expression.dart`** (still reachable through
  the barrel) beside the parser it drives.
- **The mutation scope has an inventory gate**: `mutation-scope.xml` must list
  every `lib/src` source exactly once, every exclusion proof must still match
  a source, and `mutation-weights.txt` must describe exactly the scoped files
  (`test/mutation_scope_inventory_test.dart`). The `visiting` cycle guard was
  replaced by pre-order marking in `plan.dart`, so its unanchored exclusion is
  gone.
- **`api.txt` is a committed golden**, checked by `dart run api_summary
  --check` in CI: the public API changes only as a reviewed diff.
- **`lints: ^6.1.0` plus `unawaited_futures`, `discarded_futures`,
  `close_sinks` and `cancel_subscriptions`**, with every finding fixed. The
  SDK floor is `^3.8.0` (the dev toolchain's floor), and the tree is formatted
  in the tall style that language version selects.

### Added

- **`zci version` / `--version`** prints the engine version, and every text
  and JSON report names the engine that produced the verdict.
- **`zci manifest-check` enforces the strict single-registry law** (issue
  #25): `dual-host-drift` (a package on pub.zuzu.dev must declare
  `publish_to: https://pub.zuzu.dev`, and pub.dev-only packages must never
  target it), `zuzu-override-of-pubdev-package` (no override or hosted
  dependency of a pub.dev-only package may point at pub.zuzu.dev), and
  `reverse-registry-leakage` (a pub.dev package must not depend on a
  pub.zuzu.dev package). The catalogue is offline by default via
  `--registry <file>`; `--live` probes pub.zuzu.dev instead.
- **The federated-plugin profile and its reusable workflow**:
  `zci manifest-check --profile federated-plugin` gates a federated plugin's
  workspace, `zci init --profile federated-plugin` scaffolds the caller
  workflow, the local-gate adapter and the hooksman hooks, and
  `.github/workflows/reusable-federated-plugin.yml` is the matching
  `workflow_call` provider.
- **`zci app-gate`** (the strict v8 app chain), the strict app profile, and
  the `reusable-zuraffa-app.yml` provider for app callers.
- **The documented subcommand surface**: `zci workspace`
  (format/analyze/test/pub-get/pub-upgrade over a workspace), `zci hooks`
  (install/status/uninstall with pre-commit and stacked-PR pre-push gates),
  `zci coverage` (package-scoped coverage gate for Dart and Flutter), and
  `zci publish-check` (multi-registry wait, multi-package lockstep,
  `--enforce-lockfile`).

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
## [0.5.1] - 2026-12-13

### Fixed

- **The exemption scanner reads nested string interpolation.** `maskNonCode`
  closed a string literal at the first quote it met, so a single-quoted literal
  holding a single-quoted literal — `'$name<${names.join(', ')}>'`, the ordinary
  way to build an arg list — ended the outer literal early, left the rest of the
  file reading as code, and finally reported `unterminated string literal in a
  measured source`. Two of the fleet's packages do exactly that in `lib/`
  (`zuraffa_codegen`'s `route_plugin.dart`, `zorphy`'s `intent_emitter.dart`),
  so neither could be gated at all. `${…}` is now scanned as CODE: nested
  literals are masked recursively, braces are balanced so a `{` written inside
  one cannot end the interpolation early, `$identifier` interpolation is masked,
  and raw literals (`r'…'`) are left un-interpolated as Dart defines them.
- **A block comment no longer masks the rest of the file.** The ported
  `/* … */` branch decremented its nesting depth at the closing token and kept
  looping, so everything after a block comment was masked — and therefore never
  scanned. A `$`-archetype declared below one was silently *not* exempted, and
  the gate then demanded coverage for a generator-input body that never runs.
  The nesting close now returns. `zuraffa_core`'s 100% measurement is unaffected
  (it has no block comments in `lib/`); `zuraffa_codegen` gains the 12 archetype
  bodies it always meant to exempt, each printed as `exempt: <file>:<line>`.
- `maskNonCode` is documented for what it now does, and its unterminated-string
  and unterminated-interpolation failures stay hard errors: an exemption that
  cannot be bounded is never silently skipped.

## [0.5.0] - 2026-12-13

### Added

- **`zci coverage` — the 100% line-coverage gate, generalised for any Dart
  package.** `zuraffa_core` implemented it as a ~120-line repository script
  (`scripts/check_coverage.sh`); the fleet now has one implementation and a
  one-line adapter. It runs the suite with coverage, formats lcov, and measures
  **only the package's own `lib/`** — the lcov also carries every pub-cache
  dependency and the test files themselves, which is why a gate that sums the
  whole report measures nothing. `--min` (default 100), every uncovered line
  named with its file, and `--json` on stdout with the human report on stderr.
- **Coverage completeness, without ever touching the checkout.**
  `dart test --coverage` records only the files that were COMPILED, so a lib
  source no test imports is absent from the report and passes vacuously.
  A throwaway bootstrap test importing every non-generated, non-`part of` lib
  source is run in the same invocation, and it lives in a temp directory rather
  than in `test/` as the repository script did. Two measured details make that
  work: the suite has to be named relative to the package (`dart test
  --coverage=DIR` writes a suite's coverage *beside* the suite when the path is
  absolute — the first version left 21 `*.vm.json` files in the checkout and
  measured 0 lines), and the bootstrap's own record is folded back into the
  report directory, because it is the only place the lib sources no test
  imports appear. `test/coverage_command_test.dart` asserts the tree is
  byte-identical before and after.
- **A red suite is not a verdict: exit 3.** Coverage of a red suite cannot be
  trusted, because some lines did not run for the wrong reason. Exit codes: 0
  pass (or nothing to cover yet), 1 below `--min`, 2 usage, 3 the suite failed.
- **One narrow, loud exemption**, ported from zuraffa_core's
  `tool/exempt_generator_input.dart` (zuraffa_core#94) and generalised:
  `--exempt-declaration` leaves out the body of any top-level declaration whose
  name matches (default `^\$`, the zorphy generator-input archetypes) and
  `--exempt-file` leaves out a whole path. Comments and string literals are
  masked before the scanner looks, every exempted line is printed with its
  owning declaration, and an unreadable source or an unbounded range is a hard
  error — the exemption cannot become a silent green.

## [0.4.0] - 2026-12-13

### Added

- **`zci janitor` — the account-level CI cleanup, as one command with a
  plan/execute split.** Two hand-run scripts (`ci_cancel_stale.sh`,
  `ci_delete_old_runs.py`) did this on one machine; the fleet gets one
  implementation and a one-line adapter per repo. It is two passes: **cancel**
  an `in_progress` / `queued` / `waiting` run whose own branch has a newer run
  (`concurrency: cancel-in-progress` only covers a ref somebody pushed again, so
  a run left behind by a rebase, a force-push or a deleted branch keeps its
  runner slot), and **delete** a `completed` run older than `--older-than`
  (default 30 days), because the record and its artifacts fill the small
  artifact quota. The newest run of every branch is never touched, whatever its
  age: the head verdict has to stay readable. Measured on this account: 53
  repos, 3 cancellations, and ~40,000 runs of history (zuraffa 12,188,
  zuraffa_codegen 5,032, pi 3,728, zorphy 3,301) of which a 5,000 cap deleted
  4,992.
- **The rate budget is watched, not discovered.** That scratch run spent the
  whole 5,000-request budget and the 403/429s that followed blocked unrelated
  work for an hour, and 8 "HTTP 403"s turned out to be the primary limit rather
  than a permissions problem. So reads are one page of 100 runs per request (one
  paginated listing per repo answers both passes, where the scratch version
  asked for a branch's tip once per active run), mutations run at
  `--concurrency` (default 4), a rate rejection backs off on `retry-after` with
  a 60-second cap, and the run stops before the next request once
  `X-RateLimit-Remaining` is at or below `--rate-floor` (default 500) and says
  so. `--cap` (default 1000) bounds the mutations per invocation, cancels first.
- **A plan is printed before anything is mutated.** `--dry-run` prints it and
  mutates nothing; without `--yes` the plan is printed and the exit is 2. Each
  mutation then prints one audit line — `cancel owner/repo#<run> (<branch>,
  superseded by <newer>)`, `delete owner/repo#<run> (<workflow>, <created>)` —
  so the log is the record of what a run touched. `--json` owns stdout and every
  human line goes to stderr. Exit codes: 0 clean, 1 a mutation failed, 2 usage,
  3 the rate floor stopped the run early.
- **`bin/zci.dart`, so `dart run zuraffa_ci:zci <command>` resolves.** The
  `executables:` map only covers the globally-activated `zci` binary; `dart run`
  looks for the file. Both entrypoints call the same dispatcher.

### First published in 0.4.0

These landed on `master` after 0.3.0 shipped and appear here for the first time;
0.4.0 is the first release to carry them:

- `zci workspace|manifest-check|publish-check`: multi-package format/analyze/
  test runs, a pure-YAML manifest scanner per profile, and a publish dry run
  that can wait for a version to go live.
- `secrets.*` reaches a local run from `LOCAL_CI_SECRET_<NAME>` (or
  `LOCAL_CI_SECRETS` as JSON), an unset secret is a neutral
  `SKIPPED-SECRET-UNSET` rather than a `PARTIAL`, and active secrets are masked
  in output.
- Repo-local composite actions and reusable workflows run, with `inputs.*` and
  `github.action_path` bound and nesting capped at 5; a cycle or a deeper chain
  is a configuration error (exit 2).
- Each step runs in its own process group with an idle watchdog
  (`--idle-timeout`, exit 4 `INCONCLUSIVE_HUNG`), a hard `--step-timeout`
  ceiling, and a `--min-free-mb` disk floor (exit 4).
- `--jobs` as an alias of `--parallel`, `--test-concurrency` for the bare
  `dart test` / `flutter test` steps, and a standalone `flutter clean` /
  `dart pub cache clean` line skipped (with `--allow-clean` to run it) instead
  of wiping the host cache.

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
