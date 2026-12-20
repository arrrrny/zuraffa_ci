# Bug Fix PR: Preserve Flutter's requested lcov output

- **Slug**: flutter-lcov-output-collision
- **Opened**: 2026-12-20T15:54:00Z
- **PR**: 174
- **URL**: https://github.com/arrrrny/zuraffa_ci/pull/174
- **Branch**: fix/issue-169-flutter-lcov-collision
- **Issue**: 169
- **Pool implementation task**: 90ac2afb-90ff-4cb3-acd7-14e0525a34ae

Preserves Flutter's requested `coverage/lcov.info` using temporary batch reports, per-batch freshness fingerprints, and non-destructive cleanup. Includes 169 focused tests and real Flutter proof. The PR #174 review follow-up gates the overwrite diagnostic on an actually changed checkout report and documents package-root resolution for relative `--lcov` paths, with separate RED/GREEN evidence. Current master was merged into the branch before delivery; no force-push was used.
