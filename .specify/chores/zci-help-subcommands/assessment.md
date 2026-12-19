# Chore Assessment: `zci --help` subcommands block is mangled

- **Slug**: zci-help-subcommands
- **Created**: 2026-12-19
- **Source**: user request (no tracked issue)
- **Verdict**: in scope
- **Size**: small

## Report (verbatim or summarized)

> The first section of `zci --help` is well organized, but the subcommands part
> is clobbered, mangled. Fix that and open a PR on a tmp clone.

The rendered block confirms it:

- `publish-check`'s continuation line is indented 18 spaces, not the 16 its
  first option starts at.
- `api-golden check ...` and `write ...` are glued together; `write` reads as an
  option of `check`.
- Only 5 of the 15 commands carry a description, and every one sits at the same
  10-space indent, which is not a stable column for any of them.
- `Subcommands` starts on the line right after `-h, --help`, with no blank
  separator.

## Summary

`_subcommandsHelp` in `lib/src/cli/options.dart` is a hand-maintained constant
appended to `ArgParser.usage` in `lib/src/cli.dart`, pinned line for line by
`test/help_text_test.dart`. It is an index, not a second options manual: its
header already points at `zci <command> --help`. The fix turns it into a
uniformly aligned index - one entry per subcommand, a description for each,
continuation lines at one column - so it cannot render as a clobbered block.

## Constitution Check

`AGENTS.md` is the active contract:

- **English only**: help text and artifacts are written in English.
- **TDD**: the golden pin in `test/help_text_test.dart` is updated first and
  watched fail before the constant changes.
- **Dependency floor**: no dependency change.
- **`dart analyze --fatal-infos`, `dart format --set-exit-if-changed`,
  `dart test -j 2`**: run in the clone before the PR.
- **Generated code**: none touched.
- **Mutation gate**: `lib/src/cli/options.dart` and `lib/src/cli.dart` are in
  `mutation-scope.xml`; the exact golden pin kills any string or newline
  mutant.

## Affected Paths

- `lib/src/cli/options.dart` - rewrite `_subcommandsHelp` as an aligned index.
- `lib/src/cli.dart` - one blank line between `parser.usage` and the block.
- `test/help_text_test.dart` - the new golden expectation.
- `.specify/chores/zci-help-subcommands/` - this assessment, `implement.md`,
  `pr.md`.

## Proposed Approach

Keep the 15 subcommands in dispatcher order, align the name column, and give
every entry a one-line description wrapped at a fixed continuation column.
Drop the partial per-command flag lists: they drift from the real parsers
(`manifest-check` omits `federated-plugin`, `coverage` lists 6 of its 15
options, `janitor` omits `-v` and `--progress`) and `zci <command> --help` is
the authoritative surface the header points at.

**Alternatives**:

- Keep the flag lists and only fix indentation - rejected: leaves the stale,
  partial synopses (the drift that produced the mangling) in place and keeps
  `api-golden`'s two subcommands ambiguous.
- Generate the index from each command's `ArgParser` - a larger refactor: the
  parsers are built inside each command; out of scope for this chore.

**Verification to run** (in the clone):

- `dart test -j 2 test/help_text_test.dart` (red, then green)
- `dart analyze --fatal-infos`
- `dart format --set-exit-if-changed .`
- `dart test -j 2`
- `dart run bin/zci.dart api-golden check` (no public API change expected)

## Risks & Considerations

- The golden pin is exact: any unseen character difference fails until the
  constant and the expectation match.
- The mutation gate runs in CI; the golden pin is the killer for both changed
  files.

## Open Questions

- None. If the maintainer prefers the per-command flag synopsis, the index can
  grow an optional second line per entry.
