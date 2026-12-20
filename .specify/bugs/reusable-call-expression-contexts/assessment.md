# Bug Assessment: reusable-call expression contexts

- **Slug**: reusable-call-expression-contexts
- **Created**: 2026-12-20T14:40:00Z
- **Source**: https://github.com/arrrrny/zuraffa_ci/issues/170 (github.com: allowlisted; body read via `gh issue view`, no page fetch needed)
- **Verdict**: valid, reproduced locally
- **Severity**: high

## Report (verbatim or summarized)

`local_ci` (1.4.0 at report time, 1.5.0 on this tree) cannot simulate a
federated-plugin repo's CI: it does not resolve `workflow_call` input
**defaults** in step expressions, and it does not support
`needs.<job>.outputs.*`. Both keep the merge gate permanently red on a green
tree. The reporter reproduced on `arrrrny/zuraffa_messaging` PR #12 and named
three symptoms:

1. `${{ inputs.manifest-profile }}` stays unresolved when the caller omits the
   input, although the callee declares `default: ecosystem-flutter`.
2. `${{ needs.guard.outputs.base }}` is unsupported even though `guard` ran in
   the same invocation, and a step whose `if:` cannot be evaluated is **run**
   instead of skipped.
3. `dart pub global activate` succeeds but the next step cannot find the
   activated executable (`zfa: command not found`, exit 127) because the pub
   cache bin directory is not on the step's PATH.

## Symptom

A reusable workflow sees an empty value for an input the caller did not pass
even though the callee declared a default; a callee job cannot read a sibling
callee job's declared output because the inlined job ids no longer match the
`needs.<id>` names written in the callee; an unevaluable `if:` executes the
step anyway; and globally activated Dart tools are unreachable from later
steps.

## Reproduction

On this tree (`fix/issue-170`, base `11e9611`), with a local caller/callee
pair and `dart run bin/zci.dart --repo <fixture>`:

- Callee declares `inputs.manifest-profile.default: ecosystem-flutter`, caller
  passes nothing, step echoes `${{ inputs.manifest-profile }}`:
  `PROFILE=` (expected `ecosystem-flutter`).
- Callee `guard` declares `outputs.base`, callee `diff` needs it and sets
  `env.BASE: ${{ needs.guard.outputs.base }}`:
  `! Emit the changed scope: skipped (unsupported expression: ${{ needs.guard.outputs.base }})`.
  The same expression in a non-reusable workflow resolves correctly
  (`BASE=origin/master`), which isolates the defect to the inline rename.
- A step with `if: steps.changed.outputs.run == 'true'` where `changed` never
  ran: `! Sweep the changed scope: if: not evaluated (...)` followed by
  `sweep ran` (the step executed).
- PATH: the ambient shell already carries `~/.pub-cache/bin` here, so the
  missing entry is only observable with a scrubbed PATH; the step env in
  `step_executor.dart` only ever adds `$GITHUB_PATH` lines and the ambient
  PATH.

## Suspected Code Paths

- `lib/src/workflow_loader.dart:_expandCall` — builds `inputs` from the
  caller's `with:` only; never merges the callee's
  `on.workflow_call.inputs.<name>.default`.
- `lib/src/workflow_loader.dart:_expandCall` / `_inlinedJob` — rewrites
  `CiJob.needs` to `caller__callee` ids but leaves every `needs.<callee-id>`
  reference inside the callee's step and job expressions untouched.
- `lib/src/runner.dart:_needsOutputsFor` / `_jobOutputs` — outputs are keyed by
  the inlined id, so the untouched callee expression misses.
- `lib/src/runner/step_executor.dart` (the `if:` gate) — a null
  `evaluateCondition` result records a gap and falls through to execution.
- `lib/src/runner/step_executor.dart` (step env) — PATH = `$GITHUB_PATH` lines
  + ambient PATH; no pub cache bin.

## Root Cause Hypothesis

High confidence. The loader inlines a reusable workflow's jobs under
`<caller>__<callee>` ids and rewrites the `needs:` graph accordingly, but the
expression strings keep the callee's original names, and the callee's declared
input defaults are not folded into the caller's `with:` map. The runner then
resolves both contexts to nothing. The unknown-`if:` fall-through is an
explicit, now-outdated policy choice ("run the step and record a gap"), and
PATH simply inherits the lane's ambient value.

## Proposed Remediation

**Preferred**:

1. Parse `on.workflow_call.inputs.<name>.default` (stringified) when a callee is
   read and merge it under the caller's `with:` values (caller wins) in
   `_expandCall`.
2. When inlining a callee job, rewrite `needs.<callee-id>` references to the
   inlined ids across the callee job's expression-bearing fields (steps' run,
   working-directory, env, with, if, continue-on-error; the job's if, env,
   outputs, continue-on-error, concurrency group).
3. Treat an unevaluable step `if:` as a skip: record the gap and a skipped
   step result instead of executing.
4. Prepend the pub cache bin directory (`$PUB_CACHE/bin`, else
   `$HOME/.pub-cache/bin`) to every step's PATH after the `$GITHUB_PATH`
   entries.

**Files likely to change**:
- `lib/src/workflow_loader.dart`
- `lib/src/runner/step_executor.dart`
- `lib/src/paths.dart` (the pub cache bin resolution, unit-testable)
- `test/reusable_workflow_test.dart`
- `test/step_conditions_test.dart`
- `test/runner_test.dart`
- `test/paths_test.dart`

**Tests to add or update**:
- an input default applies when the caller omits it, and `with:` overrides it;
- a callee job resolves `needs.<callee-id>.outputs` (env, if, job outputs);
- a `needs` reference to an id outside the callee is left untouched;
- a step with an unevaluable `if:` is skipped, records the gap and does not run;
- a step sees the pub cache bin on PATH (and the resolver honors `PUB_CACHE`
  over `$HOME/.pub-cache`).

## Risks & Considerations

- The renaming must stay inside `${{ }}` blocks for free text (a `run:` script
  may legitimately contain the literal `needs.x`), and a callee id that
  collides with a caller id must resolve to the callee's job inside the
  callee.
- Skipping an unevaluable `if:` changes a step from "ran with a gap" to
  "skipped with a gap"; the job stays PARTIAL either way, so no green is
  manufactured.
- Any public API change would require regenerating `api.txt`; the preferred
  shape keeps the changes internal.
- `mutation-scope.xml` demands 100% kill on the touched files; each new
  branch needs a test that observes it.

## Open Questions

- None blocking: the issue states the requested behavior for all three
  symptoms.
