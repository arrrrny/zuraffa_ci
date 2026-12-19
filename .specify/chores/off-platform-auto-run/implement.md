# Chore Implementation: Run off-platform automatically when no job targets this OS

- **Slug**: off-platform-auto-run
- **Implemented**: 2026-12-19
- **Assessment**: ./assessment.md
- **Status**: applied
- **Branch**: `chore/off-platform-auto-run`

## Summary

When every planned job targets another OS, `zci` now rebuilds the plan with
off-platform execution instead of grading nothing and exiting 3, printing one
stderr note that names the host OS. An explicit `--run-off-platform` keeps
forcing it for a mixed plan, where a foreign job still stays
`INCONCLUSIVE-OFF-PLATFORM`. The agent guidance now teaches waiting on a
background task's completion (and `WaitFor`) instead of polling, with 5400s as
the recommended background timeout.

## Changes

| File | Change | Notes |
|---|---|---|
| `lib/src/cli.dart` | modified | Plan is built from the requested flag; when it was not requested and every planned job is off-platform, the plan is rebuilt with off-platform execution and a stderr note is printed. `builder.notes` still feeds the empty-plan error. |
| `lib/src/runner.dart` | modified | The foreign-job note says `(off-platform)` instead of claiming `(--run-off-platform)`, which is no longer always the reason. |
| `lib/src/cli/options.dart` | modified | `--run-off-platform` help says it is automatic when no job targets this OS. |
| `test/cli_test.dart` | modified | The old `all matching jobs off-platform exits 3` test is now `a plan where every job targets another OS runs them natively` (exit 0, Windows skip removed); a mixed-plan test pins that one matching job keeps the foreign job inconclusive. |
| `test/help_text_test.dart` | modified | Help golden follows the `--run-off-platform` wording. |
| `AGENTS.md` | modified | Exit-code row `3` now describes the off-platform calibration case and the automatic fallback. |
| `README.md` | modified | Exit-code paragraph matches the new contract. |
| `doc/local-ci-agent-guidelines.md` | modified | Waiting-without-polling section (background task, automatic notification, `WaitFor`, 5400s timeout), off-platform flag note and exit-code bullet. |
| `.specify/chores/off-platform-auto-run/` | added | Assessment, implementation report, PR body and PR record. |

## Verification

- `dart format --set-exit-if-changed lib test bin` → Formatted 122 files (0 changed)
- `dart analyze --fatal-infos` → No issues found!
- `dart run api_summary --check` → exit 0 (no public API change)
- `dart test -j 2 test/help_text_test.dart test/cli_test.dart` → All tests passed (+52)
- `dart test -j 2` → All tests passed (+1394), run as background task `bash-cibifq9b`
- End-to-end on the reported repository: `dart run bin/zci.dart --repo ~/Developer/zuraffa_core --job format --quiet` on macOS printed the fallback note and graded `format PASS` (ubuntu-latest job ran natively), exit 0.

## Deviations from Assessment

- The assessment did not list `lib/src/runner.dart`: its foreign-job note
  claimed `(--run-off-platform)`, which is wrong once the fallback can be
  automatic. The note now reads `(off-platform)`; the existing runner test
  matches on `ran natively` and `(linux)`, so no test change was needed.
- The assessment did not list `lib/src/cli/options.dart` / the help golden:
  the flag's help now states the automatic fallback, so both moved together.

## Follow-ups

- Add a `--no-run-off-platform` opt-out if anyone needs the old exit-3 default.
- Raise kimi-code's `[background] bash_task_timeout_s` to 5400 on hosts where
  agents should wait out a full forklift task (machine config, not this repo).
