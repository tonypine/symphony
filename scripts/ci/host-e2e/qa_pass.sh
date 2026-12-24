# Sourced by scripts/ci/linux-host-e2e.sh: a stepped QA pass of the ticket on the host, by the path a person's ticket
# takes. The ticket is moved to QA (its own Code Review runs on Symphony, not on a host), and the runner starts the
# fixture's site and the database it reads, drives it through the web adapter of this tree and quits it. Only the model
# is scripted (linux-qa-lead.json plans and gives the verdict, linux-qa-walk.json walks). Each check is its own stage,
# so a failure names what broke.

# What the pass walks, at the end of the ticket's ask (JSON-escaped).
qa_walkthrough='\n\n## User walkthrough\n\n1. Open the home page: its heading is the greeting the database holds.\n2. Open the about page: its heading says it is about the greeting.'

# What the scripted model knows the pass's two sessions by: the first words of their prompts (priv/qa_steps/app).
qa_lead="You plan this QA pass of the app."
qa_walk="You walk one step of the ticket's user walkthrough in the app"

# The ticket's phase, as Symphony records it.
ticket_phase() {
  curl -fsS "$engine/api/v1/$ticket" | jq -r '.ticket.phase // empty'
}

qa_step_passed() {
  printf '[.. | objects | select(.type? == "step.completed" and (.payload.step_id? // "" | test("^%s$")) and .payload.outcome? == "passed")] | length > 0' "$1"
}

qa_pass() {
  qa_began="$(date +%s)"
  control POST move -d "{\"repo_key\":\"$repo_key\",\"issue_identifier\":\"$ticket\",\"to\":\"QA\",\"note\":\"The end-to-end test's QA pass.\"}" >/dev/null \
    || { log "STAGE FAILED: the ticket moved to QA"; exit 1; }
  stage "QA: the pass sent to the host" '[.. | objects | select(.type? == "run.dispatched" and .payload.kind? == "qa")] | length > 0'
  stage "QA: the site built, its database with it" "$(qa_step_passed build)"
  stage "QA: the site launched through the adapter" "$(qa_step_passed launch)"
  stage "QA: both pages walked" "$(qa_step_passed 'walk.*')"
  stage "QA: the site quit" "$(qa_step_passed quit)"
  stage "QA: the pass's verdict" '[.. | objects | select(.type? == "verdict.recorded" and .payload.kind? == "qa" and .payload.outcome? == "pass")] | length > 0'
  stage "QA: the picture on the ticket" '[.. | strings | select(test("^QA picture: .+\\.png$"))] | length > 0'
  stage "QA: the adapter's log on the ticket" '[.. | strings | select(. == "QA report: adapter.log")] | length > 0'
  # An adapter that went away, a page that did not open: each is a tool's error.
  $requests answered "$work/logs/model-requests.jsonl" "$qa_walk" 9 \
    || { log "STAGE FAILED: QA: every tool of the walk answered"; exit 1; }
  log "stage passed: QA: every tool of the walk answered"
  # A search that finds nothing is no error: what the walk was told holds the row of the database, the second page's
  # heading and the size the site declares.
  for told in '"name":"Hello from the database"' '"name":"About the greeting"' '"height":900,"width":1440'; do
    jq -e -s --arg walk "$qa_walk" --arg told "$told" \
      'any(.[]; .script == $walk and ((.last_tool_result // "") | tostring | contains($told)))' "$work/logs/model-requests.jsonl" >/dev/null \
      || { log "STAGE FAILED: QA: the walk was never told $told"; exit 1; }
  done
  log "stage passed: QA: both pages read, at the size the site declares"
  qa_leaves_nothing_running
  log "the QA pass took $(($(date +%s) - qa_began)) s"
}

# What the pass started is gone from the host: the site's database, and in each sandbox the site and its browser.
qa_left_running() {
  sudo docker ps --filter label=symphony.service --format '{{.Names}} {{.Image}}'
  for sandbox in $(sudo docker ps --filter label=symphony.ticket --format '{{.Names}}'); do
    processes="$(sudo docker top "$sandbox" -eo pid,args 2>&1)" || { echo "the processes of $sandbox can't be read: $processes"; continue; }
    printf '%s\n' "$processes" | grep -e 'site/server.mjs' -e 'chrom' -e 'web-playwright' || true
  done
}

qa_leaves_nothing_running() {
  for _ in $(seq 60); do [ -z "$(qa_left_running)" ] && break; sleep 1; done
  [ -z "$(qa_left_running)" ] || { log "STAGE FAILED: QA: nothing left running on the host:"; qa_left_running >&2; exit 1; }
  log "stage passed: QA: nothing left running on the host"
}
