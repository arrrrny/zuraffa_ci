# Chore PR: fix(cli): run the plan off-platform when no job targets this OS

- **Slug**: off-platform-auto-run
- **Opened**: 2026-12-19
- **PR**: 129
- **URL**: https://github.com/arrrrny/zuraffa_ci/pull/129
- **Branch**: chore/off-platform-auto-run

When every planned job targets another OS, `zci` now runs the plan
off-platform instead of grading nothing and exiting 3; an explicit
`--run-off-platform` keeps forcing it for a mixed plan. The agent guidance
documents waiting on background-task completion (`WaitFor`, 5400s) instead of
polling.
