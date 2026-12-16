#!/usr/bin/env sh
# The local gate: zci reproduces this repository's pull_request workflows.
set -eu
exec dart run zuraffa_ci:local_ci "$@"
