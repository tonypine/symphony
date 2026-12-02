#!/bin/sh
# Whether a change is more than the architecture map (.symphony/architecture.md), from the paths it
# changed, one per line on stdin. Prints `code=true|false` as a GitHub step output: `false` only
# when the map is the one path changed, so backend-ci's jobs have nothing to check. No path at all
# reads as `true`: when unsure, the checks run.
set -eu

code=true
seen=false

while IFS= read -r path; do
  [ -n "$path" ] || continue
  if [ "$path" = ".symphony/architecture.md" ] && [ "$seen" = false ]; then
    code=false
  else
    code=true
  fi
  seen=true
  [ "$code" = true ] && break
done

echo "code=$code"
