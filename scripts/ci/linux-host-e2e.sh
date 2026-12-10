#!/bin/sh
# The linux-host-e2e job (.github/workflows/linux-host-e2e.yml), on a GitHub-hosted ubuntu runner
# that is itself the host (no nested VM, no Mac app):
#
#   scripts/ci/linux-host-e2e.sh <work dir>             the run
#   scripts/ci/linux-host-e2e.sh --teardown <work dir>  stops and removes what the run installed,
#                                                       then fails on any sandbox left behind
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
#      download trusting that authority) as root, wait for its enrolment and capacity;
#   5. file a ticket and follow it from the control API through each stage: dispatched to the host,
#      setup steps; the agent's edit of a protected path (.github/workflows/greet.yml) refused, its
#      question to the Director (whose option unlocks that path) and the step paused on it; the
#      answer given through the control API (decide), taken by the run (question.answer_delivered)
#      and the step resumed on it; while that turn runs, the answer taken back (Undo) and given
#      again in other words, which the host agent delivers to the runner; the edit allowed, the code
#      step recorded, machine checks, pushed to the origin with the protected file (the push gate
#      accepts the granted path), PR opened, the next turn opened with the changed answer
#      (question.answer_corrected) and the handoff step passed. A stage that does not come in time
#      fails with its name and the ticket's events. Code Review and the merge run on Symphony itself, not on a host: their
#      own tests cover them, and the scripted model has no reviewer's replies;
#   6. teardown: no sandbox container, network or volume left.
#
# Environment: E2E_RELEASE (a built release to use), E2E_ENGINE_PORT (the loopback HTTP port,
# 4777), E2E_HOSTS_PORT (the hosts' HTTPS port, 4443), E2E_STAGE_TIMEOUT (seconds a stage may take,
# 300), E2E_REGISTRY_USER and E2E_REGISTRY_TOKEN (the run image's pull credential; unset, a
# placeholder: the host already holds the image built from this tree).
set -eu

repo="$(cd "$(dirname "$0")/../.." && pwd)"
stage_timeout="${E2E_STAGE_TIMEOUT:-300}"
repo_key=greet
owner_repo=e2e/greet

usage() {
  echo "usage: scripts/ci/linux-host-e2e.sh [--teardown] <work dir>" >&2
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

control() {
  method="$1" path="$2"; shift 2
  curl -fsS -X "$method" -H "Authorization: Bearer $(cat "$work/state/control_token")" \
    -H 'content-type: application/json' "$engine/api/v1/control/$path" "$@"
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

teardown() {
  work="$1"
  mkdir -p "$work/logs"
  # A run a failed stage left under way is cancelled first, while Symphony and the agent are still
  # up: its sandbox goes as a cancelled ticket's does, so a failed job leaves none behind either.
  if [ -f "$work/ticket" ] && [ -f "$work/state/control_token" ] && [ -n "$(sandboxes_left)" ]; then
    curl -fsS -X POST -H "Authorization: Bearer $(cat "$work/state/control_token")" -H 'content-type: application/json' \
      "http://127.0.0.1:${E2E_ENGINE_PORT:-4777}/api/v1/control/cancel" -d "{\"issue_identifier\":\"$(cat "$work/ticket")\"}" >/dev/null 2>&1 || true
    for _ in $(seq 60); do [ -z "$(sandboxes_left)" ] && break; sleep 2; done
  fi
  if [ -f "$work/agent.pid" ]; then sudo kill "$(cat "$work/agent.pid")" 2>/dev/null || true; fi
  for pid_file in "$work"/*.pid; do
    [ -f "$pid_file" ] && kill "$(cat "$pid_file")" 2>/dev/null || true
  done
  sudo cp /var/log/symphony-agent.log "$work/logs/" 2>/dev/null || true
  left="$(sandboxes_left)"
  sudo rm -rf /etc/symphony-agent /var/lib/symphony-agent
  if [ -n "$left" ]; then
    log "sandbox leftovers after the run:"; echo "$left" >&2; exit 1
  fi
  log "teardown clean: no sandbox container, network or volume left"
}

run() {
  work="$1"
  mkdir -p "$work/logs" "$work/state" "$work/bin" "$work/origins" "$work/workspaces"

  # 1. The release, with the host agents and this tree's runner (release.yml builds them the same way).
  if [ -z "${E2E_RELEASE:-}" ]; then
    (cd "$repo" && make host-agent >"$work/logs/host-agent-build.log" 2>&1)
    "$repo/scripts/build-runner.sh" "linux-$(dpkg --print-architecture)" "$work/runner-dist" >"$work/logs/build-runner.log" 2>&1
    (cd "$repo" && MIX_ENV=prod make release >"$work/logs/release-build.log" 2>&1)
    release="$repo/_build/prod/rel/symphony"
    runners="$(echo "$release"/lib/symphony_elixir-*/priv)/runner"
    mkdir -p "$runners"
    cp "$work"/runner-dist/symphony-runner-*.tar.gz "$runners/"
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
  git -C "$work/checkout" add -A
  git -C "$work/checkout" -c user.name=e2e -c user.email=e2e@example.test commit -qm "chore: the fixture repository"
  git -C "$work/checkout" push -q origin HEAD:main
  # Symphony's own clone of it (`workspace.source`), made here from the bare origin, so it never
  # clones from github.com; it fetches the clone's origin before each dispatch.
  mkdir -p "$work/clones/e2e"
  git clone -q --no-checkout "file://$bare" "$work/clones/$owner_repo"

  python3 -B "$repo/test/support/stubs/github.py" --repo "$owner_repo=$bare" --port 0 \
    --log "$work/logs/github-requests.jsonl" >"$work/logs/github.log" 2>&1 &
  echo $! >"$work/github.pid"
  gh_url="$(wait_line "$work/logs/github.log" 's/^github stub on \(http[^ ]*\).*/\1/p' "$(cat "$work/github.pid")")"
  cp "$repo/test/support/stubs/fake-gh" "$work/bin/gh"

  # The run image of this tree, built here: the host finds it and pulls nothing.
  image="ghcr.io/tonypine/symphony-run:$(git -C "$repo" rev-parse HEAD:images/run)"
  sudo docker image inspect "$image" >/dev/null 2>&1 \
    || sudo docker build -t "$image" --build-arg "TARGETARCH=$(dpkg --print-architecture)" "$repo/images/run" \
      >"$work/logs/run-image-build.log" 2>&1 \
    || { log "the run image did not build:"; tail -20 "$work/logs/run-image-build.log" >&2; exit 1; }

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
  curl -fsS --cacert /etc/symphony-agent/ca.pem -o "$work/symphony-agent" "$agent_url/binary/$(dpkg --print-architecture)"
  sudo install -m 0755 "$work/symphony-agent" /usr/local/bin/symphony-agent
  sudo sh -c "/usr/local/bin/symphony-agent -config-dir /etc/symphony-agent -max-slots 1 >/var/log/symphony-agent.log 2>&1 & echo \$! >'$work/agent.pid'"
  for _ in $(seq 120); do
    curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e '[.. | objects | select(.capacity? != null)] | length > 0' >/dev/null 2>&1 && break
    sleep 1
  done
  curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -e '[.. | objects | select(.capacity? != null)] | length > 0' >/dev/null \
    || { log "the host did not enrol:"; sudo tail -50 /var/log/symphony-agent.log >&2; exit 1; }
  log "host enrolled"

  # 5. The ticket, stage by stage.
  ticket="$(control POST tickets -d "{\"repo\":\"$repo_key\",\"title\":\"Mark the greeting as changed\",\"ask\":\"Add a comment to greet.sh saying the scripted agent changed it.\",\"priority\":\"urgent\"}" | jq -r .issue_identifier)"
  printf '%s' "$ticket" >"$work/ticket"
  log "filed $ticket"
  stage "dispatched to the host" '[.. | objects | .host_id? // empty] | length > 0'
  stage "setup steps" '[.. | objects | select(.type? == "run.prepared")] | length > 0'
  stage "its question to the Director" '[.. | objects | select(.type? == "question.asked")] | length > 0'
  # Refused by the deny rule for the path (the tool result says a permission denied it), not by any
  # other error, and the file is not in the run's workspace.
  requests="python3 -I $repo/scripts/ci/host-e2e/model_requests.py"
  $requests clean "$work/logs/model-requests.jsonl" \
    || { log "STAGE FAILED: the scripted model failed a request (a {{cwd}} with no working directory)"; exit 1; }
  $requests refused "$work/logs/model-requests.jsonl" 1 \
    || { log "STAGE FAILED: the protected edit refused (the Write of .github/workflows/greet.yml was not denied by its permission rule)"; exit 1; }
  sandbox="$(sudo docker ps --filter label=symphony.ticket --format '{{.Names}}' | head -1)"
  cwd="$(jq -r 'select(.reply == 1) | .cwd // empty' "$work/logs/model-requests.jsonl" | head -1)"
  [ -n "$sandbox" ] && [ -n "$cwd" ] && ! sudo docker exec "$sandbox" test -e "$cwd/.github/workflows/greet.yml" \
    || { log "STAGE FAILED: the protected edit refused (.github/workflows/greet.yml is in the workspace, or no sandbox or working directory to look in)"; exit 1; }
  log "stage passed: the protected edit refused"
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
  # The resumed Write, with the grant the answer gave, landed (no tool error); and the happy path has
  # no tool error: run_tests (reply 5) answered without one.
  $requests landed "$work/logs/model-requests.jsonl" 4 \
    || { log "STAGE FAILED: the resumed Write answered with a tool error"; exit 1; }
  $requests landed "$work/logs/model-requests.jsonl" 6 \
    || { log "STAGE FAILED: run_tests answered with a tool error"; exit 1; }
  stage "pushed" '[.. | objects | .head_sha? // .pushed_sha? // empty] | length > 0'
  stage "PR opened" '[.. | strings] | any(test("https://github.com/e2e/greet/pull/[0-9]+"))'
  stage "the next turn opened with the changed answer" \
    "[.. | objects | select(.type? == \"question.answer_corrected\" and .payload.delivery_id? == \"$question_id:1\")] | length > 0"
  stage "handoff passed" '[.. | objects | select(.type? == "step.completed" and .payload.step_id? == "handoff" and .payload.outcome? == "passed")] | length > 0'
  $requests clean "$work/logs/model-requests.jsonl" \
    || { log "the scripted model failed a request (a {{cwd}} with no working directory)"; exit 1; }

  git --git-dir "$bare" show auto/GR-1:greet.sh | grep -q "changed by the scripted agent" \
    || { log "the origin's auto/GR-1 does not carry the agent's change"; exit 1; }
  git --git-dir "$bare" show auto/GR-1:.github/workflows/greet.yml | grep -q "sh test/greet_test.sh" \
    || { log "the origin's auto/GR-1 does not carry the protected file the Director's answer unlocked"; exit 1; }
  log "the ticket went from filed to an open pull request, run on the host"

  # The ticket is cancelled: its sandbox (container, network, volume) goes, which teardown checks.
  control POST cancel -d "{\"issue_identifier\":\"$ticket\"}" >/dev/null
  for _ in $(seq 120); do
    [ -z "$(sudo docker ps -a --filter label=symphony.ticket -q; sudo docker volume ls --filter label=symphony.ticket -q)" ] && break
    sleep 2
  done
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
