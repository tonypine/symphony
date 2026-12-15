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
#      whose manifest, an architecture map, pins erlang, elixir and xcodegen, holds a mix.lock with
#      one Hex package, a test command, a desktop e2e suite, and an app, Hello, built on a UI library
#      that a gallery app catalogs), QA on, walked in steps on the host;
#   4. mint an enrolment token, write it and the agent channel's address into
#      /etc/symphony-agent, install the agent as a launchd daemon and wait for its first report;
#   5. file a ticket; the scripted agent's edit of a protected path is refused, it asks the Director
#      (an option unlocks the path) and the step pauses; the job answers through the control API
#      (decide), the run takes the answer and resumes, and while that turn runs the job takes the
#      answer back (Undo) and gives it again, which the host agent delivers to the runner; the edit
#      is allowed, the agent writes a file, runs `run_tests`, and ends its step; the walk runs the
#      manifest's test and e2e steps, and the next turn opens with the changed answer
#      (question.answer_corrected); the change (to the UI library) is pushed and its PR opened; the
#      ticket waits in Code Review (off here: it runs on Symphony's machine, not a host) and the job
#      moves it to QA as the Director would;
#   6. QA: the change reaches Hello, so its pass is Hello's on macOS with the gallery as its
#      instrument; the pass runs on this host, walked in steps (build, launch, gallery, quit, attach,
#      review): Hello is built and launched in the desktop session through the macOS UI adapter
#      (Appium's Mac2 driver, under the grants the host holds), the gallery of the change and of its
#      base draw the library's card and the changed picture is kept, and the review records the
#      verdict; the PR watcher then merges the PR at the GitHub stand-in and the ticket is Done;
#   7. assert, from the agent's log, the run's reports and the sandbox: the sandbox user, the
#      rendered Seatbelt profile and the proxy port while the run lives; prepare's runtimes from the
#      APFS-cloned store with xcodegen on the PATH, mix deps.get over the loopback lock, a TLS fetch
#      through the proxy with the CA store, MIX_HOME/HEX_HOME in the home; run_tests and the test
#      step with the runtimes; Claude Code's files under CLAUDE_CODE_TMPDIR and none in /tmp; the
#      desktop job ran its XCUITest; the QA pass drove Hello, never the gallery, the gallery served
#      as the pass's instrument, and the QA verdict is recorded;
#   8. teardown (--teardown), then scripts/ci/macos-host-leftovers.sh fails on anything left.
#
# What it relies on:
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
#   E. The macOS UI adapter's host (scripts/qa-vm/provision.sh --appium-mac2): Node 22 in mise's
#      shared installs, WebDriverAgentMac built and granted Accessibility and Screen Recording, and
#      the grants file. The adapter of this tree goes into the host's adapter cache before the agent
#      starts (built here with scripts/build-adapter.sh), so a tree the release workflow has not
#      published yet is driven as it is.
set -eu

repo="$(cd "$(dirname "$0")/../.." && pwd)"
agent_label=com.tonypine.symphony.agent
agent_plist="/Library/LaunchDaemons/$agent_label.plist"
stage_timeout="${E2E_STAGE_TIMEOUT:-600}"
repo_key=greet
owner_repo=e2e/greet
agent_desktop_lock=/var/run/symphony-desktop.lock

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
  sudo rm -rf /etc/symphony-agent /var/lib/symphony-agent "$agent_desktop_lock"
  for pid_file in "$work"/*.pid; do
    [ -f "$pid_file" ] && kill "$(cat "$pid_file")" 2>/dev/null || true
  done
}

log() { echo "macos-host-e2e: $*" >&2; }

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

# Fails naming what is missing, with the ticket, its events and the agent's log.
fail() {
  log "FAILED: $*"
  echo "--- ticket" >&2; curl -fsS "$engine/api/v1/$ticket" >&2 2>/dev/null || true
  # Every event, whole, in the logs artifact; here one line each: seq, phase, type, run, payload.
  echo "--- events (whole in the logs artifact, ticket-events.json)" >&2
  python3 -I "$repo/scripts/ci/host-e2e/ticket_events.py" "$engine/api/v1/repos/$repo_key/tickets/$ticket/events" \
    >"$work/logs/ticket-events.json" 2>&1 || true
  python3 -I -c 'import json,sys
for e in json.load(open(sys.argv[1]))["events"]: print(e.get("seq"), e.get("phase"), e.get("type"), e.get("run_id"), json.dumps(e.get("payload"))[:300])' \
    "$work/logs/ticket-events.json" >&2 2>&1 || true
  echo "--- agent log" >&2; sudo tail -80 /var/log/symphony-agent.log >&2 || true
  # The ticket's cancel ends its run and the agent, still up, removes the sandbox: a failed job
  # leaves the machine as a passing one does.
  control POST cancel -d "{\"issue_identifier\":\"$ticket\"}" >/dev/null 2>&1 || true
  for _ in $(seq 120); do dscl . -list /Users | grep -q '^symphony-run-' || break; sleep 1; done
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

  # The macOS UI adapter of this tree, in the host's adapter cache, where the agent looks before it
  # fetches the adapter's published artifact (host_agent/internal/sandbox/macuser/adapters.go).
  adapter_tree="$(git -C "$repo" rev-parse HEAD:adapters/macos-appium)"
  adapter_folder="/opt/symphony/adapters/macos-appium-$adapter_tree"
  if ! sudo test -x "$adapter_folder/bin/adapter"; then
    node_bin=""
    for bin in /usr/local/share/mise/installs/node/22*/bin; do [ -x "$bin/node" ] && node_bin="$bin"; done
    [ -n "$node_bin" ] || { log "no Node 22 in mise's shared installs: scripts/qa-vm/provision.sh --appium-mac2"; exit 1; }
    tarball="$(PATH="$node_bin:$PATH" "$repo/scripts/build-adapter.sh" macos-appium darwin-arm64 "$work/adapter-dist" 2>"$work/logs/build-adapter.log")" \
      || { log "the macOS UI adapter did not build:"; tail -40 "$work/logs/build-adapter.log" >&2; exit 1; }
    sudo rm -rf "$adapter_folder.partial" && sudo mkdir -p "$adapter_folder.partial"
    sudo tar -xzf "$tarball" -C "$adapter_folder.partial"
    sudo chmod -R a+rX "$adapter_folder.partial"
    sudo mv "$adapter_folder.partial" "$adapter_folder"
  fi
  log "the macOS UI adapter at $adapter_tree"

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
# The PR watcher reads the PR at the GitHub stand-in: QA starts only on its decision, which waits
# on a draft PR, so the PR opens ready for review.
pull_requests:
  enabled: true
  poll_interval_ms: 2000
github:
  open_pull_requests_as_draft: false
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
# QA of a Mac app change, on the host, in steps: build, launch, the gallery compared with its base's,
# quit, attach and the review that gives the verdict (no plan or walk: the ticket names no
# walkthrough).
auto_review:
  enabled: true
  playbooks:
    macos_app:
      build: sh App/build.sh Hello
      app: App/build/Hello.app
phases:
  qa:
    stepped: true
    playbooks:
      macos_app:
        steps:
          - {id: build, title: Build the app, mode: machine, command: "symphony:qa_build", timeout_ms: 1800000, on_fail: quit}
          - {id: launch, title: Launch the app, mode: machine, command: "symphony:qa_launch", timeout_ms: 300000, on_fail: quit}
          - {id: gallery, title: Draw the Gallery and compare it with the base's, mode: machine, command: "symphony:qa_gallery", timeout_ms: 1800000, on_fail: quit}
          - {id: quit, title: Quit the app, mode: machine, command: "symphony:qa_quit", timeout_ms: 60000}
          - {id: attach, title: Attach the evidence, mode: machine, command: "symphony:qa_attach", timeout_ms: 60000}
          - {id: review, title: Review and verdict, mode: orchestrated, session: lead}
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
    SYMPHONY_HOSTS_PORT="${E2E_HOSTS_PORT:-4443}" \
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
  # desktop jobs run as the user already at the desktop.
  enrolment="$(control POST infrastructure/hosts/enrolment_tokens -d '{"owner_id":"pac_owned"}')"
  agent_url="$(printf "%s" "$enrolment" | jq -r .agent_url)"
  case "$agent_url" in https://*) ;; *) log "the enrolment names no https address: $enrolment"; exit 1 ;; esac
  sudo mkdir -p /etc/symphony-agent /opt/symphony
  printf '%s' "$(printf "%s" "$enrolment" | jq -r .token)" | sudo tee /etc/symphony-agent/enrolment-token >/dev/null
  sudo chmod 600 /etc/symphony-agent/enrolment-token
  printf '%s' "$agent_url" | sudo tee /etc/symphony-agent/url >/dev/null
  printf "%s" "$enrolment" | jq -er .ca_pem | sudo tee /etc/symphony-agent/ca.pem >/dev/null
  desktop_user="${E2E_DESKTOP_USER:-$(stat -f %Su /dev/console)}"
  printf '%s' "$desktop_user" | sudo tee /etc/symphony-agent/desktop-user >/dev/null
  log "agent channel at $agent_url, desktop user $desktop_user"
  sudo curl -fsS --cacert /etc/symphony-agent/ca.pem -o /opt/symphony/symphony-agent "$agent_url/binary/darwin-arm64"
  sudo chmod 0755 /opt/symphony/symphony-agent
  # One desktop lock on this Mac: the agent's desktop jobs wait for the CI steps that drive the screen (the app's
  # end-to-end tests, the update test), and those for them.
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

  # 5. The ticket: the scripted agent changes the UI library and runs run_tests; the walk runs the
  # test and End-to-end tests steps, pushes and opens the PR; QA runs its pass on this host.
  ticket="$(control POST tickets -d "{\"repo\":\"$repo_key\",\"title\":\"Show the UI library's second version on the greeting card\",\"ask\":\"The greeting card's badge says GreetingUI 2.\",\"priority\":\"urgent\"}" | jq -r .issue_identifier)"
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
  $requests landed "$work/logs/model-requests.jsonl" 6 coding || fail "list_tests answered with a tool error"
  $requests landed "$work/logs/model-requests.jsonl" 7 coding || fail "run_tests answered with a tool error"
  # The resumed Write, with the grant the answer gave, landed: no tool error, and the file is there.
  stage "the resumed Write landed" "$requests landed $work/logs/model-requests.jsonl 4 coding 2>/dev/null && sudo test -f $sandbox_home/workspace/.github/workflows/greet.yml"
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

  # The handoff: the change pushed to the origin, its PR opened at the GitHub stand-in.
  stage "the PR opened" "python3 -I $events | grep -q 'https://github.com/$owner_repo/pull/'"
  stage "the handoff passed" "python3 -I $events | python3 -c 'import json,sys; sys.exit(not any(e[\"type\"]==\"step.completed\" and e[\"payload\"].get(\"step_id\")==\"handoff\" and e[\"payload\"].get(\"outcome\")==\"passed\" for e in json.load(sys.stdin)[\"events\"]))'"
  git -C "$bare" log --all --format=%s | grep -q 'greeting card' || fail "the origin has no branch with the change"

  # Code Review runs on Symphony's own machine, not a host, and is off here (its reviewer is the
  # Linux job's concern): the ticket waits in Code Review, and the job moves it on to QA as the
  # Director would.
  stage "the ticket waits in Code Review" "python3 -I $events | python3 -c 'import json,sys; sys.exit(not any(e[\"type\"]==\"phase.entered\" and e[\"payload\"].get(\"to\")==\"Code Review\" for e in json.load(sys.stdin)[\"events\"]))'"
  control POST move -d "{\"issue_identifier\":\"$ticket\",\"to\":\"QA\",\"note\":\"The end-to-end job's Code Review is off: on to QA.\"}" >/dev/null || fail "the Director's move to QA was refused"

  # 6. QA: the change reaches Hello through the UI library, so its one pass is Hello's on macOS with
  # the gallery as its instrument, walked in steps on this host.
  qa="python3 -I $repo/scripts/ci/host-e2e/qa_pass.py"
  stage "QA traced one pass: Hello on macOS, the gallery its instrument" "python3 -I $events | $qa reached hello-app macos gallery"
  stage "the QA run built Hello on the host" "python3 -I $events | $qa step build passed" 1800
  stage "the QA run launched Hello in the desktop session and found it healthy" "python3 -I $events | $qa step launch passed"
  stage "the gallery of the change and of its base drew the card; the changed picture is kept" \
    "python3 -I $events | $qa step gallery passed && python3 -I $events | $qa drew 1" 1800
  stage "the review recorded the QA verdict" "python3 -I $events | $qa verdict"
  # The review's qa_verdict call landed: the request after it (its script's reply 1) carries no tool error.
  $requests landed "$work/logs/model-requests.jsonl" 1 qa || fail "qa_verdict answered with a tool error"
  $requests clean "$work/logs/model-requests.jsonl" || fail "the scripted model failed a request"
  log "QA's verdict: $(python3 -I $events | $qa verdict)"
  log "the QA pass drove Hello on the host, the gallery as its instrument, and recorded its verdict"

  # The pass moves the ticket on: the PR watcher merges the PR, green with no CI, at the GitHub
  # stand-in, the ticket is Done, and the agent removes its sandbox, which teardown then finds gone.
  stage "the PR watcher merged the PR" "curl -fsS $gh_url/pulls | python3 -c 'import json,sys; sys.exit(not any(p[\"merged\"] for p in json.load(sys.stdin)))'"
  stage "the ticket is Done" "curl -fsS $engine/api/v1/$ticket | python3 -c 'import json,sys; sys.exit(json.load(sys.stdin)[\"phase_path\"][\"current\"] != \"Done\")'"
  stage "the sandbox is removed" "! dscl . -list /Users | grep -q '^symphony-run-'"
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
