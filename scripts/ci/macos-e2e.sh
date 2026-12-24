#!/bin/sh
# The macos-e2e job (.github/workflows/macos-e2e.yml), inside the repository's job VM:
#
#   scripts/ci/macos-e2e.sh <work dir>             the run
#   scripts/ci/macos-e2e.sh --teardown <work dir>  stops and removes what the run installed
#
# The path, as it is meant to run:
#   1. build the PR's host agent (darwin-arm64), its runner release (scripts/build-runner.sh
#      darwin-arm64) and bin/symphony, and pack the macOS UI adapter of this tree
#      (scripts/build-adapter.sh macos-appium darwin-arm64) into the host's adapter cache, root's
#      and read-only, as the agent unpacks it from the registry;
#   2. start the scripted model (scripts/ci/host-e2e/scripted_model.py) on the loopback;
#   3. start a headless Symphony over the memory tracker with one repository (a fixture checkout
#      whose manifest pins erlang, elixir and xcodegen, holds a mix.lock with one Hex package, a
#      test command and a desktop e2e suite);
#   4. mint an enrolment token, write it and the agent channel's address into
#      /etc/symphony-agent, install the agent as a launchd daemon and wait for its first report;
#      /var/db/symphony-agent is removed first, so the agent makes it 0700 as on a new host;
#   5. file a ticket; the scripted agent's edit of a protected path is refused, it asks the Director
#      (an option unlocks the path) and the step pauses; the job answers through the control API
#      (decide), the run takes the answer and resumes, and while that turn runs the job takes the
#      answer back (Undo) and gives it again, which the host agent delivers to the runner; the edit
#      is allowed, the agent's `mix test` is refused in each of its shells and told on the ticket, it writes a
#      file, runs `run_tests` on a whole file and on one test alone, and ends its step; the walk runs the
#      manifest's test and e2e steps, and the next turn opens with the changed answer
#      (question.answer_corrected); the run is stopped before the handoff's push;
#   4b. reach the host as a person does: the real `symphony host ssh`, through a stand-in for the Mac
#      that would hold the VM, runs a command on this machine over its own SSH server, as root by
#      sudo; its exit status and its record on the ledger are checked;
#   5b. while the step waits for its answer (the sandbox lives), open a relayed macOS UI session on
#      the sandbox's desktop socket, as a QA pass's runner does (scripts/ci/host-e2e/ui_session.py):
#      the agent runs the cached adapter as the desktop user, which says hello, starts by its
#      path an app the sandbox's user built in its home, as a QA pass starts its run's build, and looks; the look's picture is read back through the agent's evidence endpoint; once the agent
#      answers that the pass is closed,
#      nothing the pass started is left (app, adapter, servers, WebDriverAgentMac's runner, Appium
#      home) and the desktop user's own processes, the GitHub runner among them, live on;
#   6. assert, from the agent's log, the run's reports and the sandbox: the sandbox user, the
#      rendered Seatbelt profile and the proxy port while the run lives; prepare's runtimes from the
#      APFS-cloned store with xcodegen on the PATH, mix deps.get over the loopback lock, a TLS fetch
#      through the proxy with the CA store, MIX_HOME/HEX_HOME in the home; run_tests and the test
#      step with the runtimes; Claude Code's files under CLAUDE_CODE_TMPDIR and none in /tmp; the
#      desktop job ran its XCUITest;
#   7. teardown (--teardown), then scripts/ci/macos-host-leftovers.sh fails on anything left.
#
# What it relies on:
#   A. The desktop user: the agent takes -desktop-user <name> (or /etc/symphony-agent/desktop-user)
#      and uses that user, already at the desktop, as it is: it never makes users, moves auto-login,
#      resets a password or touches a keychain. The job names the runners' console user.
#   B. The model's address: execution.providers.anthropic.base_url, set through
#      POST /api/v1/control/providers/anthropic/base_url, reaches every run as ANTHROPIC_BASE_URL and
#      its host:port the sandbox's egress. The scripted model serves TLS (--tls-cert/--tls-key) on
#      the VM's address, under a certificate Symphony's own authority signs.
#   C. Symphony over HTTPS: Symphony's own listener (a free port, or E2E_HOSTS_PORT) under its own
#      authority; the mint answers agent_url and ca_pem, written to /etc/symphony-agent/{url,ca.pem};
#      the agent and every sandbox trust it (/etc/symphony-agent/ca-bundle.pem). /etc/ssl/cert.pem
#      is never touched.
#   D. Claude connected: SYMPHONY_CLAUDE_TOKEN at Symphony's start.
set -eu

repo="$(cd "$(dirname "$0")/../.." && pwd)"
agent_label=com.tonypine.symphony.agent
agent_plist="/Library/LaunchDaemons/$agent_label.plist"
agent_program=/opt/symphony/symphony-agent
# The machine's own program while a run's is in its place.
agent_program_kept=/opt/symphony/symphony-agent.before-e2e
stage_timeout="${E2E_STAGE_TIMEOUT:-600}"
repo_key=greet
owner_repo=e2e/greet
agent_desktop_lock=/var/run/symphony-desktop.lock

usage() {
  echo "usage: scripts/ci/macos-e2e.sh [--teardown] <work dir>" >&2
  exit 2
}

teardown() {
  work="$1"
  mkdir -p "$work/logs"
  # The agent first: stopping it while a sandbox lives leaves the sandbox for the next start, so
  # every ticket is removed before (its end removes its sandbox), and here only the daemon goes.
  if [ -f "$agent_plist" ]; then
    sudo launchctl bootout system "$agent_plist" 2>/dev/null || true
    sudo rm -f "$agent_plist"
  fi
  if [ -f "$agent_program_kept" ]; then sudo mv -f "$agent_program_kept" "$agent_program"; fi
  [ -f /var/log/symphony-agent.log ] && sudo cp /var/log/symphony-agent.log "$work/logs/" 2>/dev/null || true
  # What provision-operator made, and Remote Login as the run found it.
  sudo rm -f /etc/sudoers.d/symphony-operator /etc/ssh/sshd_config.d/010-symphony-operator.conf
  "$repo/scripts/ci/macos-host-remote-login.sh" restore >&2 || echo "Remote Login was not restored (above): its record is kept" >&2
  if dscl . -read /Users/symphony-operator >/dev/null 2>&1; then
    # shellcheck disable=SC2024 # the log is this user's, as every other
    sudo /usr/sbin/sysadminctl -deleteUser symphony-operator >"$work/logs/delete-operator.log" 2>&1 \
      || { echo "deleting symphony-operator failed:" >&2; cat "$work/logs/delete-operator.log" >&2; }
  fi
  sudo rm -rf /Users/symphony-operator
  sudo rm -rf /etc/symphony-agent /var/lib/symphony-agent /var/db/symphony-agent "$agent_desktop_lock"
  [ -f "$work/adapter-folder" ] && sudo rm -rf "$(cat "$work/adapter-folder")"
  for pid_file in "$work"/*.pid; do
    [ -f "$pid_file" ] && kill "$(cat "$pid_file")" 2>/dev/null || true
  done
}

log() { echo "macos-e2e: $*" >&2; }

# Waits for the first line of `file` matching `pattern` (sed -n s///p), printing what it captured.
wait_line() {
  file="$1" pattern="$2" pid="$3"
  for _ in $(seq 600); do
    found="$(sed -n "$pattern" "$file" 2>/dev/null | head -1)"
    [ -n "$found" ] && { printf '%s' "$found"; return 0; }
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  log "no ready line in $file:"; cat "$file" >&2; return 1
}

control() {
  method="$1" path="$2"; shift 2
  curl -fsS -X "$method" -H "Authorization: Bearer $(cat "$work/state/control_token")" \
    -H 'content-type: application/json' "$engine/api/v1/control/$path" "$@"
}

# The agent says it carried out command $1 (run.stop, run.remove) on the sandbox of a run of this ticket.
# The agent's log outlives a job and a sandbox's name comes again, so a command counts by its run.
agent_did() {
  runs="$(python3 -I "$repo/scripts/ci/host-e2e/ticket_events.py" "$engine/api/v1/repos/$repo_key/tickets/$ticket/events" 2>/dev/null | jq -r '[.events[].run_id // empty] | unique[]')"
  for run in $runs; do
    ! sudo grep -qF "$1 for run $run done in sandbox ${sandbox_user#symphony-run-}" /var/log/symphony-agent.log || return 0
  done
  return 1
}

# The agent says it removed the sandbox of a run of this ticket, all of it: its user goes in the middle of that.
sandbox_removed() { agent_did run.remove; }

# The agent says it stopped a run of this ticket, whose sandbox it keeps.
run_stopped() { agent_did run.stop; }

# Fails naming what is missing, with the ticket, its events and the agent's log.
fail() {
  log "FAILED: $*"
  echo "--- ticket" >&2; curl -fsS "$engine/api/v1/$ticket" >&2 2>/dev/null || true
  echo "--- events" >&2; python3 -I "$repo/scripts/ci/host-e2e/ticket_events.py" "$engine/api/v1/repos/$repo_key/tickets/$ticket/events" >&2 2>/dev/null || true
  echo "--- agent log" >&2; sudo tail -80 /var/log/symphony-agent.log >&2 || true
  # The ticket's cancel ends its run and the agent, still up, removes the sandbox: a failed job
  # leaves the machine as a passing one does.
  control POST cancel -d "{\"issue_identifier\":\"$ticket\"}" >/dev/null 2>&1 || true
  sandbox_user="${sandbox_user:-$(dscl . -list /Users | grep '^symphony-run-' | head -1)}"
  if [ -n "$sandbox_user" ]; then for _ in $(seq 120); do sandbox_removed && break; sleep 1; done; fi
  exit 1
}

# Waits until `check` (a shell command) holds, at most `limit` seconds; fails naming the stage.
stage() {
  name="$1" check="$2" limit="${3:-$stage_timeout}"
  log "stage: $name"
  deadline=$(( $(date +%s) + limit ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if sh -c "$check" >/dev/null 2>&1; then log "stage passed: $name"; return 0; fi
    sleep 2
  done
  fail "$name (not reached in ${limit}s)"
}

run() {
  work="$1"
  mkdir -p "$work/logs" "$work/state" "$work/bin" "$work/origins" "$work/workspaces"

  shasum -a 256 /etc/ssl/cert.pem >"$work/cert.pem.sha256"

  # 1. The release (ERTS included), with the host agents and this tree's runner in priv/runner.
  if [ -z "${E2E_RELEASE:-}" ]; then
    "$repo/scripts/build-runner.sh" darwin-arm64 "$work/runner-dist" >"$work/logs/build-runner.log" 2>&1
    (cd "$repo" && MIX_ENV=prod make release >"$work/logs/release-build.log" 2>&1)
    release="$repo/_build/prod/rel/symphony"
    runners="$(echo "$release"/lib/symphony_elixir-*/priv)/runner"
    mkdir -p "$runners"
    cp "$work"/runner-dist/symphony-runner-*.tar.gz "$runners/"
  else
    release="$E2E_RELEASE"
  fi
  # The macOS UI adapter of this tree, where the agent's cache holds it (macuser's AdapterRoot,
  # <adapter>-<tree>): packed as the release packs it, unpacked root's and read-only, at a path its
  # build never knew. The agent finds it there and fetches nothing.
  adapter_tree="$(git -C "$repo" rev-parse HEAD:adapters/macos-appium)"
  adapter_folder="/opt/symphony/adapters/macos-appium-$adapter_tree"
  mise install -q node@22
  adapter_tarball="$(mise exec node@22 -- "$repo/scripts/build-adapter.sh" macos-appium darwin-arm64 "$work/adapter-dist" 2>"$work/logs/build-adapter.log")" \
    || { log "packing the macOS adapter failed:"; tail -50 "$work/logs/build-adapter.log" >&2; exit 1; }
  echo "$adapter_folder" >"$work/adapter-folder"
  sudo rm -rf "$adapter_folder"
  sudo mkdir -p "$adapter_folder"
  sudo tar --no-same-owner -xzf "$adapter_tarball" -C "$adapter_folder"
  sudo chown -R root:wheel "$adapter_folder"
  sudo chmod -R go-w "$adapter_folder"

  # 2. The edges: the fixture repository (a bare origin and Symphony's own clone of it), the GitHub
  # stand-in behind the fake gh.
  # The bare origin sits where Symphony's clone URL for e2e/greet points (managed_clone_url_base,
  # set below), so the clone's origin is the URL Symphony expects and the run's push goes to it.
  bare="$work/origins/$owner_repo.git"
  mkdir -p "$(dirname "$bare")"
  git init -q --bare -b main "$bare"
  git clone -q "$bare" "$work/checkout" 2>/dev/null
  cp -R "$repo/test/fixtures/remote_run_e2e/mac_repo/." "$work/checkout/"
  printf -- '---\n---\nThe macOS host end-to-end test'"'"'s fixture repository.\n' >"$work/checkout/WORKFLOW.md"
  git -C "$work/checkout" add -A
  git -C "$work/checkout" -c user.name=e2e -c user.email=e2e@example.test commit -qm "chore: the fixture repository"
  git -C "$work/checkout" push -q origin HEAD:main
  mkdir -p "$work/clones/e2e"
  git clone -q --no-checkout "file://$bare" "$work/clones/$owner_repo"
  python3 -B "$repo/test/support/stubs/github.py" --repo "$owner_repo=$bare" --port 0 \
    --log "$work/logs/github-requests.jsonl" >"$work/logs/github.log" 2>&1 &
  echo $! >"$work/github.pid"
  gh_url="$(wait_line "$work/logs/github.log" 's/^github stub on \(http[^ ]*\).*/\1/p' "$(cat "$work/github.pid")")"
  cp "$repo/test/support/stubs/fake-gh" "$work/bin/gh"

  # 3. A headless Symphony, as scripts/ci/linux-host-e2e.sh starts it: its own HTTPS listener for
  # hosts, Claude's token at start, no Tailscale, no SYMPHONY_AGENT_URL.
  (umask 077 && od -An -N24 -tx1 /dev/urandom | tr -d ' \n' >"$work/state/control_token")
  printf '{"issues": []}\n' >"$work/issues.json"
  cat >"$work/symphony.yml" <<YAML
issues:
  provider: memory
  poll_interval_ms: 1000
  memory:
    issues_file: $work/issues.json
repositories:
  - key: $repo_key
    prefix: GR
    workflow: WORKFLOW.md
    route:
      team: E2E
    workspace:
      source: $owner_repo
workspaces:
  root: $work/workspaces
  clones_root: $work/clones
pull_requests:
  poll_interval_ms: 2000
execution:
  harnesses:
    claude:
      command: claude --dangerously-skip-permissions --verbose
      small_model:
        anthropic: claude-haiku-4-5
runs:
  default:
    harness: claude
    provider: anthropic
    model: claude-opus-5-5
YAML
  port="${E2E_ENGINE_PORT:-4777}"
  engine="http://127.0.0.1:$port"
  (
    cd "$work"
    unset SYMPHONY_DISABLE_ORCHESTRATOR SYMPHONY_AGENT_RUNTIME
    PATH="$work/bin:$PATH" \
    SYMPHONY_QA_GH_URL="$gh_url" \
    SYMPHONY_STATE_ROOT="$work/state" SYMPHONY_LOGS_ROOT="$work/logs/symphony" \
    SYMPHONY_GITHUB_WEBHOOK_SECRET=e2e-github SYMPHONY_LINEAR_WEBHOOK_SECRET=e2e-linear \
    SYMPHONY_SECRETS_KEY_SOURCE=file SYMPHONY_THIS_MAC=off \
    SYMPHONY_HOSTS_PORT="${E2E_HOSTS_PORT:-0}" \
    SYMPHONY_CLAUDE_TOKEN=e2e-scripted-model \
    ERL_AFLAGS="-symphony_elixir managed_clone_url_base '<<\"file://$work/origins/\">>'" \
      exec "$release/bin/symphony-app" --config "$work/symphony.yml" --port "$port" \
        >"$work/logs/engine.log" 2>&1
  ) &
  echo $! >"$work/engine.pid"
  for _ in $(seq 300); do curl -fsS "$engine/api/v1/state" >/dev/null 2>&1 && break; sleep 0.2; done
  curl -fsS "$engine/api/v1/state" >/dev/null || { log "Symphony did not start:"; tail -50 "$work/logs/engine.log" >&2; exit 1; }
  log "Symphony up at $engine"

  # The model over TLS on this machine's address, under a certificate Symphony's authority signs.
  address="$(ipconfig getifaddr en0)"
  tls="$work/state/hosts-tls"
  openssl ecparam -name prime256v1 -genkey -noout -out "$work/model-key.pem"
  openssl req -new -key "$work/model-key.pem" -subj "/CN=$address" -out "$work/model.csr"
  printf 'subjectAltName=IP:%s\nextendedKeyUsage=serverAuth\n' "$address" >"$work/model.ext"
  openssl x509 -req -in "$work/model.csr" -CA "$tls/ca.pem" -CAkey "$tls/ca-key.pem" -CAcreateserial \
    -days 2 -extfile "$work/model.ext" -out "$work/model.pem" 2>/dev/null
  mkdir -p "$work/signals"
  python3 -I "$repo/scripts/ci/host-e2e/scripted_model.py" --script "$repo/scripts/ci/host-e2e/macos-run.json" \
    --signals "$work/signals" --log "$work/logs/model-requests.jsonl" --host "$address" --tls-cert "$work/model.pem" --tls-key "$work/model-key.pem" \
    >"$work/logs/model.log" 2>&1 &
  echo $! >"$work/model.pid"
  model_url="$(wait_line "$work/logs/model.log" 's/^scripted model listening on //p' "$(cat "$work/model.pid")")"
  control POST providers/anthropic/base_url -d "{\"base_url\":\"$model_url\"}" >/dev/null
  log "model at $model_url"

  # 4. The host: this Mac, enrolled at Symphony's own listener, the agent a launchd daemon whose
  # desktop jobs run as the user already at the desktop. It enrols as a Mac's host VM does, with the
  # token of the script its machine asks for; the machine is a stand-in, two requests of its agent.
  enrolment="$(control POST infrastructure/hosts/enrolment_tokens -d '{"owner_id":"pac_owned"}')"
  agent_url="$(printf "%s" "$enrolment" | jq -r .agent_url)"
  case "$agent_url" in https://*) ;; *) log "the enrolment names no https address: $enrolment"; exit 1 ;; esac
  printf "%s" "$enrolment" | jq -er .ca_pem >"$work/ca.pem"
  machine_credential="$(control POST infrastructure/hosts/enrol -d "{\"token\":\"$(printf "%s" "$enrolment" | jq -r .token)\",\"name\":\"e2e-mac\",\"agent_version\":\"e2e\",\"kind\":\"machine\"}" | jq -er .agent_credential)"
  as_machine() {
    curl -fsS --cacert "$work/ca.pem" -H "Authorization: Bearer $machine_credential" -H 'content-type: application/json' "$agent_url/$1" -d "$2"
  }
  (umask 077 && as_machine host_vm/enrolment '{"platform":"macos"}' | jq -er .user_data >"$work/enrolment.sh")
  token="$(sed -n "s/^(umask 077 && printf '%s' '\([^']*\)' > \/etc\/symphony-agent\/enrolment-token)$/\1/p" "$work/enrolment.sh")"
  [ -n "$token" ] || { log "the host VM's enrolment script names no token"; exit 1; }
  # The agent makes its own folder, 0700, as on a host made now: a folder left by hand (0755) would
  # hide a path the desktop user must reach under it.
  sudo rm -rf /var/db/symphony-agent
  sudo mkdir -p /etc/symphony-agent /opt/symphony
  printf '%s' "$token" | sudo tee /etc/symphony-agent/enrolment-token >/dev/null
  sudo chmod 600 /etc/symphony-agent/enrolment-token
  printf '%s' "$agent_url" | sudo tee /etc/symphony-agent/url >/dev/null
  sudo cp "$work/ca.pem" /etc/symphony-agent/ca.pem
  desktop_user="${E2E_DESKTOP_USER:-$(stat -f %Su /dev/console)}"
  printf '%s' "$desktop_user" | sudo tee /etc/symphony-agent/desktop-user >/dev/null
  log "agent channel at $agent_url, desktop user $desktop_user"
  # A job VM has a program of its own there, which symphony-build is a link to: another job may be running it, and
  # macOS kills a program whose file is written over (Killed: 9). So the new one takes its name, as the
  # enrolment script does it, and the teardown gives the name back.
  if [ -f "$agent_program" ] && [ ! -f "$agent_program_kept" ]; then sudo ln "$agent_program" "$agent_program_kept"; fi
  sudo curl -fsS --cacert /etc/symphony-agent/ca.pem -o "$agent_program.new" "$agent_url/binary/darwin-arm64"
  sudo chmod 0755 "$agent_program.new"
  sudo mv -f "$agent_program.new" "$agent_program"
  # A person's SSH access, by the script's own line, twice: the second run changes nothing. This VM is
  # kept between jobs and Symphony did not make it, so it keeps its SSH host keys and its users'
  # logins (-keep-ssh-settings). Remote Login and com.apple.access_ssh do change: what they were is
  # recorded first, in a file of root's a killed job leaves behind, and put back by the teardown, or
  # by the next job (macos-host-remote-login.sh).
  ssh_settings() {
    sudo sh -c 'cat /etc/ssh/ssh_host_*_key.pub 2>/dev/null; true'
    sudo /usr/sbin/sshd -T -C "user=$(id -un),host=localhost,addr=127.0.0.1" | sort
  }
  sudo ssh-keygen -A >/dev/null
  ssh_settings >"$work/logs/ssh-settings-before.txt"
  "$repo/scripts/ci/macos-host-remote-login.sh" restore >&2
  "$repo/scripts/ci/macos-host-remote-login.sh" record
  provision_operator="$(grep '^/opt/symphony/symphony-agent provision-operator ' "$work/enrolment.sh")" \
    || { log "the host VM's enrolment script provisions no operator"; exit 1; }
  for pass in 1 2; do
    # shellcheck disable=SC2024 # the log is this user's, as every other
    sudo /bin/sh -c "$provision_operator -keep-ssh-settings" >"$work/logs/provision-operator-$pass.log" 2>&1 \
      || { log "provisioning the operator failed (run $pass, status $?):"; cat "$work/logs/provision-operator-$pass.log" >&2; exit 1; }
  done
  ssh_settings >"$work/logs/ssh-settings-after.txt"
  diff "$work/logs/ssh-settings-before.txt" "$work/logs/ssh-settings-after.txt" >&2 || { log "provision-operator changed this VM's own SSH host keys or logins (above)"; exit 1; }
  ! grep '^installed: ' "$work/logs/provision-operator-2.log" >&2 || { log "a second provision-operator changed the host (named above)"; exit 1; }
  # One desktop lock on this Mac: the agent's lock file (desktop jobs, UI sessions) is a link to the
  # CI steps' (scripts/ci/desktop-lock.sh), so the agent waits for the CI steps that drive the screen
  # (the app's end-to-end tests, the update test, the adapters' conformance), and those for it.
  ci_locks="${DESKTOP_LOCK_DIR:-$HOME/.ci-locks}"
  mkdir -p "$ci_locks" && touch "$ci_locks/desktop.lock"
  sudo ln -sfn "$ci_locks/desktop.lock" "$agent_desktop_lock"
  # The job the enrolment's user data installs (Infrastructure's @macos_agent_job).
  sudo tee "$agent_plist" >/dev/null <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>$agent_label</string>
	<key>ProgramArguments</key>
	<array>
		<string>/opt/symphony/symphony-agent</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>KeepAlive</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>/var/log/symphony-agent.log</string>
</dict>
</plist>
PLIST
  sudo launchctl bootstrap system "$agent_plist"
  for _ in $(seq 120); do
    curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e '[.. | objects | select(.capacity? != null)] | length > 0' >/dev/null 2>&1 && break
    sleep 1
  done
  curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e '[.. | objects | select(.capacity? != null)] | length > 0' >/dev/null \
    || { log "the host did not enrol:"; sudo tail -50 /var/log/symphony-agent.log >&2; exit 1; }
  log "host enrolled"

  # 4b. A person's SSH session on the host, by the command they type. The machine says where its VM
  # is; the host's own report brought its SSH host key.
  as_machine report "{\"status\":\"live\",\"services\":{},\"machine\":{},\"agent_version\":\"e2e\",\"host_vm\":{\"state\":\"Running\",\"address\":\"$address\"}}" >/dev/null
  host_ssh() { SYMPHONY_STATE_ROOT="$work/state" SYMPHONY_CONTROL_URL="$engine" "$release/bin/symphony-app" host ssh symphony-host "$@"; }
  ssh_failed() { log "FAILED: symphony host ssh: $*"; cat "$work/logs/host-ssh.log" >&2; exit 1; }
  uid="$(host_ssh -- sudo -n id -u 2>"$work/logs/host-ssh.log")" || ssh_failed "sudo -n id -u exited with status $?"
  [ "$uid" = 0 ] || ssh_failed "sudo -n id -u answered '$uid', not 0"
  echoed="$(printf 'over ssh' | host_ssh -- 'cat; exit 7' 2>"$work/logs/host-ssh.log")" && status=0 || status=$?
  [ "$echoed $status" = "over ssh 7" ] || ssh_failed "'cat; exit 7' answered '$echoed' with status $status"
  control GET infrastructure/hosts/ssh_sessions >"$work/logs/ssh-sessions.json"
  jq -e --arg person "$(id -un)" '[.sessions[] | [.person, .command, .exit_status]] == [[$person, "cat; exit 7", 7], [$person, "sudo -n id -u", 0]]' \
    "$work/logs/ssh-sessions.json" >/dev/null || { log "the ledger does not hold the two sessions:"; cat "$work/logs/ssh-sessions.json" >&2; exit 1; }
  log "a person reached the host as root over SSH"

  # 5. The ticket: the scripted agent writes a file and runs run_tests; the walk runs the test and
  # End-to-end tests steps.
  ticket="$(control POST tickets -d "{\"repo\":\"$repo_key\",\"title\":\"Leave a scripted change\",\"ask\":\"Write scripted-change.txt.\",\"priority\":\"urgent\"}" | jq -r .issue_identifier)"
  log "filed $ticket"
  agent_log=/var/log/symphony-agent.log
  stage "a sandbox user runs it" "dscl . -list /Users | grep -q '^symphony-run-'"
  sandbox_user="$(dscl . -list /Users | grep '^symphony-run-' | head -1)"
  sandbox_home="/Users/$sandbox_user"
  # 6. While the run lives: its Seatbelt profile, its egress proxy, then what the run left behind.
  stage "its Seatbelt profile" "sudo find /var/run/symphony -name '*.sb' | grep -q ."
  sudo find /var/run/symphony -name '*.sb' -exec cp {} "$work/logs/" \; 2>/dev/null || true
  stage "its egress proxy listens" "sudo lsof -nP -iTCP:47200-47455 -sTCP:LISTEN | grep -q LISTEN"
  # Every page of the ticket's events (the API answers 50 at a time; a run's later events are past it).
  events="$repo/scripts/ci/host-e2e/ticket_events.py $engine/api/v1/repos/$repo_key/tickets/$ticket/events"
  stage "prepare ran: runtimes, Hex over the proxy, xcodegen" \
    "python3 -I $events | grep -q '\"run.prepared\"' && sudo test -d $sandbox_home/workspace/deps/jason && sudo test -d $sandbox_home/workspace/App/Hello.xcodeproj"
  stage "the agent turn reached the model" "[ -s $work/logs/model-requests.jsonl ]"
  # Refused by the deny rule for the path (the tool result says a permission denied it), not by any
  # other error, and the file is not in the run's workspace.
  requests="python3 -I $repo/scripts/ci/host-e2e/model_requests.py"
  stage "the protected edit refused" "$requests refused $work/logs/model-requests.jsonl 1 2>/dev/null"
  $requests clean "$work/logs/model-requests.jsonl" || fail "the scripted model failed a request (a {{cwd}} with no working directory)"
  ! sudo test -e "$sandbox_home/workspace/.github/workflows/greet.yml" || fail "the refused .github/workflows/greet.yml is in the workspace"
  stage "the step paused on its question" "python3 -I $events | python3 -c 'import json,sys; sys.exit(not any(e[\"type\"]==\"step.completed\" and e[\"payload\"].get(\"outcome\")==\"paused\" for e in json.load(sys.stdin)[\"events\"]))'"
  # 5b. While the step waits for its answer, its sandbox lives: a relayed macOS UI session on its
  # desktop socket, as a QA pass's runner opens one. The agent runs the cached adapter as the desktop
  # user (who owns the pass's evidence folder), and the look's picture comes back through the agent.
  [ "$(sudo stat -f %Lp /var/db/symphony-agent)" = 700 ] || fail "the agent did not make /var/db/symphony-agent 0700"
  desktop_socket="$(sudo find /var/run/symphony -name desktop.sock | head -1)"
  [ -n "$desktop_socket" ] || fail "no desktop socket for the run's sandbox under /var/run/symphony"
  [ "$(stat -L -f %i "$agent_desktop_lock")" = "$(stat -f %i "$ci_locks/desktop.lock")" ] \
    || fail "the agent's desktop lock ($agent_desktop_lock) is not the CI steps' ($ci_locks/desktop.lock)"
  # The app is the sandbox user's own build, in its home: the desktop user opens it there by its path
  # only through the home's rights, and Launch Services has never seen its bundle id.
  session_app="$sandbox_home/ui-session-app/Hello.app"
  session_app_id=test.symphony.e2e.hello-session
  sudo -u "$sandbox_user" -H sh -eu -s "$session_app" "$session_app_id" "$sandbox_home/workspace/App/Hello/main.swift" >&2 <<'BUILD' \
    || fail "the sandbox user could not build the UI session's app"
cd "$HOME"
mkdir -p "$1/Contents/MacOS"
plutil -create xml1 "$1/Contents/Info.plist"
plutil -insert CFBundleIdentifier -string "$2" "$1/Contents/Info.plist"
plutil -insert CFBundleExecutable -string Hello "$1/Contents/Info.plist"
plutil -insert CFBundlePackageType -string APPL "$1/Contents/Info.plist"
xcrun swiftc -module-cache-path "$HOME/ui-session-app/modules" -o "$1/Contents/MacOS/Hello" "$3"
codesign --force --sign - "$1"
BUILD
  ui_pass=e2e-ui-session
  log "stage: a relayed macOS UI session as the desktop user"
  # The agent takes the desktop lock for the session, and its lock file is the CI steps' own
  # (the link made at step 4): the session waits while another job's step holds the screen, and
  # holds it from them while it runs. Wrapping this call in desktop-lock.sh would deadlock: the
  # wrapper would hold the lock the agent waits for. The timeout is room for that wait.
  sudo python3 -I "$repo/scripts/ci/host-e2e/ui_session.py" --socket "$desktop_socket" --tree "$adapter_tree" \
    --bundle-id "$session_app_id" --app-path "$session_app" --pass "$ui_pass" --picture "$work/logs/ui-session-look.png" --timeout 1800 >&2 \
    || fail "the relayed macOS UI session (hello, start the sandbox's own build by its path, look, its picture read back, the pass closed)"
  sudo grep -q "ui session: adapter macos-appium at $adapter_tree started for pass $ui_pass" "$agent_log" \
    || fail "the agent's log names no UI session of macos-appium at $adapter_tree for $ui_pass"
  evidence_owner="$(sudo sh -c "stat -f %Su /var/db/symphony-ui-evidence/*/$ui_pass")"
  [ "$evidence_owner" = "$desktop_user" ] || fail "the pass's evidence folder is $evidence_owner's, not the desktop user's ($desktop_user)"
  log "stage passed: a relayed macOS UI session as the desktop user"
  # The pass ends only what it started, and all of it: the app, the adapter, and what the adapter's
  # session started and made (xcodebuild, WebDriverAgentMac's runner, the Appium server and its
  # home), as the session's adapter-logs/servers.json names them (the adapter's bin/leftovers.mjs).
  # Only this pass's count: the other runner's jobs share the desktop user and run their own. Each
  # one found is named. The desktop user's other processes (the GitHub runner among them) live on.
  log "stage: the UI session's pass left nothing"
  node_bin="$(mise exec node@22 -- sh -c 'command -v node')"
  pass_evidence="$(sudo sh -c "ls -d /var/db/symphony-ui-evidence/*/$ui_pass")"
  sudo "$node_bin" "$adapter_folder/bin/leftovers.mjs" --expect-records --wait 60 "$pass_evidence" \
    || fail "the UI session's pass left what its adapter started or made (named above)"
  # The app and the adapter itself, by this pass's adapter folder: gone already, as the agent said.
  pass_own="$session_app/|$adapter_folder/bin/adapter"
  left="$(pgrep -U "$desktop_user" -lf "$pass_own" || true)"
  [ -z "$left" ] || fail "the UI session's pass left its app or adapter running: $left"
  log "stage passed: the UI session's pass left nothing"
  # -a: the runner this job runs under counts, which pgrep leaves out as its own ancestor.
  [ "$(id -un)" != "$desktop_user" ] || pgrep -a -U "$desktop_user" -f Runner.Listener >/dev/null \
    || fail "the desktop user's GitHub runner (Runner.Listener) did not outlive the UI session's pass"
  question_id="$(python3 -I $events | python3 -c 'import json,sys; print(next(e["payload"]["question_id"] for e in json.load(sys.stdin)["events"] if e["type"]=="question.asked"))')"
  decide() {
    control POST decide -d "{\"issue_identifier\":\"$ticket\",\"question_id\":\"$question_id\",\"picks\":[{\"question_id\":\"$question_id\",\"question\":\"May this ticket add a CI workflow that runs the greeting test?\",\"answer\":\"Allow the workflow file\"$1}]}" >/dev/null || fail "the Director's answer was refused"
  }
  decide ""
  # Undo's window is 10 s from the Decide: the answer is taken back as soon as the run took it
  # (polled at 0.2 s, not a stage's 2 s), and given again in other words. The model holds the
  # resumed turn's Write until the changed answer is delivered.
  log "stage: the run took the answer"
  # Polled for 8 s at most: Undo's window closes 10 s after the Decide, so a later take fails here, by name.
  deadline=$(($(date +%s) + 8))
  took() { python3 -I $events | python3 -c "import json,sys; sys.exit(not any(e['type']=='question.answer_delivered' and e['payload'].get('delivery_id')=='$question_id' for e in json.load(sys.stdin)['events']))"; }
  while [ "$(date +%s)" -lt "$deadline" ]; do took && break; sleep 0.2; done
  took || fail "the run took the answer"
  log "stage passed: the run took the answer"
  control POST undo -d "{\"issue_identifier\":\"$ticket\"}" >/dev/null || fail "Undo of the answer within its window"
  decide ',"text":"Allow it, and name the job greet."'
  stage "the host agent delivered the changed answer to the runner" "sudo grep -q 'answer $question_id:1 delivered to run' $agent_log"
  stage "the resumed turn reached the model" "[ -f $work/signals/waiting-answer-changed ]"
  touch "$work/signals/answer-changed"
  stage "Claude Code's temp files under CLAUDE_CODE_TMPDIR" "sudo find $sandbox_home /private/tmp/sy -name scripted-mark 2>/dev/null | grep -q ."
  stage "run_tests ran" "grep -q '\"assistant_messages\": 7' $work/logs/model-requests.jsonl"
  # The happy path has no tool error: list_tests (reply 5) and run_tests (reply 6) answered without one.
  $requests landed "$work/logs/model-requests.jsonl" 6 || fail "list_tests answered with a tool error"
  $requests landed "$work/logs/model-requests.jsonl" 7 || fail "run_tests answered with a tool error"
  # It ran the file whole and its one test alone, which is an event of its own.
  stage "the single test ran alone" "python3 -I $events | python3 -c 'import json,sys; sys.exit(not any(e[\"type\"]==\"tests.ran\" and e[\"payload\"].get(\"tests\")==[\"test/greet_check.exs: greets the world\"] and e[\"payload\"].get(\"passed\")==1 for e in json.load(sys.stdin)[\"events\"]))'"
  # The agent's Bash call starts with the manifest's test command, plain, from a login bash, zsh and sh (whose
  # profile puts the system's folders first again) and through mise: each refused, and told on the ticket.
  stage "the agent's test command refused in each of its shells" "python3 -I $events | python3 -c 'import json,sys; refused=sorted(e[\"payload\"][\"text\"] for e in json.load(sys.stdin)[\"events\"] if e[\"type\"]==\"agent.event\" and e[\"payload\"].get(\"kind\")==\"test_command_refused\"); sys.exit(refused!=[\"mise exec -- mix test\"]+4*[\"mix test\"])'"
  # The resumed Write, with the grant the answer gave, landed: no tool error, and the file is there.
  stage "the resumed Write landed" "$requests landed $work/logs/model-requests.jsonl 4 2>/dev/null && sudo test -f $sandbox_home/workspace/.github/workflows/greet.yml"
  $requests clean "$work/logs/model-requests.jsonl" || fail "the scripted model failed a request (a {{cwd}} with no working directory)"
  stage "the code step passed" "python3 -I $events | python3 -c 'import json,sys; sys.exit(not any(e[\"type\"]==\"step.completed\" and e[\"payload\"].get(\"step_id\")==\"code\" and e[\"payload\"].get(\"outcome\")==\"passed\" for e in json.load(sys.stdin)[\"events\"]))'"
  # Room for the desktop job to wait while a CI step holds the screen (the update test: 25 minutes).
  stage "the End-to-end tests step passed (XCUITest as the desktop user)" "python3 -I $events | python3 -c 'import json,sys; sys.exit(not any(e[\"type\"]==\"step.completed\" and e[\"payload\"].get(\"step_id\")==\"e2e_tests\" and e[\"payload\"].get(\"outcome\")==\"passed\" for e in json.load(sys.stdin)[\"events\"]))'" 2400

  sudo test -d "$sandbox_home/.mix" -o -d "$sandbox_home/.hex" || fail "no MIX_HOME/HEX_HOME in the sandbox home"
  if sudo find /private/tmp -maxdepth 1 -user "$sandbox_user" -name 'claude-*' | grep -q .; then
    fail "Claude Code wrote under /tmp, not CLAUDE_CODE_TMPDIR"
  fi
  [ "$(shasum -a 256 /etc/ssl/cert.pem)" = "$(cat "$work/cert.pem.sha256")" ] || fail "/etc/ssl/cert.pem changed"
  stage "the next turn opened with the changed answer" "python3 -I $events | python3 -c 'import json,sys; sys.exit(not any(e[\"type\"]==\"question.answer_corrected\" and e[\"payload\"].get(\"delivery_id\")==\"$question_id:1\" for e in json.load(sys.stdin)[\"events\"]))'"
  log "the Mac host sandbox ran the ticket's run with its runtimes, tools and desktop suite"

  # The run is stopped before its push (the walk's later steps are the Linux job's), as a person stops it: its
  # sandbox is kept, with nothing running in it.
  log "stage: a stopped run's sandbox is kept"
  control POST stop -d "{\"issue_identifier\":\"$ticket\"}" | jq -e '.stopped == true' >/dev/null || fail "the ticket had no run to stop"
  for _ in $(seq "$stage_timeout"); do run_stopped && break; sleep 1; done
  run_stopped || fail "the host stopped the run (not reached in ${stage_timeout}s)"
  # The stop is over once the stopped run's end is on the ticket: what is there then is what the stop left, and a
  # removal a stop wrongly caused would be on the ticket by then too.
  stage "the stopped run's end is on the ticket" "python3 -I $events | python3 -c 'import json,sys; sys.exit(not any(e[\"type\"]==\"run.finished\" and e[\"payload\"].get(\"outcome\")==\"stopped\" for e in json.load(sys.stdin)[\"events\"]))'"
  # That end has Symphony tell the host the run is over, and the host reports at once: the first report decided with
  # the run's spec gone, which is when a removal a stop wrongly caused would be sent. So the checks wait for a report
  # of the run's host later than the run's end (whole seconds, the report's own being the later one).
  stage "the run's host reported since the stopped run's end" "python3 -I $events | jq -e --argjson hosts \"\$(curl -fsS $engine/api/v1/infrastructure/hosts)\" 'def seconds: sub(\"\\\\.[0-9]+\"; \"\") | fromdateiso8601; ([.events[] | select(.type == \"run.finished\" and .payload.outcome == \"stopped\")] | last | .at | seconds) as \$ended | ([.events[] | select(.type == \"run.dispatched\")] | last | .payload.host_id) as \$host | [\$hosts.hosts[] | select(.id == \$host) | .last_reported_at | seconds] | any(. > \$ended)'"
  dscl . -read "/Users/$sandbox_user" >/dev/null 2>&1 || fail "the stop removed the sandbox's user, which it must keep"
  ! sandbox_removed || fail "the stop removed the sandbox it must keep"
  sh -c "python3 -I $events | python3 -c 'import json,sys; sys.exit(any(e[\"type\"]==\"run.removed\" for e in json.load(sys.stdin)[\"events\"]))'" \
    || fail "the stop recorded the removal of the sandbox it must keep"
  log "stage passed: a stopped run's sandbox is kept"

  # The ticket is moved to Done while it is stopped, which is not a cancel: the agent removes the sandbox all the
  # same, which teardown then finds gone.
  log "stage: the sandbox of a ticket moved to Done while stopped is removed"
  control POST move -d "{\"issue_identifier\":\"$ticket\",\"to\":\"Done\"}" | jq -e '.moved == true' >/dev/null || fail "the stopped ticket did not move to Done"
  for _ in $(seq "$stage_timeout"); do sandbox_removed && break; sleep 1; done
  sandbox_removed || fail "the sandbox is removed (not reached in ${stage_timeout}s)"
  ! dscl . -read "/Users/$sandbox_user" >/dev/null 2>&1 || fail "the sandbox's user is left after the removal"
  # The move is what removed it: the ticket held no removal once the stop was over, and holds one now.
  sh -c "python3 -I $events | python3 -c 'import json,sys; sys.exit(not any(e[\"type\"]==\"run.removed\" for e in json.load(sys.stdin)[\"events\"]))'" \
    || fail "the sandbox's removal is not recorded on the ticket moved to Done"
  log "stage passed: the sandbox of a ticket moved to Done while stopped is removed"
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
