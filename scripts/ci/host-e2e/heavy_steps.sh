# Sourced by scripts/ci/linux-host-e2e.sh: two tickets on the host at once, which runs one heavy step at a time. The
# tests of the first are held open by a file in its sandbox; those of the second wait for them, which its ticket says,
# and start once they end. Each side is real: Symphony sends the limit, the agent keeps the queue, the runners ask it.

heavy_steps_failed() {
  log "STAGE FAILED: $1"
  for ticket in ${holding:-} ${waiting:-}; do echo "--- $ticket" >&2; ticket_events >&2; done
  echo "--- hosts" >&2; curl -fsS "$engine/api/v1/infrastructure/hosts" >&2 || true
  echo "--- agent" >&2; sudo tail -40 /var/log/symphony-agent.log >&2
  exit 1
}

# Its ask is what the scripted model knows it by (--script-for).
file_ticket() {
  control POST tickets -d "{\"repo\":\"$repo_key\",\"title\":\"$1\",\"ask\":\"$1\",\"priority\":\"urgent\"}" | jq -r .issue_identifier
}

# The sandbox whose tests are held open now, empty for none.
holding_sandbox() {
  for sandbox in $(sudo docker ps --filter label=symphony.ticket --format '{{.Names}}'); do
    sudo docker exec "$sandbox" test -e /tmp/e2e-tests-held 2>/dev/null && printf '%s' "$sandbox" && return
  done
  return 0
}

heavy_steps_take_turns() {
  control PUT "infrastructure/hosts/$host/limits" \
    -d '{"places":2,"tickets":2,"github_jobs":0,"kept_for_github":0,"heavy_steps":1}' >/dev/null \
    || heavy_steps_failed "the host's limits were refused"

  holding="$(file_ticket "Run the greeting's tests and hold them.")"
  ticket="$holding"
  printf '%s' "$holding" >"$work/ticket"
  log "stage: the first ticket's tests run"
  for _ in $(seq "$stage_timeout"); do
    held="$(holding_sandbox)"
    [ -n "$held" ] && break
    sleep 1
  done
  [ -n "$held" ] || heavy_steps_failed "the first ticket's tests run"
  log "stage passed: the first ticket's tests run"

  waiting="$(file_ticket "Run the greeting's tests beside them.")"
  ticket="$waiting"
  printf '%s' "$waiting" >"$work/second-ticket"
  stage "the second ticket waits for the first one's tests" \
    "[.. | objects | select(.type? == \"heavy_step.waiting\" and .payload.name? == \"tests\" and .payload.waiting_for? == \"$holding's tests\")] | length == 1"
  # The turn is the queue's to give, not a matter of time: nothing starts while the first still runs.
  sleep 5
  ticket_events | jq -e '[.. | objects | select(.type? == "heavy_step.started")] | length == 0' >/dev/null \
    || heavy_steps_failed "the second ticket's tests started beside the first one's"

  sudo docker exec "$held" rm /tmp/e2e-hold-tests
  stage "the second ticket's tests start once the first one's end" \
    '[.. | objects | select(.type? == "heavy_step.started" and .payload.name? == "tests" and .payload.waited_ms? >= 5000)] | length == 1'
  ticket="$holding"
  ticket_events | jq -e '[.. | objects | select(.type? == "heavy_step.waiting")] | length == 0' >/dev/null \
    || heavy_steps_failed "the first ticket waited, with nothing before it"

  # Both are cancelled in their turn, and their sandboxes go.
  for ticket in "$holding" "$waiting"; do control POST cancel -d "{\"issue_identifier\":\"$ticket\"}" >/dev/null; done
  touch "$work/signals/heavy-steps-over"
  for _ in $(seq 120); do [ -z "$(sandboxes_left)" ] && break; sleep 2; done
  log "two tickets on one host ran their tests one after the other"
}
