#!/usr/bin/env bash
# hooksman pre-push source: stacked-PR integrity, then the local gate.
# A force-push that drops commits already on the upstream branch orphans every
# PR merged into the old tip - GitHub still reports MERGED - so it is refused.
set -euo pipefail

upstream="$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)"
if [ -n "$upstream" ] && ! git merge-base --is-ancestor "$upstream" HEAD; then
  echo "pre-push: HEAD does not contain $upstream - a force-push would drop" >&2
  echo "  already-pushed work (stacked-PR integrity). Rebase the whole stack," >&2
  echo "  or push with --force-with-lease after checking every merged PR." >&2
  exit 1
fi
exec sh scripts/local_ci.sh "$@"
