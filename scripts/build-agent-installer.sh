#!/usr/bin/env bash
# Builds the Windows installer of the host agent (host_agent/cmd/symphony-agent-installer), a
# GUI-subsystem .exe for windows/amd64 (its own native window, never a console), into host_agent/dist/symphony-agent-installer-windows-amd64.exe:
# what Symphony's /join page serves from a checkout (with Symphony's address after it, read by the
# installer from its own file), and what `make release` puts in the release's priv/host_agent/.
# It is built here and never run here: it installs the agent on the Windows machine that opens it.
#
#   scripts/build-agent-installer.sh
#
# Prints the installer's path. The installer has no version of its own: it downloads the agent of
# the Symphony that served it. A machine fetches it again when its SHA-256 changes, so nothing of the
# commit is in it (-buildvcs=false).
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd -P)"
out="$repo/host_agent/dist/symphony-agent-installer-windows-amd64.exe"

cd "$repo/host_agent"
CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -buildvcs=false \
  -ldflags "-s -w -H windowsgui" \
  -o "$out" ./cmd/symphony-agent-installer
echo "$out"
