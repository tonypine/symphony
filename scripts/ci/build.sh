#!/bin/bash
# The builds of this repository's macOS jobs, each made once per source tree by symphony-build, which Symphony's job VM
# has. On a machine without it (GitHub's own runners) they are built in place each time.
#
#   build.sh app                      macos/.build/ci/SymphonyBar: the app's executable, a release build
#   build.sh server <build number>    _build/ci/symphony-<build number>: the Symphony release (`make release`)
#   build.sh gallery                  macos/build/SymphonyGallery.app (`make gallery-app`)
#   build.sh tests                    runs the Swift tests, each time, on what their compiler kept
#
# With CLEAN=true (main, before a release) a build starts from nothing and takes only one that did.
#
# The --input lists are the whole contract: a path that feeds a build and is missing from its list lets a job take a stale
# one. When unsure, list it.
set -euo pipefail
cd "$(dirname "$0")/../.."

APP=(macos/Sources macos/Package.swift macos/Package.resolved macos/Makefile .xcode-version scripts/ci/build.sh)
GALLERY=("${APP[@]}" macos/Gallery macos/Tests/Fixtures test/fixtures/api)
SERVER=(lib config priv rel host_agent mix.exs mix.lock mise.toml Makefile scripts/build-agent-installer.sh scripts/ci/build.sh)
# The compilers' own folders.
RELEASE_KEPT=macos/.build/ci-release
DEBUG_KEPT=macos/.build/ci-debug
MIX_KEPT=_build/ci/mix

inputs() { for path in "$@"; do printf -- '--input\n%s\n' "$path"; done; }

# Runs `build.sh make-<what> [argument]` through symphony-build with its options.
once() { # <what and argument>... -- <symphony-build option>...
  local what=()
  while [ "$1" != -- ]; do what+=("$1"); shift; done
  shift
  if ! command -v symphony-build > /dev/null; then exec bash scripts/ci/build.sh "make-${what[0]}" "${what[@]:1}"; fi
  if [ "${CLEAN:-}" = true ]; then set -- "$@" --clean; fi
  exec symphony-build "$@" -- bash scripts/ci/build.sh "make-${what[0]}" "${what[@]:1}"
}

# A compiler's folder kept from another commit still has the objects of the sources deleted since, and the linker and the
# gallery take in every object they find. So an object with no source of its name goes, with what the compiler wrote beside
# it, and so do the build plans, which it writes again.
drop_orphans() {
  local object source sources
  [ -d "$1" ] || return 0
  # The packages it depends on are checked out in the folder itself.
  sources=$({ git ls-files --cached --others --exclude-standard -- macos priv; find "$1/checkouts" -name '*.swift' 2> /dev/null || true; } | sed 's|.*/||')
  while IFS= read -r object; do
    source=$(basename "$object" .o)
    if ! grep -qxF "$source" <<< "$sources"; then
      rm -f "$(dirname "$object")/${source%.swift}".*
    fi
  done < <(find "$1" -name '*.swift.o')
  find "$1" -maxdepth 2 -name '*.yaml' -delete
}

case "${1:-} $#" in
  "app 1")
    # shellcheck disable=SC2046
    once app -- --artifact macos/.build/ci/SymphonyBar --keep "$RELEASE_KEPT" $(inputs "${APP[@]}") ;;
  "server 2")
    # shellcheck disable=SC2046
    once server "$2" -- --artifact "_build/ci/symphony-$2" --keep "$MIX_KEPT" --env SYMPHONY_BUILD_SHA --env SYMPHONY_BUILD_REPO $(inputs "${SERVER[@]}") ;;
  "gallery 1")
    # shellcheck disable=SC2046
    once gallery -- --artifact macos/build/SymphonyGallery.app --keep "$DEBUG_KEPT" $(inputs "${GALLERY[@]}") ;;
  "tests 1")
    once tests -- --keep "$DEBUG_KEPT" ;;

  "make-app 1")
    drop_orphans "$RELEASE_KEPT"
    swift build --package-path macos --scratch-path "$RELEASE_KEPT" -c release --product SymphonyBar
    mkdir -p macos/.build/ci
    cp "$(swift build --package-path macos --scratch-path "$RELEASE_KEPT" -c release --show-bin-path)/SymphonyBar" macos/.build/ci/SymphonyBar ;;
  "make-server 2")
    export MIX_BUILD_ROOT="$PWD/$MIX_KEPT/_build" MIX_DEPS_PATH="$PWD/$MIX_KEPT/deps"
    # Mix keeps the application file, which carries the build number, while mix.exs is unchanged, so a second build would
    # report the first one's number.
    rm -f "$MIX_BUILD_ROOT/prod/lib/symphony_elixir/ebin/symphony_elixir.app"
    env -u SYMPHONY_AGENT_RUNTIME SYMPHONY_BUILD_NUMBER="$2" make release
    built="$MIX_BUILD_ROOT/prod/rel/symphony"
    [ -d "$built/releases/0.0.1-$2" ] || { echo "::error::make release left no build $2 in $built" >&2; exit 1; }
    rm -rf "_build/ci/symphony-$2"
    ditto "$built" "_build/ci/symphony-$2" ;;
  "make-gallery 1")
    drop_orphans "$DEBUG_KEPT"
    make -C macos gallery-app SWIFT_FLAGS="--scratch-path $PWD/$DEBUG_KEPT" ;;
  "make-tests 1")
    drop_orphans "$DEBUG_KEPT"
    swift test --package-path macos --scratch-path "$DEBUG_KEPT" ;;
  *) sed -n '5,8p' "$0" >&2; exit 2 ;;
esac
