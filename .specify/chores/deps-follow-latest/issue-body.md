## Objective

Make "every `zuraffa*` repo references the latest published fleet version" a **verified invariant** instead of a convention, without hand-pinning anything. One implementation in `zuraffa_ci` (the gate every fleet repo already depends on), adopted by bumping one pin.

## Ground truth (verified 2027-01-01)

- The fleet is on a rapid dev-prerelease train (`8.0.0-dev.N`, 1-2 releases/day). Consumers declare **stale carets**: `zuraffa_graphql: ^8.0.0-dev.51`, `zuraffa_storage: ^dev.58`, `zuraffa_vendure: ^dev.72`. A caret over a prerelease admits **every** later `dev.N`, so a fresh checkout resolves whatever kernel published last (`zuraffa_core` latest today: `8.0.0-dev.73` on pub.dev and pub.zuzu.dev).
- **21 fleet repos gitignore the root `pubspec.lock`**, and `reusable-dart.yml` runs a bare `dart pub get` in every job with **no resolve-strictness input** (inputs today: `manifest-profile`, `test-concurrency`, `test-timeout`, `coverage-min`, `working-directory`, `max-file-lines`, `upload-coverage-artifact`, `coverage-artifact-name`).
- Empirical (fresh clone of `arrrrny/zuraffa_vendure` @ master, empty `PUB_CACHE`): resolved `zuraffa_core 8.0.0-dev.73` / `zuraffa_codegen 8.0.0-dev.74` where the last CI ran on `dev.72`. `dart analyze` green; **2 tests red**: `test/api_surface_test.dart` (`ZfaWatch` moved libraries in the kernel, golden stale) and `test/v8/vendure_client_test.dart` ("a non-HTTP Error from the transport propagates" - `Result` wrapping changed). That is the exact caret-drift `arrrrny/zuraffa_vendure#122` warns about.

## Deliverable

### 1. `zci deps` subcommand (`lib/src/deps.dart`)

- **`zci deps check`** - read `pubspec.yaml`, find every `zuraffa_*` dependency (both `dependencies` and `dev_dependencies`), query `--registry` (default `https://pub.dev`; `PUB_HOSTED_URL` env honored when the flag is absent, as `zci train` does) for each package's latest version, and fail (exit `1`) naming each mismatch as `package current -> latest`. Exit `0` when every fleet caret equals the latest published version.
- **`zci deps latest`** - rewrite each stale `zuraffa_*` caret to the latest published version **idempotently, preserving comments and key order** (the `scripts/fleet_pubspec_tool.py` rewrite semantics: only the `^<semver>` token after the package name changes). `--dry-run` prints the plan and writes nothing (exit `1` if anything would change). `--package <name>` (repeatable) restricts both modes to the named packages. `--json` emits a machine-readable document for the scheduled sweep.
- Prerelease semantics: "latest" is the registry's `latest.version` **only when it is a prerelease the caret already admits** - a repo on the `8.0.0-dev` line follows `dev.N`, never jumps to a stable or another prerelease line (pinned by a test).

### 2. `enforce-latest` input on `reusable-dart.yml`

New boolean `workflow_call` input `enforce-latest` (default `false`). When `true`, the `analyze` job runs `dart run zuraffa_ci:zci deps check` **after** `dart pub get` (the check reads the manifest, not the resolve graph), so a PR cannot merge carrying a stale fleet caret. Default `false` keeps every existing caller byte-identical.

### 3. Surface, docs, gate hygiene

- `_subcommandsHelp` row in `lib/src/cli/options.dart`, `deps --help` usage pinned in `test/help_text_test.dart`.
- `AGENTS.md` subcommand table + `README.md` Usage line + a `## zci deps` section.
- `CHANGELOG.md` under a new `## 1.5.15` -> `### Added`.
- `api.txt` golden regenerated (`zci api-golden write`); `pubspec.yaml` version -> `1.5.15`.
- `lib/src/deps.dart` added to `mutation-scope.xml` at a **100% kill rate**.

## Constraints

- **No new dependencies**: `http`, `yaml`, `pub_semver`, `args`, `path` are already in the dependency floor.
- **Strict TDD**: one failing test per behaviour before the code (AGENTS.md non-negotiable 2); `dart analyze --fatal-infos`, `dart format --set-exit-if-changed`, `dart test -j 2` all green.
- Exit-code contract: `0` pass / `1` stale (check) or would-change (latest --dry-run) / `2` usage or registry unreachable.

## Out of scope (follow-ups, `Depends on:` this)

- The release-train hook (`zuraffa/scripts/release_train.sh` -> kick the fleet `deps latest` sweep after the last stop) and the scheduled fleet sweep workflow.
- Any per-consumer `pubspec.yaml` edit - consumers adopt by flipping `enforce-latest: true` in their caller after this publishes.

## Acceptance criteria

- [ ] `zci deps check` exits `0` when every `zuraffa_*` caret equals the registry latest; `1` naming each `package current -> latest` otherwise; `2` on a bad `--registry`.
- [ ] `zci deps latest` rewrites stale carets idempotently (running twice is byte-identical), preserving comments and key order; `--dry-run` writes nothing.
- [ ] `zci deps check` on a repo on the `8.0.0-dev` line never reports a stable or a different prerelease line as "latest".
- [ ] `reusable-dart.yml` exposes `enforce-latest` (default `false`); when `true` the analyze job runs `zci deps check` after `pub get`; `test/reusable_workflows_test.dart` pins the input, default, and the gated step.
- [ ] Help text, README, AGENTS.md, CHANGELOG, `api.txt`, `mutation-scope.xml` updated; `dart analyze --fatal-infos` / `format` / `dart test -j 2` exit `0`; mutation gate on `lib/src/deps.dart` at 100%.
