#!/bin/sh
# The fixture app's release pair, as `make -C macos release-pair` builds Symphony's: release N (1.0, build 1) to
# install, and an update feed serving N+1 (2.0, build 2), for the macOS adapter's update flow conformance case.
#
#   sh test/ui_adapters/fixtures/macos/release-pair.sh <QaFixture.app> <out>
#
# leaves <out>/1.0/QaFixture.app (N), <out>/feed/ (version.json, QaFixture-2.0.zip, release_notes.md: N+1) and
# <out>/manifest.json naming both, as the update feed's none mode reads N from it. Both apps are signed ad hoc.
set -eu
app=$1
out=$2

release() { # <version> <build> <folder>
  rm -rf "$3" && mkdir -p "$3"
  ditto "$app" "$3/QaFixture.app"
  plutil -replace CFBundleShortVersionString -string "$1" "$3/QaFixture.app/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "$2" "$3/QaFixture.app/Contents/Info.plist"
  codesign --force --deep --sign - "$3/QaFixture.app" >/dev/null 2>&1
}

rm -rf "$out" && mkdir -p "$out/feed"
release 1.0 1 "$out/1.0"
release 2.0 2 "$out/n1"
ditto -c -k --keepParent "$out/n1/QaFixture.app" "$out/feed/QaFixture-2.0.zip"
rm -rf "$out/n1"
printf '{"version": "2.0", "build": 2, "zip": "QaFixture-2.0.zip"}\n' > "$out/feed/version.json"
printf 'The fixture'"'"'s release 2.0.\n' > "$out/feed/release_notes.md"
printf '{"n": {"version": "1.0", "build": 1}, "n1": {"version": "2.0", "build": 2}}\n' > "$out/manifest.json"
