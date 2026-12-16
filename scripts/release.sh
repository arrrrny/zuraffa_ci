#!/usr/bin/env bash
# release.sh - zuraffa_ci's local publish flow. PUBLISH.md is the contract.
#
#   ./scripts/release.sh <development|staging|production>
#
# development runs the release gate and the publish dry run only: nothing is
# tagged, published or released. staging and production run the real flow;
# this package has ONE registry (pub.dev), so the environment is recorded,
# never gated on. The flow is resumable: a version the registry already
# carries is never re-published, and only the missing tag/release steps run.
set -euo pipefail

usage() {
  cat <<'EOF'
usage: scripts/release.sh <environment>

  development  the release gate and the publish dry run only - nothing ships
  staging      the real flow (one registry: staging == production here)
  production   the real flow

The flow: release gate on a pristine clone -> tag v<version> -> push tag ->
dart pub publish -> verify the live artifact -> GitHub release.
EOF
}

ENVIRONMENT="${1:-}"
case "$ENVIRONMENT" in
  development|staging|production) ;;
  "")
    echo "release: no environment given" >&2
    usage >&2
    exit 2
    ;;
  *)
    echo "release: unknown environment '$ENVIRONMENT'" >&2
    usage >&2
    exit 2
    ;;
esac

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

REGISTRY="https://pub.dev" # pubspec.yaml declares no publish_to
PKG="$(awk '/^name:/ {print $2; exit}' pubspec.yaml)"
VER="$(awk '/^version:/ {print $2; exit}' pubspec.yaml)"
TAG="v$VER"
DRY_RUN=0
if [ "$ENVIRONMENT" = development ]; then DRY_RUN=1; fi

say() { printf 'release: %s\n' "$*"; }
die() {
  printf 'release: %s\n' "$*" >&2
  exit 1
}

GATE_DIR=""
NOTES_FILE=""
cleanup() {
  if [ -n "$GATE_DIR" ]; then rm -rf "$GATE_DIR"; fi
  if [ -n "$NOTES_FILE" ]; then rm -f "$NOTES_FILE"; fi
  return 0
}
trap cleanup EXIT INT TERM

# --- 0. tools and preconditions -------------------------------------------
command -v git >/dev/null 2>&1 || die "git is required"
command -v dart >/dev/null 2>&1 || die "dart is required"
command -v curl >/dev/null 2>&1 || die "curl is required"
if [ "$DRY_RUN" -eq 0 ]; then
  command -v gh >/dev/null 2>&1 || die "gh is required for the release steps"
fi

DEFAULT="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')"
DEFAULT="${DEFAULT:-master}"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
[ "$BRANCH" = "$DEFAULT" ] \
  || die "on '$BRANCH', not $DEFAULT: a release runs from the default branch"
[ -z "$(git status --porcelain)" ] \
  || die "the worktree is not clean - commit or stash first"
git fetch --quiet origin "$DEFAULT" || die "cannot fetch origin/$DEFAULT"
[ "$(git rev-parse HEAD)" = "$(git rev-parse "origin/$DEFAULT")" ] \
  || die "HEAD is not origin/$DEFAULT - push or pull first: the release commit must be the pushed tip"

[ -n "$PKG" ] && [ -n "$VER" ] || die "cannot read name/version from pubspec.yaml"
grep -Eq "^## \[?${VER//./\\.}\]?([[:space:]]|$)" CHANGELOG.md \
  || die "CHANGELOG.md has no '$VER' section - the version is not release-ready"

# --- 1. what already exists (the resume state, forklift#1936) ------------
version_listed() {
  local body status
  body="$(curl -sS --max-time 20 -w '\n%{http_code}' "$REGISTRY/api/packages/$PKG")" \
    || return 2
  status="${body##*$'\n'}"
  body="${body%$'\n'*}"
  case "$status" in
    200) ;;
    404) echo no; return 0 ;; # never published: a normal first release
    *) return 2 ;;
  esac
  if command -v python3 >/dev/null 2>&1; then
    printf '%s' "$body" | python3 -c '
import json, sys
version = sys.argv[1]
data = json.load(sys.stdin)
print("yes" if any(v.get("version") == version for v in data.get("versions", [])) else "no")
' "$VER"
  else
    printf '%s' "$body" | grep -o '"version": *"[^"]*"' | cut -d'"' -f4 \
      | grep -qx "$VER" && echo yes || echo no
  fi
}

LISTED="$(version_listed || true)"
if [ -z "$LISTED" ]; then
  say "warning: cannot read $REGISTRY/api/packages/$PKG - treating $VER as not listed"
  LISTED=no
fi
TAGGED=no
if [ -n "$(git ls-remote --tags origin "refs/tags/$TAG")" ]; then TAGGED=yes; fi
RELEASED=no
if [ "$DRY_RUN" -eq 0 ] && gh release view "$TAG" >/dev/null 2>&1; then
  RELEASED=yes
fi
say "$PKG $VER: registry=$LISTED tag=$TAGGED release=$RELEASED ($TAG)"

if [ "$DRY_RUN" -eq 0 ] && [ "$LISTED" = yes ] && [ "$TAGGED" = yes ] \
  && [ "$RELEASED" = yes ]; then
  say "nothing to ship: $VER is published, $TAG is tagged and released"
  exit 0
fi
if [ "$TAGGED" = yes ]; then
  TAG_SHA="$(git ls-remote --tags origin "refs/tags/$TAG^{}" | cut -f1)"
  [ -n "$TAG_SHA" ] \
    || TAG_SHA="$(git ls-remote --tags origin "refs/tags/$TAG" | cut -f1)"
  [ "$TAG_SHA" = "$(git rev-parse HEAD)" ] \
    || die "$TAG points at ${TAG_SHA:-?}, HEAD is $(git rev-parse --short HEAD) - push a new version instead"
fi
RESUME=0
if [ "$LISTED" = yes ]; then
  RESUME=1
  say "$VER is already on the registry - the upload is skipped, only the missing tag/release steps run (pub versions are immutable)"
fi

# --- 2. the release gate: a pristine clone of the release commit ----------
# A release is proven by CI's clean checkout, never by this machine's tree.
# Same steps as .github/workflows/ci.yml's analyze + test jobs; the mutation
# sweep stays CI's (it is hours, not a gate).
say "release gate: fresh clone of $(git rev-parse --short HEAD)"
GATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/zuraffa_ci-release-$VER.XXXXXX")"
git clone --quiet --no-hardlinks "$ROOT_DIR" "$GATE_DIR"
git -C "$GATE_DIR" checkout --quiet "$(git rev-parse HEAD)"
(
  cd "$GATE_DIR"
  # CI's own order (.github/workflows/ci.yml): resolve, analyze, format.
  # Formatting before resolution is a false red - with no package config the
  # formatter picks a different default language version and rewrites files
  # that are already clean under the package's resolved language version.
  dart pub get --enforce-lockfile
  dart analyze --fatal-infos
  dart format --set-exit-if-changed .
  dart run api_summary --check
  bash scripts/check_coverage.sh --min "$(cat coverage-floor.txt)"
)
say "release gate: green"

# --- 3. the repo's own publish validation (clean-worktree dry run) --------
# A publish task runs this from a fresh clone: resolve first, and never past
# the committed lock.
dart pub get --enforce-lockfile
dart run zuraffa_ci:zci publish-check --package "$PKG" --version "$VER" \
  --enforce-lockfile --registry "$REGISTRY"

if [ "$DRY_RUN" -eq 1 ]; then
  say "development: gate and publish dry run passed - nothing tagged, published or released"
  exit 0
fi

# --- 4. tag, publish, verify, release --------------------------------------
if [ "$TAGGED" = no ]; then
  if ! git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then
    git tag -a "$TAG" -m "$PKG $VER"
  fi
  git push origin "$TAG"
  say "pushed $TAG"
fi

if [ "$RESUME" -eq 0 ]; then
  dart pub publish --force
else
  say "the registry already carries $VER - dart pub publish skipped"
fi

say "verify: waiting for $PKG $VER to be live and resolvable"
dart run zuraffa_ci:zci publish-check --package "$PKG" --version "$VER" \
  --registry "$REGISTRY" --wait-live

if [ "$RELEASED" = no ]; then
  NOTES_FILE="$(mktemp "${TMPDIR:-/tmp}/zuraffa_ci-$VER-notes.XXXXXX")"
  awk -v ver="$VER" '
    !found && /^## / {
      heading = $0
      sub(/^## +/, "", heading)
      gsub(/[\[\]]/, "", heading)
      sub(/[ \t].*$/, "", heading)
      if (heading == ver) { found = 1; next }
    }
    found && /^## / { exit }
    found { print }
  ' CHANGELOG.md >"$NOTES_FILE"
  [ -s "$NOTES_FILE" ] || die "the CHANGELOG $VER section is empty"
  gh release create "$TAG" --title "$PKG $VER" --notes-file "$NOTES_FILE"
  rm -f "$NOTES_FILE"
  NOTES_FILE=""
  say "created the GitHub release $TAG"
fi

say "done: $PKG $VER ($ENVIRONMENT) - $TAG tagged, registry verified, release present"
