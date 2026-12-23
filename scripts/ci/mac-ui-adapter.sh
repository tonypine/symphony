#!/bin/sh
# The macOS UI adapter (adapters/macos-appium) as a CI job on the Mac drives an app with it: its own conformance suite
# (ui-adapters-ci.yml), and the Mac app's places (macos-checks.yml).
#
#   mac-ui-adapter.sh check          the VM has what its provisioning gives, checked before anything waits for the
#                                    desktop: each one missing fails, naming it and how to provision it.
#   mac-ui-adapter.sh pack <folder>  packs the adapter as the release packs it (scripts/build-adapter.sh: npm ci and
#                                    prepare-artifact in a folder of its own) and unpacks it read-only at
#                                    <folder>/macos-appium, so a write into its folder, or a path its build recorded,
#                                    fails here and not on a host.
#   mac-ui-adapter.sh remove <folder>  the packed adapter, made writable again.
set -eu
cd "$(dirname "$0")/../.."

check() {
  version=$(node -p 'require("./adapters/macos-appium/package.json").dependencies["appium-mac2-driver"]')
  provision="a job VM has it from its Mac's job copy (symphony-agent provision-desktop); on another Mac run scripts/qa-vm/provision.sh --appium-mac2 <user>@<vm>"
  if ! ls "/opt/symphony/wda-mac/$version"/Build/Products/*.xctestrun > /dev/null 2>&1; then
    echo "::error::WebDriverAgentMac $version is not built at /opt/symphony/wda-mac/$version: $provision"
    exit 1
  fi
  if ! automationmodetool 2>&1 | sh scripts/qa-vm/provision.sh --automation-mode-free; then
    echo "::error::grant automation-mode: Automation Mode needs a password on this VM: $provision"
    exit 1
  fi
  for grant in accessibility screen-capture; do
    state=$(node -p "JSON.stringify(require('/var/db/symphony-desktop-grants.json')['$grant'] ?? false)" 2>&1 || true)
    if [ "$state" != true ]; then
      echo "::error::grant $grant is $state in /var/db/symphony-desktop-grants.json: $provision, or give it by hand and run provision.sh --record-grant $grant"
      exit 1
    fi
  done
}

remove() {
  [ ! -d "$1" ] || { chmod -R u+w "$1" && rm -rf "$1"; }
}

pack() {
  tarball=$(scripts/build-adapter.sh macos-appium darwin-arm64 "$1-dist")
  remove "$1"
  mkdir -p "$1/macos-appium"
  tar -xzf "$tarball" -C "$1/macos-appium"
  chmod -R a-w "$1"
}

case "${1:-}:$#" in
  check:1) check ;;
  pack:2) pack "$2" ;;
  remove:2) remove "$2" ;;
  *) echo "usage: $0 check | pack <folder> | remove <folder>" >&2; exit 2 ;;
esac
