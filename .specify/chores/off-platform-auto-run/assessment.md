# Chore Assessment: Run off-platform automatically when no job targets this OS

- **Slug**: off-platform-auto-run
- **Created**: 2026-12-19
- **Source**: conversation context (user report: a plain `zci` in `~/Developer/zuraffa_core` on macOS planned 9 `ubuntu-latest` jobs and ran none of them, exit 3; the user asked for automatic execution and for agents to wait on completion instead of polling)
- **Verdict**: in scope
- **Size**: small

## Report (verbatim or summarized)

> "lets say Developer/zuraffa_core when zci is ran ... it does zero job, and it feels
> like a bug, I want it to run automatically in the background with 5400 seconds
> timeout. which is the forklift task limit owns it, currently every agent, polls
> every 5 seconds, which burns tokens for nothing."

Confirmed on this machine: `zci --list` in `zuraffa_core` lists 9 jobs from
`ci.yaml`, every one `runs-on: ubuntu-latest`; a plain run on macOS reports every
job `INCONCLUSIVE-OFF-PLATFORM` and exits 3, so the local gate grades nothing.
`--run-off-platform` already runs those jobs natively with target-OS-labelled
verdicts and calibration-aware exit codes.

## Summary

When every planned job targets another OS, `zci` should run the plan natively
(off-platform) instead of doing nothing and exiting 3. This is a maintenance
change to the engine's default behavior plus the agent-facing guidance; it is
not a feature (no new user-facing capability - `--run-off-platform` already
exists) and not a bug (the exit-3 contract was documented and intentional).

## Constitution Check

`.specify/memory/constitution.md` is the unfilled template, so `AGENTS.md` is the
active contract:

- **English only**: every document, test name and comment stays English.
- **TDD**: the existing `all matching jobs off-platform exits 3` test is rewritten
  to the new expectation first and must fail before the engine change.
- **Dependency floor**: no new dependency.
- **Analyze/format/test**: `dart analyze --fatal-infos`,
  `dart format --set-exit-if-changed`, `dart test -j 2`.
- **Mutation gate**: `lib/src/cli.dart` is in `mutation-scope.xml`; the new
  condition must be killed by tests for every mutator it adds (`&&` to `||`,
  `if` negation, the `isNotEmpty` guard).
- **Generated code**: untouched.

## Affected Paths

- `lib/src/cli.dart:235-250` - plan construction; the only place that knows both
  the requested flag and the built plan.
- `test/cli_test.dart:310-333` - the exit-3 test that pins the old default;
  becomes the red test, plus mixed-plan coverage that keeps the fallback narrow.
- `doc/local-ci-agent-guidelines.md` - exit-3 contract and the
  background/`WaitFor` waiting guidance (already drafted in the clone).
- `AGENTS.md` - exit-code contract table row for `3`.
- `README.md:75-78` - exit-code paragraph.
- `.specify/chores/off-platform-auto-run/` - assessment, implementation and PR
  records.

## Proposed Approach

**Preferred**: in `runLocalCi`, build the plan from the requested
`--run-off-platform` value; when the flag was not requested and every planned
job is off-platform (and the plan is not empty), rebuild the plan with
off-platform execution and print one stderr note naming the host OS. stderr
keeps `--json` stdout a single document. Explicit `--run-off-platform` keeps its
current meaning for a mixed plan (some jobs match, some do not); the fallback
never triggers there, so a foreign job in a mixed plan stays
`INCONCLUSIVE-OFF-PLATFORM`.

**Alternatives**:
- Add an env var / config instead of changing the default - rejected by the
  user, who wants it automatic.
- Change `PlanBuilder` itself - rejected: the builder has no notion of "the
  whole plan is foreign", and keeping the decision in `runLocalCi` keeps
  `plan.dart`'s contract unchanged.

**Paths likely to change**:
- `lib/src/cli.dart`
- `test/cli_test.dart`
- `doc/local-ci-agent-guidelines.md`
- `AGENTS.md`
- `README.md`

**Verification to run**:
- `dart test -j 2 test/cli_test.dart` (red first, then green)
- `dart format --set-exit-if-changed .`
- `dart analyze --fatal-infos`
- `dart test -j 2`
- `zci --dry-run` in `~/Developer/zuraffa_core` (plan unchanged) and a
  `--job`-sliced real run to see the fallback note

## Risks & Considerations

- The default exit-3 contract changes; three documents state it and must move
  together, or the contract drifts.
- Off-platform runs can hit real macOS/Linux environment differences; the
  existing calibration-only logic (#68) keeps those inconclusive rather than red.
- Equivalent mutants in the new condition would redden the mutation gate; the
  mixed-plan test is chosen to kill the `&&`/negation variants.

## Open Questions

- None: the user chose the automatic off-platform default over an env opt-in.
