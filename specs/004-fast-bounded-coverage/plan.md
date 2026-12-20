# Implementation Plan: Fast and Bounded `zci coverage`

## Design Decisions

1. **Stay strictly within the existing `lib/src/coverage/` module** (`lcov.dart`, `command.dart`, `bootstrap.dart`) so zero new files enter `mutation-scope.xml` and the change stays minimal.
2. **Use `--package=.` and `--report-on=<libRelative>`** in `coverage:format_coverage` (verified via `dart run coverage:format_coverage --help`: `--packages` is deprecated; `--package` is the supported flag).
3. **Add `LcovReport.merge(Iterable<LcovReport>)` and `LcovReport.toLcov()`** in `lib/src/coverage/lcov.dart`:
   - Keeps lcov parsing, merging, and serialization cohesive in one zero-dependency class.
   - Reuses sorted `LcovRecord` invariants (`LF`/`LH` recomputed from `DA`).
4. **Normalize `--tags` / `--exclude-tags` via a small helper `_parseTags`**:
   - Accepts repeatable flags (`--exclude-tags a --exclude-tags b`) and comma-separated lists (`--exclude-tags a,b`).
   - Rejects empty entries (e.g. `""` or `"a,"`) with exit code `2`.
   - Includes sorted `tags` and `excludeTags` in `_coverageReuseKey`.
5. **Chunked batch execution via `--batch-size <N>`**:
   - Lists `*_test.dart` files under `testDir`, sorted as relative POSIX paths.
   - Partitions into chunks of size `N`, then appends `[bootstrap]` as its own final batch so importing all `lib/` sources never inflates a test worker's RAM.
   - Each Dart batch writes raw VM JSON into `workdir/batch_$i/raw`, formats immediately with `--package=. --report-on=$libRelative`, parses into `LcovReport`, then deletes `workdir/batch_$i/raw` in a `finally` block before moving to the next batch.
   - Each Flutter batch writes to `workdir/batch_$i/lcov.info` (falling back to checkout `coverage/lcov.info` if produced there and cleaning it up if `!coverageExisted`).
   - Merges all parsed reports and writes the merged lcov to `lcovPath` (and `--reuse-coverage` cache if enabled).
6. **Direct grading via `--lcov-input <path>`**:
   - Mutually exclusive with `--batch-size` (exit `2`).
   - Missing file exits `2`.
   - Resolves relative paths against `root`, calls `measureAndReport(inputFile)` directly without spawning test or format processes or writing the bootstrap test.

## Affected Files

- `lib/src/coverage/lcov.dart` — `LcovReport.merge`, `LcovReport.toLcov`
- `lib/src/coverage/command.dart` — `--tags`, `--exclude-tags`, `--batch-size`, `--lcov-input`, `--package=. --report-on=<libRelative>`, batch execution, cache key update, help text
- `test/coverage_lcov_test.dart` — unit tests for `merge` and `toLcov`
- `test/coverage_command_test.dart` — command tests for all new flags and behaviors
- `test/help_texts.dart` — updated `coverageHelp` golden
- `api.txt` — regenerated via `dart run api_summary --write`
