# Implementation Plan: `zci zorphy regen`

## Design Decisions

1. **One new flat module `lib/src/zorphy.dart`** holding `ZorphyCommand`,
   mirroring the `version.dart` / `deps.dart` flat pattern. Its paired test is
   exactly `test/zorphy_test.dart` (the TDD pairing rule: strip `lib/src/`,
   replace `.dart` with `_test.dart`). Keeping a single file keeps the module
   under the 600-line ceiling and the mutation scope to one entry.
2. **Reuse the package's one spawn primitive**: the default step is
   `processRun` from `lib/src/process.dart` ("the one way this package spawns
   a subprocess"), injected as the existing `ProcessStep` typedef
   (`lib/src/workspace_command/model.dart`) so tests record calls instead of
   spawning build_runner. No network, no real suite in tests.
3. **Dispatch**: `case 'zorphy':` in the `runLocalCi` switch in
   `lib/src/cli.dart`, passing `root` (the current directory) like every other
   subcommand; `ZorphyCommand.run` handles the `regen` action and flags.
4. **Flags**: `--package-path <path>` (default: the command root),
   negatable `--delete-conflicting-outputs` (default **on** — a regen must
   overwrite stale generated outputs), `--dry-run`, `--help`.
5. **Preconditions are usage errors (exit 2)**: no `pubspec.yaml` or no
   `build.yaml` in the package directory — the zorphy builder is configured
   in `build.yaml`, and without it a regen would silently do nothing.
6. **Exit-code contract**: `0` success / dry-run / help, `1` build_runner
   failure (stderr quotes the output tail), `2` usage error. This matches the
   repo's exit-code contract (a failed step is `1`, never a pass).
7. **Wiring**: barrel export `export 'src/zorphy.dart' show ZorphyCommand;`
   in `lib/zuraffa_ci.dart`, `zorphy` entry in `_subcommandsHelp`
   (`lib/src/cli/options.dart`), `api.txt` regenerated, and
   `mutation-scope.xml` + `mutation-weights.txt` entries for the new file
   (measured mutant count from a scoped sweep, 100% kill rate required).

## Affected Files

- `lib/src/zorphy.dart` — new: `ZorphyCommand` (paired: `test/zorphy_test.dart`)
- `lib/src/cli.dart` — `zorphy` dispatch case + import
- `lib/src/cli/options.dart` — `_subcommandsHelp` entry
- `lib/zuraffa_ci.dart` — barrel export
- `test/zorphy_test.dart` — new paired command tests (recorded `ProcessStep`)
- `test/cli_test.dart` — dispatch coverage for `zorphy`
- `test/help_texts.dart` — help golden update
- `api.txt` — regenerated golden
- `mutation-scope.xml`, `mutation-weights.txt` — new file entries
- `AGENTS.md`, `README.md`, `CHANGELOG.md` — subcommand docs
- `specs/005-zci-zorphy-regen/` — spec, plan, tasks, tdd artifacts
