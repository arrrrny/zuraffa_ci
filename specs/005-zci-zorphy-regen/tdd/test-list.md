# TDD Test List — `005-zci-zorphy-regen`

| ID | Level | AC | Behavior | Test file | Status |
|---|---|---|---|---|---|
| B1 | acceptance | AC-1, AC-2, AC-4 | `zci zorphy regen` spawns `dart run build_runner build --delete-conflicting-outputs` in the package directory and exits `0` on success | `test/zorphy_test.dart` | DONE |
| B2 | acceptance | AC-2, AC-3 | `--no-delete-conflicting-outputs` omits the flag; `--package-path` selects the working directory; the default is the command root | `test/zorphy_test.dart` | DONE |
| B3 | acceptance | AC-5, AC-6 | Missing `pubspec.yaml` or `build.yaml` in the package directory is a usage error, exit `2`, naming the directory | `test/zorphy_test.dart` | DONE |
| B4 | acceptance | AC-4 | A failing build_runner exits `1` and quotes the output tail (fail-closed), truncating to the last ten lines | `test/zorphy_test.dart` | DONE |
| B5 | acceptance | AC-7, AC-8 | `--dry-run` prints the exact command and spawns nothing (exit `0`); `--help` exits `0`; missing `regen` action or unknown flag exits `2` | `test/zorphy_test.dart` | DONE |
| B6 | acceptance | AC-9 | `zci` dispatch routes `zorphy` to `ZorphyCommand`; `zci --help` lists the subcommand; help goldens and `api.txt` match | `test/help_text_test.dart` (real-CLI pin), `api.txt` | DONE |
