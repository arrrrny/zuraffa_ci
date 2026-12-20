# Bug Issue: zci coverage deletes Flutter's requested lcov report

- **Slug**: flutter-lcov-output-collision
- **Fetched**: 2026-12-20T15:28:45Z
- **Issue**: 169
- **URL**: https://github.com/arrrrny/zuraffa_ci/issues/169
- **State**: open
- **Severity**: unknown
- **Author**: arrrrny
- **Labels**: spec
- **Pool task**: 90ac2afb-90ff-4cb3-acd7-14e0525a34ae, claimed by MacbookBro-i9

## Body

`zci coverage --lcov coverage/lcov.info` in a Flutter package runs the whole suite green and then fails:

```
coverage: coverage/lcov.info was not produced
[coverage] summary: fail (exit 2) after 3m12s - prepare 0.1s, suite 3m12s
```

Repro (zuraffa_purchase, Flutter workspace, zuraffa_ci 1.5.0):

```bash
cd packages/zuraffa_purchase
dart run zuraffa_ci:zci coverage --min 98 --lcov coverage/lcov.info
```

Without `--lcov` the same run measures fine (1208/1225 lines, 98.61%).

## Root cause

For a Flutter package zci passes `--coverage-path <lcov>` to `flutter test` (`command.dart`, `runOneBatch`). With `--lcov coverage/lcov.info`, that path is exactly Flutter's checkout report (`<package>/coverage/lcov.info`), so:

1. `produced` (the checkout report) exists and `produced.copySync(batchLcovPath)` copies the file onto itself;
2. `coverageExisted` is false (zci created the directory), so the code deletes `coverage/` recursively - deleting the report it was just asked to keep;
3. the later `File(batchLcovPath).existsSync()` check reports "was not produced" and exits 2.

## Workaround (verified in a consumer)

Do NOT pass the colliding path. Collect the report under a sibling name:

```bash
mkdir -p coverage
dart run zuraffa_ci:zci coverage --min 98 --lcov coverage/zci-lcov.info
mv coverage/zci-lcov.info coverage/lcov.info
```

`mkdir -p coverage` alone is NOT enough: it stops zci from deleting the directory, but the copy onto itself already truncated the report. Measured in the consumer: `coverage/lcov.info` ends at 0 bytes and the gate answers `coverage: VACUOUS PASS - 0 executable lines in the measured tree after exemptions` with exit 0 - the exact symptom this bug is about.

## Acceptance criteria

- [ ] `--lcov coverage/lcov.info` (with no pre-existing `coverage/`) either keeps the report or is refused up front with a usage error naming the collision.
- [ ] A regression test covers a Flutter package whose `--lcov` path equals Flutter's checkout coverage path.

## Comments

**arrrrny** (2026-12-20T15:28:01Z): Forklift task `90ac2afb-90ff-4cb3-acd7-14e0525a34ae` claimed this issue on lane `MacbookBro-i9`.
