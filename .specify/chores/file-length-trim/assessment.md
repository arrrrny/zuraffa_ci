# Assessment — Trim `lib/src/file_length_check.dart` to <=600 LOC on PR #367 (issue #411)

## Summary
`zci file-length-check` (implemented in `lib/src/file_length_check.dart`) enforces a
600-line ceiling over hand-written `lib/src` files — but its own implementation grew
to 620 lines in PR #367's review-fix commit `3164397`, so the gate fails on the very
file that enforces it. This chore trims the implementation back under the ceiling
without dropping the #323 hardening behavior (allowlist duplicate/non-positive/repo-
escaping rejection, root deduplication, `followLinks: false`), registers any
extraction in the mutation scope, and re-measures the mutant-mass table.

## Root cause
`3164397` (fix: address review comments on #367) added ~20 lines to
`lib/src/file_length_check.dart` (600 -> 620) without re-running the file-length
gate. The file is the gate's own implementation, so it is both enforcer and
enforc-ee; the pre-existing `lib/src/train/io.dart` (651) violation is fixed
separately by PR #398 (open) and does not appear on this branch's gate output.

## Scope
- `lib/src/file_length_check.dart` — extract the pure recursive glob-expansion
  helper `_expandGlobDirs` into `lib/src/file_length_check_glob.dart` (pure move:
  the helper has no instance state; the command surface and all #323 hardening
  behavior are unchanged). Main file 620 -> 572; new helper 64.
- `mutation-scope.xml` — register the new file (every hand-written `lib/src` file
  is mutation-scoped, enforced by `mutation_scope_inventory_test`).
- `mutation-weights.txt` — re-measure the mutant-mass census (new file + the
  relocated helper's mutants). The re-measure also refreshed counts for files the
  long-lived branch had changed since the last measurement.
- `test/file_length_check_test.dart` — add a regression test that runs the real
  gate against the checkout's `lib/src` and asserts the 600-line ceiling (red
  before the trim, green after).

Out of scope: `lib/src/train/io.dart` (fixed separately by PR #398, open), any
behavior change to the allowlist/roots/symlink logic, and unrelated refactors.

## Remediation
1. Extract the pure `_expandGlobDirs(segments, index, current)` to
   `lib/src/file_length_check_glob.dart` as `expandGlobDirs`; `_expandRoot` calls
   it. Behavior-identical (verified by the full hardening suite).
2. Register the new file in `mutation-scope.xml`; re-run the mutation gate census
   (`--measure-weights`) to refresh `mutation-weights.txt`.
3. Add the repo-gate regression test (red committed first, green with the fix).
4. Verify: gate exits 0; `test/file_length_check_test.dart` green; caller slice
   (`cli_test`, `reusable_workflows_test`) green; `dart analyze --fatal-infos`
   clean; `dart format --set-exit-if-changed` clean; mutation inventory green.

## Acceptance (issue #411)
- [ ] `lib/src/file_length_check.dart` on PR #367 head is <=600 lines and
      `dart run zuraffa_ci:zci file-length-check --roots lib/src --format text`
      exits 0.
- [ ] `dart analyze --fatal-infos` and
      `dart format --output=none --set-exit-if-changed .` exit 0.
- [ ] `test/file_length_check_test.dart` passes with all #323 hardening tests intact.
- [ ] PR #367 body evidence updated with the command outputs.