# Chore Assessment: raise the ci.yml `test` job timeout above the full-suite runtime under host load

- **Slug**: ci-full-suite-timeout
- **Created**: 2026-12-30T00:00:00Z
- **Source**: pasted text — arrrrny/zuraffa_ci issue #383 "step cap: full-coverage step killed at 20m ci.yml job timeout under host load (PR #366 gate)"
- **Verdict**: in scope
- **Size**: small

## Report (verbatim or summarized)

Issue #383: the ci.yml `test` job (its single step
`bash scripts/check_coverage.sh --floor-file coverage-floor.txt --exempt-file
'api_summary/**'`, which runs the full 71-file suite for the coverage + test
verdicts) was SIGTERM'd by GitHub at `timeout-minutes: 20` (1200s) — "step
exceeded 1200s - killing its process group", "job timeout-minutes 20 exceeded"
— after 20m1s on a host running 4 concurrent agents (2 cores, 4GB). No test
failure: the step was killed before completing; the analyze job was green
(19.4s) and the §4 changed slice was green (92 passed). The repo's own CI job
should accommodate its full-coverage step so the job is not SIGTERM'd at 20m
under host load. Until then the full-coverage job is inconclusive-under-load,
not a red.

## Summary

Raise the ci.yml `test` job `timeout-minutes` from 20 to 60 so the full
coverage/test job is not SIGTERM'd at 20m under host load. This is a
workflow-budget config chore, not a code change; the full suite is not the §4
default merge gate (the changed slice was green), but the repo's own CI job
must not kill its slowest step by wall clock.

## Constitution Check

- No new runtime dependencies; no lib/ source touched — workflow YAML + a
  regression test only. Honors the "lightweight dependency floor".
- `dart analyze --fatal-infos` / `dart format --set-exit-if-changed` / the
  touched slice stay green; the repo gate is not widened, only one job budget
  is raised.
- English-only comments/messages.

## Affected Paths

- `.github/workflows/ci.yml:45` — the `test` job `timeout-minutes: 20` → 60
  (the job carrying the full-coverage step; lines 28/65 are `analyze` and
  `dogfood`, left at their own budgets).
- `test/reusable_workflows_test.dart` — regression test pinning the ci.yml
  `test` job timeout to 60 (mirrors the issue #287 pin for reusable-flutter
  at `reusable_workflows_test.dart:519`).

## Proposed Approach

**Preferred**: bump the `test` job's `timeout-minutes: 20` → `60` in
`.github/workflows/ci.yml` and add a pinning test asserting
`ci.yml.jobs.test['timeout-minutes'] == 60`, referencing #383. 60 follows the
repo's own precedent (issue #287 raised the equivalent reusable-flutter
analyze/test jobs 30→60 for the same loaded-host kill and pins it there).
Red first (test expects 60, tree has 20), then the one-line YAML change.

**Alternatives**:
- Raise only the `check_coverage.sh` step budget — the step has no separate
  budget; the job `timeout-minutes` IS its ceiling (JobBudget.boundStepTimeout
  = min(remaining, ceiling) per the engine's job_timeout tests), so the job
  cap is the correct single knob.
- Also bump `dogfood` (it re-runs analyze/test via `local_ci.sh`) — out of
  scope: the issue names the `test` job only; the dogfood job is a separate
  self-dogfood job and raising it would widen the blast radius beyond the
  request.

**Paths likely to change**:
- `.github/workflows/ci.yml`
- `test/reusable_workflows_test.dart`

**Verification to run**:
- `dart test -j 2 test/reusable_workflows_test.dart` (the pinning test: red
  before, green after).
- `dart analyze` + `dart format --set-exit-if-changed` on the touched test
  file; the YAML is parsed by the test itself (loadYaml), so a malformed
  workflow fails the slice.
- Slice only — no whole-suite run (forklift#1184: the merge task is the only
  whole-suite owner).

## Risks & Considerations

- A larger job cap masks a genuinely hung suite until the cap; 60 is 2.25x
  the former ceiling and matches the repo's #287 precedent — a hang still
  fails the job at 60m. GitHub's per-job max is 360, so 60 is well within
  bounds.
- The `analyze` (line 28) and `dogfood` (line 65) jobs stay at 20: analyze is
  ~20s (green in 19.4s) and dogfood re-runs the gate locally — not named by
  the issue.

## Open Questions

- None blocking. The full-suite wall time under load was never observed (the
  step was killed at 20m1s before completing); 60 is the precedent-backed
  cap, not a measurement of the true runtime.