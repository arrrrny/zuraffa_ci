---
feature: acceptance-follow-up-for-pr-162
loop: outside-in
profile: .specify/memory/tdd-profile.md
spec_criteria: 2
planned_at: 6358e0a
updated_at: 6358e0a
suite_baseline: red
---

# Test List: Refresh the AppGate API golden for macOS release acceptance

## Outer loop: acceptance behaviors

| id | behavior | traces | kind | state | test |
| --- | --- | --- | --- | --- | --- |
| A1 | The generated API golden contains the `AppGate.offPlatformOs` constructor parameter and getter added by PR #162 | AC-1 | contract | GREEN | tool/api_summary.dart |
| A2 | A committed clean macOS checkout completes the real staging release gate without skipped checks | AC-2 | acceptance | GREEN | scripts/release.sh |

## Evidence model

- A1 uses the repository's existing `dart run api_summary --check` contract test. Its original RED and post-regeneration GREEN are recorded in `tdd/cycle-log.md`; no redundant Dart unit test is added for generated golden content.
- A2 is an end-to-end release acceptance check, not a library behavior change. The committed clean staging run passed with exit 0 and zero publish warnings.
- No production Dart source or test expectation changes are part of this fix.

## Verification commands

- API contract: `dart run api_summary --check`
- Full staging gate: `env -u ZCI_OFF_PLATFORM -u ZURAFFA_CI_PACKAGE ./scripts/release.sh staging`
- Analyze: `dart analyze --fatal-infos`
- Format: `dart format --output=none --set-exit-if-changed .`
