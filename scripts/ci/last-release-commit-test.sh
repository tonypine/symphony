#!/bin/sh
# Tests scripts/ci/last-release-commit.sh on a scratch repository with a stand-in gh:
#   sh scripts/ci/last-release-commit-test.sh
set -u

script="$(cd "$(dirname "$0")" && pwd)/last-release-commit.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/last-release-test.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
failures=0

# The stand-in gh: prints $LATEST_TAG, or fails when there is none, as gh does on a 404.
cat >"$scratch/gh" <<'GH'
#!/bin/sh
[ -n "${LATEST_TAG:-}" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
printf '%s\n' "$LATEST_TAG"
GH
chmod +x "$scratch/gh"
export GH_COMMAND="$scratch/gh" GITHUB_REPOSITORY=o/r
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

expect() {
  name="$1" status="$2" needle="$3"
  output="$(cd "$scratch/repo" && sh "$script" 2>&1)"
  actual=$?
  if [ "$actual" -ne "$status" ] || ! printf '%s' "$output" | grep -q -- "$needle"; then
    echo "FAIL $name: status $actual, output: $output"
    failures=$((failures + 1))
  else
    echo "ok   $name"
  fi
}

# v1 is published; the next commit's release failed, so it has no release; HEAD is the one after it.
git init -q -b main "$scratch/repo"
cd "$scratch/repo" || exit 1
git commit -q --allow-empty -m one
git tag -a v1 -m "an annotated tag"
published="$(git rev-parse HEAD)"
git commit -q --allow-empty -m "its release failed"
git commit -q --allow-empty -m three

LATEST_TAG=v1 expect "the last published release, not the commit before HEAD" 0 "^$published\$"
LATEST_TAG="" expect "no release read fails" 1 "Not Found"
LATEST_TAG=v9 expect "a tag the checkout does not hold fails" 128 "Needed a single revision"

git checkout -q -b newer
git commit -q --allow-empty -m four
git tag v2
git checkout -q main
LATEST_TAG=v2 expect "a release newer than HEAD fails" 1 "no ancestor of HEAD"

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
