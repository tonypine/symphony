#!/bin/sh
# Which groups of Mac checks (macos-checks.yml) the release gate still has to run, as `<group>=true|false`
# lines for GitHub's step outputs:
#
#   sh scripts/ci/mac-checks-left.sh
#
# On a merge to main, a group is left out when nothing since the last published release reaches it
# (mac-check-groups.sh), or when the merged pull request passed it on this very tree
# (proved-by-pull-request.sh). Three always run or run unless proved, as their inputs are wider than the paths a
# pull request is asked by: `smoke` builds the release that is published, `installer` installs the release
# published last, and `update` runs unless the pull request passed it. A tag, a release started by hand or run
# again, and one whose changes cannot be read run every group.
set -eu

here="$(cd "$(dirname "$0")" && pwd)"
every_group() { echo "every group runs: $1" >&2; sh "$here/mac-check-groups.sh" failure < /dev/null; exit 0; }
on() { printf '%s\n' "$2" | grep -qx "$1=true"; }

[ "${GITHUB_EVENT_NAME:-}" = push ] && [ "${GITHUB_REF:-}" = refs/heads/main ] || every_group "no merge to main"
[ "${GITHUB_RUN_ATTEMPT:-1}" = 1 ] || every_group "the release is run again"
released="$(sh "$here/last-release-commit.sh")" || every_group "the last published release could not be read"

changed="$(git diff --name-only --no-renames "$released" HEAD)"
reached="$(printf '%s\n' "$changed" | sh "$here/mac-check-groups.sh")"
proved=""
if head="$(sh "$here/proved-by-pull-request.sh" macos-ci)"; then
  echo "macos-ci passed on this tree, on $head" >&2
  changed="$(git diff --name-only --no-renames HEAD^1 HEAD)"
  proved="$(printf '%s\n' "$changed" | sh "$here/mac-check-groups.sh")"
fi

for group in build unit sandbox helpers update smoke installer e2e places; do
  left=false
  case "$group" in
    smoke | installer) left=true ;;
    update) on "$group" "$proved" || left=true ;;
    *) if on "$group" "$reached" && ! on "$group" "$proved"; then left=true; fi ;;
  esac
  echo "$group=$left"
done
