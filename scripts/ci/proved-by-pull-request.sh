#!/bin/sh
# Prints the head commit of the pull request whose merge HEAD is, when a check of it already passed on the
# very tree HEAD holds: what it proved is not run again (.github/workflows/release-checks.yml, backend-ci.yml).
#
#   sh scripts/ci/proved-by-pull-request.sh <check name>
#
# Read from GitHub (`gh`, GITHUB_REPOSITORY). It fails, saying why, when HEAD is no pull request's merge, when
# the two trees differ (one merged behind main), when the check's newest run did not pass, and when any of it
# cannot be read: the caller then runs the check. GH_COMMAND names another command for the tests.
set -eu

check="$1"
gh="${GH_COMMAND:-gh}"
commit="$(git rev-parse HEAD)"

head="$("$gh" api "repos/$GITHUB_REPOSITORY/commits/$commit/pulls" --jq "[.[] | select(.merge_commit_sha == \"$commit\" and .merged_at != null) | .head.sha][0] // empty")"
[ -n "$head" ] || { echo "$commit is no pull request's merge" >&2; exit 1; }

tree="$(git rev-parse 'HEAD^{tree}')"
tested="$("$gh" api "repos/$GITHUB_REPOSITORY/git/commits/$head" --jq .tree.sha)"
[ "$tested" = "$tree" ] || { echo "$head holds the tree $tested, not $tree" >&2; exit 1; }

# GitHub Actions' own check, its newest run (`filter=latest`, the default).
conclusion="$("$gh" api -X GET "repos/$GITHUB_REPOSITORY/commits/$head/check-runs" -f check_name="$check" -F app_id=15368 --jq '[.check_runs[]] | sort_by(.started_at) | last | .conclusion // empty')"
[ "$conclusion" = success ] || { echo "$check on $head: ${conclusion:-no result}" >&2; exit 1; }
echo "$head"
