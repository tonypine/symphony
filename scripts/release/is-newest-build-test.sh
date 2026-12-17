#!/bin/sh
# Tests scripts/release/is-newest-build.sh with a stand-in curl:
#   sh scripts/release/is-newest-build-test.sh
set -u

script="$(cd "$(dirname "$0")" && pwd)/is-newest-build.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/is-newest-test.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
failures=0

# The stand-in curl: the latest release ($LATEST its status, $ASSETS its assets), then version.json.
cat >"$scratch/curl" <<'CURL'
#!/bin/sh
while [ $# -gt 1 ]; do [ "$1" = -o ] && out="$2"; shift; done
case "$1" in
  */releases/latest) printf '{"tag_name":"v9","assets":%s}' "$ASSETS" >"$out"; printf '%s' "${LATEST:-200}" ;;
  */releases/assets/7) printf '%s' "$VERSION" >"$out"; printf '%s' "${ASSET:-200}" ;;
esac
CURL
chmod +x "$scratch/curl"
export CURL_COMMAND="$scratch/curl" GITHUB_REPOSITORY=o/r GH_TOKEN=t
export ASSETS='[{"name":"version.json","id":7}]' VERSION='{"build":42}'

expect() {
  name="$1" status="$2" printed="$3" build="$4"
  output="$(sh "$script" "$build" 2>/dev/null)"
  actual=$?
  if [ "$actual" -ne "$status" ] || [ "$output" != "$printed" ]; then
    echo "FAIL $name: status $actual, output: $output"
    failures=$((failures + 1))
  else
    echo "ok   $name"
  fi
}

expect "a newer build is the latest" 0 true 43
expect "numbers compare as numbers" 0 true 100
expect "the same build, published again, stays the latest" 0 true 42
expect "an older build stays behind a newer one" 0 false 41
VERSION='{"build":"42"}' expect "a build written as text is read" 0 false 9
LATEST=404 expect "the first release is the latest" 0 true 1
LATEST=502 expect "GitHub down fails" 1 "" 43
ASSETS='[]' expect "a latest release with no version.json fails" 1 "" 43
ASSET=502 expect "a version.json that can't be read fails" 1 "" 43
VERSION='{}' expect "a version.json with no build fails" 1 "" 43

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
