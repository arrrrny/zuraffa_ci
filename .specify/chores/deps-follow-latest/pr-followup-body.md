Follow-up to #430 (merged at `cdc16de`). The pool's review fixes grew `lib/src/deps.dart` from 92 to 107 mutants; the graded sweep on the merged tree found **1 survivor** in the new `handPinnedFleetEntries` block scanner:

```
survived  lib/src/deps.dart:109 builtin.op.leq
  Original: if (nextIndent <= indent) break; // a sibling key ends the block
  Mutation: if (nextIndent == indent) break;
```

No test exercised a block line *less* indented than the fleet key, so the `<=` → `==` mutant survived: under it, a top-level key directly after a `git:`/`path:` body (indent 0 < 2) would be swallowed into the pin's `declared` text instead of ending the block.

## Change

- `test/deps_test.dart` (+19): a `git:` block followed directly by a top-level section header. Under the mutant the header leaks into `declared`; the test pins `declared` to exactly the block body. Red under the mutant, green on the real code (proved by hand before the sweep).
- `.specify/chores/deps-follow-latest/implement.md`: the 107-mutant census and sweep evidence.

`lib/src/deps.dart` is unchanged from `master`.

## Verification (on this tree, isolated worktree)

- `zmutation_gate --config .specify/chores/deps-follow-latest/mutation-deps.xml --allow-local-full` → `mutants: 107 (107 killed, 0 excluded by proof, 0 survived)`, `mutation_gate: pass`, rating A, 11m39s
- `dart test test/deps_test.dart` → 42/42
- `dart format --set-exit-if-changed` → clean; `dart analyze --fatal-infos` → clean (re-run below before merge)

## Notes

- The kill was written before #430 merged but landed on the PR branch after the merge commit (`cdc16de` 07:36Z vs push 07:44Z), so it travels as its own PR.
- `skill sync: n/a` (test + chore record only; no exported behavior change).
