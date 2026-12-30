#!/usr/bin/env bash
# hooksman pre-commit source: format + analyze the staged Dart files, then the
# manifest contract for the ecosystem-flutter profile.
# Install with scripts/install_hooks.sh; bypass with HOOKSMAN=0 or SKIP=1.
set -euo pipefail

git diff --cached -z --name-only --diff-filter=ACMR -- '*.dart' | xargs -0 -r dart format --output=none --set-exit-if-changed
git diff --cached -z --name-only --diff-filter=ACMR -- '*.dart' | xargs -0 -r flutter analyze --fatal-infos
dart run zuraffa_ci:zci manifest-check --profile ecosystem-flutter
