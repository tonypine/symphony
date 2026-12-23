#!/bin/sh
# Registers the app at <app> with Launch Services as the only app of its bundle id: every other
# registered copy (an older build in another job's DerivedData, say) is unregistered first. Mac2
# launches an app, and opens its URLs, by bundle id, and Launch Services then picks one of the
# copies it knows, not necessarily the one just built: in a VM that ran both the conformance suite got the
# end-to-end tests' older QaFixture, without the conformance pad.
#
# LSREGISTER overrides lsregister, for scripts/ci/register-only-build-test.sh.
set -eu

[ $# -eq 1 ] || { echo "usage: $0 <path to the .app>" >&2; exit 2; }
app="$(cd "$1" && pwd -P)"
lsregister="${LSREGISTER:-/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister}"
bundle_id="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$app/Contents/Info.plist")"

# The dump's bundle records: a "path:" line, then the record's "identifier:" line; records are
# separated by lines of dashes.
others="$("$lsregister" -dump | awk -v id="$bundle_id" '
  /^-+$/ { path = "" }
  /^path:/ { path = $0; sub(/^path: +/, "", path); sub(/ \(0x[0-9a-f]+\)$/, "", path) }
  /^identifier:/ && path != "" { value = $0; sub(/^identifier: +/, "", value); if (value == id) print path; path = "" }
' | sort -u | grep -vxF "$app" || true)"

printf '%s\n' "$others" | while IFS= read -r other; do
  [ -n "$other" ] || continue
  echo "unregistering $other ($bundle_id)"
  "$lsregister" -u "$other" || true
done
"$lsregister" -f "$app"
echo "registered $app as the only $bundle_id"
