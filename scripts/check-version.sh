#!/usr/bin/env bash
# Checks that a release tag, bin/simlease and CHANGELOG.md name the same version.
# Usage: scripts/check-version.sh [vX.Y.Z]
#   With a tag: the tag is vX.Y.Z, bin/simlease says SIMLEASE_VERSION="X.Y.Z" and
#   CHANGELOG.md has a "## X.Y.Z" section. The release workflow runs this before it
#   publishes; run it yourself before you push a tag.
#   Without a tag: CHANGELOG.md has a section for the script's SIMLEASE_VERSION.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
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

if (( $# == 1 )); then
  tag="$1"
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "tag $tag is not vX.Y.Z"
  [[ "${tag#v}" == "$version" ]] || fail "tag $tag, but bin/simlease says SIMLEASE_VERSION=\"$version\""
fi

awk -v v="$version" '$1 == "##" && $2 == v { found = 1 } END { exit !found }' "$ROOT/CHANGELOG.md" \
  || fail "CHANGELOG.md has no \"## $version\" section"

echo "version $version: bin/simlease${tag:+, tag $tag} and CHANGELOG.md agree"
