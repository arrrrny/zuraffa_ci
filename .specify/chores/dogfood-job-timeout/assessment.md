# Chore Assessment: raise the ci.yml `dogfood` job timeout above its coverage step runtime under host load

- **Slug**: dogfood-job-timeout
- **Created**: 2026-12-30T15:15:00Z
- **Source**: pasted text — arrrrny/zuraffa_ci issue #410 "dogfood job timeout-minutes 20 is shorter than its ~29m coverage step (killed locally)"
- **Verdict**: in scope
- **Size**: small

## Report (verbatim or summarized)

Issue #410: the `dogfood` job in `.github/workflows/ci.yml` (the self-dogfood job that re-runs analyze/test through `zci` / `scripts/local_ci.sh --job analyze --job test`) carried `timeout-minutes: 20`. That is shorter than the ~29m the full-coverage step needs on a host shared by up to 4 agents — measured on the merge result of PR #382 (tree `a1d7dbf`): the `test` job's `check_coverage.sh` passed at 29m26s under its 35-minute cap, while the dogfood job's nested coverage step was killed at 19m45s by its own 20-minute cap (`exit -15`, `step exceeded 1200s`, `job timeout-minutes 20 exceeded`) with zero test failures. The identical coverage is green under the test job's cap. The dogfood job cannot pass locally for a workflow-timeout reason, not a code defect.

Note: the `test` job was already raised 20→60 by #383 (commit `1200252`); this chore raises the separate `dogfood` job to the issue's explicitly requested 35 and leaves `analyze` at its own 20 (line 28, not named by the issue).

## Summary

Raise the `dogfood` job `timeout-minutes` from 20 to 35 so its nested coverage step is not SIGTERM'd by the job's own cap under host load. This is a workflow-budget config chore, not a code change; the repo gate is not widened — only one job budget is raised, to the value the issue explicitly requests. 35 is ~6m of headroom over the ~29m measured coverage.

## Constitution Check

- No new runtime dependencies; no `lib/` source touched — workflow YAML + a pinning test only. Honors the lightweight dependency floor.
- `dart analyze --fatal-infos` / `dart format --set-exit-if-changed` / the touched slice stay green; the repo gate is not widened, only one job budget is raised to the issue's explicit value.
- English-only comments/messages.

## Affected Paths

- `.github/workflows/ci.yml:68` — the `dogfood` job `timeout-minutes: 20` → `35`. (Line 28 `analyze` stays 20 — not named by the issue; line 48 `test` is already 60 from #383.)
- `test/reusable_workflows_test.dart` — regression test pinning the ci.yml `dogfood` job timeout to 35 (mirrors the #383 pin for `test` and the #287 pin for reusable-flutter).
- `.specify/chores/dogfood-job-timeout/assessment.md` — this plan (committed with the implementation, per the #383 convention).

## Proposed Approach

**Preferred**: bump the `dogfood` job's `timeout-minutes: 20` → `35` in `.github/workflows/ci.yml` and add a pinning test asserting `ci.yml.jobs.dogfood['timeout-minutes'] == 35`, referencing #410. Red first (test expects 35, tree has 20), then the one-line YAML change.

**Alternatives**:
- Raise `dogfood` to 60 to match the post-#383 `test` job — rejected: the issue explicitly requests 35; matching would widen the hosted budget beyond the ask.
- Raise only the coverage step — rejected: the step has no separate budget; the job `timeout-minutes` IS its ceiling (`JobBudget.boundStepTimeout = min(remaining, ceiling)`).

**Paths likely to change**:
- `.github/workflows/ci.yml`
- `test/reusable_workflows_test.dart`
- `.specify/chores/dogfood-job-timeout/assessment.md`

**Verification to run**:
- `dart test -j 2 test/reusable_workflows_test.dart` (the pinning test: red before, green after).
- `dart analyze --fatal-warnings` + `dart format --output=none --set-exit-if-changed` on the touched files.
- The YAML is parsed by the pinning test itself (loadYaml), so a malformed workflow fails the slice.
- Slice only — no whole-suite run (forklift#1184: the merge task is the only whole-suite owner).

## Risks & Considerations

- None material: a single job-budget value; the dogfood job still re-runs the full gate, now under a cap above the measured ~29m runtime.

## Open Questions

- None.
