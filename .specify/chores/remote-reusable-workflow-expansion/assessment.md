# Chore Assessment: local_ci cannot build a plan from SHA-pinned reusable workflow references

- **Slug**: remote-reusable-workflow-expansion
- **Created**: 2026-12-18
- **Source**: https://github.com/arrrrny/zuraffa_ci/issues/101 (github.com: allowlisted; body read via `gh issue view`, no page fetch needed)
- **Verdict**: in scope
- **Size**: medium

## Report (verbatim or summarized)

`sh scripts/local_ci.sh` prints `local_ci: the plan is empty - check --job /
--workflow` on a repository whose only workflows are generated SHA-pinned
reusable calls:

```yaml
jobs:
  ci:
    uses: arrrrny/zuraffa_ci/.github/workflows/reusable-flutter.yml@5f934294b1b84426e102887a5ddad921f7cb7c99
```

CI on the same workflows runs jobs, so the local gate has nothing to run while
CI does. The pre-push hook exits at the empty plan and any local red is hidden.
Reproduced on zuraffa_commerce (2026-12-17) with `ci.yml` + `mutation.yml`.

Request: expand reusable workflow references when building the local plan
(fetching the pinned workflow at its SHA), or at minimum report which
workflows were skipped and why, and offer a `--job`/`--workflow` passthrough
documented in the error.

## Summary

A job-level remote `uses:` is parsed as an ordinary job with no steps, so the
plan drops it and a caller-only workflow plans nothing. The chore teaches the
loader to resolve those pinned calls (fetch at the exact ref, inline the called
jobs) and makes the empty-plan error name every skipped job.

## Constitution Check

`.specify/memory/constitution.md` is still the unfilled template (no
principles), so the effective constitution is `AGENTS.md`. Its non-negotiables
apply and are honoured: English only, TDD (red before green), the lightweight
dependency floor (`http` is already a runtime dependency; nothing new is
added), `dart analyze --fatal-infos` / `dart format` / `dart test -j 2` clean,
no generated code touched, and the 100% mutation gate (the new file is added to
`mutation-scope.xml` with its measured weight and a surveyed kill rate).

## Affected Paths

- `lib/src/workflow_loader.dart` — the job loop inlines only `./` calls; the
  inlining body is extracted so a remote call shares it.
- `lib/src/reusable_workflows.dart` (new) — reference parsing, the pinned
  fetch (raw, then contents API with a token), and the pre-pass resolver.
- `lib/src/cli.dart` — resolves remote sources before loading; the empty-plan
  error carries the builder's notes.
- `lib/src/plan.dart` — accumulates notes and names unresolved calls.
- `lib/src/model.dart` — `CiJob.unresolvedReusableWorkflow`.
- `api.txt`, `mutation-scope.xml`, `mutation-weights.txt` — the public API
  golden and the mutation gate's file set.
- `README.md`, `CHANGELOG.md` — the old "remote workflows are never fetched"
  claim and the release note.
- `test/remote_reusable_workflow_test.dart` (new) — the red-first suite.

## Proposed Approach

**Preferred**: resolve remote calls in an async pre-pass (`resolveRemoteReusableWorkflows`)
that seeds from every workflow under `.github/workflows`, fetches each
`owner/repo/path@ref` once via `fetchReusableWorkflow`, and follows nested
calls with a depth cap. Pass the map to `WorkflowLoader`, which inlines a
fetched call through the same `_expandCall` path as a local one (inputs,
secrets, matrix, needs, if, env). An unfetched call stays as a step-less job
carrying its `uses:`; `PlanBuilder` names it in its notes, and the empty-plan
error prints those notes beside the existing `--job` / `--workflow` hint.

**Alternatives**:
- Report-only (the issue's minimum): smaller, but the pre-push hook stays
  unusable, which is the reported harm.
- Fetching inside the synchronous loader: would force the loader async and
  ripple through every caller and test; the pre-pass keeps it synchronous.

**Paths likely to change**: as listed above.

**Verification to run**:
- red/green: `dart test -j 2 test/remote_reusable_workflow_test.dart`
- slice: the touched suites (`reusable_workflow`, `reusable_workflows`,
  `plan`, `workflow_loader`, `workflow_loader_edges`, `cli`, `report`,
  `model`, `cli_process`, `mutation_scope_inventory`, `coverage_floor_ratchet`)
- `dart analyze --fatal-infos` and `dart format --set-exit-if-changed .`
- `dart run api_summary --check`
- single-file mutation survey of `lib/src/reusable_workflows.dart`

## Risks & Considerations

- Network at plan time: a fetch failure must degrade to a named skip, never
  fail the whole gate (it does; `fetchReusableWorkflow` returns null on any
  transport error).
- Private repositories: the raw host 404s, so the contents API with a token
  is the fallback; without a token the call is a named skip.
- A pinned ref can be rewritten upstream (force-push); the SHA is fetched
  exactly as written, matching GitHub's behavior.
- Mutation scope: the new file needs a clean sweep; two dead conditions were
  removed and one equivalent mutant is proved in the manifest.

## Open Questions

- None: the issue's two accepted outcomes are both satisfied (expansion is
  implemented; the report-only error text remains as the fallback).
