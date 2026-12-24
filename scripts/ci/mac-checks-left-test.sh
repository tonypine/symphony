#!/bin/sh
# Tests scripts/ci/mac-checks-left.sh and proved-by-pull-request.sh on a scratch repository with a stand-in gh:
#   sh scripts/ci/mac-checks-left-test.sh
set -u

scripts="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/mac-checks-left-test.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
failures=0

# The stand-in gh answers what each `--jq` would leave of GitHub's answer.
cat > "$scratch/gh" <<'GH'
#!/bin/sh
case "$*" in
  *releases/latest*) echo v1 ;;
  */pulls*) printf '%s\n' "$PULL_HEAD" ;;
  */git/commits/*) printf '%s\n' "$PULL_TREE" ;;
  */check-runs*) printf '%s\n' "$CONCLUSION" ;;
  *) echo "gh: unexpected $*" >&2; exit 1 ;;
esac
GH
chmod +x "$scratch/gh"
export GH_COMMAND="$scratch/gh" GITHUB_REPOSITORY=o/r
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

commit() { mkdir -p "$(dirname "$1")"; echo "$1" >> "$1"; git add -A; git commit -qm "$1"; }

# The groups left, on one line, with the variables given (`NAME=value`) in place of the ones exported.
left() { env "$@" sh "$scripts/mac-checks-left.sh" 2> "$scratch/said" | sed -n 's/=true$//p' | tr '\n' ' ' | sed 's/ $//'; }

expect() {
  name="$1" wanted="$2"
  shift 2
  got="$(left "$@")"
  if [ "$got" = "$wanted" ]; then echo "ok   $name"; else
    echo "FAIL $name: wanted '$wanted', got '$got' ($(cat "$scratch/said"))"; failures=$((failures + 1)); fi
}

git init -q -b main "$scratch/repo" && cd "$scratch/repo" || exit 1
commit README.md
git tag v1
commit macos/Sources/App/Home.swift

export GITHUB_EVENT_NAME=push GITHUB_REF=refs/heads/main GITHUB_RUN_ATTEMPT=1
export PULL_HEAD=abc CONCLUSION=success PULL_TREE
PULL_TREE="$(git rev-parse 'HEAD^{tree}')"
every="any build unit sandbox helpers update smoke installer e2e places"

expect "what the pull request passed on this tree is not run again" "update smoke installer"
expect "a check that did not pass proves nothing" "build unit update smoke installer e2e places" CONCLUSION=failure
expect "nor does one with no result" "build unit update smoke installer e2e places" CONCLUSION=""
expect "nor one on another tree" "build unit update smoke installer e2e places" PULL_TREE=other
expect "nor a commit pushed with no pull request" "build unit update smoke installer e2e places" PULL_HEAD=""
expect "a release run again runs every group" "$every" GITHUB_RUN_ATTEMPT=2
expect "a tag's release runs every group" "$every" GITHUB_REF=refs/tags/v9
expect "so does one started by hand" "$every" GITHUB_EVENT_NAME=workflow_dispatch

# The merge before it was replaced before its gate passed: its groups are not this pull request's to prove.
commit scripts/release/smoke_test.sh
PULL_TREE="$(git rev-parse 'HEAD^{tree}')"
expect "a change of an earlier merge with no release still runs" "build unit smoke installer e2e places"

git checkout -q -b newer v1 && commit lib/a.ex && git checkout -q main
git tag -f v1 newer > /dev/null
expect "a release that is no ancestor runs every group" "$every"

[ "$failures" -eq 0 ] || { echo "$failures failed"; exit 1; }
echo "all passed"
