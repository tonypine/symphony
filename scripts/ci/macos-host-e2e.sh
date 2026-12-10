#!/bin/sh
# The macos-host-e2e job (.github/workflows/macos-host-e2e.yml), inside ci-macos:
#
#   scripts/ci/macos-host-e2e.sh <work dir>             the run
#   scripts/ci/macos-host-e2e.sh --teardown <work dir>  stops and removes what the run installed
#
# The path, as it is meant to run:
#   1. build the PR's host agent (darwin-arm64), its runner release (scripts/build-runner.sh
#      darwin-arm64) and bin/symphony;
#   2. start the scripted model (scripts/ci/host-e2e/scripted_model.py) on the loopback;
#   3. start a headless Symphony over the memory tracker with one repository (a fixture checkout
#      whose manifest pins erlang, elixir and xcodegen, holds a mix.lock with one Hex package, a
#      test command and a desktop e2e suite with grants [accessibility, screen-capture]);
#   4. mint an enrolment token, write it and the agent channel's address into
#      /etc/symphony-agent, install the agent as a launchd daemon and wait for its first report;
#   5. file a ticket; the scripted agent writes a file, runs `run_tests`, and ends its step; the walk
#      runs the manifest's test and e2e steps; the run is stopped before the handoff's push;
#   6. assert, from the agent's log, the run's reports and the sandbox: the sandbox user, the
#      rendered Seatbelt profile and the proxy port while the run lives; prepare's runtimes from the
#      APFS-cloned store with xcodegen on the PATH, mix deps.get over the loopback lock, a TLS fetch
#      through the proxy with the CA store, MIX_HOME/HEX_HOME in the home; run_tests and the test
#      step with the runtimes; Claude Code's files under CLAUDE_CODE_TMPDIR and none in /tmp; the
#      desktop job ran with its grants;
#   7. teardown (--teardown), then scripts/ci/macos-host-leftovers.sh fails on anything left.
#
# The engine and agent pieces it needed are in (2026-12-10); stages 3-6 are still to be written and
# proven on ci-macos (a throwaway clone of the cirruslabs base image can run them too):
#   A. The desktop user: the agent takes -desktop-user <name> (or /etc/symphony-agent/desktop-user)
#      and uses that user, already at the desktop, as it is: it never makes users, moves auto-login,
#      resets a password or touches a keychain. The job names the runners' console user.
#   B. The model's address: execution.providers.anthropic.base_url, set through
#      POST /api/v1/control/providers/anthropic/base_url, reaches every run as ANTHROPIC_BASE_URL and
#      its host:port the sandbox's egress. The scripted model serves TLS (--tls-cert/--tls-key) on
#      the VM's address, under a certificate Symphony's own authority signs.
#   C. Symphony over HTTPS: Symphony's own listener (SYMPHONY_HOSTS_PORT, 4443) under its own
#      authority; the mint answers agent_url and ca_pem, written to /etc/symphony-agent/{url,ca.pem};
#      the agent and every sandbox trust it (/etc/symphony-agent/ca-bundle.pem). /etc/ssl/cert.pem
#      is never touched.
#   D. Claude connected: SYMPHONY_CLAUDE_TOKEN at Symphony's start.
# TCC: the desktop job's grants are written into the system TCC.db, which needs SIP off. The
# cirruslabs macOS images ship with SIP off (their image build disables it from recovery mode,
# unattended: macos-image-templates' disable-sip template), and a tart clone keeps it; no person
# boots recovery. scripts/ci/macos-host-e2e-setup.sh checks it.
set -eu

repo="$(cd "$(dirname "$0")/../.." && pwd)"
agent_label=com.tonypine.symphony.agent
agent_plist="/Library/LaunchDaemons/$agent_label.plist"

usage() {
  echo "usage: scripts/ci/macos-host-e2e.sh [--teardown] <work dir>" >&2
  exit 2
}

teardown() {
  work="$1"
  mkdir -p "$work/logs"
  # The agent first: stopping it while a sandbox lives leaves the sandbox for the next start, so
  # every ticket is removed before (the run's own cancel), and here only the daemon goes.
  if [ -f "$agent_plist" ]; then
    sudo launchctl bootout system "$agent_plist" 2>/dev/null || true
    sudo rm -f "$agent_plist"
  fi
  [ -f /var/log/symphony-agent.log ] && sudo cp /var/log/symphony-agent.log "$work/logs/" 2>/dev/null || true
  sudo rm -rf /etc/symphony-agent /var/lib/symphony-agent
  for pid_file in "$work"/*.pid; do
    [ -f "$pid_file" ] && kill "$(cat "$pid_file")" 2>/dev/null || true
  done
}

run() {
  work="$1"
  mkdir -p "$work/logs"

  # 1. Builds.
  (cd "$repo/host_agent" && GOOS=darwin GOARCH=arm64 go build -o "$work/symphony-agent" ./cmd/symphony-agent)
  "$repo/scripts/build-runner.sh" darwin-arm64 "$work/runner-dist" >"$work/logs/build-runner.log" 2>&1

  # 2. The model.
  python3 -I "$repo/scripts/ci/host-e2e/scripted_model.py" --script "$repo/scripts/ci/host-e2e/macos-run.json" \
    --log "$work/logs/model-requests.jsonl" >"$work/logs/model.log" 2>&1 &
  echo $! >"$work/model.pid"

  # 3-6 are not written yet (see this script's header): stages 3-4 follow scripts/ci/linux-host-e2e.sh
  # (headless Symphony, model over TLS under its authority, enrolment with agent_url and ca_pem),
  # with the agent installed as the launchd daemon and -desktop-user naming the console user.
  echo "macos-host-e2e: stages 3-6 are not written yet (see this script's header)." >&2
  exit 1
}

[ $# -ge 1 ] || usage
case "$1" in
  --teardown)
    [ $# -eq 2 ] || usage
    teardown "$2"
    ;;
  *)
    [ $# -eq 1 ] || usage
    run "$1"
    ;;
esac
