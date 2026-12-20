# Bug Verification: Off-platform env leaks into nested coverage tests

- **Slug**: off-platform-env-nested-coverage
- **Tested**: 2026-12-20T11:09:14Z
- **Assessment**: ./assessment.md
- **Fix**: ./fix.md
- **Result**: verified
- **TDD verification**: ./tdd/verification.md (`PASS_WITH_GAPS`, no blocking findings; quick mode skipped mutation measurement); final `zfa tdd verify --branch --base origin/master --no-tasks` with zuraffa_codegen 8.0.0-dev.52 -> `PASS`, 3/3 changed lib files TEST_FIRST.

## Summary

The original nested-process symptom no longer reproduces. Direct command construction ignores ambient `ZCI_OFF_PLATFORM`, while both outer CLI paths retain explicit off-platform calibration. The full local suite and static checks pass.

## Checks Performed

| Check | Command / Action | Result | Notes |
| --- | --- | --- | --- |
| Reproduction (post-fix) | `ZCI_OFF_PLATFORM=linux dart test -j 2 test/coverage_command_test.dart --plain-name "a bare number stays the calibrated default"` | pass | Original failing scenario now passes. |
| New direct-process regression | `dart test -j 2 test/coverage_command_test.dart --plain-name "ambient off-platform env does not change a direct command"` | pass | Observed RED `linux`, then GREEN `on-platform`. |
| New outer CLI regressions | `dart test -j 2 test/cli_process_test.dart --plain-name "coverage resolves the outer off-platform environment"` and `--plain-name "app-gate forwards the outer off-platform environment"` | pass | Both observed missing-marker RED in the intermediate state after A1 and before outer forwarding, then GREEN. They pass on the original baseline because the original outer CLI honors ambient environment. |
| Focused regression files | `dart test -j 2 test/coverage_command_test.dart test/cli_process_test.dart test/app_gate_test.dart` | pass | 200 tests. |
| Full regression suite | `dart test -j 2` | pass | 1507 tests in 4m33s (local), final log `/tmp/zci-159-final-suite.log`. |
| Lint / type-check | `dart analyze --fatal-infos` | pass | No issues. |
| Format | `dart format --set-exit-if-changed .` | pass | 130 files, 0 changed. |
| TDD audit | `zfa tdd verify .specify/bugs/off-platform-env-nested-coverage --no-tasks quick` | pass with gaps | Three proven behaviors, four of four criteria, no blocking findings; mutation unmeasured in quick mode. |
| Clean production release gate | pending after pool merge | not-run | Must run from a pristine checkout of the exact release commit. |

## Output Excerpts

- Full suite: `04:33 +1507: All tests passed!`
- Original reproduction: `00:01 +1: All tests passed!`
- Audit: `PASS_WITH_GAPS: no blocking findings; some evidence is weak`

## Residual Risks

- The clean production release gate has not yet run on the merged fix.
- Quick TDD audit did not measure mutation score; the final branch audit proves commit order but is not a mutation sweep.
- No GitHub Actions result is claimed; all results above are local.

## Recommendation

Open the #159 PR for pool review. After merge, run the clean 1.5.1 release gate from a pristine exact-commit checkout before publishing to either registry.
