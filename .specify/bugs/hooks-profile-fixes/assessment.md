# Bug Assessment: hooks persist --profile, skip *.zorphy.dart in format, flutter analyze, fail closed in runPrePush

- **Slug**: hooks-profile-fixes
- **Created**: 2026-12-29T16:52:14Z
- **Source**: https://github.com/arrrrny/zuraffa_ci/issues/316
- **Verdict**: valid
- **Severity**: high

## Report (verbatim or summarized)

Issue #316 (label: bug) reports four defects in `zci hooks`, all in
`lib/src/hooks/command.dart` at base ref `2af131d`:

1. `install` / `_script` discard `args['profile']` — `install(force: args['force'] as bool)`
   writes `exec zci hooks run pre-commit "$@"`, so `zci hooks install --profile
   ecosystem-flutter` silently installs a `kernel` hook.
2. `runPreCommit` formats ALL staged `.dart` files, including generated
   `*.zorphy.dart` (contradicting #249 / `reusable-federated-plugin.yml`).
3. `runPreCommit` always runs `dart analyze --fatal-infos`, even when
   `pubspec.yaml` declares Flutter (should be `flutter analyze --fatal-infos`).
4. `runPrePush` fail-opens: when `git merge-base --is-ancestor` exits with an
   unexpected code (`!= 0 && != 1`) or `git rev-list --merges` exits non-zero,
   it logs/ignores the failure and returns `0`.

## Symptom

A Flutter-profile install installs a kernel hook; generated `*.zorphy.dart`
staged in a commit get reformatted by the pre-commit hook (wrongting generated
output); Flutter repos get `dart analyze` instead of `flutter analyze`; and a
pre-push that cannot resolve a ref silently passes when git errors with a
non-`0`/`1` exit code.

## Reproduction

1. In a git repo, `zci hooks install --profile app` then read `.git/hooks/pre-commit` —
   it contains `exec zci hooks run pre-commit "$@"` with no `--profile app`.
2. Stage a `*.zorphy.dart` (plus a normal `.dart`) and run `zci hooks run pre-commit` —
   `dart format` is invoked on the generated file.
3. In a Flutter package, stage a Dart file and run `zci hooks run pre-commit` —
   the process runs `dart analyze`, not `flutter analyze`.
4. In a scratch repo, run `zci hooks run pre-push` with a ref line whose
   `git merge-base --is-ancestor` exits 128 (unknown revision) — the hook exits
   `0` (fail-open) instead of `1`.

## Suspected Code Paths

- `lib/src/hooks/command.dart:111` — `install(force: args['force'] as bool)` discards `profile`.
- `lib/src/hooks/command.dart:155-161` — `_script` emits no `--profile` for pre-commit.
- `lib/src/hooks/command.dart:279-336` — `runPreCommit` formats every staged `.dart` and always runs `dart analyze`.
- `lib/src/hooks/command.dart:344-413` — `runPrePush` skips (returns 0) on unexpected git exit codes.

## Root Cause Hypothesis

High confidence: `run` never forwards the parsed `--profile` option to `install`,
`_script` has no profile parameter, `runPreCommit` treats every staged `.dart`
identically and hardcodes `dart`, and `runPrePush` treats any non-`0`/`1` git
exit as "skip" instead of "fail". Each is a local omission in `command.dart`,
not an upstream dependency.

## Proposed Remediation

**Preferred** (per the issue's implementation plan, smallest diff):
- `run`: pass `profile: args['profile'] as String` into
  `install({bool force = false, String profile = 'kernel'})`; `_script` emits
  `exec zci hooks run pre-commit --profile $profile "$@"` (pre-push unchanged).
- `runPreCommit`: filter `*.zorphy.dart` out of the `dart format` input (skip
  format cleanly when none remain, still analyze + manifest-check); read
  `pubspec.yaml` at `root` via `loadYaml` and run `flutter analyze
  --fatal-infos` when `pubspecDeclaresFlutter(doc)` is true, else `dart analyze`.
- `runPrePush`: set `failed = true` when `ancestor.exitCode != 0 && != 1` or
  when `dropped.exitCode != 0`, reporting the git exit code.
- Regenerate `api.txt` (`dart run zuraffa_ci:api_summary --write`) because
  `install` gains the optional named `profile` param.

**Files likely to change**:
- `lib/src/hooks/command.dart`
- `test/hooks_command_test.dart` (failing-first tests for all four fixes + the two existing assertions that encoded the buggy stubs/fail-open)
- `api.txt` (regenerated after the signature change)

**Tests to add or update**: six failing-first regression tests (profile stub,
zorphy format exclusion, flutter analyze, fail-closed on merge-base 128 and
rev-list 2) plus updates to the exact-stub and unknown-commit assertions.

## Risks & Considerations

- The default stub now carries `--profile kernel` explicitly, so the existing
  exact-stub assertion must be updated to the corrected output (not a behavior
  regression — the profile is now persisted by construction).
- `runPrePush` now exits `1` when git cannot compare refs, so the existing
  "unknown commit" assertion changes from `0` to `1` (fail-closed is the fix).
- `pubspec.yaml` absence/non-YAML must fall back to `dart analyze`
  (`pubspecDeclaresFlutter` returns false for a non-Map).

## Open Questions

None — the issue is fully specified by its body and the implementation plan.