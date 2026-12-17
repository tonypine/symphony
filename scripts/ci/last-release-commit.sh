#!/bin/sh
# Prints the commit of the last published release, for what changed since (macos-e2e.yml):
#
#   sh scripts/ci/last-release-commit.sh
#
# Read from GitHub's latest release (`gh`, GITHUB_REPOSITORY), whose tag the checkout must hold. It
# fails, saying why, when the release or its tag cannot be read, and when the commit is no ancestor of
# HEAD (an old release run again after a newer one was published): what changed since is then not known.
# GH_COMMAND names another command for the tests.
set -eu

tag="$("${GH_COMMAND:-gh}" api "repos/$GITHUB_REPOSITORY/releases/latest" --jq .tag_name)"
[ -n "$tag" ] || { echo "GitHub named no latest release" >&2; exit 1; }
commit="$(git rev-parse --verify "refs/tags/$tag^{commit}")"
git merge-base --is-ancestor "$commit" HEAD || { echo "$tag ($commit) is no ancestor of HEAD" >&2; exit 1; }
echo "$commit"
