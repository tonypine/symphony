#!/bin/sh
# Lets a compiled build restored from CI's cache be used. A checkout writes every file anew, and Mix compiles the
# whole project again when a file of config/ is newer than the build, whatever it holds. (A source file that is newer
# it reads again, and compiles only when its content changed.) So with the config/ the restored build was compiled
# with, its files get a time older than any build, and only what changed is compiled.
#
#   sh scripts/ci/config-times.sh        after the cache is restored, before mix runs
#
# Which config/ that was is a file of deps/, which every cache of a build holds. It is written here for the build this
# job compiles, which is saved only when the job got that far.
set -eu

record=deps/.compiled-with-config
held="$(find config -type f | LC_ALL=C sort | while IFS= read -r file; do printf '%s ' "$file"; git hash-object "$file"; done)"

if [ -f "$record" ] && [ "$(cat "$record")" = "$held" ]; then
  find config -type f -exec touch -t 200001010000 {} +
  echo "config/ is the restored build's: only what changed is compiled"
else
  echo "no build of this config/ was restored: everything is compiled"
fi
mkdir -p deps
printf '%s\n' "$held" > "$record"
