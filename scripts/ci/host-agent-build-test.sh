#!/usr/bin/env bash
# Tests that the host agent is the same program in every release its source did not change in: `make host-agent` run
# on two commits, in two folders, under two build numbers, makes byte for byte the same agents and installer. Symphony has a
# host update its agent when these bytes differ, and the host takes no new work until it did.
#
#   bash scripts/ci/host-agent-build-test.sh
#
# HOST_AGENT_GO=go1.x.y builds with another Go than the Makefile's.
set -euo pipefail
repo="$(cd "$(dirname "$0")/../.." && pwd -P)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# What `make host-agent` makes of the checkout, uncommitted changes among it, as a commit of its own that also changed `note`.
build() { # <folder> <build number>
  local folder="$work/$1"
  mkdir -p "$folder"
  (cd "$repo" && git ls-files -z --cached --others --exclude-standard -- Makefile host_agent scripts/build-agent-installer.sh |
    tar --null -T - -cf -) | tar -xf - -C "$folder"
  echo "release $2" > "$folder/note"
  git -C "$folder" init -q
  git -C "$folder" add -A
  git -C "$folder" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false commit -q -m "release $2"
  SYMPHONY_BUILD_NUMBER="$2" make -C "$folder" host-agent > "$work/$1.log" 2>&1 || { cat "$work/$1.log" >&2; exit 1; }
  (cd "$folder/host_agent/dist" && shasum -a 256 symphony-agent-*) > "$work/$1.sha256"
}

build first 1001
build of-another-length 1002
if ! diff "$work/first.sha256" "$work/of-another-length.sha256"; then
  echo "FAILED: the same source made other programs: every host would update its agent at each release" >&2
  exit 1
fi
[ "$(wc -l < "$work/first.sha256")" -eq 5 ] || { echo "FAILED: not the four agents and the installer:" >&2; cat "$work/first.sha256" >&2; exit 1; }
cat "$work/first.sha256"
echo "ok: the same source is the same agent in every release"
