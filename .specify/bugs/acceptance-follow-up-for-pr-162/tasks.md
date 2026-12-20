# Tasks: Refresh the AppGate API golden for macOS release acceptance

- [x] [behavior: A1] Reproduce the stale API golden at merged master `6358e0a`.
- [x] [behavior: A1] Regenerate `api.txt`, inspect the two-line public API addition, and prove `dart run api_summary --check` GREEN.
- [x] [behavior: A1] Run analyze, format, the full test/coverage job, and record the passing result.
- [ ] [behavior: A2] Commit the intended fix and bug evidence, remove generated test output, and rerun the complete staging gate from a clean Git state.
- [ ] Record final verification, open a PR containing `Closes #164`, and merge it as explicitly requested by the release owner.
