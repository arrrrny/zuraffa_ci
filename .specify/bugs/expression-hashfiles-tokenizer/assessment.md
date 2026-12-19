# Bug Assessment: hashFiles walk and if: single-quote tokenizer

- **Slug**: expression-hashfiles-tokenizer
- **Created**: 2026-12-19
- **Source**: https://github.com/arrrrny/zuraffa_ci/issues/135 (host github.com - allowlisted)
- **Verdict**: valid
- **Severity**: high

## Report (summarized)

Issue #135 reports two defects in `lib/src/expression.dart`:

1. `ExpressionContext.hashFiles` walks the whole repo including `.git/`,
   `build/`, `.dart_tool/`, follows symlinks (crashing on broken/cyclic ones),
   buffers every matched file in one `List<int>`, and concatenates raw bytes
   without boundaries, so `a="ab", b="c"` hashes like `a="a", b="bc"`.
2. `_tokenizeCondition` backslash-escapes inside single-quoted strings, while
   GitHub Actions escapes a single quote by doubling it (`''`) and treats `\`
   literally. `'it''s'` mis-tokenizes and `'foo\'` throws unterminated string.

## Symptom

`${{ hashFiles(...) }}` is slow and unsafe on a real repo, can crash on a
symlink, and is not a faithful content identity; `if:` conditions with a
doubled quote or a trailing backslash evaluate as unknown (`null`) instead of
their real value.

## Reproduction

1. `hashFiles('**')` over a temp tree with a broken/cyclic/outward symlink, a
   `.git/` directory, and two file splits of the same bytes.
2. `evaluateCondition("'it''s' == 'it''s'")` and
   `evaluateCondition(r"'foo\' == 'foo\'")`.
3. Covered by the added tests in `test/expression_test.dart` and
   `test/runner_test.dart`.

## Suspected Code Paths

- `lib/src/expression.dart:318` - `ExpressionContext.hashFiles`
- `lib/src/expression.dart:426` - `_tokenizeCondition`

## Root Cause Hypothesis

High confidence. `Directory.listSync(recursive: true)` defaults to
`followLinks: true` and has no directory pruning; the bytes of every file are
appended to one growing list before a single `sha256Hex`; and the tokenizer's
escape branch runs for both quote kinds instead of applying GitHub's
single-quote doubling rule.

## Proposed Remediation

**Preferred**: walk manually with `listSync(followLinks: false)`, pruning
`.git`/`.dart_tool`/`build`/`.pub-cache` unless a pattern names the directory;
hash each file's relative path together with its own digest into a manifest
(one file in memory at a time); in the tokenizer, handle `''` inside single
quotes, keep `\` literal there, and keep the double-quote backslash extension.

**Files likely to change**:
- `lib/src/expression.dart`
- `test/expression_test.dart`
- `test/runner_test.dart`

**Tests to add or update**:
- symlink safety (broken, cyclic, outward link)
- `.git` exclusion and explicit `.git` matching
- boundary collision and rename resistance
- doubled single quote and trailing backslash in `if:`

## Risks & Considerations

- The digest is not byte-for-byte GitHub's; the contract is only that equal
  trees hash equally and distinct trees differ.
- Skipping heavyweight directories changes the digest of trees that contain
  them; a pattern that names the directory still includes it.

## Open Questions

- None.
