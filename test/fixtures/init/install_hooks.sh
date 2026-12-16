#!/usr/bin/env bash
# Register the hooks/ sources. hooksman owns them when it is installed;
# otherwise they are copied into the hooks directory git actually reads.
set -euo pipefail
cd "$(dirname "$0")/.."
chmod +x hooks/*.sh
if command -v hooksman >/dev/null 2>&1; then
  hooksman register
  exit 0
fi
hooks_dir="$(git rev-parse --git-path hooks)"
mkdir -p "$hooks_dir"
cp hooks/pre_commit.sh "$hooks_dir/pre-commit"
cp hooks/pre_push.sh "$hooks_dir/pre-push"
chmod +x "$hooks_dir/pre-commit" "$hooks_dir/pre-push"
echo "hooks installed into $hooks_dir"
echo "activate hooksman once with: dart pub global activate hooksman"
