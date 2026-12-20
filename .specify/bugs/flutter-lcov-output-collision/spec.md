# Specification: Preserve Flutter's requested lcov output

## Background

`zci coverage --lcov coverage/lcov.info` currently aliases Flutter's checkout report with the final requested output. Self-copying and recursive cleanup can delete or truncate that output after a green suite.

## Acceptance criteria

- [x] AC-1: With no pre-existing `coverage/`, `--lcov coverage/lcov.info` keeps a valid report and returns the measurement verdict rather than reporting the file missing.
- [x] AC-2: A regression test covers a Flutter package whose relative `--lcov` path equals Flutter's checkout coverage path.
- [x] AC-3: Absolute and normalized relative aliases never self-copy, and pre-existing user files are not deleted.
- [x] AC-4: Batched Flutter coverage still merges temporary reports into the requested destination, and red suites retain their existing exit-3 contract.

## Functional requirements

- **FR-1:** Resolve a relative `--lcov` against the package root, not the process working directory.
- **FR-2:** Run Flutter batches against temporary workdir outputs and copy successful reports to the final destination without self-copying.
- **FR-3:** Preserve the explicitly requested output during checkout cleanup and never remove pre-existing user files.
- **FR-4:** Keep package-scoped measurement, cleanup, exit codes, and runtime dependencies unchanged.

## Out of scope

- Rejecting the documented Flutter output path.
- Changing coverage floors or resolver package scope.
- Running a full local mutation sweep.
