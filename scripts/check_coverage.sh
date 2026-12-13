#!/usr/bin/env bash
# check_coverage.sh — the line-coverage gate, through `zuraffa_ci`.
#
# This repository IS `zuraffa_ci`, so the gate it runs is the one in this
# checkout: `bin/zci.dart`. Every other repository in the fleet is a one-line
# adapter over this file's shape and resolves the engine from a sibling
# checkout or from pub.dev; here the engine is the tree under test, and running
# the published release instead would measure this repository with someone
# else's code.
#
# What the engine does, i.e. what used to be ~120 lines in `zuraffa_core`:
#
#   * it runs the suite with coverage collection and formats the report to lcov;
#   * it measures ONLY this package's own `lib/` — the lcov also carries every
#     transitive dependency (pub-cache) and the test files themselves, and
#     summing those measures nothing;
#   * it closes the completeness hole: `dart test --coverage` records only the
#     files that were COMPILED, so a lib source no test imports is absent from
#     the report and would pass vacuously. A throwaway bootstrap test importing
#     every non-generated, non-`part of` lib source joins the same run. It lives
#     in a temp directory, never in this checkout — and the tree is
#     byte-identical afterwards;
#   * it names every uncovered line, and treats a red suite as no verdict at all.
#
# Usage:
#   bash scripts/check_coverage.sh [--min <percent>] [--lcov <path>]
#
# `--min` defaults to 100. The committed floor is `coverage-floor.txt`; CI reads
# it — `bash scripts/check_coverage.sh --min "$(cat coverage-floor.txt)"` — and
# `test/coverage_floor_ratchet_test.dart` is the ratchet that keeps that number
# from going down. `docs/coverage-fleet.md` is the record of every repository's
# measured percentage and floor.
#
# Exit codes: 0 pass (or nothing to cover yet), 1 below --min, 2 usage, 3 the
# suite itself failed red.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

MIN=100
LCOV="coverage/lcov.info"
while [ $# -gt 0 ]; do
    case "$1" in
        --min|--lcov)
            # A missing value is a usage error (exit 2), not an unbound
            # variable abort: the header promises 2 for usage.
            [ $# -ge 2 ] || { echo "check_coverage: $1 needs a value" >&2; exit 2; }
            if [ "$1" = --min ]; then MIN="$2"; else LCOV="$2"; fi
            shift 2 ;;
        -h|--help) sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "check_coverage: unknown argument: $1" >&2; exit 2 ;;
    esac
done

command -v dart >/dev/null 2>&1 || { echo "check_coverage: dart is required" >&2; exit 2; }

args=(coverage --min "$MIN" --lcov "$LCOV")

if [ ! -f "$ROOT_DIR/bin/zci.dart" ]; then
    echo "check_coverage: no bin/zci.dart — this adapter only runs inside the" >&2
    echo "check_coverage: zuraffa_ci checkout that owns the engine" >&2
    exit 2
fi

cd "$ROOT_DIR"
echo "check_coverage: zuraffa_ci $(GIT_CEILING_DIRECTORIES="$ROOT_DIR/.." git rev-parse --short HEAD 2>/dev/null || echo unknown) (this checkout)" >&2
exec dart run "$ROOT_DIR/bin/zci.dart" "${args[@]}"
