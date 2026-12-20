# Bug Fix: Preserve Flutter's requested lcov output

- **Slug**: flutter-lcov-output-collision
- **Fixed**: 2026-12-20T15:52:00Z
- **Assessment**: ./assessment.md
- **Status**: applied
- **TDD artifacts**: ./tdd/test-list.md, ./tdd/cycle-log.md, ./tdd/verification.md
- **Branch**: `fix/issue-169-flutter-lcov-collision`
- **Commits**: tests `cc83385`, production `1dbb9f1` (rebased from `187202b` / `a17ef8d`)

## Summary

Flutter coverage now writes batch reports to temporary paths and delivers the successful result to the requested `--lcov` destination. Relative paths resolve against the package root, stale checkout reports are not accepted as new output, and cleanup removes only the known Flutter report rather than recursively deleting user files.

## Changes

| File | Change | Notes |
| --- | --- | --- |
| `lib/src/coverage/command.dart` | modified | Normalize final output, isolate Flutter batches, fingerprint checkout reports per batch, and make cleanup delivery-aware. |
| `test/coverage_command_test.dart` | modified | Model legacy and direct Flutter writers; cover aliases, stale reports, cleanup, and batching. |
| `.specify/bugs/flutter-lcov-output-collision/` | added | Issue, assessment, specification, tasks, and TDD evidence. |

## Tests Added or Updated

- Relative `coverage/lcov.info` collision for legacy and direct Flutter writers.
- Normalized absolute alias with a pre-existing directory and unrelated file.
- Red-suite cleanup of an undelivered requested report.
- Preservation of unrelated files beside the requested report.
- Rejection of stale checkout output when Flutter writes nothing.
- Mixed old/new Flutter batch merge to the collision path.
- Per-batch freshness so one batch cannot reuse another batch's report.

## Local Verification

- Test-only commit `cc83385` with original production: decisive collision test RED at original `command.dart:783`; `/tmp/zci-169-test-only-commit-red.log`.
- Production commit `1dbb9f1`: `dart test -j 2 test/coverage_command_test.dart` -> 167 passed; `/tmp/zci-169-production-commit-green.log`.
- `dart analyze --fatal-infos` -> no issues; `/tmp/zci-169-analyze-frozen.log`.
- `dart format --output=none --set-exit-if-changed .` -> 130 files, 0 changed; `/tmp/zci-169-format-frozen.log`.
- `dart run api_summary --check` -> exit 0; `/tmp/zci-169-api-frozen.log`.
- `zfa tdd verify .specify/bugs/flutter-lcov-output-collision --no-tasks quick` -> PASS_WITH_GAPS, no blocking findings; `/tmp/zci-169-feature-audit-final.log`.
- `zfa tdd verify --branch --base origin/master --no-tasks` -> PASS, 1/1 lib file test-first; `/tmp/zci-169-branch-audit-after-red.log`.
- Real Flutter 3.50.1 fixture: 2/2 executable lines, 100%, exit 0; requested report survives with `SF:lib/demo.dart`, `LF:2`, `LH:2`; `/tmp/zci-169-real-flutter-e2e.log`.

## Deviations from Assessment

- The first implementation used recursive cleanup with a requested-file exception. Review regressions proved that could delete unrelated files, so the final implementation removes only the known Flutter report.
- The checkout report is fingerprinted before every batch, not once per run, to prevent cross-batch reuse.
- The fake Flutter harness initially had an early branch that bypassed the configurable writer. That branch was removed and all dual-writer evidence was regenerated.

## Follow-ups

- Hosted CI owns the full repository suite and any full mutation certification.
- No full local test suite or mutation sweep was run because the shared host was serializing the active zorphy suite and local full automation requires explicit opt-in.
