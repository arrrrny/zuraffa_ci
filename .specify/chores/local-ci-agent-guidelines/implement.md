# Chore Implementation: Fleet-wide local CI and progress-tracking guideline doc

- **Slug**: local-ci-agent-guidelines
- **Implemented**: 2026-12-18
- **Assessment**: ./assessment.md
- **Status**: applied

## Summary

Added `doc/local-ci-agent-guidelines.md` as the fleet-wide reference for running `zuraffa_ci` (`zci` / `local_ci`) without blind `ps` polling or silent buffered-log waits, and linked it from `README.md` alongside `zci run` and `zci status --status-file` examples.

## Changes

| File | Change | Notes |
|---|---|---|
| `doc/local-ci-agent-guidelines.md` | added | Covers `zci run`, `zci status` (`--status-file` and `--pid`), `zci sweep-progress`, `--progress` / `--progress-file` (`coverage`, `workspace`, `app-gate`, `publish-check`, `janitor`), `local_ci` workflow flags, `zci init`, `scripts/zci_engine.sh`, `zci api-golden`, `zci release-audit`, exit codes `0..4`, and a reusable `AGENTS.md` snippet. |
| `README.md` | modified | Added `zci run` and `zci status --status-file` to the `zci` command block and linked `doc/local-ci-agent-guidelines.md`. |
| `.specify/chores/local-ci-agent-guidelines/assessment.md` | added | Chore assessment linking `arrrrny/forklift#2249`. |
| `.specify/chores/local-ci-agent-guidelines/issue.md` | added | Tracked chore issue record (`arrrrny/zuraffa_ci#112`). |

## Verification

- `dart analyze --fatal-infos` → No issues found!
- `dart format --set-exit-if-changed .` → Formatted 119 files (0 changed)
- `dart run api_summary --check` → exit 0 (API golden matches)
- `dart test -j 2 test/coverage_floor_ratchet_test.dart test/mutation_scope_inventory_test.dart test/help_text_test.dart` → All tests passed (+29)
- `dart test -j 2 test/command_progress_test.dart test/status_test.dart test/sweep_progress_test.dart test/progress_test.dart test/init_test.dart test/engine_contract_test.dart test/reusable_workflows_test.dart` → All tests passed (+103)

## Deviations from Assessment

None.

## Follow-ups

- Adopt the new guideline doc and `zci run` / `zci status` / `zci sweep-progress` patterns in `arrrrny/forklift#2249`.
- Implement `arrrrny/zuraffa_ci#108`–`#111` before cutting the next `zuraffa_ci` release.
