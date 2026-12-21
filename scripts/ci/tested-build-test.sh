#!/bin/bash
# Tests scripts/ci/tested-build.sh on a made-up app and release in a temp folder.
#   bash scripts/ci/tested-build-test.sh
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
failures=0
check() { if [ "$2" = "$3" ]; then echo "ok [$1]"; else echo "FAIL [$1]: wanted '$2', got '$3'"; failures=$((failures + 1)); fi; }
build() { bash "$here/tested-build.sh" "$@" 2>&1; }

mkdir -p "$tmp/symphony/bin" "$tmp/symphony/erts"
printf '#!/bin/sh\necho app\n' > "$tmp/Bar"; printf '#!/bin/sh\necho release\n' > "$tmp/symphony/bin/symphony-app"
chmod +x "$tmp/Bar" "$tmp/symphony/bin/symphony-app"; ln -s ../bin/symphony-app "$tmp/symphony/erts/link"

sha=$(build pack "$tmp/a.tgz" "$tmp/Bar" "$tmp/symphony" abc 42)
check "packing says the file's SHA-256" 64 "${#sha}"
mkdir "$tmp/out"; touch "$tmp/out/old"
check "the same build is taken" "" "$(build unpack "$tmp/a.tgz" "$tmp/out" "$sha" abc 42)"
check "its app runs, and its release through the link it had" "app release" "$("$tmp/out/SymphonyBar") $("$tmp/out/symphony/erts/link")"
check "and nothing else is in the folder" "SymphonyBar symphony " "$(ls "$tmp/out" | tr '\n' ' ')"
check "a build of another commit is refused" "::error::the tested build is of another commit or build: it has commit=abc build=42, the release is of commit=def build=42" \
  "$(build unpack "$tmp/a.tgz" "$tmp/other" "$sha" def 42)"
check "so is another build of the commit" 1 "$(build unpack "$tmp/a.tgz" "$tmp/other" "$sha" abc 43 > /dev/null; echo $?)"
echo x >> "$tmp/a.tgz"
check "and a file that changed on the way" 1 "$(build unpack "$tmp/a.tgz" "$tmp/other" "$sha" abc 42 > /dev/null; echo $?)"
check "and a gate that handed over none" "::error::the release gate handed over no tested build" "$(build unpack "$tmp/a.tgz" "$tmp/other" "" abc 42)"
check "each leaves nothing to release" no "$([ -e "$tmp/other" ] && echo yes || echo no)"
check "nothing is packed without a release" 1 "$(build pack "$tmp/b.tgz" "$tmp/Bar" "$tmp/none" abc 42 > /dev/null; echo $?)"
check "nor without its commit" 1 "$(build pack "$tmp/b.tgz" "$tmp/Bar" "$tmp/symphony" "" 42 > /dev/null; echo $?)"
check "it says how it is called" 2 "$(build > /dev/null; echo $?)"
if [ "$failures" -gt 0 ]; then echo "$failures failure(s)"; exit 1; fi
echo "tested-build-test: all passed"
