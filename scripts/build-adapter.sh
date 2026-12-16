#!/usr/bin/env bash
# Builds a UI adapter's artifact (adapters/README.md) of HEAD for one platform and packs it as
# <out>/symphony-ui-adapter-<adapter>-<tree>-<platform>.tar.gz, the adapter's folder ready to run
# (bin/adapter, capabilities.json, its dependencies) at the archive's root. <tree> is the git tree
# of adapters/<adapter> at HEAD (`SymphonyElixir.BuildInfo.adapter_tree/1`): the artifact's image,
# ghcr.io/tonypine/symphony-ui-adapter-<adapter>:<tree>, holds this folder at /adapter, and a host
# agent copies it out by that name (host_agent/internal/sandbox/docker/adapters.go).
#
#   scripts/build-adapter.sh <adapter> <linux-amd64|linux-arm64|darwin-arm64> [out dir]
#
# The folder is taken from `git archive HEAD`, so it holds exactly the tree it is named after:
# uncommitted changes to tracked files are refused. A Node adapter (a package.json) installs its
# locked dependencies (`npm ci`) and then runs its own `prepare-artifact` script, if it has one
# (web-playwright installs its headless Chromium into its folder there, PLAYWRIGHT_BROWSERS_PATH=0).
# Linux artifacts build in Docker, in $SYMPHONY_ADAPTER_BUILDER, by default the `node` image of
# images/base/images.txt, read by scripts/base-image.sh (Debian bookworm, the run image's base),
# for the platform asked; macOS's builds natively, with the node on PATH. The out dir defaults to
# _build/adapter-dist. Prints the tarball's path. Nothing is published.
set -euo pipefail

usage() {
  echo "usage: scripts/build-adapter.sh <adapter> <linux-amd64|linux-arm64|darwin-arm64> [out dir]" >&2
  exit 2
}

[ $# -ge 2 ] && [ $# -le 3 ] || usage
adapter="$1"
platform="$2"
case "$adapter" in
  _* | */* | "") usage ;;
esac
case "$platform" in
  linux-amd64 | linux-arm64 | darwin-arm64) ;;
  *) usage ;;
esac

repo="$(cd "$(dirname "$0")/.." && pwd -P)"
out="${3:-$repo/_build/adapter-dist}"
folder="adapters/$adapter"

if ! tree="$(git -C "$repo" rev-parse --verify --quiet "HEAD:$folder")"; then
  echo "build-adapter: $folder is not in HEAD" >&2
  exit 1
fi
if ! git -C "$repo" diff --quiet HEAD -- "$folder"; then
  echo "build-adapter: uncommitted changes in $folder; the adapter is built from HEAD's tree only" >&2
  exit 1
fi

mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
tarball="$out/symphony-ui-adapter-$adapter-$tree-$platform.tar.gz"
partial="$tarball.partial"
trap 'rm -f "$partial"' EXIT

echo "build-adapter: $adapter tree $tree for $platform" >&2

# The steps in the adapter's folder, the same in Docker and on a Mac: the folder comes in on stdin
# as a tar and goes out on stdout as a gzipped tar; the build's own output goes to stderr.
# shellcheck disable=SC2016
pack='
  mkdir -p /tmp/adapter && cd /tmp/adapter && tar -xf -
  if [ -f package.json ]; then
    {
      npm ci --no-audit --no-fund
      npm run --if-present prepare-artifact
    } >&2
  fi
  tar -czf - .
'

case "$platform" in
  linux-*)
    builder="${SYMPHONY_ADAPTER_BUILDER:-$("$repo/scripts/base-image.sh" pull node "linux/${platform#linux-}")}"
    git -C "$repo" archive --format=tar "HEAD:$folder" |
      docker run --rm -i --platform "linux/${platform#linux-}" \
        -e PLAYWRIGHT_BROWSERS_PATH=0 -e npm_config_update_notifier=false \
        "$builder" sh -ec "$pack" > "$partial"
    ;;
  darwin-arm64)
    if [ "$(uname -s)-$(uname -m)" != "Darwin-arm64" ]; then
      echo "build-adapter: darwin-arm64 builds natively on an Apple silicon Mac" >&2
      exit 1
    fi
    work="$(mktemp -d)"
    trap 'rm -f "$partial"; rm -rf "$work"' EXIT
    git -C "$repo" archive --format=tar "HEAD:$folder" |
      (
        cd "$work"
        export PLAYWRIGHT_BROWSERS_PATH=0
        sh -ec "${pack//\/tmp\/adapter/$work/adapter}"
      ) > "$partial"
    ;;
esac

mv "$partial" "$tarball"
echo "$tarball"
