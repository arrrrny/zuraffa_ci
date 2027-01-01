# Tasks: `zci zorphy regen`

## Phase 1: Behavior (TDD loop)

- [ ] T001 [B1] `ZorphyCommand` spawns `dart run build_runner build` with
  `--delete-conflicting-outputs` in the package directory and exits `0` on
  success (`lib/src/zorphy.dart`, `test/zorphy_test.dart`)
- [ ] T002 [B2] `--no-delete-conflicting-outputs` omits the flag;
  `--package-path <path>` selects the working directory; the default is the
  command root (`lib/src/zorphy.dart`, `test/zorphy_test.dart`)
- [ ] T003 [B3] Preconditions: a directory without `pubspec.yaml` or without
  `build.yaml` is a usage error, exit `2`, naming the directory
  (`lib/src/zorphy.dart`, `test/zorphy_test.dart`)
- [ ] T004 [B4] A failing build_runner exits `1` and quotes the output tail on
  stderr — fail-closed (`lib/src/zorphy.dart`, `test/zorphy_test.dart`)
- [ ] T005 [B5] `--dry-run` prints the exact command and spawns nothing
  (exit `0`); `--help` exits `0`; a missing `regen` action or an unknown flag
  is a usage error, exit `2` (`lib/src/zorphy.dart`, `test/zorphy_test.dart`)

## Phase 2: Non-behavior wiring & verification

- [ ] T006 Dispatch `case 'zorphy':` in `lib/src/cli.dart` with dispatch
  coverage in `test/cli_test.dart`
- [ ] T007 `zorphy` entry in `_subcommandsHelp` (`lib/src/cli/options.dart`)
  and the `test/help_texts.dart` golden
- [ ] T008 Barrel export in `lib/zuraffa_ci.dart`; regenerate `api.txt` and
  verify `dart run api_summary --check`
- [ ] T009 `mutation-scope.xml` + `mutation-weights.txt` entries for
  `lib/src/zorphy.dart`; scoped mutation sweep clean (100% kill rate)
- [ ] T010 Docs: `AGENTS.md` subcommand list, `README.md`, `CHANGELOG.md`
- [ ] T011 Gates: `dart analyze --fatal-infos`, `dart format
  --set-exit-if-changed`, `dart test -j 2`, `zfa tdd verify --branch`, and
  `specs/005-zci-zorphy-regen/tdd/verification.md`
