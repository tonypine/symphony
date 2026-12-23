# Sourced by scripts/ci/linux-host-e2e.sh: two tickets on the host at once, which runs one heavy step at a time. The
# tests of the first are held open by a file in its sandbox; those of the second wait for them, which its ticket says,
# and start once they end. Each side is real: Symphony sends the limit, the agent keeps the queue, the runners ask it.
#
# Then the host's places, which are both taken: the first ticket's run is stopped, so its sandbox is kept with nothing
# running in it, and a third ticket starts on the place that gave back while the kept sandbox is still on the host. The
# stopped ticket is moved to Done, and its sandbox goes from the host with nobody cancelling it. At the end no sandbox
# of any of the three is left.

heavy_steps_failed() {
  log "STAGE FAILED: $1"
  for ticket in ${holding:-} ${waiting:-} ${third:-}; do echo "--- $ticket" >&2; ticket_events >&2; done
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

# The last run of ticket $1 that was sent to a host, by its id. Empty while none was.
last_run_of() {
  (ticket="$1"; ticket_events) \
    | jq -r '[.events[]? | select(.type == "run.dispatched") | .payload.run_id // empty] | last // empty' 2>/dev/null
}

# The sandbox of ticket $1 as the host names it: the repository's key and the ticket's id, which the id of each of its
# runs starts with (<ticket's id>-<digits>-<digits>). Empty while no run of it was sent to a host.
sandbox_of() {
  last_run_of "$1" | sed -E "s/-[0-9]+-[0-9]+\$//; s/^/$repo_key-/"
}

# What the host last reported of its places and its sandboxes.
host_capacity() {
  curl -fsS "$engine/api/v1/infrastructure/hosts" | jq -c --arg host "$host" '.hosts[] | select(.id == $host) | .last_report.capacity'
}

# Whether the host's last report lists sandbox $1.
host_lists_sandbox() {
  host_capacity | jq -e --arg sandbox "$1" '(.sandboxes // []) | index($sandbox) != null' >/dev/null 2>&1
}

# Whether Docker holds anything of sandbox $1: its container, stopped or not, or its volume.
sandbox_on_disk() {
  [ -n "$(sudo docker ps -a --filter "label=symphony.ticket=$1" -q; sudo docker volume ls --filter "label=symphony.ticket=$1" -q)" ]
}

# A control call whose refusal is told with Symphony's own words: `control` keeps only the status.
control_or_fail() {
  what="$1"; shift
  answer="$(curl -sS -X POST -H "Authorization: Bearer $(cat "$work/state/control_token")" -H 'content-type: application/json' \
    -w '\n%{http_code}' "$engine/api/v1/control/$1" -d "$2")" || heavy_steps_failed "$what: Symphony did not answer"
  [ "$(printf '%s' "$answer" | tail -n 1)" = 200 ] || heavy_steps_failed "$what: Symphony answered $(printf '%s' "$answer" | tr '\n' ' ')"
  printf '%s' "$answer" | sed '$d'
}

# A stopped run's sandbox holds no place, and a ticket that ends while it is stopped leaves no sandbox.
kept_sandbox_holds_no_place() {
  kept="$(sandbox_of "$holding")"
  stopped_run="$(last_run_of "$holding")"
  [ -n "$kept" ] && [ "$kept" != "$repo_key-" ] && [ -n "$stopped_run" ] || heavy_steps_failed "the first ticket has no run on a host to stop"
  host_capacity | jq -e '.places_by_runs == true' >/dev/null \
    || heavy_steps_failed "the host does not report that it counts its places by the runs that are going"

  # Both places are taken by a run that is going. The first is stopped, as a person stops it: the sandbox stays.
  log "stage: a stopped run's sandbox is kept"
  stop_answer="$(control_or_fail "stopping the first ticket's run" stop "{\"issue_identifier\":\"$holding\"}")"
  printf '%s' "$stop_answer" | jq -e '.stopped == true' >/dev/null \
    || heavy_steps_failed "the first ticket had no run to stop: $stop_answer"
  # The stop of that run, by its id: every run's end has the agent write a run.stop for the sandbox it ran in.
  for _ in $(seq "$stage_timeout"); do
    sudo grep -qF "run.stop for run $stopped_run done in sandbox $kept" /var/log/symphony-agent.log && break
    sleep 1
  done
  sudo grep -qF "run.stop for run $stopped_run done in sandbox $kept" /var/log/symphony-agent.log \
    || heavy_steps_failed "the host stopped the first ticket's run $stopped_run (not reached in ${stage_timeout}s)"
  sandbox_on_disk "$kept" || heavy_steps_failed "the stop removed the sandbox it must keep"
  log "stage passed: a stopped run's sandbox is kept"

  # A third ticket: the host takes two, one is still running, and the other place is free, though its sandbox is there.
  # Its tests wait for no turn (a heavy step that did not wait records no event), so what says it runs is their result.
  third="$(file_ticket "Run the greeting's tests on the place a stop gave back.")"
  printf '%s' "$third" >"$work/third-ticket"
  ticket="$third"
  stage "a third ticket starts on the host beside the kept sandbox" \
    "([.. | objects | select(.type? == \"run.dispatched\" and .payload.host_id? == \"$host\")] | length >= 1)
      and ([.. | objects | select(.type? == \"tests.ran\" and .payload.passed? == 1)] | length >= 1)"
  sandbox_on_disk "$kept" && host_lists_sandbox "$kept" \
    || heavy_steps_failed "the kept sandbox was gone when the third ticket started: its place was not shown free with the sandbox there"
  started="$(sandbox_of "$third")"
  [ -n "$(sudo docker ps --filter "label=symphony.ticket=$started" --filter "name=^symphony-sbx-$started\$" -q)" ] \
    || heavy_steps_failed "the third ticket's sandbox does not run on this host"

  # The stopped ticket is moved to Done, which is not a cancel: its sandbox goes from the host all the same.
  log "stage: a ticket moved to Done while stopped leaves no sandbox"
  move_answer="$(control_or_fail "moving the stopped ticket to Done" move "{\"issue_identifier\":\"$holding\",\"to\":\"Done\"}")"
  printf '%s' "$move_answer" | jq -e '.moved == true' >/dev/null \
    || heavy_steps_failed "the stopped ticket did not move to Done: $move_answer"
  for _ in $(seq "$stage_timeout"); do
    sandbox_on_disk "$kept" || host_lists_sandbox "$kept" || break
    sleep 1
  done
  ! sandbox_on_disk "$kept" || heavy_steps_failed "Docker still holds the sandbox of the ticket moved to Done (after ${stage_timeout}s)"
  ! host_lists_sandbox "$kept" || heavy_steps_failed "the host still reports the sandbox of the ticket moved to Done (after ${stage_timeout}s)"
  sandbox_on_disk "$started" || heavy_steps_failed "the removal took the third ticket's sandbox too"
  log "stage passed: a ticket moved to Done while stopped leaves no sandbox"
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

  log "two tickets on one host ran their tests one after the other"

  kept_sandbox_holds_no_place

  # The two still open are cancelled in their turn, and their sandboxes go: none of an ended ticket is left, on the
  # host's disk or in what it reports.
  for ticket in "$waiting" "$third"; do control POST cancel -d "{\"issue_identifier\":\"$ticket\"}" >/dev/null; done
  touch "$work/signals/heavy-steps-over"
  log "stage: no sandbox of an ended ticket is left"
  for _ in $(seq 120); do
    [ -z "$(sandboxes_left)" ] && host_capacity | jq -e '(.sandboxes // []) == []' >/dev/null 2>&1 && break
    sleep 2
  done
  [ -z "$(sandboxes_left)" ] || heavy_steps_failed "sandboxes of ended tickets are left on the host: $(sandboxes_left | tr '\n' ' ')"
  host_capacity | jq -e '(.sandboxes // []) == []' >/dev/null \
    || heavy_steps_failed "the host still reports sandboxes of ended tickets: $(host_capacity)"
  log "stage passed: no sandbox of an ended ticket is left"
}
