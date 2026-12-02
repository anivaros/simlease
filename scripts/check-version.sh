#!/usr/bin/env bash
# Checks that a release tag, bin/simlease and CHANGELOG.md name the same version.
# Usage: scripts/check-version.sh [vX.Y.Z]
#   With a tag: the tag is vX.Y.Z, bin/simlease says SIMLEASE_VERSION="X.Y.Z",
#   CHANGELOG.md has a "## X.Y.Z" section and an empty "## Unreleased" section, and
#   the tag is higher than every other vX.Y.Z tag in the checkout (each published
#   release becomes the one `simlease update` installs). The release workflow runs
#   this before it publishes; run it yourself, after `git fetch --tags`, before you
#   push a tag.
#   Without a tag: CHANGELOG.md has a section for the script's SIMLEASE_VERSION.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CHANGELOG="$ROOT/CHANGELOG.md"
tag=""

fail() {
  printf 'check-version: %s\n' "$1" >&2
  exit 1
}

(( $# <= 1 )) || { echo "usage: scripts/check-version.sh [vX.Y.Z]" >&2; exit 2; }

[[ "$(grep -c '^SIMLEASE_VERSION=' "$ROOT/bin/simlease")" == 1 ]] \
  || fail "bin/simlease must have exactly one SIMLEASE_VERSION line"
version="$(sed -n 's/^SIMLEASE_VERSION="\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)"$/\1/p' "$ROOT/bin/simlease")"
[[ -n "$version" ]] || fail "SIMLEASE_VERSION in bin/simlease is not X.Y.Z"

awk -v v="$version" '$1 == "##" && $2 == v { found = 1 } END { exit !found }' "$CHANGELOG" \
  || fail "CHANGELOG.md has no \"## $version\" section"

if (( $# == 1 )); then
  tag="$1"
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "tag $tag is not vX.Y.Z"
  [[ "${tag#v}" == "$version" ]] || fail "tag $tag, but bin/simlease says SIMLEASE_VERSION=\"$version\""
  # Lines under "## Unreleased" mean changes that this tag would ship without listing them.
  awk '$1 == "##" { inside = ($0 == "## Unreleased"); next } inside && NF { found = 1 } END { exit !found }' "$CHANGELOG" \
    && fail "CHANGELOG.md lists changes under \"## Unreleased\"; tag the release commit, or move them into \"## $version\""
  highest="$( (git -C "$ROOT" tag -l 'v*' 2>/dev/null || true) \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | grep -vxF "$tag" | sort -V | tail -n 1 || true)"
  if [[ -n "$highest" && "$(printf '%s\n' "$highest" "$tag" | sort -V | tail -n 1)" != "$tag" ]]; then
    fail "tag $tag is not higher than the existing tag $highest"
  fi
fi

echo "version $version: bin/simlease${tag:+, tag $tag} and CHANGELOG.md agree"
