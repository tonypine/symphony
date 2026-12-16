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
# $SYMPHONY_RUNNER_BUILDER, by default the `elixir` image of images/base/images.txt, read by
# scripts/base-image.sh (Debian bookworm, the run image's base, so ERTS links against the
# libraries the image holds), for the platform asked; macOS's builds natively, on an Apple silicon Mac, with the
# Erlang and Elixir mise pins. The BEAM's JIT maps its code twice, which QEMU's emulation of
# another architecture refuses (Erlang stops at boot with `nouser`): when Docker's own architecture
# is not the platform's, `+JMsingle true` maps it once. The out dir defaults to _build/runner-dist.
# Prints the tarball's path.
#
# $SYMPHONY_RUNNER_DEPS_CACHE, when set, names a folder that keeps a Linux build's Hex and rebar,
# deps/ and compiled dependencies (_build/prod/lib without symphony_elixir) for the next build of the
# same platform: the build starts from them and Mix fetches and recompiles only what changed, so a
# tree that changes no dependency compiles only Symphony's own code. Without it, every build starts
# from nothing.
set -euo pipefail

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
    arch="${platform#linux-}"
    builder="${SYMPHONY_RUNNER_BUILDER:-$("$repo/scripts/base-image.sh" pull elixir "linux/$arch")}"
    docker_args=(--rm -i --platform "linux/$arch")
    case "$(docker info --format '{{.Architecture}}')" in
      x86_64 | amd64) docker_arch=amd64 ;;
      aarch64 | arm64) docker_arch=arm64 ;;
      *) docker_arch=unknown ;;
    esac
    if [ "$docker_arch" != "$arch" ]; then docker_args+=(-e ERL_AFLAGS="+JMsingle true"); fi
    if [ -n "${SYMPHONY_RUNNER_DEPS_CACHE:-}" ]; then
      mkdir -p "$SYMPHONY_RUNNER_DEPS_CACHE"
      docker_args+=(-v "$(cd "$SYMPHONY_RUNNER_DEPS_CACHE" && pwd -P):/cache" -e MIX_HOME=/cache/mix -e HEX_HOME=/cache/hex)
    fi
    # The source goes in on stdin and the tarball comes out on stdout; the build's own output goes
    # to stderr.
    git -C "$repo" archive --format=tar HEAD |
      docker run "${docker_args[@]}" \
        -e MIX_ENV=prod \
        -e SYMPHONY_RUNNER_TREE="$tree" \
        -e SYMPHONY_BUILD_NUMBER="${SYMPHONY_BUILD_NUMBER:-}" \
        -e LANG=C.UTF-8 \
        "$builder" sh -ec '
          mkdir -p /build && cd /build && tar -xf -
          {
            if [ -d /cache ]; then
              mkdir -p /cache/deps /cache/lib deps _build/prod/lib
              cp -a /cache/deps/. deps/
              cp -a /cache/lib/. _build/prod/lib/
            fi
            mix local.hex --force --if-missing
            mix local.rebar --force --if-missing
            mix deps.get --only prod
            mix release runner --overwrite
            if [ -d /cache ]; then
              rm -rf /cache/deps /cache/lib
              cp -a deps /cache/deps
              cp -a _build/prod/lib /cache/lib
              rm -rf /cache/lib/symphony_elixir
            fi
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
