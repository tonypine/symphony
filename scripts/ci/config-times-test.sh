#!/bin/sh
# Tests scripts/ci/config-times.sh on a scratch folder:
#   sh scripts/ci/config-times-test.sh
set -u

script="$(cd "$(dirname "$0")" && pwd)/config-times.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/config-times-test.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
cd "$scratch" || exit 1
failures=0

# Whether config/config.exs is older than a build made now.
expect() {
  name="$1" wanted="$2" old=no
  said="$(sh "$script" 2>&1)" || said="failed: $said"
  [ -n "$(find config/config.exs ! -newer reference)" ] && old=yes
  if [ "$old" = "$wanted" ]; then echo "ok   $name"; else echo "FAIL $name: old is $old ($said)"; failures=$((failures + 1)); fi
}

mkdir config && echo "import Config" > config/config.exs
touch -t 201001010000 reference
expect "with no build restored, config/ keeps its time" no
touch config/config.exs
expect "with the config/ the build was compiled with, it is older than the build" yes
echo "# changed" >> config/config.exs
expect "with another config/, it keeps its time" no
touch config/config.exs
expect "and the next build of that one finds it" yes
echo "import Config" > config/test.exs
touch config/config.exs
expect "a file added to config/ is another config/" no

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
