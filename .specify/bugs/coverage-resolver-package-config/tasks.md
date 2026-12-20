# Tasks: Scope the coverage resolver to the measured package

- [x] [behavior: A2] Prove RED that the formatter currently receives the consumer root instead of a measured-package-only config.
- [x] [behavior: A2] Generate and pass a scoped package-spec file; prove the formatter-boundary regression GREEN.
- [x] [behavior: A2] Prove malformed consumer JSON is not parsed by `zuraffa_ci` when constructing the scoped map.
- [x] [behavior: A1] Re-run all existing dependency raw hit-map filtering regressions.
- [x] [behavior: A3] Verify real target `package:`/`file:` resolution, symlinked roots, custom lib measurement paths, and bootstrap folding for the standard lib layout.
- [x] [behavior: A4] Verify final lcov scope and record real before/after formatter timing.
- [x] Run focused and full regression suites, analyze, format, and the committed dev.52 branch TDD audit; mutation score remains a pool-gate step.
- [ ] Open a PR containing `Closes #165` and let the pool complete review, fixes, and merge.
