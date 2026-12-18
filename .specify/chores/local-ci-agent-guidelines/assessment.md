# Chore Assessment: Fleet-wide local CI and progress-tracking guideline doc

- **Slug**: local-ci-agent-guidelines
- **Created**: 2026-12-18
- **Source**: https://github.com/arrrrny/forklift/issues/2249 (host: github.com, allowlisted) + user request
- **Verdict**: in scope
- **Size**: small

## Report (verbatim or summarized)

> Create a fleet-wide local CI and progress-tracking guideline doc (`doc/local-ci-agent-guidelines.md`) that every zuraffa fleet package can adapt and use, plus link it from `README.md`, documenting `zci run`, `zci status`, `zci sweep-progress`, `zci coverage --progress/--progress-file`, `zci workspace`, `zci app-gate`, `zci_engine.sh`, remote reusable workflow expansion, and exit-code/timeout contracts so agents stop looping blindly with `ps` and unobservable logs.
>
> Linked forklift issue: https://github.com/arrrrny/forklift/issues/2249

## Summary

Add a canonical fleet guideline document (`doc/local-ci-agent-guidelines.md`) and link it from `README.md` so any Zuraffa/Dart/Flutter package and its AI agents can adopt `zuraffa_ci`'s observability, timeout, concurrency, and local-CI workflows consistently. This is a documentation maintenance chore with no runtime code or public API changes.

## Constitution Check

`.specify/memory/constitution.md` is the unfilled template, so `AGENTS.md` is the active contract:
- **English only**: documentation written strictly in English.
- **No runtime dependencies / no `lib/` edits**: `pubspec.yaml`, `api.txt`, and `mutation-scope.xml` are untouched.
- **`dart analyze --fatal-infos`, `dart format --set-exit-if-changed .`, `dart test -j 2`**: verified before opening the PR.
- **No generated code edits**: none touched.

## Affected Paths

- `doc/local-ci-agent-guidelines.md` (new) — fleet-wide, copy-adaptable guideline covering `zci run`, `zci status`, `zci sweep-progress`, `--progress` / `--progress-file` on `coverage` / `workspace` / `app-gate` / `publish-check` / `janitor`, `zci init` + `scripts/zci_engine.sh` + `ZCI_MIN_VERSION`, remote reusable workflow expansion, `--idle-timeout` / `--step-timeout` / `--test-concurrency 2`, exit codes `0..4`, and ready-to-paste `AGENTS.md` / adapter snippets for fleet packages.
- `README.md` — add a concise link/pointer to `doc/local-ci-agent-guidelines.md` and document `zci run` / `zci status --status-file` / `zci release-audit` where missing so readers find the newest commands and the guideline doc.
- `.specify/chores/local-ci-agent-guidelines/` — chore assessment, issue record, implementation report, and PR record.

## Proposed Approach

**Preferred**: Write `doc/local-ci-agent-guidelines.md` structured around the exact problems agents hit in practice:
1. Why blind `ps` / buffered-log loops happen (`\r`-separated test output, silent Dart/Flutter compile phases, bare `local_ci.sh` line-buffering vs `zci run` / `--progress-file`).
2. Decision matrix: which `zci` command/flag to use for each scenario (`zci run --status ... --log ...`, `zci coverage --progress json --progress-file ...`, `zci workspace`, `zci app-gate`, `zci sweep-progress`, `zci status --status-file` / `--pid`).
3. Exact status schemas & verdict vocabulary (`aliveProgressing`, `aliveQuiet`, `suspectedHang`, `done`, `failed`, `unknown` for `zci run`/`zci status`; `ProgressEvent` for `--progress-file`).
4. Package adoption checklist (`zci init`, `scripts/local_ci.sh`, `scripts/zci_engine.sh`, `scripts/check_coverage.sh`, `coverage-floor.txt`, `# gate-timeout:`, `--test-concurrency 2`, `AGENTS.md` snippet).
5. Exit-code (`0..4`) and timeout/calibration handling (`--idle-timeout`, `--step-timeout`, `--run-off-platform`, `--test-timeout`).

Then link `doc/local-ci-agent-guidelines.md` from `README.md` (and verify every command/flag documented matches `lib/src/cli/options.dart`, `lib/src/command_progress.dart`, `lib/src/status.dart`, `lib/src/sweep_progress.dart`, `lib/src/coverage/command.dart`, and `lib/src/init.dart`).

**Alternatives**:
- Put everything inline in `README.md` — rejected because fleet packages need a standalone, adaptable guideline document under `doc/` alongside `doc/coverage-fleet.md`.

**Paths likely to change**:
- `doc/local-ci-agent-guidelines.md`
- `README.md`

**Verification to run**:
- `dart analyze --fatal-infos`
- `dart format --set-exit-if-changed .`
- `dart run api_summary --check`
- `dart test -j 2`
- `./scripts/local_ci.sh --job analyze --job test`

## Risks & Considerations

- Documentation drift against `zuraffa_ci` CLI flags: every flag, default, JSON field, and exit code will be cross-checked directly against `lib/src/*.dart` and `test/help_texts.dart`.
- Ensure `dart test -j 2` passes (especially `test/coverage_floor_ratchet_test.dart`, which inspects `doc/coverage-fleet.md`, and `test/help_text_test.dart`).

## Open Questions

- None.
