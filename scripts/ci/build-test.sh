#!/bin/bash
# Tests scripts/ci/build.sh in a copy of its repository's shape, with stand-ins for the build tools.
#   bash scripts/ci/build-test.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
copy="$work/repo"; tools="$work/tools"
mkdir -p "$copy/scripts/ci" "$copy/macos/Sources" "$copy/priv" "$tools"
cp "$here/build.sh" "$copy/scripts/ci/build.sh"
echo "let kept = 1" > "$copy/macos/Sources/Kept.swift"
git -C "$copy" init -q
export SAID="$work/said"

tool() { printf '#!/bin/bash\n%s\n' "$2" > "$tools/$1"; chmod +x "$tools/$1"; }
# shellcheck disable=SC2016
tool swift 'echo "swift $*" >> "$SAID"
while [ $# -gt 0 ]; do case "$1" in --scratch-path) bin="$2/bin";; --show-bin-path) echo "$bin"; exit;; esac; shift; done
mkdir -p "$bin"; echo built > "$bin/SymphonyBar"'
# shellcheck disable=SC2016
tool make 'echo "make $*" >> "$SAID"; [ "$1" != release ] || [ -n "${NO_RELEASE:-}" ] || mkdir -p "$MIX_BUILD_ROOT/prod/rel/symphony/releases/0.0.1-$SYMPHONY_BUILD_NUMBER"'
# shellcheck disable=SC2016
tool ditto 'cp -R "$1" "$2"'
export PATH="$tools:/usr/bin:/bin"

fail() { echo "build-test: $*" >&2; cat "$SAID" >&2 2> /dev/null || true; exit 1; }
said() { grep -qF -- "$1" "$SAID" || fail "nothing said: $1"; }
build() { : > "$SAID"; bash "$copy/scripts/ci/build.sh" "$@"; }

# Without symphony-build, each is built in place.
build app
[ "$(cat "$copy/macos/.build/ci/SymphonyBar")" = built ] || fail "no executable"
mkdir -p "$copy/_build/ci/mix/_build/prod/rel"
build server 7
[ -d "$copy/_build/ci/symphony-7/releases/0.0.1-7" ] || fail "no release"
if (NO_RELEASE=1 build server 8) 2> /dev/null; then fail "a release of another build number was taken"; fi
build gallery; said "gallery-app"
build tests; said "swift test"
if build unknown 2> /dev/null; then fail "an unknown build passed"; fi

# The objects of a deleted source go before a build; a source's own, and a package's it depends on, stay.
objects="$copy/macos/.build/ci-debug"; mkdir -p "$objects/x" "$objects/checkouts/Package"
touch "$objects/checkouts/Package/Theirs.swift" "$objects/x/"{Kept,Theirs,Gone}.swift.o "$objects/x/Gone.swiftdeps" "$objects/x/plan.yaml"
build tests
[ "$(cd "$objects/x" && echo ./*)" = "./Kept.swift.o ./Theirs.swift.o" ] || fail "left: $(ls "$objects/x")"

# With it, each goes through it, a clean one says so, and every path it names as an input is in this repository.
# shellcheck disable=SC2016
tool symphony-build 'printf "%s\n" "$@" >> "$SAID"'
for what in app gallery "server 7"; do
  # shellcheck disable=SC2086
  build $what
  said "--artifact"; said "make-${what% *}"
  ! grep -qx -- --clean "$SAID" || fail "$what is asked for clean"
  while IFS= read -r path; do
    git -C "$repo" cat-file -e "HEAD:$path" 2> /dev/null || [ -e "$repo/$path" ] || fail "$what has an input that is not there: $path"
  done < <(grep -A1 -x -- --input "$SAID" | grep -vx -e --input -e --)
done
CLEAN=true build tests; said "--clean"; said "make-tests"
if grep -qx -- --artifact "$SAID"; then fail "the tests are kept instead of run"; fi

echo "build-test: all passed"
