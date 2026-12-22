#!/bin/bash
# The build the release gate tested, as one file the release takes: the app's executable, the Symphony release and which
# build they are. Whatever account or Mac the release job runs on, it publishes what was tested and builds nothing again.
#
#   tested-build.sh pack <file> <executable> <release folder> <commit> <build number>    prints the file's SHA-256
#   tested-build.sh unpack <file> <folder> <sha-256> <commit> <build number>             SymphonyBar and symphony/ in <folder>;
#                                                       exit 1 when the file is not the one packed, or of another build
set -euo pipefail

refuse() { echo "::error::$*" >&2; exit 1; }

case "${1:-} $#" in
  "pack 6")
    file=$2 executable=$3 release=$4 build="commit=$5 build=$6"
    [ -n "$5" ] && [ -n "$6" ] || refuse "a tested build needs its commit and its build number"
    [ -x "$executable" ] && [ -x "$release/bin/symphony-app" ] || refuse "there is no built app at $executable, or no release at $release"
    staged=$(mktemp -d); trap 'rm -rf "$staged"' EXIT
    cp "$executable" "$staged/SymphonyBar"
    cp -R "$release" "$staged/symphony"
    echo "$build" > "$staged/build"
    tar -czf "$file" -C "$staged" build SymphonyBar symphony
    shasum -a 256 "$file" | cut -d' ' -f1 ;;
  "unpack 6")
    file=$2 folder=$3 sha256=$4 build="commit=$5 build=$6"
    [ -n "$sha256" ] || refuse "the release gate handed over no tested build"
    [ "$(shasum -a 256 "$file" | cut -d' ' -f1)" = "$sha256" ] || refuse "$file is not the build the release gate tested: its SHA-256 differs"
    packed=$(tar -xzOf "$file" build)
    [ "$packed" = "$build" ] || refuse "the tested build is of another commit or build: it has $packed, the release is of $build"
    rm -rf "$folder"; mkdir -p "$folder"
    tar -xzf "$file" -C "$folder"
    rm "$folder/build" ;;
  *) sed -n '5,7p' "$0" >&2; exit 2 ;;
esac
