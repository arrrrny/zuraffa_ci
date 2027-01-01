# Chore Assessment: `zci deps` — the fleet's "follow-latest" dependency gate

- **Slug**: deps-follow-latest
- **Created**: 2027-01-01
- **Source**: pasted text (fleet-wide misfire reported by an agent; reproduced on
  `arrrrny/zuraffa_vendure` master `22f6108`, 2027-01-01)
- **Verdict**: in scope
- **Size**: medium

## Report (verbatim or summarized)

> On a dev-prerelease train with a gitignored lockfile, a same-day kernel
> publish can redden a fresh checkout between the last CI and the audit — the
> exact caret-drift #122 warns about; a fresh-resolve CI job plus exact dev-pin
> (or committed lock) is the structural fix.

Ground truth gathered before assessing:

- The fleet ships one mono-version line, `8.0.0-dev.N`, at 1–2 releases a day.
- Consumers declare stale carets: `zuraffa_vendure` `zuraffa_core: ^8.0.0-dev.72`,
  `zuraffa_storage` `^8.0.0-dev.58`, `zuraffa_graphql` / `zuraffa_session` /
  `zuraffa_observability` `^8.0.0-dev.51`. Pub's prerelease rule makes a caret
  over `dev.N` admit every later `dev.M ≥ N`, so each repo resolves whatever
  published last, which is not the version its last CI ran against.
- Twenty-one fleet repos gitignore the root `pubspec.lock`.
- `reusable-dart.yml` runs a bare `dart pub get` in all three jobs and exposes
  no resolve-strictness input.
- Reproduced: a fresh clone of `zuraffa_vendure` with an empty `PUB_CACHE` resolved
  `zuraffa_core 8.0.0-dev.73` and `zuraffa_codegen 8.0.0-dev.74` (local lock:
  `dev.72`); `dart analyze` stayed green, two tests went red —
  `test/api_surface_test.dart` (the kernel moved `ZfaWatch` to its own library, so
  `api.txt` no longer matches) and `test/v8/vendure_client_test.dart` (the kernel's
  `Result` wraps a thrown `StateError` differently than the expectation asserts).
- The fleet requirement (user, this session): every repo references the **latest**
  published version, dynamically, never hand-pinned, while tests never go red.

## Summary

Add a `zci deps` subcommand (`check` / `latest`) to `zuraffa_ci` that reads the
registry and keeps every `zuraffa_*` caret equal to the latest published version,
and an `enforce-latest` input on `reusable-dart.yml` that runs the check in the
analyze job. This is a chore: a tooling change inside the shared CI package, no
behaviour of any shipped runtime package changes, and it introduces no new
capability for an end user of `zuraffa` itself.

## Constitution Check

`.specify/constitution.md` is absent in this checkout. The repo `AGENTS.md`
"Non-negotiables" apply and the approach honors each:

- **TDD** — every behaviour below starts as a failing test; the test list is in
  the Proposed Approach.
- **The lightweight dependency floor** — registry access uses `http` (already a
  runtime dependency), manifest parsing uses `yaml` + `pub_semver` (present).
  No new dependency.
- **analyze / format / `dart test -j 2` green** — verification list below.
- **100% mutation gate** — the new `lib/src/deps*.dart` files enter
  `mutation-scope.xml` only after their sweep is clean.

## Affected Paths

- `lib/src/cli.dart:70-120` — the subcommand `switch`; add `case 'deps'`.
- `lib/src/cli/options.dart:212-234` — `_subcommandsHelp`; add the `deps` row.
- `lib/src/publish_check.dart:22-60` and `lib/src/publish_check_verifier.dart:322-352, 361-371` — the precedent to mirror: constructor-injected `http.Client`, `ProcessStep`, `emit` / `emitError`, `--registry` flag, `MockClient`-driven tests, and the `Usage:` text shape.
- `lib/src/release_audit/git_and_registry.dart:198-206` — second precedent for the `/api/packages/<name>` listing fetch.
- `test/help_text_test.dart:150-175, 254-275` — root `--help` pin and per-subcommand help pin; both gain a `deps` entry.
- `test/reusable_workflows_test.dart:503-513` — `inputDefault` helper and the `reusable-dart.yml` input pins; gains `enforce-latest` (default `false`) and the bound step.
- `.github/workflows/reusable-dart.yml:27-66, 81` — `workflow_call.inputs`; add `enforce-latest` (boolean, default `false`) and a step after `dart pub get` in `analyze`.
- `README.md:10-81, 460` — the Usage block and a `## zci deps` section next to `release-audit`.
- `AGENTS.md:129-158` — the subcommand listing.
- `CHANGELOG.md:1` — an `### Added` entry under the next version.
- `api.txt:724` — the golden; `PublishCheck` sits at line 724, so a new public class `DepsCheck` lands nearby and must be regenerated.
- `mutation-scope.xml:70-73` — add the new source files.
- `test/publish_check_test.dart:65-112` — the `MockClient` fixture pattern to reuse.

## Proposed Approach

**Preferred**: one new command class, `DepsCheck` in `lib/src/deps_check.dart`
(+ `lib/src/deps_check/registry.dart` for the listing fetch, mirroring the
`publish_check` / `publish_check_verifier.dart` library-part split), wired into
the `cli.dart` switch as `deps`. All IO goes through constructor seams so the
tests are deterministic and the mutation gate can reach 100%.

Behaviour, each with its failing test first:

`zci deps check [--package <name>]… [--registry <url>] [--json]`

1. Reads the root `pubspec.yaml`; collects every `zuraffa_*` entry in
   `dependencies` and `dev_dependencies` that is a string constraint (a map
   value — `path:` / `git:` — is skipped with a note, never a failure).
2. For each, fetches `<registry>/api/packages/<name>` (default
   `https://pub.dev`; `PUB_HOSTED_URL` from the environment overrides the default,
   matching how `publish-check` lets a mirror drive `--registry`), reads
   `latest.version` (the pub API's `latest` field ignores prereleases — for the
   `8.0.0-dev.N` line the newest version is instead the max of `versions[]`
   whose `version` shares the declared constraint's major.minor.patch and
   prerelease identifier; the implementation compares with `pub_semver`).
3. `check`: exit `0` when every caret equals the computed latest; exit `1`
   naming each drift as `<name>: ^<declared> -> ^<latest>`. A declared version
   newer than the registry's (a not-yet-published local bump) is reported as
   `ahead of registry` and also fails, so a consumer cannot sit on a version
   nobody can resolve.
4. `latest`: rewrites each drifted caret in place, preserving comments, key
   order and every non-fleet line byte for byte (the
   `zuraffa/scripts/fleet_pubspec_tool.py` single-line `<pkg>: ^<semver>`
   rewrite semantics, so `update_fleet.sh` and this command agree on the file
   shape). Running it twice yields a byte-identical file. `--dry-run` prints
   the rewrite plan and exits with the `check` verdict without writing.
5. `--json` emits `{ "registry": …, "packages": [ { "name", "declared",
   "latest", "status": "latest"|"stale"|"ahead"|"skipped" } ], "ok": bool }`.
6. Usage errors (no pubspec, unreadable YAML, non-http `--registry`, unknown
   package via `--package`) exit `2`; a registry that cannot be reached exits
   `1` with the request named, never `0`.

`reusable-dart.yml` gains `enforce-latest` (boolean, default `false`); when
true, the analyze job runs `dart run zuraffa_ci:zci deps check` right after
`dart pub get`. Default-off keeps every existing caller byte-identical in
behaviour; a repo opts in by adding one line.

**Alternatives**:

- Exact pins or a committed lockfile per consumer — rejected: it freezes the
  fleet on a version and contradicts "always reference the latest"; it also
  needs a hand bump per repo per release, which is the drift this fixes.
- Extend `update_fleet.sh --check` — rejected: it needs all thirty checkouts
  locally, targets a fixed version, and lives outside the package every CI
  job already runs. The check belongs where CI already is.

**Paths likely to change**: `lib/src/deps_check.dart`, `lib/src/deps_check/registry.dart`,
`lib/src/cli.dart`, `lib/src/cli/options.dart`, `.github/workflows/reusable-dart.yml`,
`test/deps_check_test.dart`, `test/reusable_workflows_test.dart`, `test/help_text_test.dart`,
`README.md`, `AGENTS.md`, `CHANGELOG.md`, `api.txt`, `mutation-scope.xml`.

**Verification to run**:

- `dart pub get` then `dart test test/deps_check_test.dart -j 2` red → green per behaviour.
- `dart test test/reusable_workflows_test.dart test/help_text_test.dart -j 2`.
- `dart analyze --fatal-infos`, `dart format --set-exit-if-changed .`, `dart test -j 2` (full).
- `dart run zuraffa_ci:api_summary --check` after regenerating the golden.
- Mutation sweep of the new files at 100% before adding them to `mutation-scope.xml`.
- Real end-to-end against the registry: in a `/tmp` clone of `zuraffa_vendure`,
  `dart run zuraffa_ci:zci deps check --registry https://pub.dev` reports the
  three stale carets; `deps latest --dry-run` prints the rewrite plan.

## Risks & Considerations

- **Registry availability in CI** — `deps check` needs network. The step is
  opt-in (`enforce-latest`), and a transport failure is exit `1` with the request
  named, so a registry outage reddens the check loudly rather than passing.
- **pub.dev `latest` vs the dev line** — the pub API's `latest` is the newest
  *stable*; on a prerelease-only line the implementation must compute the max
  matching `versions[]` entry. A test pins this with a fixture listing.
- **Mirror lag** — `pub.zuzu.dev` may trail pub.dev by minutes. `PUB_HOSTED_URL`
  chooses the registry; the release-train hook (out of scope) should run the
  sweep after `publish-check --wait-live` confirms the version on that registry.
- **Mutation gate cost** — two new files at 100%; the constructor seams keep the
  branch count low, and the fixture-driven tests cover every exit path.
- **`api.txt` churn** — a new public class is a golden diff; regenerated through
  `zci api-golden write`, never hand-edited.

## Open Questions

- None blocking. The release-train hook (`zuraffa/scripts/release_train.sh`:
  publish done → sweep every fleet repo with `zci deps latest` → PR) is a
  follow-up with `Depends on: arrrrny/zuraffa_ci#<this issue>`.
