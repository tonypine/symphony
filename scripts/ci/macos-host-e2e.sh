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
# Seams this job waits on (each a product change; see the report of 2026-12-10):
#   A. The desktop user. The agent makes symphony-desktop and moves macOS's auto-login to it at
#      every start (macuser.EnsureDesktopUser). On ci-macos that would take the console from the
#      runners' user (the macos-checks UI jobs need it) and only takes effect after a reboot, which
#      a job cannot do. Needed: an agent option naming an existing user already at the desktop,
#      which the agent then only checks, never changes.
#   B. The model's address. Claude Code reads ANTHROPIC_BASE_URL, but the runner's agent env is an
#      allow list (SymphonyElixir.AgentEnv) and a spec's credentials are Symphony's secrets, which
#      nothing can set for a repository. Needed: a way for a run's agent to get a model base URL
#      (as a provider's base_url, or a repository secret a person can set).
#   C. Symphony over HTTPS. A sandbox's runner reaches Symphony only over https:// through the
#      egress proxy, and trusts the bundle the agent names (/etc/ssl/cert.pem). Without Tailscale
#      Serve, the job needs a TLS front on the loopback with a throwaway CA the sandbox trusts:
#      either the job adds it to /etc/ssl/cert.pem and restores the file at teardown, or the
#      agent takes an option naming the bundle.
#   D. Claude connected. Dispatch holds every run until Connect Claude stored a token; the only
#      way in is `claude setup-token` behind POST /control/infrastructure/claude/login. The job
#      can put a stand-in `claude` on Symphony's PATH for that login (the shared piece the Linux
#      job needs too), or the headless Symphony takes a token at start.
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
  if [ -f "$work/cert.pem.orig" ]; then
    sudo cp "$work/cert.pem.orig" /etc/ssl/cert.pem
  fi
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

  # 3-6 wait on the seams above.
  echo "macos-host-e2e: the run cannot go on until seams A-D land (see this script's header)." >&2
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
