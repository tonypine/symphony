#!/bin/sh
# The linux-host-e2e job (.github/workflows/linux-host-e2e.yml), on a GitHub-hosted ubuntu runner
# that is itself the host (no nested VM, no Mac app):
#
#   scripts/ci/linux-host-e2e.sh [--part <part>] <work dir>  the run, or one part of it
#   scripts/ci/linux-host-e2e.sh --teardown <work dir>       stops and removes what the run installed,
#                                                            then fails on any sandbox left behind
#
# The parts, which CI runs at the same time, a machine each: `tickets` (5 below), `site` (the GitHub job, 6 and 7) and
# `environments` (a second environment beside a deployed site, and 8). Each does 1 to 4 first.
#
# The path:
#   1. build the PR's engine release (make release, which carries the Linux host agents and, from
#      scripts/build-runner.sh, the runner of this tree in priv/runner);
#   2. the edges: a bare repo as the fixture repository's origin (test/fixtures/remote_run_e2e/repo),
#      the GitHub stand-in (test/support/stubs/github.py) behind the fake gh
#      (test/support/stubs/fake-gh, first on the engine's PATH as `gh`), and the scripted model
#      (scripts/ci/host-e2e/scripted_model.py, replies in scripts/ci/host-e2e/linux-run.json);
#   3. a headless Symphony: bin/symphony-app over the memory tracker, with the environment the Mac
#      app gives it (state and logs roots, webhook secrets, the control token), Claude's token at
#      start (SYMPHONY_CLAUDE_TOKEN, a stand-in the scripted model never checks), and no Tailscale
#      and no SYMPHONY_AGENT_URL: hosts reach its own HTTPS listener (SYMPHONY_HOSTS_PORT) on this
#      machine's address, under its own certificate authority. Through the control API: the model's
#      endpoint (execution.providers.anthropic.base_url, the scripted model over TLS under a
#      certificate that authority signs, so every sandbox trusts it) and the run image's pull
#      credential (the job's token on GitHub; the image itself is built from this tree before the
#      run, so a PR that changes images/run never waits on, or races, its publish);
#   4. the host: mint an enrolment token, write its address and Symphony's authority (the mint's
#      agent_url and ca_pem) where the agent reads them, install the agent the release serves (its
#      download trusting that authority) as root, set this machine up as a new host VM is (symphony-agent
#      set-up), wait for its enrolment and capacity, and for the checks a new VM passes before it takes
#      work (a container of its own);
#      then, as a person would, run commands on it (bin/symphony-app host ssh <host> -- …): input of
#      20 MB back byte for byte, both outputs, the exit status, root, a time limit that ends the
#      process group, Ctrl-C, the same limit with the agent killed, a process left running that
#      outlives that, no command without the control token and no command's text in the journal;
#      and open a shell there (bin/symphony-app vm shell <host>) in a terminal of their own size,
#      type in it and get its exit status back;
#   5. file a ticket and follow it from the control API through each stage: dispatched to the host,
#      setup steps; the agent's edit of a protected path (.github/workflows/greet.yml) refused, its
#      question to the Director (whose option unlocks that path) and the step paused on it; the
#      answer given through the control API (decide), taken by the run (question.answer_delivered)
#      and the step resumed on it; while that turn runs, the answer taken back (Undo) and given
#      again in other words, which the host agent delivers to the runner; the edit allowed, the
#      manifest's test command refused in each of the agent's shells and told on the ticket while run_tests
#      runs it (its test's python3, which nothing declares, installed by run_tests through the host), and runs the
#      fixture's Playwright page test with the web QA adapter's Chromium (built from this tree with
#      scripts/build-adapter.sh into the host's adapter cache; the fixture's node_modules installed with no
#      browser into the origin's commit only), the code step recorded, machine checks, pushed to the origin with the protected file (the push gate
#      accepts the granted path), PR opened, the next turn opened with the changed answer
#      (question.answer_corrected) and the handoff step passed. A stage that does not come in time
#      fails with its name and the ticket's events. Code Review and the merge run on Symphony itself, not on a host: their
#      own tests cover them, and the scripted model has no reviewer's replies: the ticket is moved to QA as the Director
#      moves one, and its pass runs on the host (scripts/ci/host-e2e/qa_pass.sh): the fixture's site, which reads a
#      database, is started and driven through the web adapter of this tree. Then two tickets at once on the host
#      (scripts/ci/host-e2e/heavy_steps.sh), whose tests run one after the other: the host takes one heavy step at a time;
#      one of them stopped, a third starts on its place while the stopped one's sandbox is kept, and the stopped one moved
#      to Done leaves no sandbox,
#      and a GitHub job gets a runner there (scripts/ci/host-e2e/github_jobs.sh), which breaks; after the restart in 6 the job runs again;
#   6. Symphony's address through Cloudflare, with Cloudflare's API, DNS and edge stood in
#      (test/support/stubs/cloudflare.py, its edge on 443 under a certificate Symphony's authority
#      signs) and the real, pinned cloudflared Symphony downloads, kept off Cloudflare by TUNNEL_EDGE
#      (the stand-in records that it dialled there). The stand-in's API and DNS reach the engine as
#      app configuration at start only (ERL_AFLAGS), never through the API. Stages: the switch to
#      one.e2e.test comes up and passes the check from outside; the host is pointed at it; the switch
#      to two.e2e.test, kept waiting on DNS, is cut short by a Symphony restart and reads failed while
#      one comes back, its connector a fresh cloudflared that dialled again (the old one stopped, no
#      orphan left); chosen again, it comes up, the host is moved there (its agent's url) and one is
#      retired (no DNS record, the edge answers 404 there);
#   7. deploys (scripts/ci/host-e2e/deploys.sh, which says how): a site put up on the host by hand is taken
#      over and deployed twice without a moment down, a third deploy's failed migration keeps the second,
#      Symphony restarted as a release with another cloudflared replaces the host's connector, a live version
#      that broke is replaced by the deploy that fixes it, and the site comes back from a restart of Docker;
#   8. the second environment (deploys.sh), whose app keeps a file in its file storage over its deploys, moves to a
#      second host with it and is removed; then the move of the site there with its data (scripts/ci/host-e2e/move.sh):
#      no moment down, every row the old database took is in the new one, and the old copy goes only on a person's yes;
#   9. teardown: no sandbox container, network, volume or network monitor (`ip monitor`) left; after
#      the restart in 6 only the new Symphony's monitor runs.
#
# Environment: E2E_RELEASE (a built release to use), E2E_ENGINE_PORT (the loopback HTTP port,
# 4777), E2E_CLOUDFLARE_PORT (the Cloudflare stand-in's API, 4780), E2E_HOSTS_PORT (the hosts' HTTPS port, a free one), E2E_STAGE_TIMEOUT (seconds a stage may take,
# 300), E2E_REGISTRY_USER and E2E_REGISTRY_TOKEN (the run image's pull credential; unset, a
# placeholder: the host already holds the image built from this tree).
set -eu

repo="$(cd "$(dirname "$0")/../.." && pwd)"
stage_timeout="${E2E_STAGE_TIMEOUT:-300}"
repo_key=greet
owner_repo=e2e/greet

. "$repo/scripts/ci/host-e2e/heavy_steps.sh"
. "$repo/scripts/ci/host-e2e/qa_pass.sh"
. "$repo/scripts/ci/host-e2e/github_jobs.sh"
. "$repo/scripts/ci/host-e2e/deploys.sh"
. "$repo/scripts/ci/host-e2e/move.sh"

usage() {
  echo "usage: scripts/ci/linux-host-e2e.sh [--part tickets|site|environments] <work dir>" >&2
  echo "       scripts/ci/linux-host-e2e.sh --teardown <work dir>" >&2
  exit 2
}

log() { echo "linux-host-e2e: $*" >&2; }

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

# A control request. One Symphony refuses fails as before, and says what Symphony answered.
control() {
  method="$1" path="$2"; shift 2
  answer="$(curl -sS --fail-with-body -X "$method" -H "Authorization: Bearer $(cat "$work/state/control_token")" \
    -H 'content-type: application/json' "$engine/api/v1/control/$path" "$@")" \
    || { status=$?; printf 'linux-host-e2e: %s control/%s was refused: %s\n' "$method" "$path" "$answer" >&2; return "$status"; }
  printf '%s\n' "$answer"
}

ticket_events() {
  # Every page: the API answers 50 events at a time, and a run's later events are past the first.
  python3 -I "$repo/scripts/ci/host-e2e/ticket_events.py" "$engine/api/v1/repos/$repo_key/tickets/$ticket/events" 2>/dev/null || echo "(no events)"
}

# Waits until `jq_test` holds for [GET /api/v1/<ticket>, its events]; fails naming the stage, with
# the ticket and its events.
stage() {
  name="$1" jq_test="$2"
  log "stage: $name"
  deadline=$(( $(date +%s) + stage_timeout ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if { curl -fsS "$engine/api/v1/$ticket"; ticket_events; } 2>/dev/null \
      | jq -se "$jq_test" >/dev/null 2>&1; then
      log "stage passed: $name"; return 0
    fi
    sleep 2
  done
  log "STAGE FAILED: $name (not reached in ${stage_timeout}s)"
  echo "--- ticket" >&2; curl -fsS "$engine/api/v1/$ticket" >&2 || true
  echo "--- events" >&2; ticket_events >&2
  echo "--- hosts" >&2; curl -fsS "$engine/api/v1/infrastructure/hosts" >&2 || true
  exit 1
}

# Sandboxes of this run: containers, networks and volumes.
sandboxes_left() {
  sudo docker ps -a --filter label=symphony.ticket --format '{{.Names}}'
  sudo docker network ls --filter name=symphony-sbx --format '{{.Name}}'
  sudo docker volume ls --filter label=symphony.ticket --format '{{.Name}}'
}

# What the Cloudflare stand-in said, and what holds its ports (stand_in_ports), for a failure that may
# be the stand-in's: it exits with the reason when a listener cannot bind or its edge stops.
cloudflare_diagnostics() {
  echo "--- cloudflare stand-in log" >&2; cat "$work/logs/cloudflare.log" >&2 || true
  stand_in_ports >&2
}

# Waits until `jq_test` holds for [GET /api/v1/infrastructure/address, the Cloudflare stand-in's
# state]; fails naming the stage, with both and the engine log's tail.
address_stage() {
  name="$1" jq_test="$2"
  log "stage: $name"
  deadline=$(( $(date +%s) + stage_timeout ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if { curl -fsS "$engine/api/v1/infrastructure/address"; curl -fsS "$cloudflare/_stub/state"; } 2>/dev/null \
      | jq -se "$jq_test" >/dev/null 2>&1; then
      log "stage passed: $name"; return 0
    fi
    sleep 2
  done
  log "STAGE FAILED: $name (not reached in ${stage_timeout}s)"
  echo "--- address" >&2; curl -fsS "$engine/api/v1/infrastructure/address" >&2 || true
  echo "--- cloudflare stand-in" >&2; curl -fsS "$cloudflare/_stub/state" >&2 || true
  echo "--- engine log" >&2; tail -80 "$work/logs/engine.log" >&2 || true
  cloudflare_diagnostics
  exit 1
}

# A free port, chosen once for the run: the host keeps the address it enrolled with across Symphony's
# restarts. Below the ports Linux gives outgoing connections (32768 and up), so none takes it meanwhile.
free_port() {
  python3 -I -c '
import random, socket
while True:
    port = random.randint(20000, 29999)
    with socket.socket() as probe:
        try:
            probe.bind(("", port))
        except OSError:
            continue
        print(port)
        break'
}

# A headless Symphony on the work dir's state, its output appended to logs/engine.log.
start_engine() {
  (
    cd "$work"
    unset SYMPHONY_DISABLE_ORCHESTRATOR SYMPHONY_AGENT_RUNTIME
    # The Cloudflare stand-in's API, and the outside check's DNS and authority: app configuration at
    # start. TUNNEL_EDGE keeps the real cloudflared Symphony runs off Cloudflare.
    PATH="$work/bin:$PATH" \
    SYMPHONY_QA_GH_URL="$gh_url" \
    SYMPHONY_STATE_ROOT="$work/state" SYMPHONY_LOGS_ROOT="$work/logs/symphony" \
    SYMPHONY_GITHUB_WEBHOOK_SECRET=e2e-github SYMPHONY_LINEAR_WEBHOOK_SECRET=e2e-linear \
    SYMPHONY_SECRETS_KEY_SOURCE=file SYMPHONY_THIS_MAC=off \
    SYMPHONY_HOSTS_PORT="$hosts_port" \
    SYMPHONY_CLAUDE_TOKEN=e2e-scripted-model \
    TUNNEL_EDGE=127.0.0.1:7844 \
    ERL_AFLAGS="-symphony_elixir managed_clone_url_base '<<\"file://$work/origins/\">>' \
-symphony_elixir cloudflare '[{api_url,<<\"$cloudflare/client/v4\">>}]' \
-symphony_elixir image_registry '[{host,<<\"$shop_registry\">>},{url,<<\"http://$shop_registry\">>}]'${shop_connector:+ -symphony_elixir connector_image '<<\"$shop_connector\">>'} \
-symphony_elixir address '[{reachability,[{nameserver,{{127,0,0,1},15353}},{req_options,[{connect_options,[{transport_opts,[{cacertfile,\"$work/state/hosts-tls/ca.pem\"}]}]}]}]}]'" \
      exec "$release/bin/symphony-app" --config "$work/symphony.yml" --port "$port" \
        >>"$work/logs/engine.log" 2>&1
  ) &
  echo $! >"$work/engine.pid"
  for _ in $(seq 300); do curl -fsS "$engine/api/v1/state" >/dev/null 2>&1 && break; sleep 0.2; done
  curl -fsS "$engine/api/v1/state" >/dev/null || { log "Symphony did not start:"; tail -50 "$work/logs/engine.log" >&2; exit 1; }
  log "Symphony up at $engine"
}

# Every socket the cloudflared Symphony runs holds is on loopback: TUNNEL_EDGE kept its tunnel
# connections off Cloudflare. Fails naming any other peer. Its one lookup of Cloudflare's feature
# TXT record (cfd-features.argotunnel.com) goes through the system resolver (127.0.0.53), which
# asks public DNS: a DNS query, no connection to Cloudflare.
off_cloudflare() {
  pgrep -f 'cloudflared tunnel' >/dev/null || { log "no cloudflared runs"; exit 1; }
  peers="$(sudo ss -Htunap | grep '"cloudflared"' | awk '{print $6}' | grep -v -E '^(127\.[0-9.]+|\[::1\]|\[::ffff:127\.0\.0\.1\]|\*|0\.0\.0\.0|\[::\]):' || true)"
  [ -z "$peers" ] || { log "cloudflared reached beyond this machine: $peers"; exit 1; }
  log "cloudflared holds loopback sockets only"
}

# The host agent, as root, on /etc/symphony-agent, as a systemd service: what cloud-init makes of it.
start_agent() {
  for _ in $(seq 50); do systemctl is-active --quiet symphony-agent-e2e || break; sleep 0.2; done
  sudo systemd-run --quiet --collect --unit=symphony-agent-e2e \
    sh -c 'exec /usr/local/bin/symphony-agent -config-dir /etc/symphony-agent -max-slots 1 >>/var/log/symphony-agent.log 2>&1'
  systemctl show -p MainPID --value symphony-agent-e2e >"$work/agent.pid"
}

# Stops the host's agent and serves a second build of it, the same source stamped with another
# version (so its bytes and SHA-256 differ), from the folder Symphony serves /agent/binary/<arch> from.
# Prints the version the host reports once it runs it.
serve_next_agent() {
  arch="$(dpkg --print-architecture)" version="e2e-next"
  (cd "$repo/host_agent" && CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build -trimpath \
    -ldflags "-s -w -X main.version=$version" -o "$work/symphony-agent-next" ./cmd/symphony-agent) \
    >"$work/logs/host-agent-next-build.log" 2>&1 || { log "the second agent build did not build:"; tail -20 "$work/logs/host-agent-next-build.log" >&2; exit 1; }
  sudo systemctl stop symphony-agent-e2e
  served="$(echo "$release"/lib/symphony_elixir-*/priv/host_agent)"
  [ -d "$served" ] || { log "no folder serves the agent builds in $release"; exit 1; }
  cp "$work/symphony-agent-next" "$served/symphony-agent-linux-$arch.next"
  mv "$served/symphony-agent-linux-$arch.next" "$served/symphony-agent-linux-$arch"
  printf '%s' "$version"
}

# Starts the stopped agent on its old build: it reports it, Symphony sends agent.update, the agent
# installs the served build and exits (no supervisor restarts the e2e unit), and it is started again
# on the new build. Fails unless the host then reports `version`, the served build's.
agent_takes_update() {
  version="$1"
  start_agent
  for _ in $(seq 120); do systemctl is-active --quiet symphony-agent-e2e || break; sleep 1; done
  ! systemctl is-active --quiet symphony-agent-e2e \
    || { log "STAGE FAILED: the agent did not take the update"; sudo tail -50 /var/log/symphony-agent.log >&2; exit 1; }
  start_agent
  for _ in $(seq 120); do
    curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e --arg v "$version" '[.. | objects | select(.agent_version? == $v)] | length > 0' >/dev/null 2>&1 && break
    sleep 1
  done
  curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e --arg v "$version" '[.. | objects | select(.agent_version? == $v)] | length > 0' >/dev/null \
    || { log "STAGE FAILED: the host reports the served agent build"; sudo tail -50 /var/log/symphony-agent.log >&2; exit 1; }
  log "stage passed: the host reports the served agent build"
}

# A person's command on the host, through the packaged CLI, as they run it.
host_ssh() { SYMPHONY_CONTROL_URL="$engine" SYMPHONY_CONTROL_TOKEN="$(cat "$work/state/control_token")" "$release/bin/symphony-app" host ssh "$@"; }

# Commands on the host through the real CLI, Symphony and agent: the streams byte for byte, the exit
# status, two at once, the time limit on the whole process group, with the agent dead too, Ctrl-C, and
# none without the token.
host_commands() {
  log "stage: commands on the host"
  began="$(date +%s)"
  failed() { log "STAGE FAILED: commands on the host: $1"; cat "$work/logs/host-command.err" >&2 || true; sudo tail -20 /var/log/symphony-agent.log >&2; exit 1; }
  errors="$work/logs/host-command.err"
  # The stream connects beside the first report.
  for _ in $(seq 30); do host_ssh "$host" -- true </dev/null >/dev/null 2>"$errors" && break; sleep 1; done
  echo "from stdin" >"$work/stdin"
  status=0
  out="$(host_ssh "$host" -- 'id -u; cat; echo "to stderr" >&2; exit 7' <"$work/stdin" 2>"$errors")" || status=$?
  [ "$status" = 7 ] && [ "$out" = "0
from stdin" ] && [ "$(cat "$errors")" = "to stderr" ] || failed "got status $status, output '$out'"

  head -c 20971520 /dev/urandom >"$work/input.bin"
  host_ssh "$host" -- 'cat > /run/e2e-input.bin; cat /run/e2e-input.bin; rm /run/e2e-input.bin' <"$work/input.bin" >"$work/output.bin" 2>"$errors" &
  large=$!
  [ "$(host_ssh "$host" -- 'echo beside it' </dev/null 2>/dev/null)" = "beside it" ] || failed "a second command beside a large one"
  wait "$large" && cmp "$work/input.bin" "$work/output.bin" || failed "20 MB did not come back as they went"

  status=0
  host_ssh "$host" --timeout 3s -- 'sleep 4242 & echo started; wait' </dev/null >"$work/output.bin" 2>"$errors" || status=$?
  [ "$status" = 124 ] && [ "$(cat "$work/output.bin")" = started ] && grep -q "stopped at its time limit of 3s" "$errors" || failed "the time limit: status $status"
  ! pgrep -fx 'sleep 4242' >/dev/null || failed "the time limit left a process"

  # In a session of its own, as a terminal's foreground group: a shell's background job ignores Ctrl-C.
  SYMPHONY_CONTROL_URL="$engine" SYMPHONY_CONTROL_TOKEN="$(cat "$work/state/control_token")" python3 -I -c '
import os, signal, sys
os.setsid()
signal.signal(signal.SIGINT, signal.SIG_DFL)
open(sys.argv[1], "w").write(str(os.getpid()))
os.execv(sys.argv[2], sys.argv[2:])' "$work/host-command.pid" "$release/bin/symphony-app" host ssh "$host" -- 'sleep 4343' </dev/null >/dev/null 2>"$errors" &
  interrupted=$!
  for _ in $(seq 60); do pgrep -fx 'sleep 4343' >/dev/null && break; sleep 0.5; done
  pgrep -fx 'sleep 4343' >/dev/null || failed "the command to interrupt never ran"
  # In under 10 s: a CLI that only went away has its command stopped after 15 s.
  kill -s INT -- "-$(cat "$work/host-command.pid")"
  for _ in $(seq 18); do pgrep -fx 'sleep 4343' >/dev/null || break; sleep 0.5; done
  ! pgrep -fx 'sleep 4343' >/dev/null || failed "Ctrl-C left the command running"
  status=0
  wait "$interrupted" || status=$?
  [ "$status" = 130 ] || failed "Ctrl-C: status $status"
  rm -f "$work/host-command.pid"

  # What a command left running outlives the agent: it is in a scope of its own. One still running when
  # the agent is killed ends at its limit (10 s, and 10 s the agent had for it) with no agent there.
  host_ssh "$host" -- 'nohup sleep 4444 >/dev/null 2>&1 &' </dev/null 2>"$errors" || failed "a command that leaves a process"
  left="$(pgrep -fx 'sleep 4444')" || failed "what a command left running is gone"
  grep -q symphony-host-command "/proc/$left/cgroup" || failed "a command ran in the agent's service: $(cat "/proc/$left/cgroup")"
  host_ssh "$host" --timeout 10s -- 'sleep 4545' </dev/null >/dev/null 2>&1 &
  for _ in $(seq 60); do pgrep -fx 'sleep 4545' >/dev/null && break; sleep 0.1; done
  sudo kill -9 "$(cat "$work/agent.pid")"
  sleep 1
  pgrep -fx 'sleep 4545' >/dev/null || failed "the command to bound did not run on without its agent"
  for _ in $(seq 60); do pgrep -fx 'sleep 4545' >/dev/null || break; sleep 0.5; done
  ! pgrep -fx 'sleep 4545' >/dev/null || failed "a command went on past its limit with the agent dead"
  ! systemctl is-active --quiet symphony-agent-e2e || failed "the agent came back by itself: the limit was not proven without it"
  start_agent
  for _ in $(seq 30); do host_ssh "$host" -- true </dev/null >/dev/null 2>"$errors" && break; sleep 1; done
  [ "$(host_ssh "$host" -- "kill -0 $left && kill $left && echo it runs" </dev/null 2>"$errors")" = "it runs" ] || failed "the agent's end ended what a command left running"

  refused="$(curl -sS -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' "$engine/api/v1/control/infrastructure/hosts/ssh_sessions" \
    -d "{\"host\":\"$host\",\"command\":\"touch /run/e2e-no-token\",\"person\":\"nobody\"}")"
  [ "$refused" = 401 ] && [ ! -e /run/e2e-no-token ] || failed "a command without the control token: $refused"
  control GET infrastructure/hosts/ssh_sessions | jq -e 'any(.sessions[]; .exit_status == 7 and (.command | startswith("id -u"))) and any(.sessions[]; .exit_status == 124 and (.cause | test("time limit")))' >/dev/null \
    || failed "the ledger"
  ! sudo grep -q "from stdin" /var/log/symphony-agent.log "$work/logs/engine.log" || failed "a command's input is in a log"
  # systemd logs every scope: by its session, never by the command's text.
  sudo journalctl --no-pager --output=cat --since="@$began" >"$work/journal"
  grep -q "Symphony host command ssh_" "$work/journal" || failed "the journal has no scope of a command"
  ! grep -q -e 'to stderr' -e 'sleep 4[2-5]' "$work/journal" || failed "a command's text is in the journal"
  rm -f "$work/journal"
  log "stage passed: commands on the host"
}

# A person's shell on the host through the real CLI, Symphony and agent (`vm shell`): a login shell as
# root in a terminal sized as the person's, on a connection of its own, never the command channel; what
# is typed goes in, what it prints comes back, its exit status is the CLI's and the session's on the
# ledger.
vm_shell() {
  log "stage: a shell on the host"
  failed() { log "STAGE FAILED: a shell on the host: $1"; cat "$work/logs/vm-shell.out" >&2 || true; sudo tail -20 /var/log/symphony-agent.log >&2; exit 1; }
  host="$(curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -r '[.hosts[] | select(.last_report.vm_sessions? == true) | .id] | first')"
  [ -n "$host" ] && [ "$host" != null ] || failed "no host's agent takes live sessions"
  status=0
  # script gives the CLI the terminal a person has, 101 columns by 33 rows.
  printf 'stty size; id -u; exit 5\n' | SYMPHONY_CONTROL_URL="$engine" SYMPHONY_CONTROL_TOKEN="$(cat "$work/state/control_token")" \
    script -qec "stty cols 101 rows 33; '$release/bin/symphony-app' vm shell '$host'" /dev/null >"$work/logs/vm-shell.out" 2>&1 || status=$?
  [ "$status" = 5 ] || failed "the shell's exit status came back as $status"
  # The shell's prompt may end its bracketed paste on the same line: the size ends it.
  tr -d '\r' <"$work/logs/vm-shell.out" | grep -q '33 101$' || failed "the shell's terminal is not sized as the person's"
  tr -d '\r' <"$work/logs/vm-shell.out" | grep -qx '0' || failed "the shell is not root's"
  control GET infrastructure/hosts/ssh_sessions | jq -e '.sessions[0] | .command == "shell" and .exit_status == 5' >/dev/null || failed "the ledger"
  log "stage passed: a shell on the host"
}

# What lives on the host beside its runs: a volume made by hand is in the agent's report, as what a
# recreate would erase, and a ticket's sandbox never is (checked again with one running).
host_contents() {
  log "stage: what lives on the host"
  sudo docker volume create e2e-by-hand >/dev/null
  held='[.hosts[].last_report.contents? // empty | .projects[]?.name]'
  for _ in $(seq 60); do curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e "$held | index(\"e2e-by-hand\") != null" >/dev/null && break; sleep 1; done
  curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e "($held | index(\"e2e-by-hand\") != null) and ($held | all(startswith(\"symphony-sbx-\") | not))" >/dev/null \
    || { log "STAGE FAILED: what lives on the host"; curl -fsS "$engine/api/v1/infrastructure/hosts" | jq '[.hosts[].last_report.contents?]' >&2; exit 1; }
  log "stage passed: what lives on the host"
}

# The web QA adapter of this tree where the docker driver's cache holds it (AdapterRoot,
# /var/cache/symphony-adapters/<adapter>-<tree>), packed as the release packs it: a coding run of the
# fixture's web product finds it cached at its start ("Get the UI adapter"), and its sandbox reads its
# headless Chromium at /opt/symphony/adapters.
web_adapter_cache() {
  web_tree="$(git -C "$repo" rev-parse HEAD:adapters/web-playwright)"
  web_folder="/var/cache/symphony-adapters/web-playwright-$web_tree"
  web_tarball="$(mise exec node@22 -- "$repo/scripts/build-adapter.sh" web-playwright "linux-$(dpkg --print-architecture)" "$work/adapter-dist" 2>"$work/logs/build-adapter.log")" \
    || { log "packing the web adapter failed:"; tail -50 "$work/logs/build-adapter.log" >&2; exit 1; }
  echo "$web_folder" >"$work/web-adapter-folder"
  sudo rm -rf "$web_folder"
  sudo mkdir -p "$web_folder"
  sudo tar --no-same-owner -xzf "$web_tarball" -C "$web_folder"
  sudo chmod -R a+rX,go-w "$web_folder"
}

teardown() {
  work="$1"
  mkdir -p "$work/logs"
  # A run a failed stage left under way is cancelled first, while Symphony and the agent are still
  # up: its sandbox goes as a cancelled ticket's does, so a failed job leaves none behind either.
  if [ -f "$work/ticket" ] && [ -f "$work/state/control_token" ] && [ -n "$(sandboxes_left)" ]; then
    curl -fsS -X POST -H "Authorization: Bearer $(cat "$work/state/control_token")" -H 'content-type: application/json' \
      "http://127.0.0.1:${E2E_ENGINE_PORT:-4777}/api/v1/control/cancel" -d "{\"issue_identifier\":\"$(cat "$work/ticket")\"}" >/dev/null 2>&1 || true
    for other in "$work/second-ticket" "$work/third-ticket"; do
      [ -f "$other" ] || continue
      curl -fsS -X POST -H "Authorization: Bearer $(cat "$work/state/control_token")" -H 'content-type: application/json' \
        "http://127.0.0.1:${E2E_ENGINE_PORT:-4777}/api/v1/control/cancel" -d "{\"issue_identifier\":\"$(cat "$other")\"}" >/dev/null 2>&1 || true
    done
    for _ in $(seq 60); do [ -z "$(sandboxes_left)" ] && break; sleep 2; done
  fi
  if [ -f "$work/agent.pid" ]; then sudo kill "$(cat "$work/agent.pid")" 2>/dev/null || true; fi
  [ -f "$work/web-adapter-folder" ] && sudo rm -rf "$(cat "$work/web-adapter-folder")"
  if [ -f "$work/cloudflare.pid" ]; then sudo kill "$(cat "$work/cloudflare.pid")" 2>/dev/null || true; fi
  sudo pkill -f 'cloudflared tunnel' 2>/dev/null || true
  sudo sed -i '/e2e\.test/d' /etc/hosts 2>/dev/null || true
  # Symphony's network monitor stops with it: seen while Symphony runs (so the check can see it; the
  # monitor runs as /usr/sbin/ip), gone once it stopped.
  engine_ran=no monitors_before=0
  if [ -f "$work/engine.pid" ] && kill -0 "$(cat "$work/engine.pid")" 2>/dev/null; then
    engine_ran=yes monitors_before="$(pgrep -f 'ip monitor address route' | wc -l)"
  fi
  for pid_file in "$work"/*.pid; do
    [ -f "$pid_file" ] && kill "$(cat "$pid_file")" 2>/dev/null || true
  done
  if [ -f "$work/engine.pid" ]; then
    for _ in $(seq 150); do kill -0 "$(cat "$work/engine.pid")" 2>/dev/null || break; sleep 0.2; done
  fi
  monitors="$(pgrep -a -f 'ip monitor address route' || true)"
  sudo cp /var/log/symphony-agent.log "$work/logs/" 2>/dev/null || true
  github_jobs_teardown
  move_teardown
  deploys_teardown
  sudo docker volume rm e2e-by-hand >/dev/null 2>&1 || true
  left="$(sandboxes_left)"
  sudo rm -rf /etc/symphony-agent /var/lib/symphony-agent
  if [ -n "$left" ]; then
    log "sandbox leftovers after the run:"; echo "$left" >&2; exit 1
  fi
  if [ "$engine_ran" = yes ] && [ "$monitors_before" != 1 ]; then
    log "$monitors_before network monitors ran with Symphony, not its one"; exit 1
  fi
  if [ -n "$monitors" ]; then
    log "network monitors left after Symphony stopped:"; echo "$monitors" >&2; exit 1
  fi
  log "teardown clean: no sandbox container, network, volume or network monitor left"
}

# The run image of this tree, which the host finds here: the one published for its folder's tree when there is one
# (run-image.yml), or built here, as for a change of images/run that is not published yet.
run_image() {
  image="ghcr.io/tonypine/symphony-run:$(git -C "$repo" rev-parse HEAD:images/run)"
  {
    sudo docker image inspect "$image" >/dev/null 2>&1 && return
    docker pull --quiet "$image" && return
    base="$("$repo/scripts/base-image.sh" pull debian "linux/$(dpkg --print-architecture)")" \
      && sudo docker build -t "$image" --build-arg "BASE=$base" --build-arg "TARGETARCH=$(dpkg --print-architecture)" "$repo/images/run"
  } >"$work/logs/run-image-build.log" 2>&1
}

# The image the agent builds a GitHub job's container from is over 1 GB: it is here before the job is. The agent pulls
# it when this did not.
github_runner_image() {
  docker pull --quiet "$(sed -n 's/^FROM //p' "$repo/host_agent/internal/githubrunner/Dockerfile")" >"$work/logs/github-runner-image.log" 2>&1 || true
}

# Whether this run is to do $1: one part of the scenario, or all of it, one after the other, with no --part.
takes() { [ -z "$part" ] || [ "$part" = "$1" ]; }

run() {
  work="$1"
  mkdir -p "$work/logs" "$work/state" "$work/bin" "$work/origins" "$work/workspaces"

  # 1. The release, with the host agents and this tree's runner (release.yml builds them the same way). What the
  # tickets alone need, and their images, is built beside it.
  if takes tickets; then
    run_image & run_image_pid=$!
  fi
  if takes site; then github_runner_image & fi
  if [ -z "${E2E_RELEASE:-}" ]; then
    # The runner's own build is in a container, from the tree git holds: it shares no folder with the release's.
    if takes tickets; then
      "$repo/scripts/build-runner.sh" "linux-$(dpkg --print-architecture)" "$work/runner-dist" >"$work/logs/build-runner.log" 2>&1 & runner_pid=$!
    fi
    (cd "$repo" && MIX_ENV=prod make release >"$work/logs/release-build.log" 2>&1) \
      || { log "the release did not build:"; tail -40 "$work/logs/release-build.log" >&2; exit 1; }
    log "the release is built"
    if takes tickets; then
      wait "$runner_pid" || { log "the runner did not build:"; tail -20 "$work/logs/build-runner.log" >&2; exit 1; }
      log "the runner is built"
    fi
    release="$repo/_build/prod/rel/symphony"
    runners="$(echo "$release"/lib/symphony_elixir-*/priv)/runner"
    mkdir -p "$runners"
    if takes tickets; then cp "$work"/runner-dist/symphony-runner-*.tar.gz "$runners/"; fi
  else
    release="$E2E_RELEASE"
  fi

  # 2. The edges. The fixture repository: a bare origin, and Symphony's checkout of it.
  # The bare origin sits where Symphony's clone URL for e2e/greet points (managed_clone_url_base,
  # set below), so the clone's origin is the URL Symphony expects and pushes go to it.
  bare="$work/origins/$owner_repo.git"
  mkdir -p "$(dirname "$bare")"
  git init -q --bare -b main "$bare"
  git clone -q "$bare" "$work/checkout"
  cp -R "$repo/test/fixtures/remote_run_e2e/repo/." "$work/checkout/"
  printf -- '---\n---\nThe remote-run end-to-end test'"'"'s fixture repository.\n' >"$work/checkout/WORKFLOW.md"
  # The fixture's page test: its @playwright/test installed here with no browser (the coding run uses
  # the web QA adapter's Chromium), and committed to the scenario's origin only, since the sandbox
  # gets what the origin holds through Symphony's git endpoint. Never committed to Symphony's repository.
  if takes tickets; then
    (cd "$work/checkout" && PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1 mise exec node@22 -- npm ci --no-audit --no-fund >"$work/logs/fixture-npm.log" 2>&1) \
      || { log "installing the fixture's page test failed:"; tail -30 "$work/logs/fixture-npm.log" >&2; exit 1; }
    web_adapter_cache
    git -C "$work/checkout" add -f node_modules
  fi
  git -C "$work/checkout" add -A
  git -C "$work/checkout" -c user.name=e2e -c user.email=e2e@example.test commit -qm "chore: the fixture repository"
  git -C "$work/checkout" push -q origin HEAD:main
  # Symphony's own clone of it (`workspace.source`), made here from the bare origin, so it never
  # clones from github.com; it fetches the clone's origin before each dispatch.
  mkdir -p "$work/clones/e2e"
  git clone -q --no-checkout "file://$bare" "$work/clones/$owner_repo"

  shop_repository

  python3 -B "$repo/test/support/stubs/github.py" --repo "$owner_repo=$bare" --port 0 \
    --log "$work/logs/github-requests.jsonl" >"$work/logs/github.log" 2>&1 &
  echo $! >"$work/github.pid"
  gh_url="$(wait_line "$work/logs/github.log" 's/^github stub on \(http[^ ]*\).*/\1/p' "$(cat "$work/github.pid")")"
  cp "$repo/test/support/stubs/fake-gh" "$work/bin/gh"

  if takes tickets; then
    wait "$run_image_pid" || { log "the run image did not build:"; tail -20 "$work/logs/run-image-build.log" >&2; exit 1; }
    log "the run image is here"
  fi

  # 3. A headless Symphony.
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
  - key: shop
    prefix: SH
    workflow: WORKFLOW.md
    route:
      team: SHOP
    workspace:
      source: e2e/shop
workspaces:
  root: $work/workspaces
  clones_root: $work/clones
# A QA pass starts once the watcher read the ticket's pull request, ready for review and with no check failed. No
# pull request is merged: the scenario ends at the verdict.
pull_requests:
  enabled: true
  poll_interval_ms: 2000
  auto_merge: false
  checks:
    enabled: true
github:
  open_pull_requests_as_draft: false
execution:
  harnesses:
    claude:
      command: claude --dangerously-skip-permissions --verbose
      small_model:
        anthropic: claude-haiku-4-5
phases:
  qa:
    stepped: true
runs:
  default:
    harness: claude
    provider: anthropic
    model: claude-opus-5-5
YAML
  port="${E2E_ENGINE_PORT:-4777}"
  engine="http://127.0.0.1:$port"
  hosts_port="${E2E_HOSTS_PORT:-$(free_port)}"
  cloudflare="http://127.0.0.1:${E2E_CLOUDFLARE_PORT:-4780}"
  start_engine

  # The model, over TLS on this machine's address, under a certificate Symphony's own authority
  # signs (the sandboxes trust it), named as Anthropic's endpoint.
  address="$(ip -4 route get 1.1.1.1 | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
  tls="$work/state/hosts-tls"
  openssl req -new -nodes -newkey ec -pkeyopt ec_paramgen_curve:P-256 -subj "/CN=$address" \
    -keyout "$work/model-key.pem" -out "$work/model.csr" 2>/dev/null
  printf 'subjectAltName=IP:%s\nextendedKeyUsage=serverAuth\n' "$address" >"$work/model.ext"
  openssl x509 -req -in "$work/model.csr" -CA "$tls/ca.pem" -CAkey "$tls/ca-key.pem" -CAcreateserial \
    -days 2 -extfile "$work/model.ext" -out "$work/model.pem" 2>/dev/null
  mkdir -p "$work/signals"
  python3 -I "$repo/scripts/ci/host-e2e/scripted_model.py" --script "$repo/scripts/ci/host-e2e/linux-run.json" \
    --script-for "Run the greeting's tests and hold them=$repo/scripts/ci/host-e2e/linux-run-tests-slow.json" \
    --script-for "Run the greeting's tests beside them=$repo/scripts/ci/host-e2e/linux-run-tests.json" \
    --script-for "Run the greeting's tests on the place a stop gave back=$repo/scripts/ci/host-e2e/linux-run-tests.json" \
    --script-for "$qa_lead=$repo/scripts/ci/host-e2e/linux-qa-lead.json" \
    --script-for "$qa_walk=$repo/scripts/ci/host-e2e/linux-qa-walk.json" \
    --signals "$work/signals" --log "$work/logs/model-requests.jsonl" --host "$address" --tls-cert "$work/model.pem" --tls-key "$work/model-key.pem" \
    >"$work/logs/model.log" 2>&1 &
  echo $! >"$work/model.pid"
  model_url="$(wait_line "$work/logs/model.log" 's/^scripted model listening on //p' "$(cat "$work/model.pid")")"
  control POST providers/anthropic/base_url -d "{\"base_url\":\"$model_url\"}" >/dev/null
  control POST infrastructure/image_pull_credential \
    -d "{\"username\":\"${E2E_REGISTRY_USER:-e2e}\",\"token\":\"${E2E_REGISTRY_TOKEN:-unused}\"}" >/dev/null
  log "model at $model_url"

  # 4. The host: this machine, enrolled against the local Symphony at its own HTTPS listener.
  enrolment="$(control POST infrastructure/hosts/enrolment_tokens -d '{"owner_id":"pac_owned"}')"
  agent_url="$(printf "%s" "$enrolment" | jq -r .agent_url)"
  case "$agent_url" in https://*) ;; *) log "the enrolment names no https address: $enrolment"; exit 1 ;; esac
  sudo mkdir -p /etc/symphony-agent
  printf '%s' "$(printf "%s" "$enrolment" | jq -r .token)" | sudo tee /etc/symphony-agent/enrolment-token >/dev/null
  sudo chmod 600 /etc/symphony-agent/enrolment-token
  printf '%s' "$agent_url" | sudo tee /etc/symphony-agent/url >/dev/null
  printf "%s" "$enrolment" | jq -er .ca_pem | sudo tee /etc/symphony-agent/ca.pem >/dev/null
  log "agent channel at $agent_url"
  # Each step before the enrolment has its own limit and says it began: one that stalls names itself.
  curl -fsS --max-time 120 --cacert /etc/symphony-agent/ca.pem -o "$work/symphony-agent" "$agent_url/binary/$(dpkg --print-architecture)" \
    || { log "the agent's program did not come from $agent_url in 120 s"; exit 1; }
  log "agent program fetched"
  sudo install -m 0755 "$work/symphony-agent" /usr/local/bin/symphony-agent
  # The set-up of a new VM leaves it with no machine id, for the copy's sake; this machine goes on, and keeps its own.
  machine_id="$(cat /etc/machine-id)"
  # Sysbox's package restarts Docker and wants no container running, as in a new VM: not on this machine.
  # What still runs just before the limit is written down.
  { sleep 590 >/dev/null 2>&1; log "the host's set-up still runs after 590 s:"; ps -eo pid,ppid,etimes,stat,args --sort=etimes | grep -E "symphony-agent|apt|dpkg|systemctl|docker|needrestart" | cut -c1-200; sudo tail -n 5 /var/log/apt/term.log /var/log/dpkg.log; } >&2 &
  setup_watch=$!
  # Every update of Ubuntu's takes most of the set-up, and its mirrors may stall: one part installs them, and the others'
  # machine is one that has them (linuxsetup.go's installUpdatesOnce).
  takes tickets || {
    sudo systemctl mask --now apt-daily.timer apt-daily-upgrade.timer
    sudo touch /etc/apt/apt.conf.d/99-symphony-no-automatic-updates
  }
  setup_status=0
  sudo timeout 600 /usr/local/bin/symphony-agent set-up -without-sysbox || setup_status=$?
  kill "$setup_watch" 2>/dev/null || true
  [ "$setup_status" = 0 ] || { log "the host's set-up did not end well in 600 s (exit $setup_status)"; exit 1; }
  log "host set up"
  [ ! -s /etc/machine-id ] || { log "the set-up left a machine id"; exit 1; }
  printf '%s\n' "$machine_id" | sudo tee /etc/machine-id >/dev/null
  start_agent
  for _ in $(seq 120); do
    curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e '[.. | objects | select(.capacity? != null)] | length > 0' >/dev/null 2>&1 && break
    sleep 1
  done
  curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e '[.. | objects | select(.capacity? != null)] | length > 0' >/dev/null \
    || { log "the host did not enrol:"; sudo tail -50 /var/log/symphony-agent.log >&2; exit 1; }
  log "host enrolled"
  for _ in $(seq 120); do
    curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e '[.. | objects | select(.vm_check?.state == "passed")] | length > 0' >/dev/null 2>&1 && break
    sleep 1
  done
  curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e '[.. | objects | select(.vm_check?.state == "passed")] | length > 0' >/dev/null \
    || { log "STAGE FAILED: the new VM's checks"; sudo tail -50 /var/log/symphony-agent.log >&2; exit 1; }
  log "stage passed: the new VM's checks"
  host="$(curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -r '[.hosts[] | select(.last_report.capacity? != null) | .id] | first')"
  served_agent="$work/symphony-agent"
  if takes tickets; then tickets_part; fi
  if takes site; then
    # The restart of Symphony in the switch of its address is between the two.
    github_job_runs_and_breaks
    cloudflare_stand_in
    switch_address
    github_job_runs_again
    deploys
  fi
  if takes environments; then
    if [ "$part" = environments ]; then
      cloudflare_stand_in
      address_up two
      deployed_site
    fi
    second_environment
    second_host
    move_files
    second_environment_removed
    what_held
    move_site
  fi
}

# 5. What a person and the tickets do on the host.
tickets_part() {
  host_commands
  vm_shell
  host_contents

  # The ticket, stage by stage. Symphony serves another agent build than the host runs, as right
  # after an app update: the agent is stopped first, so no update can go before the ticket is filed
  # (well inside the 180 s after which a silent host takes no run).
  next_build="$(serve_next_agent)"
  served_agent="$work/symphony-agent-next"
  ticket="$(control POST tickets -d "{\"repo\":\"$repo_key\",\"title\":\"Mark the greeting as changed\",\"ask\":\"Add a comment to greet.sh saying the scripted agent changed it.$qa_walkthrough\",\"priority\":\"urgent\"}" | jq -r .issue_identifier)"
  printf '%s' "$ticket" >"$work/ticket"
  log "filed $ticket"
  stage "held while the host's agent is behind: Host updating" \
    '(.[0] | [.. | strings] | any(. == "Host updating")) and ([.. | objects | select(.type? == "run.dispatched")] | length == 0)'
  agent_takes_update "$next_build"
  stage "dispatched to the host" '[.. | objects | .host_id? // empty] | length > 0'
  stage "setup steps" '[.. | objects | select(.type? == "run.prepared")] | length > 0'
  stage "its question to the Director" '[.. | objects | select(.type? == "question.asked")] | length > 0'
  # Refused by the deny rule for the path (the tool result says a permission denied it), not by any
  # other error, and the file is not in the run's workspace.
  requests="python3 -I $repo/scripts/ci/host-e2e/model_requests.py"
  $requests clean "$work/logs/model-requests.jsonl" \
    || { log "STAGE FAILED: the scripted model failed a request (a path of its reply that no request named)"; exit 1; }
  $requests refused "$work/logs/model-requests.jsonl" 1 \
    || { log "STAGE FAILED: the protected edit refused (the Write of .github/workflows/greet.yml was not denied by its permission rule)"; exit 1; }
  host_contents
  sandbox="$(sudo docker ps --filter label=symphony.ticket --format '{{.Names}}' | head -1)"
  cwd="$(jq -r 'select(.reply == 1) | .cwd // empty' "$work/logs/model-requests.jsonl" | head -1)"
  [ -n "$sandbox" ] && [ -n "$cwd" ] && ! sudo docker exec "$sandbox" test -e "$cwd/.github/workflows/greet.yml" \
    || { log "STAGE FAILED: the protected edit refused (.github/workflows/greet.yml is in the workspace, or no sandbox or working directory to look in)"; exit 1; }
  log "stage passed: the protected edit refused"
  # The host's package cache answers in the sandbox, at the address the sandbox names, for the registry of its Node.
  sudo docker exec "$sandbox" sh -c 'curl -fsS -m 10 -o /dev/null "$SYMPHONY_PACKAGE_CACHE/npm/"' \
    || { log "STAGE FAILED: the package cache answers in the sandbox"; exit 1; }
  log "stage passed: the package cache answers in the sandbox"
  stage "the step paused on its question" \
    '[.. | objects | select(.type? == "step.completed" and .payload.step_id? == "code" and .payload.outcome? == "paused")] | length > 0'
  question_id="$(ticket_events | jq -r '[.. | objects | select(.type? == "question.asked") | .payload.question_id] | first')"
  decide() {
    control POST decide -d "{\"issue_identifier\":\"$ticket\",\"question_id\":\"$question_id\",\"picks\":[{\"question_id\":\"$question_id\",\"question\":\"May this ticket add a CI workflow that runs the greeting test?\",\"answer\":\"Allow the workflow file\"$1}]}" >/dev/null \
      || { log "STAGE FAILED: the Director's answer was refused"; exit 1; }
  }
  decide ""
  # Undo's window is 10 s from the Decide: the answer is taken back as soon as the run took it
  # (polled at 0.2 s, not a stage's 2 s), and given again in other words. The model holds the
  # resumed turn's Write until the changed answer is delivered.
  log "stage: the run took the answer"
  took="[.. | objects | select(.type? == \"question.answer_delivered\" and .payload.delivery_id? == \"$question_id\")] | length > 0"
  # Polled for 8 s at most: Undo's window closes 10 s after the Decide, so a later take fails here, by name.
  deadline=$(($(date +%s) + 8))
  while [ "$(date +%s)" -lt "$deadline" ]; do ticket_events | jq -e "$took" >/dev/null 2>&1 && break; sleep 0.2; done
  ticket_events | jq -e "$took" >/dev/null 2>&1 || { log "STAGE FAILED: the run took the answer"; ticket_events >&2; exit 1; }
  log "stage passed: the run took the answer"
  control POST undo -d "{\"issue_identifier\":\"$ticket\"}" >/dev/null \
    || { log "STAGE FAILED: Undo of the answer within its window"; ticket_events >&2; exit 1; }
  decide ',"text":"Allow it, and name the job greet."'
  log "stage: the host agent delivered the changed answer to the runner"
  for _ in $(seq "$stage_timeout"); do sudo grep -q "answer $question_id:1 delivered to run" /var/log/symphony-agent.log && break; sleep 1; done
  sudo grep -q "answer $question_id:1 delivered to run" /var/log/symphony-agent.log \
    || { log "STAGE FAILED: the host agent delivered the changed answer to the runner"; sudo tail -50 /var/log/symphony-agent.log >&2; exit 1; }
  touch "$work/signals/answer-changed"
  stage "agent turn" '[.. | objects | select(.type? == "step.completed" and .payload.step_id? == "code" and .payload.outcome? == "passed")] | length > 0'
  # The scripted agent's shell ran its own python3 first (reply 4's command, which commits nothing without
  # it). The fixture's test calls python3 too, which its manifest does not declare and the PATH of what
  # Symphony runs does not have: run_tests installed it through the host (the version .python-version pins) and ran the test again.
  stage "python installed for run_tests" '[.. | objects | select(.type? == "runtime.added" and .payload.runtime? == "python@3.12")] | length > 0'
  # The resumed Write, with the grant the answer gave, landed (no tool error); and the happy path has
  # no tool error: run_tests (reply 5) answered without one.
  $requests landed "$work/logs/model-requests.jsonl" 4 \
    || { log "STAGE FAILED: the resumed Write answered with a tool error"; exit 1; }
  $requests landed "$work/logs/model-requests.jsonl" 6 \
    || { log "STAGE FAILED: run_tests answered with a tool error"; exit 1; }
  # The page test (reply 6) ran through run_tests in the web QA adapter's Chromium, which the host had
  # in its cache and the runner named with PLAYWRIGHT_BROWSERS_PATH: the sandbox downloads no browser.
  $requests landed "$work/logs/model-requests.jsonl" 7 \
    || { log "STAGE FAILED: run_tests of the page test answered with a tool error"; exit 1; }
  stage "the page test passed in the web adapter's Chromium" \
    '[.. | objects | select(.type? == "tests.ran" and ((.payload.files? // []) | index("e2e/page.spec.mjs")) != null and .payload.failed? == 0 and (.payload.passed? // 0) > 0)] | length > 0'
  # Its second test read the database the manifest says the tests need: nobody asked for it, Symphony started it.
  stage "the tests' database started before them" \
    '[.. | objects | select(.type? == "service.started" and .payload.service? == "postgres" and .payload.by? == "manifest")] | length > 0'
  # The agent's Bash call starts with the manifest's test command, plain, from a login bash and sh (whose
  # profile puts the system's folders first again) and through mise: each refused, and told on the ticket.
  stage "the agent's test command refused in each of its shells" \
    '[.[-1].events[] | select(.type == "agent.event" and .payload.kind == "test_command_refused") | .payload.text] | sort == ["mise exec -- sh test/greet_test.sh"] + [range(3) | "sh test/greet_test.sh"]'
  stage "pushed" '[.. | objects | .head_sha? // .pushed_sha? // empty] | length > 0'
  stage "PR opened" '[.. | strings] | any(test("https://github.com/e2e/greet/pull/[0-9]+"))'
  stage "the next turn opened with the changed answer" \
    "[.. | objects | select(.type? == \"question.answer_corrected\" and .payload.delivery_id? == \"$question_id:1\")] | length > 0"
  stage "handoff passed" '[.. | objects | select(.type? == "step.completed" and .payload.step_id? == "handoff" and .payload.outcome? == "passed")] | length > 0'
  $requests clean "$work/logs/model-requests.jsonl" \
    || { log "the scripted model failed a request (a path of its reply that no request named)"; exit 1; }

  git --git-dir "$bare" show auto/GR-1:greet.sh | grep -q "changed by the scripted agent" \
    || { log "the origin's auto/GR-1 does not carry the agent's change"; exit 1; }
  git --git-dir "$bare" show auto/GR-1:.github/workflows/greet.yml | grep -q "sh test/greet_test.sh" \
    || { log "the origin's auto/GR-1 does not carry the protected file the Director's answer unlocked"; exit 1; }
  log "the ticket went from filed to an open pull request, run on the host"

  qa_pass

  # The ticket is cancelled: its sandbox (container, network, volume) goes, which teardown checks. One its QA pass
  # already took to Done is not, and its sandbox goes with that.
  [ "$(ticket_phase)" = Done ] || control POST cancel -d "{\"issue_identifier\":\"$ticket\"}" >/dev/null
  for _ in $(seq 120); do
    [ -z "$(sudo docker ps -a --filter label=symphony.ticket -q; sudo docker volume ls --filter label=symphony.ticket -q)" ] && break
    sleep 2
  done

  heavy_steps_take_turns
}

# What holds the Cloudflare stand-in's ports (the edge 443, DNS 15353, the tunnel edge 7844), and the
# processes: printed before the stand-in starts and when it did not, so a port taken names its holder.
stand_in_ports() {
  held="$(sudo ss -Hltnup 2>/dev/null | awk '$5 ~ /:(443|15353|7844)$/')"
  [ -n "$held" ] || { echo "--- nothing holds 443, 15353 or 7844"; return 0; }
  echo "--- what holds 443, 15353 or 7844"
  echo "$held"
  for pid in $(echo "$held" | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u); do
    sudo ps -o pid=,ppid=,user=,etime=,args= -p "$pid" || true
  done
}

# 6. Symphony's address through Cloudflare, every part of Cloudflare stood in (see the top).
cloudflare_stand_in() {
  # The edge's certificate, for every name of the zone, under Symphony's own authority, which the
  # agent and the outside check trust.
  openssl req -new -nodes -newkey ec -pkeyopt ec_paramgen_curve:P-256 -subj "/CN=e2e.test" \
    -keyout "$work/edge-key.pem" -out "$work/edge.csr" 2>/dev/null
  printf 'subjectAltName=DNS:*.e2e.test,DNS:e2e.test\nextendedKeyUsage=serverAuth\n' >"$work/edge.ext"
  openssl x509 -req -in "$work/edge.csr" -CA "$tls/ca.pem" -CAkey "$tls/ca-key.pem" -CAcreateserial \
    -days 2 -extfile "$work/edge.ext" -out "$work/edge.pem" 2>/dev/null
  # The stand-in binds its edge, DNS and tunnel edge before its API answers, waits up to 30s for a port
  # something else holds, and otherwise exits naming the port: its API answering means every listener is up.
  # Its edge binds this machine's address alone: GitHub's runner image keeps an outbound proxy on
  # 127.0.0.2:443 for the whole job, so an edge on every address could never bind.
  stand_in_ports >&2
  sudo sh -c "python3 -B '$repo/test/support/stubs/cloudflare.py' --zone e2e.test --address '$address' \
    --port '${E2E_CLOUDFLARE_PORT:-4780}' --dns-port 15353 --edge-port 443 --edge-cert '$work/edge.pem' \
    --edge-key '$work/edge-key.pem' --tunnel-edge 127.0.0.1:7844 --bind-wait 30 \
    --log '$work/logs/cloudflare-requests.jsonl' >'$work/logs/cloudflare.log' 2>&1 & echo \$! >'$work/cloudflare.pid'"
  # Stops waiting as soon as the stand-in exits: it does when a listener cannot bind within its 30s.
  for _ in $(seq 400); do
    curl -fsS "$cloudflare/_stub/state" >/dev/null 2>&1 && break
    sudo kill -0 "$(cat "$work/cloudflare.pid")" 2>/dev/null || break
    sleep 0.1
  done
  curl -fsS "$cloudflare/_stub/state" >/dev/null 2>&1 || { log "the Cloudflare stand-in did not start:"; cloudflare_diagnostics; exit 1; }
  printf '%s one.e2e.test two.e2e.test\n' "$address" | sudo tee -a /etc/hosts >/dev/null

  account="$(control POST infrastructure/provider_accounts \
    -d '{"kind":"domain","provider_id":"dpv_cloudflare","name":"e2e","credentials":{"api_token":"e2e-stand-in"},"require_accepted_check":true}' \
    | jq -r .account.id)"
  log "Cloudflare account $account"
}

# Symphony at $1.e2e.test, from outside.
address_up() {
  control POST infrastructure/address -d "{\"via\":\"cloudflare\",\"account_id\":\"$account\",\"zone\":\"e2e.test\",\"subdomain\":\"$1\"}" >/dev/null
  address_stage "$1.e2e.test up, checked from outside" ".[0].active.hostname == \"$1.e2e.test\" and .[0].active.checks.reachable == true"
}

switch_address() {
  address_up one
  address_stage "cloudflared dialled the stand-in edge, not Cloudflare" '.[1].dialled == true'
  off_cloudflare

  # The host as one enrolled while one.e2e.test was the address: its agent channel there.
  sudo kill "$(cat "$work/agent.pid")"
  printf 'https://one.e2e.test/agent' | sudo tee /etc/symphony-agent/url >/dev/null
  start_agent
  for _ in $(seq 60); do grep -q '"edge": "one.e2e.test", "path": "/agent' "$work/logs/cloudflare-requests.jsonl" 2>/dev/null && break; sleep 1; done
  grep -q '"edge": "one.e2e.test", "path": "/agent' "$work/logs/cloudflare-requests.jsonl" \
    || { log "the host did not reach one.e2e.test:"; sudo tail -30 /var/log/symphony-agent.log >&2; exit 1; }
  log "the host reaches Symphony at one.e2e.test"

  # The switch to two.e2e.test, kept waiting on DNS, is cut short by a restart.
  curl -fsS -X POST "$cloudflare/_stub/hold?name=two.e2e.test" >/dev/null
  control POST infrastructure/address -d "{\"via\":\"cloudflare\",\"account_id\":\"$account\",\"zone\":\"e2e.test\",\"subdomain\":\"two\"}" >/dev/null
  address_stage "the switch to two.e2e.test waits for DNS" '.[0].pending.hostname == "two.e2e.test" and .[0].pending.step == "Waiting for DNS"'
  old_connector="$(pgrep -f 'cloudflared tunnel' | sort | tr '\n' ' ')"
  kill "$(cat "$work/engine.pid")"
  for _ in $(seq 150); do kill -0 "$(cat "$work/engine.pid")" 2>/dev/null || break; sleep 0.2; done
  log "Symphony stopped mid-switch"
  curl -fsS -X POST "$cloudflare/_stub/reset_dials" >/dev/null
  start_engine
  address_stage "after the restart the cut-short switch reads failed, one.e2e.test is back, its connector dialled again" \
    '.[0].pending.hostname == "two.e2e.test" and .[0].pending.state == "failed" and (.[0].pending.reason | test("Restarted mid-switch")) and .[0].active.hostname == "one.e2e.test" and .[0].active.reason == null and .[0].active.checks.tunnel == true and .[1].dials > 0'
  monitors="$(pgrep -f 'ip monitor address route' | wc -l)"
  [ "$monitors" = 1 ] || { log "$monitors network monitors run after the restart, not the new Symphony's one"; exit 1; }
  new_connector="$(pgrep -f 'cloudflared tunnel' | sort | tr '\n' ' ')"
  [ "$(echo $new_connector | wc -w)" = 1 ] || { log "cloudflared processes after the restart: $new_connector"; exit 1; }
  [ "$new_connector" != "$old_connector" ] || { log "the connector before the restart still runs: $old_connector"; exit 1; }
  log "one fresh cloudflared runs ($new_connector, was $old_connector)"

  # Chosen again: up, the host moved, one.e2e.test retired.
  curl -fsS -X POST "$cloudflare/_stub/release?name=two.e2e.test" >/dev/null
  control POST infrastructure/address -d "{\"via\":\"cloudflare\",\"account_id\":\"$account\",\"zone\":\"e2e.test\",\"subdomain\":\"two\"}" >/dev/null
  address_stage "two.e2e.test active, the host moved, one.e2e.test retired" \
    '.[0].active.hostname == "two.e2e.test" and .[0].active.consumers.hosts.result == "moved" and (.[0].retiring | length) == 0 and ([.[1].records[] | select(.name == "one.e2e.test")] | length) == 0'
  [ "$(sudo cat /etc/symphony-agent/url)" = "https://two.e2e.test/agent" ] \
    || { log "the agent's url is $(sudo cat /etc/symphony-agent/url), not two.e2e.test's"; exit 1; }
  grep -q '"edge": "two.e2e.test", "path": "/agent' "$work/logs/cloudflare-requests.jsonl" \
    || { log "the host never reached two.e2e.test"; exit 1; }
  status="$(curl -s -o /dev/null -w '%{http_code}' --cacert "$tls/ca.pem" https://one.e2e.test/api/v1/health)"
  [ "$status" = 404 ] || { log "one.e2e.test answers $status after it was retired"; exit 1; }
  off_cloudflare
  log "the address moved to two.e2e.test through a restart; the host followed; one.e2e.test is gone"
}

part=""
[ $# -ge 1 ] || usage
if [ "$1" = --part ]; then
  [ $# -eq 3 ] || usage
  part="$2"
  case "$part" in tickets | site | environments) ;; *) usage ;; esac
  shift 2
fi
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
