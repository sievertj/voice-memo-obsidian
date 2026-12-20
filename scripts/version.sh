#!/usr/bin/env bash
# Computes the next release version from git history.
#
# Version = MAJOR.MINOR.PATCH continuing from the highest version_X.Y.Z tag.
# Put [minor] or [major] in ANY commit message since that tag to raise the
# bump; otherwise the next release is a patch. The highest marker wins.
#
# Escape hatch: [!major] / [!minor] / [!patch] (or bare [!]) FORCE that level.
# Among overrides the LAST one (newest commit) wins.
#
# A commit that already carries the highest tag IS that release, so it keeps
# the tag's version instead of bumping past it.
#
# Before the first tag exists, the previous version is BASE_VERSION (1.0.0,
# the first public version on main), so the first automatic release is
# version_1.0.1, or version_1.1.0 when a [minor] marker is present.
#
# Usage:
#   scripts/version.sh            prints the version
#   scripts/version.sh --strict   also fails on a shallow checkout and writes
#                                 version/tag to $GITHUB_OUTPUT
set -euo pipefail

TAG_PREFIX="version_"
BASE_VERSION="1.0.0"
strict=false
if [ "${1:-}" = "--strict" ]; then
  strict=true
fi

cd "$(dirname "$0")/.."

if [ "$strict" = true ] && [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
  echo "Shallow checkout: the bump scan would be incomplete. Check out with fetch-depth: 0." >&2
  exit 1
fi

latest_tag="$(git tag -l "${TAG_PREFIX}*" \
  | grep -E "^${TAG_PREFIX}[0-9]+\.[0-9]+\.[0-9]+$" \
  | sed "s/^${TAG_PREFIX}//" \
  | sort -t. -k1,1n -k2,2n -k3,3n \
  | tail -n 1 || true)"

if [ -n "$latest_tag" ]; then
  previous="$latest_tag"
  range="${TAG_PREFIX}${latest_tag}..HEAD"
else
  previous="$BASE_VERSION"
  range="HEAD"
fi

messages="$(git log "$range" --reverse --pretty=%B)"
commits="$(git rev-list --count "$range")"

IFS=. read -r major minor patch <<<"$previous"

if [ -n "$latest_tag" ] && [ "$commits" -eq 0 ]; then
  bump="none"
  version="$previous"
else
  override="$(printf '%s\n' "$messages" | grep -oiE '\[![a-z]*\]' | tail -n 1 | tr '[:upper:]' '[:lower:]' || true)"
  case "$override" in
    "[!major]") bump="major" ;;
    "[!minor]") bump="minor" ;;
    "[!patch]" | "[!]") bump="patch" ;;
    *)
      if printf '%s\n' "$messages" | grep -qF '[major]'; then
        bump="major"
      elif printf '%s\n' "$messages" | grep -qF '[minor]'; then
        bump="minor"
      else
        bump="patch"
      fi
      ;;
  esac
  case "$bump" in
    major) version="$((major + 1)).0.0" ;;
    minor) version="${major}.$((minor + 1)).0" ;;
    *) version="${major}.${minor}.$((patch + 1))" ;;
  esac
fi

echo "Bump: ${bump} (${commits} commit(s) since ${latest_tag:+${TAG_PREFIX}}${latest_tag:-the first commit})" >&2
echo "$version"

if [ "$strict" = true ] && [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "version=${version}"
    echo "tag=${TAG_PREFIX}${version}"
  } >>"$GITHUB_OUTPUT"
fi
