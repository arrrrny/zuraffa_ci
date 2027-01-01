# Chore PR: `zci deps check|latest` follow-latest gate + `enforce-latest` workflow input

- **Slug**: deps-follow-latest
- **Opened**: 2027-01-01
- **Issue**: https://github.com/arrrrny/zuraffa_ci/issues/429 (closes)
- **PR**: https://github.com/arrrrny/zuraffa_ci/pull/430
- **Branch**: `chore/deps-follow-latest` → `master`
- **Commits**: `b84dddf` (single commit, pinned identity `ARRRRNY <ahmettok@gmail.com>`)

## Title

feat(deps): `zci deps check|latest` follow-latest gate + `enforce-latest` workflow input

## Body

`Closes #429`. Why (caret over a prerelease admits every later `dev.N`; 21 fleet repos gitignore the lockfile; fresh-resolve drift reproduced on `zuraffa_vendure`), what (`zci deps check|latest`, `enforce-latest` input defaulting to `false`), evidence (26 `deps_test` + 3 workflow pins red→green; analyze/format/`dart test -j 2` +2324 green; `api.txt` regenerated; 92-mutant census recorded), out-of-scope follow-ups (release-train hook, per-consumer adoption). `skill sync: n/a`.

## Merge ownership

The forklift pool owns the review → fixes → merge chain (`PR review zuraffa_ci#430`, `Apply review fixes`, `Merge PR`). Never merged by hand.
