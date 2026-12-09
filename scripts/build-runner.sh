#!/usr/bin/env bash
# Builds the runner release (`mix release runner`, ERTS included) of HEAD for one platform and packs
# it as <out>/symphony-runner-<tree>-<platform>.tar.gz, the release's own folder (bin/symphony_runner,
# erts-*, lib, releases) at the archive's root. <tree> is HEAD's git tree hash, the runner tree
# (`SymphonyElixir.BuildInfo.runner_tree/0`): every host, Linux or macOS, fetches the tarball by it
# from Symphony (`GET /agent/runner/<tree>/<platform>`), which serves it from the release's
# priv/runner/ or, in a dev build, from _build/runner-dist. A Linux run needs both Linux tarballs.
#
#   scripts/build-runner.sh <linux-amd64|linux-arm64|darwin-arm64> [out dir]
#
# The release is built from `git archive HEAD`, so it holds exactly the tree it is named after:
# uncommitted changes to tracked files are refused. Linux releases build in Docker, in
# $SYMPHONY_RUNNER_BUILDER (Debian bookworm, the run image's base, so ERTS links against the
# libraries the image holds), for the platform asked; macOS's builds natively, on an Apple silicon Mac, with the
# Erlang and Elixir mise pins. The BEAM's JIT maps its code twice, which QEMU's emulation of
# another architecture refuses (Erlang stops at boot with `nouser`): `+JMsingle true` maps it once. The out dir defaults to _build/runner-dist. Prints the tarball's path.
set -euo pipefail

builder="${SYMPHONY_RUNNER_BUILDER:-hexpm/elixir:1.19.5-erlang-28.5.0.5-debian-bookworm-20260824-slim}"

usage() {
  echo "usage: scripts/build-runner.sh <linux-amd64|linux-arm64|darwin-arm64> [out dir]" >&2
  exit 2
}

[ $# -ge 1 ] && [ $# -le 2 ] || usage
platform="$1"
case "$platform" in
  linux-amd64 | linux-arm64 | darwin-arm64) ;;
  *) usage ;;
esac

repo="$(cd "$(dirname "$0")/.." && pwd -P)"
out="${2:-$repo/_build/runner-dist}"

if ! git -C "$repo" diff --quiet HEAD --; then
  echo "build-runner: uncommitted changes to tracked files; the runner is built from HEAD's tree only" >&2
  exit 1
fi

tree="$(git -C "$repo" rev-parse 'HEAD^{tree}')"
mkdir -p "$out"
out="$(cd "$out" && pwd -P)"
tarball="$out/symphony-runner-$tree-$platform.tar.gz"
partial="$tarball.partial"
trap 'rm -f "$partial"' EXIT

echo "build-runner: runner tree $tree for $platform" >&2

case "$platform" in
  linux-*)
    # The source goes in on stdin and the tarball comes out on stdout; the build's own output goes
    # to stderr.
    git -C "$repo" archive --format=tar HEAD |
      docker run --rm -i --platform "linux/${platform#linux-}" \
        -e MIX_ENV=prod \
        -e SYMPHONY_RUNNER_TREE="$tree" \
        -e SYMPHONY_BUILD_NUMBER="${SYMPHONY_BUILD_NUMBER:-}" \
        -e LANG=C.UTF-8 \
        -e ERL_AFLAGS="+JMsingle true" \
        "$builder" sh -ec '
          mkdir -p /build && cd /build && tar -xf -
          {
            mix local.hex --force --if-missing
            mix local.rebar --force --if-missing
            mix deps.get --only prod
            mix release runner --overwrite
          } >&2
          tar -czf - -C _build/prod/rel/runner .
        ' > "$partial"
    ;;
  darwin-arm64)
    if [ "$(uname -s)-$(uname -m)" != "Darwin-arm64" ]; then
      echo "build-runner: darwin-arm64 builds natively on an Apple silicon Mac" >&2
      exit 1
    fi
    work="$(mktemp -d)"
    trap 'rm -f "$partial"; rm -rf "$work"' EXIT
    git -C "$repo" archive --format=tar HEAD | tar -xf - -C "$work"
    if command -v mise > /dev/null; then eval "$(mise --cd "$repo" env -s bash)"; fi
    (
      cd "$work"
      export MIX_ENV=prod SYMPHONY_RUNNER_TREE="$tree"
      {
        mix local.hex --force --if-missing
        mix local.rebar --force --if-missing
        mix deps.get --only prod
        mix release runner --overwrite
      } >&2
      tar -czf - -C _build/prod/rel/runner .
    ) > "$partial"
    ;;
esac

mv "$partial" "$tarball"
echo "$tarball"
