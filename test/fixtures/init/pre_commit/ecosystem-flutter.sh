#!/usr/bin/env bash
# hooksman pre-commit source: format + analyze the staged Dart files, then the
# manifest contract for the ecosystem-flutter profile.
# Install with scripts/install_hooks.sh; bypass with HOOKSMAN=0 or SKIP=1.
set -euo pipefail

staged="$(git diff --cached --name-only --diff-filter=ACM -- '*.dart')"
if [ -n "$staged" ]; then
  printf '%s\n' "$staged" | xargs dart format --output=none --set-exit-if-changed
  printf '%s\n' "$staged" | xargs dart analyze --fatal-infos
fi
dart run zuraffa_ci:zci manifest-check --profile ecosystem-flutter
