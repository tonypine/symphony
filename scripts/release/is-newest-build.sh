#!/bin/sh
# Prints whether build <n> is to be the latest release: `true` when GitHub's latest release is of the
# same build or an older one, or there is none; `false` when a newer build is the latest.
#
#   sh scripts/release/is-newest-build.sh <build number>
#
# The latest release's build is its version.json's `build` (a pushed v* tag does not name it). It fails
# when GitHub can't be read, so nothing is published on a guess. GITHUB_REPOSITORY and GH_TOKEN as in a
# workflow; CURL_COMMAND names another command for the tests.
set -eu

build="$1"
curl_command="${CURL_COMMAND:-curl}"
api="${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY/releases"
answer="$(mktemp "${TMPDIR:-/tmp}/latest-release.XXXXXX")"
trap 'rm -f "$answer"' EXIT

get() { "$curl_command" -sSL -o "$answer" -w '%{http_code}' -H "Authorization: Bearer $GH_TOKEN" -H "Accept: $2" "$1"; }

status="$(get "$api/latest" application/vnd.github+json)"
if [ "$status" = 404 ]; then echo true; exit 0; fi
[ "$status" = 200 ] || { echo "the latest release could not be read: HTTP $status" >&2; exit 1; }

tag="$(jq -r .tag_name "$answer")"
asset="$(jq -r '.assets[] | select(.name == "version.json") | .id' "$answer")"
[ -n "$asset" ] || { echo "the latest release, $tag, has no version.json" >&2; exit 1; }
status="$(get "$api/assets/$asset" application/octet-stream)"
[ "$status" = 200 ] || { echo "$tag's version.json could not be read: HTTP $status" >&2; exit 1; }

latest="$(jq -er '.build | tonumber' "$answer")" || { echo "$tag's version.json names no build" >&2; exit 1; }
echo "the latest release is $tag, build $latest; this is build $build" >&2
if [ "$build" -ge "$latest" ]; then echo true; else echo false; fi
