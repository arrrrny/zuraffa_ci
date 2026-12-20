# Bug Assessment: Preserve Flutter's requested lcov output

- **Slug**: flutter-lcov-output-collision
- **Created**: 2026-12-20T15:28:45Z
- **Source**: https://github.com/arrrrny/zuraffa_ci/issues/169
- **Verdict**: valid, confirmed in `CoverageCommand` source
- **Severity**: unknown

## Report

A Flutter coverage run with `--lcov coverage/lcov.info` passes the same path to Flutter and then treats the checkout report as a temporary file. It copies the file onto itself and deletes the containing directory, losing the requested report.

## Symptom

The suite succeeds but zci exits 2 with `coverage/lcov.info was not produced`; with a pre-existing directory, a self-copy can truncate the report and produce a vacuous measurement.

## Reproduction

In a Flutter package with no `coverage/` directory, run `zci coverage --min 98 --lcov coverage/lcov.info`. The command-level regression drives the same path through the recorded Flutter process boundary.

## Suspected Code Paths

- `lib/src/coverage/command.dart`: `--lcov` normalization, Flutter `--coverage-path`, checkout report copying, and cleanup.
- `test/coverage_command_test.dart`: Flutter `Harness` and fixture package.

## Root Cause

The requested final lcov path is used directly as Flutter's batch output even when it aliases `<root>/coverage/lcov.info`. Cleanup assumes every file in a newly created checkout coverage directory is disposable, which is false for the explicitly requested output.

## Proposed Remediation

Resolve the requested output against the package root. Give every Flutter batch a temporary lcov path inside the existing workdir, then copy the produced report to the requested destination after the batch succeeds and before measurement. Never copy a file onto itself. Preserve the existing checkout cleanup only for files the run created, never the requested destination or pre-existing user files. Cover relative and absolute aliases, no-preexisting and pre-existing directories, batching, and red-suite cleanup.

## Risks & Considerations

- Path comparison must normalize relative paths and `.` segments and use canonical identities for existing files so absolute/relative aliases cannot self-copy.
- A temporary Flutter output must remain readable after checkout cleanup and across batches.
- The requested report is user output and must survive success and failure cleanup once written.
- No new runtime dependency and no change to package-scoped measurement.

## Open Questions

- None; the issue permits either preservation or an up-front usage refusal, and preservation is the less disruptive contract.
