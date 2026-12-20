---
feature: flutter-lcov-output-collision
loop: outside-in
profile: .specify/memory/tdd-profile.md
spec_criteria: 4
planned_at: 11e9611
updated_at: 11e9611
suite_baseline: unknown
---

# Test List: Preserve Flutter's requested lcov output

## Outer loop: acceptance behaviors

| id | behavior | traces | kind | state | test |
| --- | --- | --- | --- | --- | --- |
| A1 | A relative Flutter `--lcov coverage/lcov.info` keeps a valid requested report (`a Flutter --lcov aliases its checkout report and keeps the requested output`) | AC-1 | acceptance | GREEN | test/coverage_command_test.dart |
| A2 | The Flutter checkout-output alias regression fails on the old implementation (`a Flutter --lcov aliases its checkout report and keeps the requested output`) | AC-2 | example | GREEN | test/coverage_command_test.dart |
| A3 | Absolute/normalized aliases never self-copy and pre-existing user files survive (`normalized Flutter --lcov aliases preserve the report and existing files`; `cleanup preserves unrelated files beside the requested report`; `a stale checkout report is not accepted as new Flutter output`) | AC-3 | example | GREEN | test/coverage_command_test.dart |
| A4 | Batched Flutter reports merge to the requested path and red suites keep exit 3 (`--batch-size merges flutter batches including coverage/lcov.info fallback`; `a later Flutter batch cannot reuse the previous batch report`; `a red Flutter suite removes an undelivered requested report`) | AC-4 | acceptance | GREEN | test/coverage_command_test.dart |
| A5 | The overwrite diagnostic requires an actually changed checkout report, and relative `--lcov` help names package-root resolution (`the overwrite diagnostic requires a changed Flutter checkout report`; `--lcov help names the package-root resolution for relative paths`) | PR #174 review | regression | GREEN | test/coverage_command_test.dart |

## Verification commands

- Focused RED/GREEN: `dart test -j 2 test/coverage_command_test.dart --plain-name "a Flutter --lcov aliases its checkout report and keeps the requested output"`
- File: `dart test -j 2 test/coverage_command_test.dart`
- Full suite: `dart test -j 2`
- Analyze: `dart analyze --fatal-infos`
- Format: `dart format --output=none --set-exit-if-changed .`
- Audit: `zfa tdd verify --branch --base origin/master --no-tasks`
