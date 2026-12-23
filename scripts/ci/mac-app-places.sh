#!/bin/sh
# The Mac app's named places (.symphony/manifest.yml, `ui.macos.places`) this run opens and proves, as
# `mix ui_places.check --places` takes them: `all`, their names with commas, or nothing.
#
# On a pull request, those its change reaches (HEAD is it merged into its base: HEAD^1). On a push to main (a release),
# those reached since the last published release, and all when that release cannot be read. On a tag or by hand, all.
# A change to the job that opens them, or to this script, reaching none opens one, so the job is proved.
#
# GITHUB_EVENT_NAME and GITHUB_REF say which it is. LAST_RELEASE_COMMAND and PLACES_COMMAND name others for the test.
set -eu
cd "$(dirname "$0")/../.."

case "$GITHUB_EVENT_NAME:$GITHUB_REF" in
  pull_request:*) base=HEAD^1 ;;
  push:refs/heads/*)
    if ! base=$(${LAST_RELEASE_COMMAND:-sh scripts/ci/last-release-commit.sh}); then
      echo "::warning::The last published release could not be read (above): every place is opened." >&2
      echo all
      exit 0
    fi ;;
  *) echo all; exit 0 ;;
esac

# The compiler prints to stdout too: the answer is the task's one `places=` line.
listed=$(${PLACES_COMMAND:-mix ui_places.check macos-appium --product mac-app --list} --base "$base")
places=$(printf '%s\n' "$listed" | sed -n 's/^places=\[\(.*\)\]$/\1/p' | tail -1 | tr -d '" ')
printf '%s\n' "$listed" | grep -q '^places=\[' || { echo "the places the change reaches could not be read:" >&2; printf '%s\n' "$listed" >&2; exit 1; }
if [ -z "$places" ] && ! git diff --quiet "$base" HEAD -- .github/workflows/macos-checks.yml scripts/ci/mac-app-places.sh scripts/ci/mac-ui-adapter.sh; then
  places=home
fi
echo "$places"
