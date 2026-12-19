# Chore Implementation: `zci --help` subcommands index

- **Slug**: zci-help-subcommands
- **Implemented**: 2026-12-19
- **Assessment**: ./assessment.md
- **Status**: applied
- **Branch**: `chore/zci-help-subcommands` (worked in a tmp clone,
  `/tmp/zuraffa_ci_help_subcommands`, as requested)

## Summary

Rewrote `_subcommandsHelp` as a uniformly aligned index - one entry per
subcommand, a description for each, continuation lines at one fixed column -
and put a blank line between the options section and the index.

## Changes

| File | Change | Notes |
|---|---|---|
| `lib/src/cli/options.dart` | modified | `_subcommandsHelp` is an aligned index; the partial flag lists are gone (they had drifted from the real parsers). |
| `lib/src/cli.dart` | modified | `parser.usage` and the index are separated by a blank line. |
| `test/help_text_test.dart` | modified | `_flatHelp` golden updated to the new output. |
| `.specify/chores/zci-help-subcommands/assessment.md` | added | This chore's assessment. |

## Verification

- **Red first**:
  `dart test test/help_text_test.dart -n 'the flat command --help is pinned'`
  failed at offset 4374 - expected the blank separator plus the index, got the
  old block.
- `dart test test/help_text_test.dart` → All tests passed (9).
- `dart format --output=none --set-exit-if-changed lib test` → 120 files, 0
  changed.
- `dart analyze --fatal-infos` → No issues found.
- `dart run bin/zci.dart api-golden check` → OK (no public API change).
- `dart run bin/zci.dart --help` → the rendered index, 80 columns at most.
- `dart test -j 2` → All tests passed (1393).

## Deviations from Assessment

None.

## Follow-ups

- The mutation gate runs in CI; the exact golden pin kills any mutant of the
  string or of the separator newline in both changed files.
