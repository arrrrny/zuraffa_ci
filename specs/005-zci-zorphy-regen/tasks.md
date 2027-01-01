# Tasks: `zci zorphy regen`

## Phase 1: Behavior (TDD loop)

- [x] T001 [B1] `ZorphyCommand` spawns `dart run build_runner build` with
  `--delete-conflicting-outputs` in the package directory and exits `0` on
  success (`lib/src/zorphy.dart`, `test/zorphy_test.dart`)
- [x] T002 [B2] `--no-delete-conflicting-outputs` omits the flag;
  `--package-path <path>` selects the working directory; the default is the
  command root (`lib/src/zorphy.dart`, `test/zorphy_test.dart`)
- [x] T003 [B3] Preconditions: a directory without `pubspec.yaml` or without
  `build.yaml` is a usage error, exit `2`, naming the directory
  (`lib/src/zorphy.dart`, `test/zorphy_test.dart`)
- [x] T004 [B4] A failing build_runner exits `1` and quotes the output tail
  (last ten lines) — fail-closed (`lib/src/zorphy.dart`, `test/zorphy_test.dart`)
- [x] T005 [B5] `--dry-run` prints the exact command and spawns nothing
  (exit `0`); `--help` exits `0`; a missing `regen` action or an unknown flag
  is a usage error, exit `2` (`lib/src/zorphy.dart`, `test/zorphy_test.dart`)

## Phase 2: Non-behavior wiring & verification

- [x] T006 Dispatch `case 'zorphy':` in `lib/src/cli.dart`; dispatch coverage
  through the real-CLI help pin in `test/help_text_test.dart`
- [x] T007 `zorphy` entry in `_subcommandsHelp` (`lib/src/cli/options.dart`)
  and the `test/help_text_test.dart` pins (`zorphyHelp` imported from the
  barrel, `_flatHelp` updated)
- [x] T008 Barrel export in `lib/zuraffa_ci.dart`; `api.txt` regenerated and
  `dart run zuraffa_ci:api_summary --check` passes
- [x] T009 `mutation-scope.xml` + `mutation-weights.txt` entries for
  `lib/src/zorphy.dart` (16 mutants, measured per-line census and span rows);
  focused sweep clean: 16/16 detected, killRate 1.0
- [x] T010 Docs: `AGENTS.md` subcommand list, `README.md`, `CHANGELOG.md`
  `[Unreleased]`
- [x] T011 Gates: `dart analyze --fatal-infos`, `dart format
  --set-exit-if-changed`, full suite + coverage floor, `api_summary --check`,
  `zfa tdd verify --branch` — see `tdd/verification.md`
