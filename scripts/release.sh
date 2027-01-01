#!/usr/bin/env bash
#
# release.sh - the local publish flow for zuraffa_ci (issue #60).
#
# The fleet PUBLISH task invokes this script verbatim as:
#
#   ./scripts/release.sh <environment>
#
# where <environment> is one of the ZikZak Environment tiers: development,
# staging, production.
#
# What a release does, in order:
#   1. Preflight (production): the working tree is clean and v<version> is not
#      tagged locally or on origin.
#   2. The release gate - the SAME steps CI runs for a pull request, through the
#      repo's own dogfooded adapter: `dart pub get --enforce-lockfile` then
#      `scripts/local_ci.sh --job analyze --job test` (format, analyze
#      --fatal-infos, api_summary, the coverage floor). The PUBLISH task's
#      clone IS the clean checkout the fleet release-gate rule requires.
#      `--skip` bypasses this gate (and the production publish-check in step
#      3) but still publishes and tags; every skipped check is printed.
#   3. Publish to pub.dev - the one registry this package has:
#        development / staging -> `dart pub publish --dry-run` (verify only)
#        production            -> the repo's own clean-worktree verify
#                                 (`zci publish-check`), `dart pub publish`,
#                                 tag v<version>, push the tag, then wait for
#                                 the version to appear on pub.dev.
#
#   --force, --yes   publish with --force and never prompt, for automation
#
# Usage:
#   release.sh <environment> [--dry-run] [--version <v>] [--root <dir>] [--skip] [--force|--yes]
#
#   <environment>   development | staging | production
#   --dry-run       print every step the release would take and change NOTHING
#                   (no file rewritten, no commit, no tag, no publish, no
#                   network).
#   --version <v>   release as <v>. The pubspec `version:` and
#                   lib/src/version.dart `engineVersion` are rewritten together
#                   (test/version_test.dart holds them in lockstep). A
#                   production release must already be committed.
#   --root <dir>    directory holding this package's pubspec.yaml (default: the
#                   parent of this script's directory).
#   --skip          bypass the CHECK steps (the release gate and the production
#                   publish-check) and still publish and tag. Every skipped
#                   check is printed where it would have run and repeated in
#                   the summary. The production preflight (clean tree, unused
#                   tag) is never skipped, and --skip is never implied by a
#                   red gate: it must be passed explicitly.
#
# Exit codes: 0 success; 1 a gate/publish failure; 2 a usage error.
set -euo pipefail

# Temp files rewritten in place by the version bump are removed on exit, even
# when a later step fails and leaves one behind.
TMP_FILES=()
cleanup_tmp() {
  if [ "${#TMP_FILES[@]}" -gt 0 ]; then
    rm -f "${TMP_FILES[@]}"
  fi
}
trap cleanup_tmp EXIT

usage() {
  cat <<'EOF'
usage: release.sh <environment> [--dry-run] [--version <v>] [--root <dir>] [--skip] [--force|--yes]

  <environment>   development | staging | production
  --dry-run       print every step the release would take; change nothing
  --version <v>   release as <v> (rewrites pubspec + lib/src/version.dart)
  --root <dir>    directory holding this package's pubspec.yaml
                  (default: the parent of this script's directory)
  --skip          bypass the check steps (the release gate and the production
                  publish-check) and still publish and tag; every skipped
                  check is printed and repeated in the summary
  --force, --yes  publish with --force and never prompt, for automation; by
                  default the production publish prompts only for a human on a
                  TTY with none of CI / PUB_NONINTERACTIVE=1 set
EOF
}

ENVIRONMENT=""
DRY_RUN=false
VERSION=""
ROOT=""
SKIP=false
FORCE=false

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run)
      DRY_RUN=true; shift ;;
    --skip)
      SKIP=true; shift ;;
    --force|--yes)
      FORCE=true; shift ;;
    --version)
      [ $# -ge 2 ] || { echo "error: --version needs a value" >&2; usage >&2; exit 2; }
      VERSION="$2"; shift 2 ;;
    --root)
      [ $# -ge 2 ] || { echo "error: --root needs a value" >&2; usage >&2; exit 2; }
      ROOT="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    -*)
      echo "error: unknown option $1" >&2; usage >&2; exit 2 ;;
    *)
      if [ -z "$ENVIRONMENT" ]; then
        ENVIRONMENT="$1"
      else
        echo "error: unexpected argument $1" >&2; usage >&2; exit 2
      fi
      shift ;;
  esac
done

case "$ENVIRONMENT" in
  development|staging|production) ;;
  "")
    echo "error: missing <environment> argument" >&2; usage >&2; exit 2 ;;
  *)
    echo "error: unknown environment '$ENVIRONMENT' - expected one of: development, staging, production" >&2
    usage >&2; exit 2 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -z "$ROOT" ]; then
  ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
fi

PUBSPEC="$ROOT/pubspec.yaml"
VERSION_DART="$ROOT/lib/src/version.dart"
REGISTRY="${RELEASE_REGISTRY:-https://pub.dev}"
REGISTRY="${REGISTRY%/}"

[ -f "$PUBSPEC" ] || { echo "error: no pubspec.yaml in $ROOT" >&2; exit 1; }

# pkg_field <pubspec-path> <key> - the first top-level (unindented) scalar.
pkg_field() {
  local file="$1" key="$2"
  [ -f "$file" ] || return 0
  sed -n "s/^${key}:[[:space:]]*//p" "$file" | head -n1 | sed 's/[[:space:]]*$//'
}

CURRENT_VERSION="$(pkg_field "$PUBSPEC" version)"
[ -n "$CURRENT_VERSION" ] || { echo "error: no version in $PUBSPEC" >&2; exit 1; }

# A --version value is sed-substituted into pubspec.yaml and version.dart, so a
# malformed value (spaces, quotes, empty) would corrupt both. Fail fast on
# anything that is not [semver] (e.g. 1.1.0-dev.3, 1.1.0+1). `+` is not special
# in a sed replacement, so build metadata is safe to substitute.
if [ -n "$VERSION" ] && ! printf '%s' "$VERSION" | grep -Eq '^[0-9]+(\.[0-9]+)*(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$'; then
  echo "error: invalid --version '$VERSION' - expected a semver like 1.1.0" >&2
  exit 2
fi

RELEASE_VERSION="${VERSION:-$CURRENT_VERSION}"

# run <cmd...> - execute, or in dry-run just print the command.
run() {
  if [ "$DRY_RUN" = true ]; then
    printf '  [dry-run]'; printf ' %q' "$@"; printf '\n'
  else
    printf '  $'; printf ' %q' "$@"; printf '\n'
    "$@"
  fi
}

# wait_for_registry <version> - poll the registry until it lists the version.
wait_for_registry() {
  local version="$1" waited=0 step=10 limit="${RELEASE_WAIT_SECONDS:-120}" body=""
  echo "verify: waiting for zuraffa_ci $version on $REGISTRY (up to ${limit}s)"
  while [ "$waited" -lt "$limit" ]; do
    # Capture the body first: `curl | grep -q` under pipefail reports a match
    # as a failure (SIGPIPE -> 141) once the JSON exceeds the pipe buffer.
    # grep -F keeps the version's dots from acting as regex wildcards.
    body="$(curl -fsS --max-time 15 "$REGISTRY/api/packages/zuraffa_ci" 2>/dev/null)" || body=""
    if printf '%s' "$body" | grep -qF "\"version\":\"$version\""; then
      echo "verify: zuraffa_ci $version is live on $REGISTRY"
      return 0
    fi
    sleep "$step"
    waited=$((waited + step))
  done
  echo "error: zuraffa_ci $version did not appear on $REGISTRY within ${limit}s - the publish may still be propagating; check $REGISTRY/packages/zuraffa_ci" >&2
  return 1
}

echo "release: zuraffa_ci $RELEASE_VERSION -> $ENVIRONMENT"
echo "root: $ROOT"
if [ "$DRY_RUN" = true ]; then
  echo "mode: dry-run (nothing will change)"
fi

# A version bump rewrites the two version sources of truth. In dry-run it is
# only announced. A production release publishes a COMMITTED version: the
# bump must land first so the tag, the pubspec and version.dart agree.
if [ "$RELEASE_VERSION" != "$CURRENT_VERSION" ]; then
  if [ "$ENVIRONMENT" = production ] && [ "$DRY_RUN" = false ]; then
    echo "error: a production release publishes a committed version - bump to $RELEASE_VERSION, commit it, and rerun" >&2
    exit 2
  fi
  [ -f "$VERSION_DART" ] || { echo "error: no $VERSION_DART to bump" >&2; exit 1; }
  echo "version bump: $CURRENT_VERSION -> $RELEASE_VERSION"
  if [ "$DRY_RUN" = true ]; then
    echo "  [dry-run] rewrite version: in $PUBSPEC"
    echo "  [dry-run] rewrite engineVersion in $VERSION_DART"
  else
    # Rewrite only the top-level version: line, leaving the rest byte-identical.
    tmp="$(mktemp)"; TMP_FILES+=("$tmp")
    sed "s/^version:[[:space:]]*.*/version: $RELEASE_VERSION/" "$PUBSPEC" > "$tmp"
    mv "$tmp" "$PUBSPEC"
    tmp="$(mktemp)"; TMP_FILES+=("$tmp")
    sed "s/^const String engineVersion = .*/const String engineVersion = '$RELEASE_VERSION';/" \
      "$VERSION_DART" > "$tmp"
    mv "$tmp" "$VERSION_DART"
  fi
fi

# Preflight (production): a clean checkout and an unused tag. A tag that
# already exists means the release was cut; publishing again would either fail
# at pub.dev (version taken) or tag the wrong commit.
if [ "$ENVIRONMENT" = production ]; then
  echo "preflight:"
  if [ "$DRY_RUN" = true ]; then
    echo "  [dry-run] git -C $ROOT status --porcelain        (must be empty)"
    echo "  [dry-run] git -C $ROOT rev-parse refs/tags/v$RELEASE_VERSION  (must be absent)"
    echo "  [dry-run] git -C $ROOT ls-remote --tags origin refs/tags/v$RELEASE_VERSION  (must be absent)"
  else
    if ! git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
      echo "error: $ROOT is not a git checkout - a release tags its commit" >&2
      exit 1
    fi
    dirty="$(git -C "$ROOT" status --porcelain)"
    if [ -n "$dirty" ]; then
      echo "error: the working tree is not clean - a release is cut from a committed checkout:" >&2
      printf '%s\n' "$dirty" >&2
      exit 1
    fi
    if git -C "$ROOT" rev-parse -q --verify "refs/tags/v$RELEASE_VERSION" >/dev/null; then
      echo "error: tag v$RELEASE_VERSION already exists locally" >&2
      exit 1
    fi
    # A command substitution's status is discarded inside an `if`, so a failed
    # ls-remote would read as "tag absent" and the release would push a tag
    # that may already exist. Guard the call before trusting its output.
    remote_tag="$(git -C "$ROOT" ls-remote --tags origin "refs/tags/v$RELEASE_VERSION")" \
      || { echo "error: cannot reach origin to check v$RELEASE_VERSION" >&2; exit 1; }
    if [ -n "$remote_tag" ]; then
      echo "error: tag v$RELEASE_VERSION already exists on origin" >&2
      exit 1
    fi
    echo "  clean tree, v$RELEASE_VERSION untagged"
  fi
fi

# The release gate - identical to the pull-request CI steps. In dry-run the
# gate is announced but NOT executed: `dart pub get` mutates .dart_tool/ and
# may hit the network, breaking the "changes nothing / no network" promise.
echo "release gate (the pull-request CI steps, through this repo's own adapter):"
if [ "$SKIP" = true ]; then
  echo "  SKIPPED (--skip): dart pub get --enforce-lockfile"
  echo "  SKIPPED (--skip): bash scripts/local_ci.sh --job analyze --job test"
elif [ "$DRY_RUN" = true ]; then
  echo "  [dry-run] ( cd $ROOT && dart pub get --enforce-lockfile )"
  echo "  [dry-run] ( cd $ROOT && bash scripts/local_ci.sh --job analyze --job test )"
else
  ( cd "$ROOT" && run dart pub get --enforce-lockfile )
  ( cd "$ROOT" && run bash scripts/local_ci.sh --job analyze --job test )
fi

echo "publish:"
if [ "$ENVIRONMENT" = production ]; then
  # The repo's own clean-worktree verify (identity, the lockfile resolve, a
  # publish dry run at HEAD) before the irreversible upload. It runs from a
  # detached worktree, so it also proves the checkout is publishable as-is.
  if [ "$SKIP" = true ]; then
    echo "  SKIPPED (--skip): dart run zuraffa_ci:zci publish-check --package zuraffa_ci@$RELEASE_VERSION --enforce-lockfile"
  else
    ( cd "$ROOT" && run dart run zuraffa_ci:zci publish-check \
        --package "zuraffa_ci@$RELEASE_VERSION" --enforce-lockfile )
  fi
  # Decide the publish invocation once: --force for an unattended run
  # (--force/--yes, CI set, PUB_NONINTERACTIVE=1, or a non-TTY stdin) and the
  # interactive prompt only for a human on a TTY with none of those. A
  # TTY-allocating harness (a terminal multiplexer, an agent harness,
  # `script(1)`) holds a TTY but has no one at the prompt, so `[ -t 0 ]` alone
  # misclassifies it as a human and the publish blocks forever (issue #434).
  if [ "$FORCE" = true ] \
    || [ -n "${CI:-}" ] \
    || [ "${PUB_NONINTERACTIVE:-0}" = "1" ] \
    || [ ! -t 0 ]; then
    PUBLISH_CMD=(dart pub publish --force)
  else
    PUBLISH_CMD=(dart pub publish)
  fi
  if [ "$DRY_RUN" = true ]; then
    printf '  [dry-run]'; printf ' %q' "${PUBLISH_CMD[@]}"; printf '\n'
    echo "  [dry-run] git tag -a v$RELEASE_VERSION -m \"zuraffa_ci $RELEASE_VERSION\""
    echo "  [dry-run] git push origin v$RELEASE_VERSION"
    echo "  [dry-run] wait for zuraffa_ci $RELEASE_VERSION on $REGISTRY"
  else
    ( cd "$ROOT" && run "${PUBLISH_CMD[@]}" )
    run git -C "$ROOT" tag -a "v$RELEASE_VERSION" -m "zuraffa_ci $RELEASE_VERSION"
    run git -C "$ROOT" push origin "v$RELEASE_VERSION"
    wait_for_registry "$RELEASE_VERSION"
  fi
else
  # development and staging: a single-registry package has no separate staging
  # registry, so both verify publishability without shipping.
  ( cd "$ROOT" && run dart pub publish --dry-run )
fi

if [ "$SKIP" = true ]; then
  echo "summary:"
  echo "  SKIPPED CHECKS (--skip was explicit; a release without it runs every one):"
  echo "    SKIPPED (--skip): dart pub get --enforce-lockfile"
  echo "    SKIPPED (--skip): bash scripts/local_ci.sh --job analyze --job test"
  if [ "$ENVIRONMENT" = production ]; then
    echo "    SKIPPED (--skip): dart run zuraffa_ci:zci publish-check --package zuraffa_ci@$RELEASE_VERSION --enforce-lockfile"
  fi
fi

echo "done: $RELEASE_VERSION -> $ENVIRONMENT"
