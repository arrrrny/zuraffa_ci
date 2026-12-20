# Tasks: Scope off-platform calibration to the outer CI command

- [x] [behavior: A1] Add and prove RED the real nested-process regression for ambient `ZCI_OFF_PLATFORM`.
- [x] [behavior: A1] Make direct `CoverageCommand` construction independent of ambient environment and prove GREEN.
- [x] [behavior: A2] Add and prove RED outer `zci coverage` environment-forwarding coverage.
- [x] [behavior: A2] Resolve the ambient target at the coverage CLI boundary and prove GREEN.
- [x] [behavior: A3] Add and prove RED outer `zci app-gate` forwarding coverage.
- [x] [behavior: A3] Forward the explicit target through app-gate and prove GREEN.
- [x] [behavior: A4] Re-run existing explicit-target characterization tests unchanged.
- [x] Run focused files, full suite, analyze, format, and TDD verification; record results. Final committed branch audit and clean release gate remain release-step checks.
