---
feature: coverage-resolver-package-config
loop: outside-in
profile: .specify/memory/tdd-profile.md
spec_criteria: 4
planned_at: 6358e0a
updated_at: 6358e0a
suite_baseline: green
---

# Test List: Scope the coverage resolver to the measured package

## Outer loop: acceptance behaviors

| id | behavior | traces | kind | state | test |
| --- | --- | --- | --- | --- | --- |
| A1 | Dependency raw hit maps never reach formatter parsing or merging | AC-1 | characterization | BASELINE | test/coverage_command_test.dart |
| A2 | The formatter receives an explicit package config containing only the measured package, generated without parsing consumer JSON | AC-2 | example | DONE | test/coverage_command_test.dart |
| A3 | Target package/file sources, symlinked roots, custom lib measurement paths, and bootstrap records still resolve for the standard lib layout | AC-3 | example | DONE | test/coverage_command_test.dart |
| A4 | Final lcov stays package-local and real formatter timing is recorded | AC-4 | acceptance | DONE | test/coverage_command_test.dart |

## Verification commands

- Focused RED/GREEN: `dart test -j 2 test/coverage_command_test.dart --plain-name "the formatter receives only the measured package config"`
- File: `dart test -j 2 test/coverage_command_test.dart`
- Full suite: `dart test -j 2`
- Analyze: `dart analyze --fatal-infos`
- Format: `dart format --output=none --set-exit-if-changed .`
