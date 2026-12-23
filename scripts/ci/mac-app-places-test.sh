#!/bin/sh
# Tests scripts/ci/mac-app-places.sh in a scratch repository, with a stand-in for the task that lists the places.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
failures=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: expected '$2', got '$3'"; failures=$((failures + 1)); fi; }

mkdir -p "$tmp/scripts/ci" "$tmp/.github/workflows"
cp "$here/mac-app-places.sh" "$tmp/scripts/ci/"
echo one > "$tmp/.github/workflows/macos-checks.yml"
cd "$tmp"
commit() { git add -A && git -c user.name=t -c user.email=t@t -c commit.gpgsign=false commit -qm "$1"; }
git init -q; commit base; echo two > other; commit "a change"
# What the task prints: the compiler's lines, then the list; and the base it was asked with, kept.
printf '#!/bin/sh\necho "Compiling 3 files (.ex)"\necho "$2" > "%s/asked"\necho "$ANSWER"\n' "$tmp" > list; chmod +x list
places() { env GITHUB_EVENT_NAME="$1" GITHUB_REF="$2" ANSWER="$3" PLACES_COMMAND="$tmp/list" LAST_RELEASE_COMMAND="${4:-echo abc123}" sh scripts/ci/mac-app-places.sh 2>/dev/null || echo "failed $?"; }

check "a pull request opens the places its change reaches" "home,settings" "$(places pull_request refs/pull/1/merge 'places=["home","settings"]')"
check "read from the commit it is merged into" "HEAD^1" "$(cat asked)"
check "and none when it reaches none" "" "$(places pull_request refs/pull/1/merge 'places=[]')"
places push refs/heads/main 'places=["home"]' > /dev/null
check "a push to main reads from the last published release" "abc123" "$(cat asked)"
check "and opens all when that release cannot be read" "all" "$(places push refs/heads/main 'places=[]' false)"
check "a tag opens all" "all" "$(places push refs/tags/v1 'places=[]')"
check "and so does a run by hand" "all" "$(places workflow_dispatch refs/heads/main 'places=[]')"
check "a list that could not be read fails" "failed 1" "$(places pull_request refs/pull/1/merge '** (Mix) no manifest')"
echo two > .github/workflows/macos-checks.yml; commit "the job itself"
check "a change to the job opens one place, so the job is proved" "home" "$(places pull_request refs/pull/1/merge 'places=[]')"
check "or those it reaches" "journal" "$(places pull_request refs/pull/1/merge 'places=["journal"]')"

if [ "$failures" -gt 0 ]; then echo "$failures failure(s)"; exit 1; fi
echo "mac-app-places-test: all passed"
