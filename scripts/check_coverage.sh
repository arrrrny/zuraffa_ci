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
#   bash scripts/check_coverage.sh [--min <percent>] [--floor-file <path>] [--lcov <path>] [--exempt-file <glob>]...
#
# `--min` defaults to 100 unless `--floor-file` is given. The committed floor is
# `coverage-floor.txt`; CI reads it through the gate itself,
# `bash scripts/check_coverage.sh --floor-file coverage-floor.txt`, because the
# file may carry per-OS entries (`linux 61.0`, `darwin 55.2`) and only `zci
# coverage` resolves the host's. `test/coverage_floor_ratchet_test.dart` is the
# ratchet that keeps every entry from going down. `doc/coverage-fleet.md` is the
# record of every repository's measured percentage and floor.
#
# Default coverage exemption: `api_summary/**` is exempt from the measurement
# AND from the completeness bootstrap — it is vendored code (temporary, while
# dart-lang/tools#3009 awaits release) that is never gate-critical, and
# bootstrapping it would compile code no verdict grades and blow the job's time
# ceiling under host load (issue #255). Callers add exemptions with
# --exempt-file; the default is not removable by flag — drop it when the
# vendoring is removed.
#
# Exit codes: 0 pass (or nothing to cover yet), 1 below --min, 2 usage, 3 the
# suite itself failed red.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

MIN=""
FLOOR_FILE=""
LCOV="coverage/lcov.info"
EXEMPT_FILES=("api_summary/**")
while [ $# -gt 0 ]; do
    case "$1" in
        --min|--floor-file|--lcov|--exempt-file)
            # A missing value is a usage error (exit 2), not an unbound
            # variable abort: the header promises 2 for usage.
            [ $# -ge 2 ] || { echo "check_coverage: $1 needs a value" >&2; exit 2; }
            case "$1" in
                --min) MIN="$2" ;;
                --floor-file) FLOOR_FILE="$2" ;;
                --lcov) LCOV="$2" ;;
                --exempt-file) EXEMPT_FILES+=("$2") ;;
            esac
            shift 2 ;;
        -h|--help) sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "check_coverage: unknown argument: $1" >&2; exit 2 ;;
    esac
done

# The temporarily vendored api_summary (dart-lang/tools#3009 patch) is excluded
# from the coverage floor until upstream publishes and the vendor is removed.
# Scoped to lib/api_summary/** — the engine matches --exempt-file globs against
# paths relative to lib/ (ExemptionPolicy.filePatterns), so this glob cannot
# reach any other source. ci.yml passes the exemption explicitly too; this
# default covers the standalone/documented bare invocation and is deduped above
# so the two never double-count. Remove BOTH this default and the ci.yml
# exemption when the vendor goes away — see AGENTS.md non-negotiable 3.
# Guard the expansion with the array count so an empty EXEMPT_FILES never
# expands under `set -u` on bash < 4.4 (macOS system bash 3.2 aborts on any
# element expansion of an empty array; the prepend has the same hazard).
if [ "${#EXEMPT_FILES[@]}" -eq 0 ]; then
    EXEMPT_FILES=('api_summary/**')
elif ! printf '%s\n' "${EXEMPT_FILES[@]}" | grep -qxF 'api_summary/**'; then
    EXEMPT_FILES=('api_summary/**' "${EXEMPT_FILES[@]}")
fi

command -v dart >/dev/null 2>&1 || { echo "check_coverage: dart is required" >&2; exit 2; }

if [ -z "$MIN" ] && [ -z "$FLOOR_FILE" ] && [ -f "$ROOT_DIR/coverage-floor.txt" ]; then
    FLOOR_FILE="$ROOT_DIR/coverage-floor.txt"
fi

args=(coverage --lcov "$LCOV")
if [ -n "$MIN" ]; then
    args+=(--min "$MIN")
elif [ -n "$FLOOR_FILE" ]; then
    args+=(--floor-file "$FLOOR_FILE")
fi
if [ "${#EXEMPT_FILES[@]}" -gt 0 ]; then
    for pattern in "${EXEMPT_FILES[@]}"; do
        args+=(--exempt-file "$pattern")
    done
fi

if [ ! -f "$ROOT_DIR/bin/zci.dart" ]; then
    echo "check_coverage: no bin/zci.dart — this adapter only runs inside the" >&2
    echo "check_coverage: zuraffa_ci checkout that owns the engine" >&2
    exit 2
fi

cd "$ROOT_DIR"
echo "check_coverage: zuraffa_ci $(GIT_CEILING_DIRECTORIES="$ROOT_DIR/.." git rev-parse --short HEAD 2>/dev/null || echo unknown) (this checkout)" >&2
exec dart run "$ROOT_DIR/bin/zci.dart" "${args[@]}"
