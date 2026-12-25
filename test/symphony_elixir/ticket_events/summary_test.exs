defmodule SymphonyElixir.TicketEvents.SummaryTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TicketEvents.{Event, Summary, Types}

  @host_limits %{
    host_id: "hst_1",
    places: 5,
    tickets: 4,
    github_jobs: 2,
    kept_for_github: 1,
    heavy_steps: 2,
    place_reserve_mb: 2048,
    place_max_mb: 4096,
    free_memory_floor_mb: 1024
  }

  @long String.duplicate("word ", 100)
  @transcript String.duplicate("ab", 32)
  @run_ended %{run_id: "run-3", run_kind: "rework", run_number: 3, exit: "handoff", transcript: @transcript}
             |> Map.merge(%{duration_ms: 1_260_000, tokens: 13_400_000, model: "claude-opus-5-5"})

  # One fixture per catalog type: the event's type, payload and artifacts, then the summary it
  # renders.
  @fixtures [
    {"phase.entered", %{to: "QA", from: "Code Review", via: "verdict", reason: "Code Review approved the head"}, [], %{title: "Entered QA from Code Review", detail: "Code Review approved the head"}},
    {"hold.set", %{kind: "blocked", reason: "Waiting on TP-12"}, [], %{title: "Blocked hold set", detail: "Waiting on TP-12"}},
    {"hold.cleared", %{kind: "blocked", by: "TP-12 done"}, [], %{title: "Blocked hold cleared", detail: "by TP-12 done"}},
    {"run.started", %{run_id: "run-3", run_kind: "rework", run_number: 3, state: "Rework", head: "e051234abcdef", model: "claude-opus-5-5", effort: "high"}, [],
     %{title: "Rework #3 started", detail: "Claude Opus 5.5 · in Rework · at e051234"}},
    {"run.started_by_person", %{run_id: "run-3", run_kind: "implementation", run_number: 1, by: "the Director", note: "customer demo"}, [],
     %{title: "Code #1 started by the Director", detail: "customer demo"}},
    {"run.ended", @run_ended, [@transcript], %{title: "Rework #3 ended: handoff", detail: "Claude Opus 5.5 · 21 min · 13.4M tokens · transcript"}},
    {"attempt.pushed", %{head: "e051234abcdef", attempt: 5, intent: "Render the summary on record"}, [], %{title: "Attempt 5 pushed e051234", detail: "Render the summary on record"}},
    {"run.changed",
     %{
       run_id: "run-3",
       start_head: "aaa1111",
       head: "bbb2222",
       commits: [%{sha: "bbb2222", subject: "Record verdicts"}],
       files: [%{path: "lib/a.ex", status: "modified"}, %{path: "lib/b.ex", status: "added"}],
       commit_count: 1,
       file_count: 2
     }, [], %{title: "Changed 2 files in 1 commit", detail: "Record verdicts"}},
    {"verdict.recorded", %{kind: "code_review", outcome: "approve", head: "e051234abcdef"}, [], %{title: "Code Review verdict: approve", detail: "on e051234"}},
    {"decision.requested", %{title: "Close TP-612 as a duplicate", question: "Should TP-612 close as a duplicate of TP-668?"}, [],
     %{title: "Decision needed from the Director", detail: "Close TP-612 as a duplicate: Should TP-612 close as a duplicate of TP-668?"}},
    {"decision.recorded", %{answer: "Close it", request: "01REQUEST"}, [], %{title: "The Director decided", detail: "Close it"}},
    {"decision.withdrawn", %{title: "Close TP-612 as a duplicate", request: "01REQUEST"}, [], %{title: "Decision request withdrawn", detail: "Close TP-612 as a duplicate"}},
    {"person.action", %{action: "stop"}, [], %{title: "The Director stopped the run", detail: nil}},
    {"step.started", %{step_id: "build", title: "Build", mode: "machine", command: "mix compile --warnings-as-errors"}, [], %{title: "Build started", detail: nil}},
    {"step.completed",
     Map.merge(%{step_id: "build", title: "Build", mode: "machine"}, %{outcome: "failed", returns_to: "code", returns_to_title: "writing the code"}) |> Map.put(:duration_ms, 240_000), ["out-1"],
     %{title: "Build failed after 4 min: back to writing the code", detail: "output kept"}},
    {"evidence", %{caption: "The Activity tab after the fix"}, ["a-1", "a-2"], %{title: "Evidence recorded with 2 files", detail: "The Activity tab after the fix"}},
    {"finding.recorded",
     %{
       class: "content clipped",
       viewport: "laptop (1440×900)",
       step: "Activity with a job open",
       severity: "major",
       description: "The job row is cut at the right edge",
       evidence: ["shot-1", "shot-2"],
       class_count: 3
     }, [], %{title: "QA found content clipped at laptop (1440×900): Activity with a job open", detail: "3rd finding of this class on this ticket · 2 screenshots"}},
    {"finding.resolved", %{finding_id: "01FINDING", how: "Let the row wrap", head: "e051234abcdef"}, [], %{title: "Finding marked resolved", detail: "Let the row wrap · on e051234"}},
    {"finding.confirmed", %{finding_id: "01FINDING", resolution: "01RESOLUTION", head: "f00ba12abcdef"}, [], %{title: "QA confirmed a finding fixed", detail: "on f00ba12"}},
    {"tests.ran", %{passed: 41, failed: 1, skipped: 2, duration_ms: 95_000}, [], %{title: "Tests ran: 1 failed, 41 passed, 2 skipped", detail: "2 min"}},
    {"checks.ran", %{findings: 2, formatted: 1}, [], %{title: "Checks ran: 2 findings", detail: "1 file formatted"}},
    {"code.looked", %{tool: "code_search", pattern: "job queue", path: "lib", ref: "origin/main", found: 0}, [],
     %{title: "The Conductor searched the code for `job queue`", detail: "lib · origin/main"}},
    {"checklist.answered", %{item: "Dark mode checked?", answer: "Yes, both themes"}, [], %{title: "Checklist item answered", detail: "Dark mode checked?: Yes, both themes"}},
    {"ticket.cancelled", %{from: "Backlog", to: "Canceled", note: "superseded"}, [], %{title: "Cancelled from Backlog", detail: "superseded"}},
    {"ticket.moved", %{from: "Backlog", to: "In Progress", note: "its work is committed"}, [], %{title: "Moved to In Progress from Backlog", detail: "its work is committed"}},
    {"drift.detected", %{record_phase: "Code Review", linear_phase: "Done"}, [], %{title: "Moved to Done in Linear by hand", detail: "Symphony's record holds Code Review"}},
    {"drift.reverted", %{record_phase: "Code Review", linear_phase: "Done"}, [], %{title: "Moved back to Code Review: it was moved to Done in Linear by hand", detail: nil}},
    {"drift.revert_failed", %{record_phase: "Code Review", linear_phase: "Done", error: ":timeout"}, [],
     %{title: "Could not move back to Code Review from Done", detail: ":timeout · tried again at the next read of Linear"}},
    {"pause.set", %{reason: "question", text: "Waiting for your answer", waits_on: %{question_id: "q-1"}}, [], %{title: "Paused: waiting for your answer", detail: nil}},
    {"pause.reason_added", %{reason: "ticket", text: "Waiting for TP-1194 to finish", waits_on: %{identifier: "TP-1194"}}, [], %{title: "Also paused: waiting for TP-1194 to finish", detail: nil}},
    {"pause.reason_cleared", %{reason: "question", text: "Waiting for your answer", waits_on: %{question_id: "q-1"}}, [], %{title: "Pause reason cleared: waiting for your answer", detail: nil}},
    {"pause.cleared", %{cleared: [%{reason: "ticket", text: "Waiting for TP-1194 to finish", waits_on: %{identifier: "TP-1194"}}]}, [],
     %{title: "Moving again", detail: "Waiting for TP-1194 to finish"}},
    {"question.asked", %{question_id: "q-1", title: "Ship TP-12 today", question: "Should TP-12 ship before the release?"}, [],
     %{title: "Asked you: Ship TP-12 today", detail: "Should TP-12 ship before the release?"}},
    {"question.answered", %{question_id: "q-1", title: "Ship TP-12 today", answer: "2", option: "Wait for the release"}, [],
     %{title: "You answered: Wait for the release", detail: "Ship TP-12 today"}},
    {"question.answer_delivered", %{question_id: "q-1", run_id: "run-1", delivery_id: "q-1"}, [], %{title: "The run took your answer", detail: nil}},
    {"question.answer_corrected", %{question_id: "q-1", run_id: "run-1", delivery_id: "q-1:1"}, [], %{title: "The run took your changed answer and redoes what depended on it", detail: nil}},
    {"question.withdrawn", %{question_id: "q-1", title: "Ship TP-12 today", reason: "TP-12 was cancelled"}, [], %{title: "Question withdrawn: TP-12 was cancelled", detail: "Ship TP-12 today"}},
    {"question.reopened", %{question_id: "q-1", title: "Ship TP-12 today"}, [], %{title: "You took back your answer: Ship TP-12 today", detail: nil}},
    {"question.not_asked", %{title: "Who may export", question: "Who may export the report?", cap: 12}, [],
     %{title: "Not asked, the run reached its limit of questions: Who may export", detail: "Who may export the report?"}},
    {"park.backfilled", %{added: ["question", "push"], question_id: "q-1", branch: "auto/TP-1248"}, [],
     %{title: "Park brought up to date at start-up", detail: "asked you whether to run it again · pushed its work to auto/TP-1248"}},
    {"workspace.synced", %{workspace_head: "aaa1111aaaa", pr_head: "bbb2222bbbb", winner: "pull_request", action: "reset", head: "bbb2222bbbb", run_kind: "qa"}, [],
     %{title: "Workspace reset to the PR head bbb2222", detail: nil}},
    {"workspace.rebuilt", %{reason: "missing_folder", branch: "auto/TP-1", winner: "pull_request", head: "bbb2222bbbb", pr_head: "bbb2222bbbb", branch_head: "aaa1111aaaa"}, [],
     %{title: "Workspace rebuilt on the PR head bbb2222", detail: "Its workspace folder was missing"}},
    {"workspace.removed", %{reason: "age_gc"}, [], %{title: "Workspace removed", detail: "It went unused too long"}},
    {"situation.changed", %{from: "working", to: "waiting_for_ci", word: "Waiting for CI", cause: "Checks are running on PR #741."}, [],
     %{title: "Waiting for CI", detail: "Checks are running on PR #741."}},
    {"note", %{text: "History before 2026-10-20 was backfilled"}, [], %{title: "Note added", detail: "History before 2026-10-20 was backfilled"}},
    {"note.read", %{note_id: "evt-1", run_id: "run-4"}, [], %{title: "Note read by a run", detail: nil}},
    {"run.dispatched", %{run_id: "run-4", host_id: "hst_1", kind: "implementation"}, [], %{title: "Run sent to a host", detail: "implementation"}},
    {"run.placed_on_old_agent", %{run_id: "run-4", host_id: "hst_1", host_name: "lab-1", error: "a runner is running in sandbox sy-1", retry_at: "2026-12-23T17:00:00Z"}, [],
     %{title: "Run sent to lab-1 on its old agent build", detail: "a runner is running in sandbox sy-1"}},
    {"reach.traced", %{head: "abc", parts: ["server", "mac-app"], passes: [%{part: "mac-app", platform: "macos", catalogs: ["gallery"]}], decision: "run"}, [],
     %{title: "The change reaches mac-app on macos (shown in gallery)", detail: "Parts: server, mac-app"}},
    {"qa_pass.judged", %{head: "abc", run_id: "qa-1-mac", part: "mac-app", platform: "macos", verdict: "fail", summary: "The row is gone."}, [],
     %{title: "QA pass on mac-app on macos: fail", detail: "The row is gone."}},
    {"run.removed", %{run_id: "run-4", host_id: "hst_1"}, [], %{title: "Sandbox removed from its host", detail: nil}},
    {"run.prepared", %{run_id: "run-4", image: "ghcr.io/symphony/sandbox:abc"}, [], %{title: "Run prepared", detail: "ghcr.io/symphony/sandbox:abc"}},
    {"run.setup_step", %{run_id: "run-4", step: "Pull the run image", state: "failed", started_at: "t1", error: "no space"}, [], %{title: "Pull the run image", detail: "failed · no space"}},
    {"runtime.added", %{run_id: "run-4", runtime: "python@3.12"}, [], %{title: "Runtime added", detail: "python@3.12"}},
    {"runtime.not_added", %{run_id: "run-4", runtime: "python@3.9", error: "The host did not install python@3.9 (500): no"}, [],
     %{title: "Runtime not added", detail: "python@3.9 · The host did not install python@3.9 (500): no"}},
    {"service.started", %{run_id: "run-4", service: "redis", image: "redis:7-alpine", by: "agent"}, [], %{title: "Service started", detail: "redis:7-alpine · started by the agent"}},
    {"work.save_asked", %{run_id: "run-4", host_id: "hst-1"}, [], %{title: "Saving the work before its sandbox is removed", detail: nil}},
    {"desktop.control_taken", %{run_id: "run-4", host_id: "hst-1", session_id: "vms_1"}, [], %{title: "A person took control of the VM's desktop", detail: nil}},
    {"desktop.control_released", %{run_id: "run-4", host_id: "hst-1", session_id: "vms_1", why: "connection"}, [],
     %{title: "A person gave the VM's desktop back", detail: "The Watch window's connection was lost"}},
    {"work.saved", %{run_id: "run-4", head: "abc", pieces: []}, [], %{title: "Work saved", detail: nil}},
    {"work.save_failed", %{run_id: "run-4", error: "session.jsonl could not be sent"}, [], %{title: "Work not saved", detail: "session.jsonl could not be sent"}},
    {"tool.crashed", %{run_id: "run-4", tool: "linear_get_document", reference: "63A1A1B3", error: "** (BadMapError) expected a map\n    (symphony) lib/mcp.ex:426"}, [],
     %{title: "Symphony failed while it ran an agent's tool", detail: "linear get document · reference 63A1A1B3 · ** (BadMapError) expected a map"}},
    {"work.restored", %{run_id: "run-5", saved_by: "run-4", continuation: "resume", why: "Its agent goes on in the session it had."}, [],
     %{title: "Work put back, same session", detail: "Its agent goes on in the session it had."}},
    {"heavy_step.waiting", %{run_id: "run-4", name: "tests", waiting_for: "SY-12's build"}, [], %{title: "Waiting for SY-12's build", detail: "tests"}},
    {"heavy_step.started", %{run_id: "run-4", name: "tests", waited_ms: 900}, [], %{title: "Started after waiting", detail: "tests"}},
    {"agent.event", %{run_id: "run-4", kind: "message", text: "Reading the failing test."}, [], %{title: "Agent event", detail: "message · Reading the failing test."}},
    {"run.finished", %{run_id: "run-4", outcome: "failed", error: "The build step failed."}, [], %{title: "Run finished: failed", detail: "The build step failed."}},
    {"run.awaiting", %{run_id: "run-4", handed_off: true, head: "e051234abcdef", reason: "CI runs on the run's head"}, [],
     %{title: "Waiting on GitHub after the run", detail: "CI runs on the run's head · e051234"}},
    {"run.decided", %{run_id: "run-4", result: "decided"}, [], %{title: "Symphony decided after the run", detail: nil}},
    {"git.pushed", %{run_id: "run-4", branch: "sy-1", head: "abc"}, [], %{title: "Branch pushed to GitHub", detail: "sy-1"}},
    {"git.push_failed", %{run_id: "run-4", branch: "sy-1", head: "abc", error: "denied"}, [], %{title: "Branch push to GitHub failed", detail: "sy-1"}},
    {"message.sent", %{text: "Keep the export button where it is."}, [], %{title: "You wrote", detail: "Keep the export button where it is."}},
    {"message.read", %{message_id: "evt-1", run_id: "run-4"}, [], %{title: "Message read by a run", detail: nil}},
    {"brief.written", %{text: "Each ticket says what it delivers.", walkthrough: "Read a ticket."}, [], %{title: "Brief written", detail: "Each ticket says what it delivers."}},
    {"conductor.update", %{junction: "after_qa_fail", text: "QA failed the login step again.", refs: ["evt_1"]}, [], %{title: "Update", detail: "QA failed the login step again."}},
    {"services.attached", %{junction: "grooming", services: ["redis", "postgres"]}, [], %{title: "Services attached to the ticket's runs", detail: "redis, postgres"}},
    {"conductor.instructions", %{junction: "after_coding", text: "Check the empty list first."}, [], %{title: "Conductor instructions", detail: "Check the empty list first."}},
    {"conductor.steer", %{text: "Stop retrying the build; read its error first.", when: "now", trigger: "step_failed_twice"}, [],
     %{title: "Conductor steered", detail: "Stop retrying the build; read its error first."}},
    {"report.published", %{run_id: "report-1", text: "TP-1 merged."}, [], %{title: "Report published", detail: "TP-1 merged."}},
    {"infrastructure.provider_account_added", %{account_id: "pac_1", provider_id: "prv_magalu", name: "Magalu · main"}, [], %{title: "Provider account added", detail: "Magalu · main"}},
    {"infrastructure.provider_account_removed", %{account_id: "pac_1", provider_id: "prv_magalu", name: "Magalu · main"}, [], %{title: "Provider account removed", detail: "Magalu · main"}},
    {"infrastructure.domain_provider_account_added", %{account_id: "dpa_1", domain_provider_id: "dpv_cloudflare", name: "Cloudflare"}, [],
     %{title: "Domain provider account added", detail: "Cloudflare"}},
    {"infrastructure.domain_provider_account_removed", %{account_id: "dpa_1", domain_provider_id: "dpv_cloudflare", name: "Cloudflare"}, [],
     %{title: "Domain provider account removed", detail: "Cloudflare"}},
    {"infrastructure.address_chosen", %{address_id: "pad_1", via: "cloudflare", hostname: "symphony.example.com", account_id: "dpa_1"}, [], %{title: "Address chosen", detail: "symphony.example.com"}},
    {"infrastructure.address_checked", %{address_id: "pad_1", hostname: "symphony.example.com", result: "failed", reason: "The tunnel isn't connected."}, [],
     %{title: "Address checked", detail: "symphony.example.com · The tunnel isn't connected."}},
    {"infrastructure.address_failed", %{address_id: "pad_1", hostname: "symphony.example.com", reason: "Funnel isn't on."}, [],
     %{title: "Address failed", detail: "symphony.example.com · Funnel isn't on."}},
    {"infrastructure.address_activated", %{address_id: "pad_1", hostname: "symphony.example.com", previous_address_ids: ["pad_0"]}, [], %{title: "Address active", detail: "symphony.example.com"}},
    {"infrastructure.address_consumers_moved", %{address_id: "pad_1", hostname: "symphony.example.com", github: "moved", linear: "none", hosts: "moved"}, [],
     %{title: "Webhooks and hosts moved", detail: "symphony.example.com"}},
    {"infrastructure.address_retired", %{address_id: "pad_0", hostname: "mac.tail1234.ts.net"}, [], %{title: "Address taken down", detail: "mac.tail1234.ts.net"}},
    {"infrastructure.address_step", %{address_id: "pad_1", hostname: "symphony.example.com", step: "Creating the tunnel"}, [],
     %{title: "Address step", detail: "symphony.example.com · Creating the tunnel"}},
    {"infrastructure.provider_account_checked", %{account_id: "pac_1", provider_id: "prv_magalu", name: "Magalu · main", result: "ok", checked_at: "2026-12-03T06:10:02Z"}, [],
     %{title: "Provider credential checked", detail: "Magalu · main · accepted"}},
    {"infrastructure.domain_provider_account_checked",
     %{account_id: "dpa_1", domain_provider_id: "dpv_cloudflare", name: "Cloudflare", result: "refused", reason: "The API token was refused (401).", checked_at: "2026-12-03T06:10:02Z"}, [],
     %{title: "Domain provider credential checked", detail: "Cloudflare · The API token was refused (401)."}},
    {"infrastructure.enrolment_token_minted", %{secret_id: "sec_1", owner_id: "pac_owned", expires_at: "2026-12-03T18:00:00Z"}, [],
     %{title: "Enrolment token minted", detail: "Expires at 2026-12-03T18:00:00Z"}},
    {"infrastructure.host_enrolled", %{host_id: "hst_1", provider_account_id: "pac_owned", name: "windows-vm", secret_id: "sec_1"}, [], %{title: "Host enrolled", detail: "windows-vm"}},
    {"infrastructure.environment_saved", %{environment_id: "env_1", repository_id: "storefront", name: "production", revision_id: "enr_1", number: 3, host_id: "hst_1"}, [],
     %{title: "Environment saved", detail: "production · revision 3"}},
    {"infrastructure.deploy_started",
     %{deploy_id: "dep_1", environment_id: "env_1", repository_id: "storefront", name: "production", host_id: "hst_1", commit: "8c1f2ab9d3e4f5a6b7c8", state: "running"}, [],
     %{title: "Deploy started", detail: "storefront production at 8c1f2ab"}},
    {"infrastructure.deploy_step", %{deploy_id: "dep_1", environment_id: "env_1", repository_id: "storefront", name: "production", host_id: "hst_1", commit: "8c1f2ab9d3e4f5a6b7c8", state: "running"},
     [], %{title: "Deploy moved on", detail: "storefront production at 8c1f2ab"}},
    {"infrastructure.deploy_finished",
     %{
       deploy_id: "dep_1",
       environment_id: "env_1",
       repository_id: "storefront",
       name: "production",
       host_id: "hst_1",
       commit: "8c1f2ab9d3e4f5a6b7c8",
       state: "failed",
       cause: "the migration ended with status 1"
     }, [], %{title: "Deploy failed", detail: "storefront production at 8c1f2ab · the migration ended with status 1"}},
    {"infrastructure.deploy_trouble",
     %{deploy_id: "dep_1", environment_id: "env_1", repository_id: "storefront", name: "production", host_id: "hst_1", deploy_state: "live", cause: "Cloudflare answered 500."}, [],
     %{title: "Deploy needs a look", detail: "storefront production · Cloudflare answered 500."}},
    {"infrastructure.deploy_trouble_over", %{deploy_id: "dep_1", environment_id: "env_1", repository_id: "storefront", name: "production", host_id: "hst_1", outcome: "put_right"}, [],
     %{title: "Deploy put right", detail: "storefront production"}},
    {"infrastructure.move_started",
     %{
       move_id: "mov_1",
       environment_id: "env_1",
       repository_id: "storefront",
       name: "production",
       from_host_id: "hst_1",
       to_host_id: "hst_2",
       to: "sites-1",
       state: "running",
       stage: "start_beside"
     }, [], %{title: "Moving to sites-1", detail: "storefront production"}},
    {"infrastructure.move_step",
     %{
       move_id: "mov_1",
       environment_id: "env_1",
       repository_id: "storefront",
       name: "production",
       from_host_id: "hst_1",
       to_host_id: "hst_2",
       to: "sites-1",
       state: "running",
       stage: "copy"
     }, [], %{title: "Copying the data to sites-1", detail: "storefront production"}},
    {"infrastructure.move_finished",
     %{
       move_id: "mov_1",
       environment_id: "env_1",
       repository_id: "storefront",
       name: "production",
       from_host_id: "hst_1",
       to_host_id: "hst_2",
       to: "sites-1",
       state: "failed",
       stage: "undo",
       cause: "Tony stopped the move."
     }, [], %{title: "Move to sites-1 failed", detail: "storefront production · Tony stopped the move."}},
    {"infrastructure.environment_adopted", %{deploy_id: "dep_1", environment_id: "env_1", repository_id: "storefront", name: "production", host_id: "hst_1", project: "by-hand"}, [],
     %{title: "Site taken over", detail: "storefront production · by-hand"}},
    {"infrastructure.environment_removing", %{environment_id: "env_1", repository_id: "shop", name: "preview", state: "running"}, [], %{title: "Environment being removed", detail: "shop preview"}},
    {"infrastructure.environment_removed", %{environment_id: "env_1", repository_id: "shop", name: "preview"}, [], %{title: "Environment removed", detail: "shop preview"}},
    {"infrastructure.published_images_read", %{registry: "ghcr.io", problem: "ghcr.io could not be reached."}, [], %{title: "Published images read", detail: "ghcr.io could not be reached."}},
    {"infrastructure.versions_changed", %{repository_id: "web"}, [], %{title: "Versions changed", detail: "web"}},
    {"infrastructure.version_rerun", %{repository_id: "web", commit: "abb05cf1234567", workflow: "ci", by: "tony"}, [], %{title: "ci run again on abb05cf", detail: "web"}},
    {"infrastructure.host_manifest_rendered", %{host_manifest_id: "hmf_1", host_id: "hst_1", environment_revision_ids: ["enr_1", "enr_2"]}, [],
     %{title: "Host manifest rendered", detail: "2 environments"}},
    {"infrastructure.host_reported", %{host_report_id: "hrp_1", host_id: "hst_1", status: "live", host_manifest_id: "hmf_1", environment_ids: ["env_1"]}, [],
     %{title: "Host reported", detail: "live"}},
    {"infrastructure.secret_put", %{secret_id: "sec_1", kind: "application_secret", name: "storefront/DATABASE_URL"}, [], %{title: "Application secret stored", detail: "storefront/DATABASE_URL"}},
    {"infrastructure.secret_refused", %{secret_id: "sec_1", name: "@symphony/image-pull:ghcr.io", host_id: "hst_1", run_id: "run-1"}, [],
     %{title: "Secret refused", detail: "@symphony/image-pull:ghcr.io"}},
    {"infrastructure.secret_removed", %{secret_id: "sec_1", name: "@symphony/CLAUDE_CODE_OAUTH_TOKEN"}, [], %{title: "Secret removed", detail: "@symphony/CLAUDE_CODE_OAUTH_TOKEN"}},
    {"infrastructure.host_vm_added", %{host_id: "hst_2", machine_id: "hst_1", name: "symphony-host"}, [], %{title: "Host VM added", detail: "symphony-host"}},
    {"infrastructure.host_vm_recovery", %{host_id: "hst_2", machine_id: "hst_1", step: "restart", by: "symphony", reason: "The host has not reported for 3 minutes while its machine does."}, [],
     %{title: "Host restart asked by Symphony", detail: "The host has not reported for 3 minutes while its machine does."}},
    {"infrastructure.host_vm_step_failed", %{host_id: "hst_2", machine_id: "hst_1", step: "recreate", error: "the cloud image: offline"}, [],
     %{title: "Host recreate failed", detail: "the cloud image: offline"}},
    {"infrastructure.host_vm_kept", %{host_id: "hst_2", machine_id: "hst_1", reason: "symphony-host holds app (1 container)."}, [],
     %{title: "Host silent after its restart, and not recreated", detail: "symphony-host holds app (1 container)."}},
    {"infrastructure.sandbox_not_removed", %{host_id: "hst_2", sandbox: "web-issue-1", run_id: "issue-1-10-1"}, [],
     %{title: "Sandbox web-issue-1 was not removed from its host", detail: "The host took the removal of run issue-1-10-1 and still lists the sandbox"}},
    {"infrastructure.github_job_not_rerun", %{github_job_id: 7, repository_id: "web", name: "build (macos)", cause: "gh: Not Found (HTTP 404)"}, [],
     %{title: "build (macos) was not run again", detail: "GitHub could not show its workflow run: gh: Not Found (HTTP 404)"}},
    {"infrastructure.github_runners_failing", %{host_id: "hst_2", name: "linux-2", repository_id: "web", failures: 3, cause: "It could not start: its disks: no such volume"}, [],
     %{title: "3 GitHub runners in a row failed on linux-2 for the same reason", detail: "It could not start: its disks: no such volume"}},
    {"infrastructure.github_job_changed", %{github_job_id: 7, repository_id: "web", state: "in_progress"}, [], %{title: "GitHub job 7 running", detail: nil}},
    {"infrastructure.github_runner_changed", %{runner_id: "rnr_1", host_id: "hst_2", repository_id: "web", state: "busy"}, [], %{title: "GitHub runner busy", detail: nil}},
    {"infrastructure.host_vm_erase_allowed", %{host_id: "hst_2", machine_id: "hst_1", lost_run_ids: ["run-1", "run-2"]}, [],
     %{title: "Host VM erased to be made again", detail: "Ended as lost: 2 runs"}},
    {"infrastructure.host_vm_attached", %{host_id: "hst_2", machine_id: "hst_1", previous_machine_id: "hst_0", name: "symphony-host"}, [],
     %{title: "Host VM kept through a new pairing", detail: "symphony-host"}},
    {"infrastructure.host_recovered", %{host_id: "hst_2", step: "restart"}, [], %{title: "Host reporting again", detail: nil}},
    {"infrastructure.host_vm_replace", %{host_id: "hst_2", machine_id: "hst_1", by: "Tony"}, [], %{title: "Host VM replace asked", detail: "Tony"}},
    {"infrastructure.host_vm_replace_stopped", %{host_id: "hst_2", machine_id: "hst_1", by: "Tony", why: "A site is on it."}, [], %{title: "Host VM replace stopped", detail: "A site is on it."}},
    {"infrastructure.host_vm_replaced", %{host_id: "hst_2", machine_id: "hst_1", by: "Tony"}, [], %{title: "Host VM replaced", detail: nil}},
    {"infrastructure.agent_update",
     %{
       host_id: "hst_2",
       from: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
       to: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
       outcome: "failed",
       error: "The agent started again on its old build."
     }, [], %{title: "Agent update failed", detail: "The agent started again on its old build."}},
    {"infrastructure.pairing_code_minted", %{owner_id: "pac_owned", expires_at: "2026-12-08T12:10:00Z"}, [], %{title: "Pairing code minted", detail: "Expires at 2026-12-08T12:10:00Z"}},
    {"infrastructure.machine_paired", %{host_id: "hst_1", provider_account_id: "pac_owned", name: "tony-pc"}, [], %{title: "Machine paired", detail: "tony-pc"}},
    {"infrastructure.machine_credential_reissued", %{host_id: "hst_1", name: "tony-mac"}, [], %{title: "Machine credential reissued", detail: "tony-mac"}},
    {"infrastructure.host_vm_settings_changed", %{machine_id: "hst_1", by: "mac_app", cpu_cores: 8, memory_gb: 16, disk_gb: 200}, [],
     %{title: "Host VM settings changed", detail: "8 cores · 16 GB memory · 200 GB disk"}},
    {"infrastructure.host_limits_changed", @host_limits, [], %{title: "Host limits changed", detail: "5 places · 4 tickets · 2 GitHub jobs"}},
    {"infrastructure.host_renamed", %{host_id: "hst_1", name: "Studio VM", previous_name: "symphony-host", by: "tony"}, [], %{title: "Host renamed", detail: "symphony-host to Studio VM · tony"}},
    {"infrastructure.job_vm_changed", %{host_id: "hst_1", cpu: 8, memory_mb: 6144, slots: 2}, [], %{title: "Job VM settings changed", detail: "8 cores · 6144 MB · 2 jobs at once"}},
    {"infrastructure.ticket_vm_changed", %{host_id: "hst_1", cpu: 4, memory_mb: 12_288}, [], %{title: "Ticket VM settings changed", detail: "4 cores · 12288 MB"}},
    {"infrastructure.macos_vms_changed", %{host_id: "hst_1"}, [], %{title: "A Mac's VMs changed", detail: nil}},
    {"infrastructure.host_vm_deleted", %{host_id: "hst_2", machine_id: "hst_1", name: "macos-2"}, [], %{title: "Host VM deleted", detail: "macos-2"}},
    {"infrastructure.host_vm_settings_applied", %{machine_id: "hst_1", cpu_cores: 8, memory_gb: 16, disk_gb: 200}, [],
     %{title: "Host VM settings applied", detail: "8 cores · 16 GB memory · 200 GB disk"}},
    {"infrastructure.host_vm_settings_failed", %{machine_id: "hst_1", error: "Resize-VHD failed"}, [], %{title: "Host VM settings failed", detail: "Resize-VHD failed"}},
    {"infrastructure.operator_session_started", %{host_id: "hst_2", session_id: "ssh_1", person: "tony", command: "sudo -n id -u"}, [], %{title: "SSH session by tony", detail: "sudo -n id -u"}},
    {"infrastructure.operator_session_ended", %{host_id: "hst_2", session_id: "ssh_1", exit_status: 0}, [], %{title: "SSH session ended", detail: "Exit status 0"}},
    {"infrastructure.host_silent", %{host_id: "hst_1", last_reported_at: "2026-12-09T10:00:00Z"}, [], %{title: "Host silent", detail: "Last reported at 2026-12-09T10:00:00Z"}},
    {"infrastructure.host_heard_again", %{host_id: "hst_1", silent_at: "2026-12-09T10:04:00Z"}, [], %{title: "Host heard again", detail: "Silent since 2026-12-09T10:04:00Z"}},
    {"infrastructure.usage_warning", %{host_id: "hst_1", vm: "symphony-job-web", warning: "swapping", sentence: "Out of memory: it writes to its swap", since: "2026-12-24T09:00:00Z"}, [],
     %{title: "VM warning", detail: "Out of memory: it writes to its swap · symphony-job-web"}},
    {"infrastructure.vm_diagnostics_kept", %{host_id: "hst_1", vm: "symphony-job-web", names: ["mds_stores_job.diag"]}, [], %{title: "A deleted VM's diagnostics kept", detail: "symphony-job-web"}},
    {"infrastructure.host_desktop_changed", %{host_id: "hst_1", held_by: "QA (pid 7) still running"}, [], %{title: "Host desktop held", detail: "QA (pid 7) still running"}},
    {"infrastructure.host_vm_state_changed", %{machine_id: "hst_1", state: "off", previous_state: "running"}, [], %{title: "Host VM off", detail: "Was running"}},
    {"rule.action", %{rule: "PR watcher R22", action: "rerun", text: "A check failed on PR #741: Symphony reran it once"}, [],
     %{title: "Reran the failed checks", detail: "A check failed on PR #741: Symphony reran it once"}},
    {"ticket.filed", %{identifier: "TP-1500", kind: "split_off", title: "Split the parser"}, [], %{title: "Split off TP-1500", detail: "Split the parser"}},
    {"ticket.filed_from", %{from: "MOT-93", by: "conductor"}, [], %{title: "Filed by the Conductor from MOT-93", detail: nil}},
    {"design.stored", %{files: [%{title: "screens.html", extension: ".html", artifact: "a1"}], identifier: "MOT-93"}, ["a1"], %{title: "Kept 1 design file from Linear", detail: "screens.html"}},
    {"files.attached", %{name: "prototype", about: "The design.", files: [%{path: "index.html", artifact: "a1", bytes: 3}]}, ["a1"], %{title: "Attached prototype", detail: "The design."}},
    {"ask.recorded", %{text: "Show the plan on the ticket page.", source: "linear"}, [], %{title: "Ask recorded", detail: "Show the plan on the ticket page."}},
    {"plan.drafted", %{version: 1, summary: "The ticket page shows the plan."}, [], %{title: "Plan drafted", detail: "The ticket page shows the plan."}},
    {"plan.traced", %{gaps: [%{severity: "major"}], earlier: [%{severity: "major", state: "open"}]}, [], %{title: "Plan traced", detail: "2 major gaps"}},
    {"plan.trace_read", %{gaps: [], earlier: []}, [], %{title: "Plan read by its reviewer", detail: "The gaps found before are marked next"}},
    {"plan.publish_refused", %{draft_id: "evt-1", reason: "Its split leaves out MT-2."}, [], %{title: "Plan not published", detail: "Its split leaves out MT-2."}},
    {"plan.written", %{version: 1, reason: "Grooming", summary: "The ticket page shows the plan."}, [], %{title: "Plan written", detail: "The ticket page shows the plan."}},
    {"check.proved", %{check_id: "c1", by: "test", test: "plan_test.exs › shows the plan"}, [], %{title: "Check proved by a test", detail: "c1 · plan_test.exs › shows the plan"}},
    {"check.waived", %{check_id: "c2", reason: "Nothing can test it."}, [], %{title: "Check waived", detail: "c2 · Nothing can test it."}},
    {"check.waiver_requested", %{check_id: "c2", reason: "Only a real build shows it."}, [], %{title: "Asked the Conductor to waive a check", detail: "c2 · Only a real build shows it."}},
    {"check.waiver_refused", %{check_id: "c2", request_id: "e1", reason: "Test the script."}, [], %{title: "The Conductor did not waive a check", detail: "c2 · Test the script."}},
    {"check.waiver_unanswered", %{check_id: "c2", request_id: "e1", cause: "watch_off"}, [], %{title: "No answer on waiving a check", detail: "c2 · The Conductor does not watch runs."}},
    {"check.reopened", %{check_id: "c1", reason: "skipped", text: "Its test was skipped."}, [], %{title: "Check not proved", detail: "c1 · Its test was skipped."}},
    {"item.recorded", %{item_id: "i1", run_kind: "code_review", text: "Read the mapping."}, [], %{title: "Item for code review", detail: "i1 · Read the mapping."}},
    {"item.answered", %{item_id: "i1", answer: "It names every module.", evidence: "mix.exs:88"}, [], %{title: "Item answered", detail: "i1 · It names every module. · mix.exs:88"}},
    {"conductor.intervention", %{action: "stopped", reason: "The plan changed.", by: "TP-1"}, [], %{title: "Run stopped by the Conductor of TP-1", detail: "The plan changed."}}
  ]

  defp event(type, payload, artifacts \\ []), do: %Event{type: type, payload: payload, artifacts: artifacts}
  defp render(type, payload, artifacts \\ []), do: Summary.render(event(type, payload, artifacts))

  test "a push Symphony refused reads as its reason" do
    assert %{title: "Push refused: ci.yml is protected", detail: "sy-1"} =
             render("git.push_failed", %{run_id: "run-4", branch: "sy-1", head: "abc", error: "denied", reason: "Push refused: ci.yml is protected"})
  end

  test "SY-60: a test run whose coverage check failed says so, its tests all passed" do
    assert %{title: "Tests ran: 3 passed, coverage below 100%"} = render("tests.ran", %{passed: 3, failed: 0, coverage_gap: ["cover.changed: App 50.00%"]})
  end

  test "a test run that skipped a test that failed before says so" do
    assert render("tests.ran", %{passed: 2, failed: 0, skipped: 1, failed_then_skipped: ["test/a_test.exs: adds"]}).title == "Tests ran: 2 passed, 1 skipped, a test that failed is now skipped"
  end

  test "a test run whose command broke or gave no result says so, its counts alone would not" do
    assert render("tests.ran", %{passed: 3, failed: 1, command_errors: ["exunit: the command ended with exit status 139"]}).title == "Tests ran: 1 failed, 3 passed, a test command failed"

    for key <- [:files_without_result, :tests_without_result],
        do: assert(render("tests.ran", %{:passed => 0, :failed => 0, key => ["a"]}).title == "Tests ran: 0 passed, some tests gave no result")
  end

  test "a test run that repeated its files says how its repeats went" do
    assert render("tests.ran", %{passed: 3, failed: 0, repeat: 20, repeats_passed: 20}).title == "Tests ran: 3 passed, 20 of 20 repeats passed"
    assert render("tests.ran", %{passed: 2, failed: 1, repeat: 20, repeats_passed: 6, failed_repeat: 7}).title == "Tests ran: 1 failed, 2 passed, repeat 7 of 20 failed"
  end

  test "a test command the agent's shell refused is told with the command, and a turn with no wrappers with why" do
    assert render("agent.event", %{run_id: "run-1", kind: "test_command_refused", text: "swift test"}) == %{title: "Test command refused in the agent's shell", detail: "swift test"}
    assert render("agent.event", %{run_id: "run-1", kind: "test_commands_not_wrapped", text: "no space"}) == %{title: "The agent's shell refuses no test command", detail: "no space"}
  end

  test "a run that started a new session because its saved one could not be resumed says so, naming the session and why" do
    text = "Started a new session: saved session s-0 could not be resumed (No conversation found with session ID: s-0)."
    assert render("agent.event", %{run_id: "run-1", kind: "transcript"}) == %{title: "Agent's session kept", detail: nil}
    assert render("agent.event", %{run_id: "run-1", kind: "session_not_resumed", text: text}) == %{title: "Started a new session", detail: text}
  end

  test "a host's desktop nothing holds any more reads as free" do
    assert %{title: "Host desktop free again"} = render("infrastructure.host_desktop_changed", %{host_id: "hst_1"})
    assert %{title: "Host desktop in use", detail: "SY-61 QA"} = render("infrastructure.host_desktop_changed", %{host_id: "hst_1", turn: "SY-61 QA"})
  end

  test "a silent machine names its VMs that still report, and one heard again says why it was silent" do
    silent = %{host_id: "hst_1", last_reported_at: "2026-12-09T10:00:00Z", reporting_vms: ["lab-1", "lab-2"]}
    assert %{title: "Host silent", detail: "Last reported at 2026-12-09T10:00:00Z · Its VMs still report: lab-1, lab-2"} = render("infrastructure.host_silent", silent)

    heard_again = %{host_id: "hst_1", silent_at: "2026-12-09T10:04:00Z", cause: "Its last 3 reports got no answer"}
    assert %{title: "Host heard again", detail: "Silent since 2026-12-09T10:04:00Z · Its last 3 reports got no answer"} = render("infrastructure.host_heard_again", heard_again)
  end

  test "a setup step with no name still reads as one" do
    assert %{title: "Setup step", detail: "done"} = render("run.setup_step", %{run_id: "run-4", state: "done", started_at: "t1"})
  end

  test "what ended of a deploy's trouble says which, and nothing more than that when it does not know" do
    ended = &render("infrastructure.deploy_trouble_over", Map.merge(%{repository_id: "storefront", name: "production"}, &1))
    assert %{title: "Address put back", detail: "storefront production"} = ended.(%{outcome: "address_put_back"})
    for payload <- [%{outcome: "changed"}, %{}], do: assert(%{title: "Environment status changed"} = ended.(payload))
  end

  test "a fixture per catalog type renders the documented wording" do
    assert @fixtures |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Types.catalog() |> Map.keys() |> Enum.sort()

    # The step fixtures are payloads the catalog accepts from Symphony.
    for {"step." <> _ = type, payload, _artifacts, _summary} <- @fixtures do
      assert {:ok, _payload} = Types.validate(type, payload, :machine, nil), type
    end

    for {type, payload, artifacts, summary} <- @fixtures do
      assert Summary.render(event(type, payload, artifacts)) == summary, type
    end
  end

  test "a heavy step that started with no turn given says so, and why" do
    assert render("heavy_step.started", %{name: "tests", waited_ms: 0, without_turn: "The host gives no turn for heavy steps: :enoent"}) ==
             %{title: "Started without its turn", detail: "tests · The host gives no turn for heavy steps: :enoent"}
  end

  test "a rule's action says what it did, and the ticket it filed; the rule is who did it" do
    assert render("rule.action", %{rule: "CI wait", action: "paused", text: "Waiting for CI on abc1234 to finish"}) ==
             %{title: "Paused the ticket", detail: "Waiting for CI on abc1234 to finish"}

    assert render("rule.action", %{rule: "Self-heal", action: "filed_ticket", filed: "TP-1501"}) == %{title: "Filed TP-1501", detail: nil}
    assert render("rule.action", %{rule: "Self-heal", action: "filed_ticket"}).title == "Filed a fix ticket"

    for {action, words} <- [
          {"parked", "Parked the ticket"},
          {"lifted_pause", "Lifted a pause"},
          {"moved", "Moved the ticket"},
          {"updated_branch", "Updated the branch"},
          {"auto_merge", "Changed auto-merge"},
          {"asked", "Asked you"},
          {"other", "Acted"}
        ] do
      assert render("rule.action", %{rule: "Idle park", action: action}).title == words, action
    end

    assert render("rule.action", %{}).title == "Acted"
    assert render("ticket.filed", %{identifier: "TP-1502", kind: "follow_up"}) == %{title: "Follow-up TP-1502 filed", detail: nil}
    assert render("ticket.filed", %{}).title == "Split off a ticket"
    assert render("ticket.filed_from", %{}).title == "Filed by the Conductor from another ticket"
  end

  test "who held the VM's desktop is named, and why it was given back" do
    taken = %Event{type: "desktop.control_taken", payload: %{run_id: "run-4"}, actor: %{kind: :person, name: "tony"}}
    assert Summary.render(taken) == %{title: "tony took control of the VM's desktop", detail: nil}

    for {why, detail} <- [
          {"person", nil},
          {"closed", "The Watch window closed"},
          {"connection", "The Watch window's connection was lost"},
          {"ended", "The session ended"},
          {"refused", "The VM could not give it"}
        ] do
      released = %Event{type: "desktop.control_released", payload: %{run_id: "run-4", why: why}, actor: %{kind: :person, name: "tony"}}
      assert Summary.render(released) == %{title: "tony gave the VM's desktop back", detail: detail}
    end
  end

  test "a message is the person's own words, and another writer is named" do
    message = %Event{type: "message.sent", payload: %{text: "Ship it."}, actor: %{kind: :person, name: "the Director"}}

    assert Summary.render(message) == %{title: "You wrote", detail: "Ship it."}
    assert Summary.render(%{message | actor: %{kind: :person, name: "Sam"}}) == %{title: "Sam wrote", detail: "Ship it."}
  end

  test "an ask says where it came from, a plan whether it is the first, a proof how, an intervention what was done" do
    assert render("ask.recorded", %{text: "Keep it.", source: "message", from: "evt-1"}).title == "Ask changed by a message"
    assert render("ask.recorded", %{text: "Do part one.", source: "parent", from: "TP-1"}).title == "Ask given by TP-1"
    assert render("ask.recorded", %{text: "Do part one.", source: "parent"}).title == "Ask given by the parent ticket"

    assert render("plan.traced", %{gaps: [%{severity: "minor"}], earlier: []}) == %{title: "Plan traced", detail: "No major gap left"}
    assert render("plan.traced", %{gaps: [%{severity: "major"}], earlier: []}) == %{title: "Plan traced", detail: "1 major gap"}
    assert render("plan.written", %{version: 2, reason: "A sub-ticket ended.", summary: "Two parts."}) == %{title: "Plan changed", detail: "A sub-ticket ended."}

    for {by, title} <- [{"qa", "Check proved by QA"}, {"design", "Check proved against the design"}, {"attached", "Check proved by an attachment"}] do
      assert render("check.proved", %{check_id: "c1", by: by, details: "Seen."}) == %{title: title, detail: "c1 · Seen."}
    end

    several = %{check_id: "c1", by: "test", test: "a.test.ts: adds", tests: [%{file: "a.test.ts", name: "adds"}, %{file: "b.test.ts"}]}
    assert render("check.proved", several) == %{title: "Check proved by a test", detail: "c1 · a.test.ts: adds; b.test.ts"}

    for {action, title} <- [{"replanned", "Plan changed"}, {"canceled", "Canceled"}, {"replaced", "Replaced"}, {"added", "Added"}] do
      assert render("conductor.intervention", %{action: action, reason: "Why.", by: "TP-1"}).title == title <> " by the Conductor of TP-1"
    end

    assert render("conductor.intervention", %{}) == %{title: "Changed by the Conductor", detail: nil}
  end

  test "an event of an unknown type renders its type and no detail" do
    assert Summary.render(event("legacy.signal", %{name: "claim"})) == %{title: "legacy.signal", detail: nil}
    assert Summary.render(%Event{type: nil}) == %{title: "unknown event", detail: nil}
    assert Summary.render(%Event{type: "note", payload: nil}) == %{title: "Note added", detail: nil}
    assert Summary.render(%{type: "legacy.signal", payload: "not a map"}) == %{title: "legacy.signal", detail: nil}
  end

  test "a verdict's reason, when it has one, opens its detail" do
    assert render("verdict.recorded", %{kind: "code_review", outcome: "approve", head: "e051234abcdef", reason: "adds 300, changes 50, removes 2,100 lines. ok"}) ==
             %{title: "Code Review verdict: approve", detail: "adds 300, changes 50, removes 2,100 lines. ok · on e051234"}
  end

  test "a review round's verdict counts its findings and the ones missed earlier (TP-1516)" do
    round = %{kind: "code_review", outcome: "request_changes", head: "e051234abcdef", reason: "The fix is wrong."}

    assert render("verdict.recorded", Map.put(round, :details, %{findings_count: 3, missed_earlier: 2})).detail ==
             "3 findings · 2 missed earlier · The fix is wrong. · on e051234"

    assert render("verdict.recorded", Map.put(round, :details, %{"findings_count" => 1, "missed_earlier" => 0})).detail ==
             "1 finding · The fix is wrong. · on e051234"

    assert render("verdict.recorded", Map.put(round, :details, %{missed_earlier: "two"})).detail == "The fix is wrong. · on e051234"
  end

  test "a known type with a missing or malformed payload renders what it can" do
    for {type, _payload, _artifacts, _summary} <- @fixtures do
      assert %{title: title} = render(type, %{})
      assert is_binary(title) and title != ""
    end

    assert render("phase.entered", %{}) == %{title: "Entered a phase", detail: nil}
    assert render("run.ended", %{run_number: -1, duration_ms: "long", tokens: "many"}) == %{title: "Run ended", detail: nil}
    assert render("attempt.pushed", %{head: " "}) == %{title: "Attempt pushed", detail: nil}
    assert render("verdict.recorded", %{}) == %{title: "Review verdict", detail: nil}
    assert render("finding.recorded", %{evidence: [1, 2]}) == %{title: "QA found a defect", detail: nil}
    # An evidence written before TP-1680 kept its files' ids in its payload too.
    assert render("evidence", %{artifacts: "a-1"}) == %{title: "Evidence recorded with 1 file", detail: nil}
    assert render("evidence", %{caption: "Old", artifacts: ["a-1", "a-2"]}).title == "Evidence recorded with 2 files"
    assert render("drift.reverted", %{}) == %{title: "Moved back to its phase: it was moved to another state in Linear by hand", detail: nil}
    assert render("pause.set", %{}) == %{title: "Paused", detail: nil}
    assert render("pause.cleared", %{cleared: "all"}) == %{title: "Moving again", detail: nil}
    assert render("pause.cleared", %{cleared: [:junk, %{text: " "}]}) == %{title: "Moving again", detail: nil}
  end

  test "a free-text answer shows its first words; a question event missing its text still renders" do
    answer = "Ship it now, but only once the release notes name the new pause in plain words"
    assert render("question.answered", %{question_id: "q-1", answer: answer}).title == "You answered: Ship it now, but only once the release…"
    assert render("question.answered", %{question_id: "q-1", answer: "  Ship   it  "}).title == "You answered: Ship it"
    assert render("question.answered", %{}) == %{title: "You answered", detail: nil}
    assert render("question.asked", %{}) == %{title: "Asked you", detail: nil}
    assert render("question.withdrawn", %{}) == %{title: "Question withdrawn", detail: nil}
  end

  test "a park brought up to date reads the reason it was paused on, and a push naming no branch" do
    assert render("park.backfilled", %{added: ["releasable_reason", "push"]}) ==
             %{title: "Park brought up to date at start-up", detail: "paused it until you unblock it · pushed its work to its branch"}
  end

  test "a workspace sync names what it did, its heads left for Diagnostics" do
    heads = %{workspace_head: "aaa1111aaaa", pr_head: "bbb2222bbbb"}

    assert render("workspace.synced", Map.merge(heads, %{action: "none", head: "bbb2222bbbb"})).title == "Workspace already on the PR head bbb2222"
    assert render("workspace.synced", Map.merge(heads, %{action: "pushed", head: "aaa1111aaaa"})).title == "Workspace's unpushed head aaa1111 pushed to the PR"

    assert render("workspace.synced", Map.merge(heads, %{action: "reset_and_pushed", head: "ccc3333cccc", recorded_head: "ccc3333cccc"})) ==
             %{title: "Workspace reset to a run's unpushed head ccc3333 and pushed", detail: nil}

    assert render("workspace.synced", Map.merge(heads, %{action: "blocked", reason: "local changes (?? notes.txt)"})) ==
             %{title: "Workspace not synced: it holds local work", detail: "local changes (?? notes.txt)"}

    assert render("workspace.synced", Map.merge(heads, %{action: "failed", reason: ":boom"})).title == "Workspace could not be synced"
    assert render("workspace.synced", %{}) == %{title: "Workspace already on the PR head", detail: nil}
  end

  test "a workspace rebuild names why and the head it chose" do
    assert render("workspace.rebuilt", %{reason: "reclaim", winner: "branch", head: "aaa1111aaaa", branch_head: "aaa1111aaaa"}) ==
             %{title: "Workspace rebuilt on the branch head aaa1111", detail: "Its old workspace was reclaimed"}

    assert render("workspace.rebuilt", %{reason: "host_change", winner: "recorded", head: "ccc3333cccc", recorded_head: "ccc3333cccc"}) ==
             %{title: "Workspace rebuilt on a run's unpushed head ccc3333", detail: "Its last run was on another host"}

    assert render("workspace.rebuilt", %{reason: "missing_folder", winner: "main"}) ==
             %{title: "Workspace rebuilt from main: the ticket has no branch yet", detail: "Its workspace folder was missing"}

    assert render("workspace.rebuilt", %{reason: "stop", winner: "local", head: "ddd4444dddd", local_head: "ddd4444dddd"}) ==
             %{title: "Workspace rebuilt on its local branch head ddd4444", detail: "Its workspace was removed when its run was stopped"}

    assert render("workspace.rebuilt", %{reason: "terminal", winner: "pull_request", head: "bbb2222bbbb", pr_head: "bbb2222bbbb", orphaned_head: "eee5555eeee"}) ==
             %{
               title: "Workspace rebuilt on the PR head bbb2222",
               detail: "Its workspace was removed when it reached a terminal state · Its local work is kept aside"
             }

    assert render("workspace.rebuilt", %{reason: "cleanup", winner: "main"}).detail == "Symphony removed its workspace"

    for {reason, detail} <- [{"stop", "Its run was stopped"}, {"terminal", "The ticket reached a terminal state"}, {"cleanup", "Symphony cleaned it up"}] do
      assert render("workspace.removed", %{reason: reason}) == %{title: "Workspace removed", detail: detail}
    end
  end

  test "a pause reason's line keeps the capital of a name it opens on" do
    assert render("pause.set", %{reason: "ticket", text: "TP-12 has to finish first"}).title == "Paused: TP-12 has to finish first"
    assert render("pause.reason_added", %{reason: "environment", text: "GitHub is down"}).title == "Also paused: GitHub is down"
  end

  test "reads a stored record whose payload kept string keys" do
    record = %{type: "attempt.pushed", payload: %{"head" => "e051234abcdef", "attempt" => 2, "pr_url" => "https://github.com/o/r/pull/1"}}

    assert Summary.render(record) == %{title: "Attempt 2 pushed e051234", detail: "https://github.com/o/r/pull/1"}
  end

  describe "wording" do
    test "a site that moves says what happens of it at each stage, and what becomes of the data it left" do
      move = %{move_id: "mov_1", environment_id: "env_1", repository_id: "shop", name: "production", from_host_id: "hst_1", to_host_id: "hst_2", to: "sites-1"}
      title = fn attrs -> render("infrastructure.move_step", Map.merge(move, attrs)).title end

      assert for(stage <- ~w(stop_writes copy check switch check_public allow_writes), do: title.(%{state: "running", stage: stage})) == [
               "Saving turned off",
               "Copying the data to sites-1",
               "Checking the copy on sites-1",
               "Sending visitors to sites-1",
               "Checking that the site answers",
               "The site is on sites-1"
             ]

      assert title.(%{state: "failed"}) == "Saving again on the old host"
      assert title.(%{state: "done", old_copy: "removing"}) == "Removing the old copy of the data"
      assert title.(%{state: "done", old_copy: "removed"}) == "Old copy of the data removed"

      not_back = "The site did not come back on pc within 5 minutes: site-x is unhealthy."
      assert render("infrastructure.move_step", Map.merge(move, %{state: "failed", stage: "undo", not_back: not_back})) == %{title: "Site did not come back", detail: "shop production · " <> not_back}

      restarted = "The maintenance page on pc was unhealthy: Symphony started it again."

      assert render("infrastructure.move_step", Map.merge(move, %{state: "running", stage: "copy", maintenance_restarted: restarted})) ==
               %{title: "Maintenance page started again", detail: "shop production · " <> restarted}
    end

    test "each step of a VM that failed names what was asked" do
      titles = for step <- ~w(create stop start), do: render("infrastructure.host_vm_step_failed", %{host_id: "hst_2", machine_id: "hst_1", step: step, error: "x"}).title
      assert titles == ["Making the VM failed", "Host stop failed", "Host start failed"]
    end

    test "a finding's detail counts its class and screenshots when it has them, else it is the description" do
      base = %{class: "text truncated", severity: "minor", description: "The title ends mid-word"}

      assert render("finding.recorded", base).detail == "The title ends mid-word"
      assert render("finding.recorded", Map.put(base, :evidence, "shot-1")).detail == "1 screenshot"
      assert render("finding.recorded", Map.merge(base, %{class_count: 1, evidence: []})).detail == "1st finding of this class on this ticket"
      assert render("finding.recorded", Map.put(base, :class_count, 0)).detail == "The title ends mid-word"
      assert render("finding.recorded", base).title == "QA found text truncated"
      assert Summary.render(%{event("finding.recorded", Map.put(base, :step, "Step 2"), []) | supersedes: "01RESOLUTION"}).title == "QA reopened text truncated: Step 2"

      unclassified = %{base | class: "unclassified"} |> Map.merge(%{severity: "unrated", step: "Step 2", viewport: "1400×900 pt"})
      assert render("finding.recorded", unclassified).title == "QA found a defect at 1400×900 pt: Step 2"

      ordinals = [{2, "2nd"}, {4, "4th"}, {11, "11th"}, {12, "12th"}, {13, "13th"}, {21, "21st"}, {22, "22nd"}, {23, "23rd"}, {111, "111th"}]

      for {count, ordinal} <- ordinals do
        assert render("finding.recorded", Map.put(base, :class_count, count)).detail == "#{ordinal} finding of this class on this ticket"
      end
    end

    test "an attempt's detail is its intent, else its pull request link" do
      assert render("attempt.pushed", %{head: "e051234", pr_url: "https://github.com/o/r/pull/9"}) ==
               %{title: "Attempt pushed e051234", detail: "https://github.com/o/r/pull/9"}

      assert render("attempt.pushed", %{head: "e051234"}).detail == nil
    end

    test "a run's detail reads its duration, tokens and transcript" do
      ended = fn payload, artifacts -> render("run.ended", Map.merge(%{run_id: "r", exit: "handoff"}, payload), artifacts) end

      assert ended.(%{}, []) == %{title: "Run ended: handoff", detail: nil}
      assert ended.(%{run_kind: "qa", duration_ms: 45_500, tokens: 999}, ["artifact-1"]).detail == "45 s · 999 tokens"
      assert ended.(%{run_kind: "qa"}, []).title == "QA ended: handoff"
      assert ended.(%{run_kind: "new_kind", run_number: 2}, []).title == "New kind #2 ended: handoff"
      assert ended.(%{run_kind: "ci_fix", run_number: 1}, []).title == "CI fix #1 ended: handoff"
      assert ended.(%{run_kind: "review_feedback"}, []).title == "Feedback ended: handoff"
      assert ended.(%{duration_ms: 3_600_000, tokens: 12_500}, []).detail == "1 h · 12.5K tokens"
      assert ended.(%{duration_ms: 5_400_000, tokens: 2_000_000}, []).detail == "1 h 30 min · 2M tokens"
      assert ended.(%{tokens: %{total_tokens: 850_000, input_tokens: 800_000}}, []).detail == "850K tokens"
      assert ended.(%{tokens: %{"total_tokens" => 1_000}}, []).detail == "1K tokens"
      # The transcript is the one the payload names: an artifact id is a sha256, never "transcript…".
      assert ended.(%{transcript: @transcript}, [@transcript]).detail == "transcript"
      assert ended.(%{duration_ms: 45_500, transcript: @transcript}, [@transcript]).detail == "45 s · transcript"
      assert ended.(%{}, [@transcript]).detail == nil
    end

    test "a run start without its kind, number, state or head" do
      assert render("run.started", %{run_id: "r", run_kind: "implementation"}) == %{title: "Code started", detail: nil}
    end

    test "a decision reads as asked, then answered or withdrawn" do
      assert render("decision.requested", %{question: "Ship it?"}).detail == "Ship it?"
      assert render("decision.requested", %{}).detail == nil
      assert render("decision.recorded", %{answer: "Yes"}) == %{title: "The Director ruled", detail: "Yes"}
    end

    test "each person action" do
      assert render("person.action", %{action: "move", to: "Rework", from: "QA"}) == %{title: "The Director moved the ticket to Rework", detail: "from QA"}
      assert render("person.action", %{action: "move", move: "backlog"}).title == "The Director moved the ticket to backlog"
      assert render("person.action", %{action: "move"}).title == "The Director moved the ticket"
      assert render("person.action", %{action: "restart_host", host_id: "hst_2"}) == %{title: "The Director asked to restart the host", detail: nil}
      assert render("person.action", %{action: "recreate_host", host_id: "hst_2"}).title == "The Director asked to recreate the host"
      assert render("person.action", %{action: "attach_host_vm", host_id: "hst_1"}).title == "The Director gave the machine its earlier host VM"
      assert render("person.action", %{action: "change_host_vm_settings", host_id: "hst_1", by: "mac_app", cpu_cores: 8}).title == "The Director changed the host VM's settings"

      assert render("person.action", %{action: "change_host_limits", host_id: "hst_1"}).title == "The Director changed how much work the host takes"
      assert render("person.action", %{action: "rename_host", host_id: "hst_1"}).title == "The Director renamed the host"
      assert render("person.action", %{action: "change_job_vm", host_id: "hst_1"}).title == "The Director changed the Mac's job VM"
      assert render("person.action", %{action: "change_ticket_vm", host_id: "hst_1"}).title == "The Director changed the Mac's ticket VMs"
      assert render("person.action", %{action: "delete_host", host_id: "hst_2"}).title == "The Director deleted a host VM"
      assert render("person.action", %{action: "delete_macos_vm", host_id: "hst_1"}).title == "The Director deleted a VM of a Mac"

      assert render("infrastructure.macos_vms_changed", %{host_id: "hst_1", name: "symphony-job-web", asked_by: "Tony"}) == %{title: "Delete of a Mac's VM asked by you", detail: "symphony-job-web"}

      assert render("infrastructure.macos_vms_changed", %{host_id: "hst_1", name: "symphony-job-web", error: "a job runs in it"}) ==
               %{title: "A Mac's VM was not deleted", detail: "symphony-job-web · a job runs in it"}

      assert render("infrastructure.host_vm_recovery", %{host_id: "hst_2", machine_id: "hst_1", step: "delete", by: "director", reason: "Deleted by Tony."}).title == "Host delete asked by you"
      assert render("infrastructure.host_vm_step_failed", %{host_id: "hst_2", machine_id: "hst_1", step: "delete", error: "the disk is in use"}).title == "Host delete failed"

      assert render("infrastructure.host_vm_step_failed", %{host_id: "hst_2", machine_id: "hst_1", step: "restart", error: "Start-VM failed"}) ==
               %{title: "Host restart failed", detail: "Start-VM failed"}

      assert render("infrastructure.agent_update", %{host_id: "hst_2", outcome: "sent"}) == %{title: "Agent update sent", detail: nil}
      assert render("infrastructure.agent_update", %{host_id: "hst_2", outcome: "updated"}).title == "Agent updated"
      assert render("infrastructure.agent_update", %{host_id: "hst_2", outcome: "refused", error: "a run is going"}) == %{title: "Agent update refused", detail: "a run is going"}

      # A force recorded before forcing was removed (TP-1611) still reads as it did.
      assert render("person.action", %{action: "force"}).title == "The Director forced a dispatch"
      assert render("person.action", %{action: "unblock"}).title == "The Director unblocked the ticket"
      assert render("person.action", %{action: "restart"}).title == "The Director restarted the ticket"
      assert render("person.action", %{action: "add_blocker", blocker: "TP-12"}).title == "The Director added TP-12 as a blocker"
      assert render("person.action", %{action: "remove_blocker", blocker: "TP-12"}).title == "The Director removed TP-12 as a blocker"
      assert render("person.action", %{action: "add_blocker"}).title == "The Director added a ticket as a blocker"
      assert render("person.action", %{action: "remove_blocker"}).title == "The Director removed a ticket as a blocker"
      assert render("person.action", %{action: "add_dependency", blocker: "TP-12", kind: "released"}).title == "The Director made the ticket depend on TP-12"
      assert render("person.action", %{action: "remove_dependency", blocker: "TP-12"}).title == "The Director removed the ticket's dependency on TP-12"
      assert render("person.action", %{action: "add_dependency"}).title == "The Director made the ticket depend on a ticket"
      assert render("person.action", %{action: "remove_dependency"}).title == "The Director removed the ticket's dependency on a ticket"
      assert render("person.action", %{action: "set_priority", from: "Low", to: "Urgent"}) |> Map.take([:title, :detail]) == %{title: "The Director set the priority to Urgent", detail: "from Low"}
      assert render("person.action", %{action: "set_priority"}).title == "The Director set the priority to another priority"
      assert render("person.action", %{action: "add_label", label: "qa:skip"}).title == "The Director added the qa:skip label"
      assert render("person.action", %{action: "remove_label", label: "plan"}).title == "The Director removed the plan label"
      assert render("person.action", %{action: "add_label"}).title == "The Director added a label"
      assert render("person.action", %{action: "decide"}).title == "The Director acted: decide"
      assert render("person.action", %{action: "set_due_date"}).title == "The Director acted: set due date"
      assert render("person.action", %{}).title == "The Director acted"
    end

    test "a checklist answer and an evidence without files" do
      assert render("checklist.answered", %{answer: "Yes"}).detail == "Yes"
      assert render("evidence", %{caption: "After"}) == %{title: "Evidence recorded", detail: "After"}
      assert render("evidence", %{caption: "Step 2", artifacts: ["a"], environment: "live"}).title == "Evidence recorded with 1 file, on the live server"
      assert render("evidence", %{caption: "Step 1", environment: "fixture"}).title == "Evidence recorded, on the fixtures"
      assert render("evidence", %{caption: "Step 1", environment: "host"}).title == "Evidence recorded, on the host's sandbox"
      assert render("evidence", %{caption: "Step 1", environment: "elsewhere"}).title == "Evidence recorded"
    end

    test "a host VM recovery names who asked for its step" do
      title = fn step, by -> render("infrastructure.host_vm_recovery", %{host_id: "h", machine_id: "m", step: step, by: by, reason: "r"}).title end

      assert title.("recreate", "director") == "Host recreate asked by you"
      assert title.("recreate", "symphony") == "Host recreate asked by Symphony"
      assert title.("restart", "director") == "Host restart asked by you"
      assert title.("restart", "symphony") == "Host restart asked by Symphony"
    end
  end

  describe "a step's line" do
    @build %{step_id: "build", title: "Build", mode: "machine"}

    test "one line per outcome" do
      completed = fn attrs -> render("step.completed", Map.merge(@build, attrs)) end

      assert completed.(%{title: "Tests", outcome: "passed", duration_ms: 125_000}) == %{title: "Tests passed in 2 min", detail: nil}
      assert completed.(%{outcome: "passed"}) == %{title: "Build passed", detail: nil}
      assert completed.(%{outcome: "paused", question_id: "q-1"}) == %{title: "Paused on your answer", detail: "Build"}
      assert completed.(%{title: "Checks", outcome: "skipped", reason: "no Elixir changed"}) == %{title: "Checks skipped: no Elixir changed", detail: nil}

      assert completed.(%{outcome: "empty", reason: "the repository's manifest has no generated check"}) ==
               %{title: "Build had nothing to run: the repository's manifest has no generated check", detail: nil}

      assert completed.(%{outcome: "failed", returns_to: "code", duration_ms: 45_000}) == %{title: "Build failed after 45 s: back to step code", detail: nil}
      assert completed.(%{outcome: "failed"}) == %{title: "Build failed", detail: nil}
    end

    test "a failed step that ends the run says so, and that it failed twice on the same inputs when that is why" do
      ends = %{outcome: "failed", returns_to: "end", returns_to_title: "the end of the run", reason: "`mix compile` exited 1"}
      completed = fn attrs -> render("step.completed", @build |> Map.merge(ends) |> Map.merge(attrs)) end

      assert completed.(%{duration_ms: 240_000}) == %{title: "Build failed after 4 min: the run ends here", detail: "`mix compile` exited 1"}

      # As the step's end is recorded, and as it is read back from a report.
      for details <- [%{failed_on_same_inputs: true}, %{"failed_on_same_inputs" => true}] do
        assert completed.(%{signal_details: details}) ==
                 %{title: "Build failed: the run ends here", detail: "it failed twice on the same inputs · `mix compile` exited 1"}
      end

      assert completed.(%{signal_details: %{failed_tests: ["a"]}}).detail == "`mix compile` exited 1"

      # A QA pass's step names no title for the end.
      assert completed.(%{title: "Reviewing", mode: "delegated", returns_to_title: nil}) ==
               %{title: "Step failed", detail: "Reviewing · the run ends here · `mix compile` exited 1"}
    end

    test "a delegated step's title and reason are the agent's words, so they stay in the detail" do
      delegated = %{step_id: "code", title: "Writing the code", mode: "delegated"}

      assert render("step.started", delegated) == %{title: "Step started", detail: "Writing the code"}
      assert render("step.completed", Map.put(delegated, :outcome, "passed")) == %{title: "Step passed", detail: "Writing the code"}

      assert render("step.completed", Map.merge(delegated, %{outcome: "skipped", reason: "nothing to change"})) ==
               %{title: "Step skipped", detail: "Writing the code · nothing to change"}

      assert render("step.completed", Map.merge(delegated, %{outcome: "failed", returns_to: "code", returns_to_title: "writing the code", duration_ms: 240_000})) ==
               %{title: "Step failed after 4 min", detail: "Writing the code · back to writing the code"}

      assert render("step.completed", Map.merge(delegated, %{outcome: "failed", returns_to: "code"})) ==
               %{title: "Step failed", detail: "Writing the code · back to step code"}
    end

    test "a step's own answer, failure reason and verdict summary are in its detail, never in a note" do
      completed = fn attrs -> render("step.completed", Map.merge(@build, attrs)) end

      answered = %{outcome: "passed", answer: [%{label: "layout", value: "two columns"}, %{"label" => "reason", "value" => String.duplicate("v", 400)}]}
      assert %{title: "Build passed", detail: detail} = completed.(answered)
      assert detail =~ "layout: two columns"
      assert detail =~ ~r/reason: v+…/

      result = %{status: "blocked", expected: "Rows", actual: "Empty state"}
      assert completed.(%{outcome: "passed", result: result, verdict_summary: "Blocked."}) == %{title: "Build passed", detail: "blocked · Empty state · Blocked."}
      assert completed.(%{outcome: "passed", result: %{status: "pass"}}) == %{title: "Build passed", detail: "pass"}

      results = [%{step: 1, status: "pass", expected: "Rows", actual: "Rows show"}, %{step: 2, status: "fail", expected: "A", actual: "B"}]
      assert completed.(%{outcome: "passed", results: results}) == %{title: "Build passed", detail: "Step 1: pass · Rows show · Step 2: fail · B"}

      assert completed.(%{outcome: "failed", returns_to: "code", reason: "refused twice"}) ==
               %{title: "Build failed: back to step code", detail: "refused twice"}

      delegated = %{step_id: "code", title: "Writing the code", mode: "delegated", outcome: "failed", returns_to: "code", reason: "no end"}
      assert render("step.completed", delegated) == %{title: "Step failed", detail: "Writing the code · back to step code · no end"}
    end

    test "a step stored before its outcome was recorded, and a stored step.skipped, still read" do
      assert render("step.completed", %{title: "Open the Activity tab", mode: "orchestrated"}) == %{title: "Open the Activity tab completed", detail: nil}
      assert render("step.completed", %{title: "Open the Activity tab", mode: "output"}) == %{title: "Step completed", detail: "Open the Activity tab"}
      assert render("step.skipped", %{title: "Open the Activity tab", mode: "output"}) == %{title: "Step skipped", detail: "Open the Activity tab"}
    end
  end

  describe "run_group/1" do
    defp run_event(seq, type, payload), do: %Event{seq: seq, type: type, payload: payload, run_id: "run-1"}

    @started %{run_id: "run-1", run_kind: "implementation", run_number: 2, state: "In Progress"}

    test "while the run is under way, its line names the step it is on" do
      started = run_event(1, "run.started", @started)
      build = run_event(2, "step.started", Map.put(@build, :command, "mix compile"))
      code = run_event(4, "step.started", %{step_id: "code", title: "Writing the code", mode: "delegated"})
      failed = run_event(3, "step.completed", Map.merge(@build, %{outcome: "failed", returns_to: "code"}))
      paused = run_event(5, "step.completed", %{step_id: "code", title: "Writing the code", mode: "delegated", outcome: "paused", question_id: "q-1"})

      assert Summary.run_group([started]) == %{title: "Code #2 started", detail: "in In Progress"}
      assert Summary.run_group([started, build]) == %{title: "Code #2 running: Build", detail: nil}
      # Between steps the run reads as started.
      assert Summary.run_group([started, build, failed]) == %{title: "Code #2 started", detail: "in In Progress"}
      assert Summary.run_group([started, build, failed, code]) == %{title: "Code #2 running a step", detail: "Writing the code"}
      assert Summary.run_group([started, build, failed, code, paused]) == %{title: "Code #2 paused on your answer", detail: "Writing the code"}
    end

    test "once the run ended, its line is its end's; a run with neither reads nil" do
      started = run_event(1, "run.started", @started)
      build = run_event(2, "step.started", Map.put(@build, :command, "mix compile"))
      ended = run_event(3, "run.ended", %{run_id: "run-1", run_kind: "implementation", run_number: 2, exit: "handoff"})

      assert Summary.run_group([started, build, ended]) == %{title: "Code #2 ended: handoff", detail: nil}
      assert Summary.run_group([build]) == nil
      assert Summary.run_group([]) == nil
    end
  end

  describe "run_outcome/2" do
    defp ended(exit), do: %Event{seq: 9, type: "run.ended", payload: %{run_id: "run-1", exit: exit}, run_id: "run-1"}
    defp verdict(kind, outcome), do: %Event{type: "verdict.recorded", payload: %{kind: kind, outcome: outcome}}

    test "an ended run comes out as the question it asked, else its verdict, else how it ended" do
      started = %Event{seq: 1, type: "run.started", payload: @started, run_id: "run-1"}
      paused = %Event{seq: 2, type: "step.completed", payload: %{step_id: "code", outcome: "paused", question_id: "q-1"}, run_id: "run-1"}
      passed = %Event{seq: 2, type: "step.completed", payload: %{step_id: "code", outcome: "passed"}, run_id: "run-1"}

      assert Summary.run_outcome([started], nil) == nil
      assert Summary.run_outcome([started, paused, ended("ended normally")], verdict("code_review", "approve")) == "Asked you a question"
      assert Summary.run_outcome([started, passed, ended("handoff")], verdict("code_review", "approve")) == "Approved"
      assert Summary.run_outcome([started, ended("handoff")], verdict("code_review", "rework")) == "Sent back to Rework"
      assert Summary.run_outcome([started, ended("handoff")], verdict("code_review", "request_changes")) == "Sent back to Rework"
      assert Summary.run_outcome([started, ended("handoff")], verdict("code_review", "block")) == "Raised a decision for you"
      assert Summary.run_outcome([started, ended("ended normally")], verdict("qa", "pass")) == "Every walkthrough step passed"
      assert Summary.run_outcome([started, ended("ended normally")], verdict("qa", "fail")) == "Sent back to Rework"
      assert Summary.run_outcome([started, ended("ended normally")], verdict("qa", "skip")) == "QA skipped"
      # A verdict the table doesn't name says nothing; the run's end does.
      assert Summary.run_outcome([started, ended("handoff")], verdict("epic_review", "pass")) == "Pushed and handed off"
      assert Summary.run_outcome([started, ended("handoff")], %Event{type: "verdict.recorded", payload: nil}) == "Pushed and handed off"
    end

    test "only a run whose kind pushes is pushed and handed off" do
      pushed = fn kind ->
        started = %Event{seq: 1, type: "run.started", payload: %{run_id: "run-1", run_kind: kind}, run_id: "run-1"}
        Summary.run_outcome([started, ended("handoff")], nil)
      end

      for kind <- ~w(implementation rework review_feedback ci_fix), do: assert(pushed.(kind) == "Pushed and handed off")
      for kind <- ~w(code_review qa epic_review landing conductor), do: assert(pushed.(kind) == nil)
      # The kind on the run's end is enough, and a run whose kind Symphony didn't record says nothing.
      step = %Event{seq: 2, type: "step.completed", payload: %{step_id: "code", outcome: "passed"}, run_id: "run-1"}
      assert Summary.run_outcome([step, %Event{ended("handoff") | payload: %{exit: "handoff", run_kind: "rework"}}], nil) == "Pushed and handed off"
      assert Summary.run_outcome([ended("handoff")], nil) == nil
    end

    test "how a run ended, in a person's words" do
      outcome = &Summary.run_outcome([%Event{seq: 1, type: "run.started", payload: %{run_kind: "implementation"}}, ended(&1)], nil)

      assert outcome.("handoff") == "Pushed and handed off"
      assert outcome.("usage limit") == "Stopped at the usage limit"
      assert outcome.("model API unreachable") == "Couldn't reach the model"
      assert outcome.("waiting for CI") == "Ended to wait for CI"
      assert outcome.("stopped: its ticket moved to Done") == "Stopped: its ticket moved to Done"
      assert outcome.("failed (exit status 1)") == "Failed"
      assert outcome.("token budget spent (12M tokens of a 10M limit)") == "Stopped: its token budget was spent"
      assert outcome.("ended normally") == nil
      assert outcome.(nil) == nil
    end
  end

  describe "bounds" do
    test "agent-supplied strings appear only in the detail, one line, cut at 200 characters with an ellipsis" do
      for {type, payload} <- [
            {"decision.requested", %{title: @long, question: @long}},
            {"decision.recorded", %{answer: @long}},
            {"decision.withdrawn", %{title: @long}},
            {"step.started", %{step_id: "s", title: @long, mode: "delegated"}},
            {"step.completed", %{step_id: "s", title: @long, mode: "delegated", outcome: "passed"}},
            {"step.completed", %{step_id: "s", title: "Looking", mode: "delegated", outcome: "skipped", reason: @long}},
            {"step.completed", %{step_id: "s", title: "Look", mode: "delegated", outcome: "failed", returns_to: "code", returns_to_title: @long}},
            {"evidence", %{caption: @long}},
            {"finding.resolved", %{finding_id: "f", how: @long}},
            {"checklist.answered", %{item: @long, answer: @long}},
            {"note", %{text: @long}},
            {"attempt.pushed", %{head: "e051234", intent: @long}}
          ] do
        %{title: title, detail: detail} = render(type, payload)

        refute title =~ "word", type
        assert String.length(detail) == 200, type
        assert String.ends_with?(detail, "word…"), type
      end

      assert render("note", %{text: "first line\n\n  second\tline  "}).detail == "first line second line"
    end

    test "titles are at most 120 characters" do
      %{title: title, detail: detail} =
        render("finding.recorded", %{class: String.duplicate("c", 100), viewport: String.duplicate("v", 100), step: "s", description: "d"})

      assert String.length(title) == 120
      assert String.ends_with?(title, "v…")
      assert detail == "d"

      for {type, payload, artifacts, _summary} <- @fixtures do
        assert String.length(Summary.render(event(type, payload, artifacts)).title) <= 120
      end
    end
  end

  describe "in a person's words" do
    @sha "2c8b2528430c3d0b69cca1e740b4c563dbb66c9e"
    @watcher_reason "the PR watcher (R24): Checks are running on PR [tonypine/symphony#894](https://linear.app/t/review/tp-1463-abc)'s head"
    @old_note "QA waits on the PR watcher · head #{@sha} · reason #{@watcher_reason} · status running (qa_head_not_green)"
    @rule_setter %{kind: "rule", name: "PR watcher R24"}

    # Every type the feed can emit, each with the codes, rule rows and full hashes Symphony keeps in
    # its payload.
    @coded [
      {"phase.entered", %{to: "Merging", from: "QA", via: "qa_pass", reason: "every journey verified", signal: "review verdict"}},
      {"hold.set", %{kind: "blocked", reason: "Blocked by #{@watcher_reason}"}},
      {"hold.cleared", %{kind: "blocked", by: "hold_cleared"}},
      {"run.started", %{run_id: "run_1", run_kind: "ci_fix", run_number: 2, state: "CI Fix", head: @sha, model: "claude-opus-5-5", effort: "medium"}},
      {"run.started_by_person", %{run_id: "run_1", by: "the Director", note: "see #{@sha}"}},
      {"run.ended", %{run_id: "run_1", run_kind: "pre_push_review", exit: "handoff_missing", model: "claude-opus-5-5", effort: "medium", head: @sha, unpushed_head: @sha}},
      {"attempt.pushed", %{head: @sha, attempt: 2, intent: "Push #{@sha}"}},
      {"run.changed",
       %{
         run_id: "run_1",
         start_head: @sha,
         head: @sha,
         files: [%{path: "lib/a_b.ex", status: "renamed", from: "lib/c.ex"}],
         file_count: 1,
         commit_count: 0
       }},
      {"verdict.recorded", %{kind: "code_review", outcome: "changes_requested", head: @sha, reason: "every journey verified (qa_pass)"}},
      {"decision.requested", %{title: "Ship it", question: "Ship #{@sha}?"}},
      {"decision.recorded", %{answer: "Yes", request: "req_1", key: "decision_key"}},
      {"decision.withdrawn", %{title: "Ship it", request: "req_1"}},
      {"question.asked", %{question_id: "q_1", title: "Ship it", question: "Ship it?", step: "write_code"}},
      {"question.answered", %{question_id: "q_1", answer: "Yes", scope: "ticket"}},
      {"question.answer_delivered", %{question_id: "q_1", run_id: "run-1"}},
      {"question.answer_corrected", %{question_id: "q_1", run_id: "run-1", delivery_id: "q_1:1"}},
      {"question.withdrawn", %{question_id: "q_1", reason: "The ticket moved", cause: "ticket_moved"}},
      {"question.reopened", %{question_id: "q_1", title: "Ship it"}},
      {"question.not_asked", %{title: "Ship it", question: "Ship it?", cap: 5}},
      {"person.action", %{action: "add_blocker", blocker: "TP-12"}},
      {"step.started", %{step_id: "pre_push", title: "Pre-push checks", mode: "machine", command: "mix test test/foo_bar_test.exs"}},
      {"step.completed", %{step_id: "pre_push", title: "Pre-push checks", mode: "machine", outcome: "failed", returns_to: "write_code"}},
      {"evidence", %{caption: "After the fix on #{@sha}", environment: "live", status: "pass"}},
      {"finding.recorded", %{class: "visual_mismatch", severity: "major", description: "Cut at the edge", step: "Step 2"}},
      {"finding.resolved", %{finding_id: "f_1", how: "Wrapped it", head: @sha}},
      {"finding.confirmed", %{finding_id: "f_1", resolution: "r_1", head: @sha}},
      {"tests.ran", %{passed: 12, failed: 0}},
      {"checks.ran", %{findings: 0, formatted: 0}},
      {"code.looked", %{tool: "code_read", ref: "origin/main", found: 0}},
      {"checklist.answered", %{item: "Dark mode", answer: "Yes"}},
      {"ticket.cancelled", %{from: "Backlog", to: "Canceled"}},
      {"ticket.moved", %{from: "Backlog", to: "Todo"}},
      {"drift.detected", %{record_phase: "QA", linear_phase: "Done"}},
      {"drift.reverted", %{record_phase: "QA", linear_phase: "Done"}},
      {"drift.revert_failed", %{record_phase: "QA", linear_phase: "Done", error: "the PR watcher (R24) timed out (linear_timeout)"}},
      {"pause.set", %{reason: "ticket", text: "Waiting for TP-1 to finish", set_by: @rule_setter}},
      {"pause.reason_added", %{reason: "build", text: "Waiting for the build", set_by: @rule_setter}},
      {"pause.reason_cleared", %{reason: "build", text: "Waiting for the build", by: @rule_setter}},
      {"pause.cleared", %{cleared: [%{reason: "build", text: "Waiting for the build of #{@sha}"}], by: @rule_setter}},
      {"situation.changed", %{to: "waiting_for_ci", from: "working", word: "Waiting for CI", cause: "Checks are running (qa_head_not_green)"}},
      {"park.backfilled", %{added: ["releasable_reason", "push"], branch: "auto/TP-1"}},
      {"workspace.synced", %{workspace_head: @sha, pr_head: @sha, winner: "equal", action: "none", head: @sha, recorded_head: @sha}},
      {"workspace.rebuilt", %{reason: "missing_folder", branch: "auto/TP-1", winner: "recorded", head: @sha, recorded_head: @sha, orphaned_head: @sha}},
      {"workspace.removed", %{reason: "age_gc"}},
      {"rule.action", %{rule: "PR watcher R29", action: "auto_merge", text: "#{@watcher_reason}: auto-merge on for #{@sha}", head: @sha}},
      {"ticket.filed", %{identifier: "TP-1500", kind: "follow_up", title: "Split the parser"}},
      {"ticket.filed_from", %{from: "TP-1500", by: "conductor", kind: "split_off"}},
      {"brief.written", %{text: "Plain words.", walkthrough: "Read it."}},
      {"conductor.update", %{junction: "before_merge", text: "QA passed every step; it merges next."}},
      {"conductor.instructions", %{junction: "after_rework", text: "Walk the empty state first."}},
      {"services.attached", %{junction: "grooming", services: ["redis"]}},
      {"conductor.steer", %{text: "Read the failing test before you change the code again.", when: "next_turn", trigger: "step_failed"}},
      {"report.published", %{run_id: "report_1", text: "TP-1 merged."}},
      {"infrastructure.provider_account_added", %{account_id: "pac_1", provider_id: "prv_magalu", name: "Magalu · main"}},
      {"infrastructure.provider_account_removed", %{account_id: "pac_1", provider_id: "prv_magalu", name: "Magalu · main"}},
      {"infrastructure.domain_provider_account_added", %{account_id: "dpa_1", domain_provider_id: "dpv_cloudflare", name: "Cloudflare"}},
      {"infrastructure.domain_provider_account_removed", %{account_id: "dpa_1", domain_provider_id: "dpv_cloudflare", name: "Cloudflare"}},
      {"infrastructure.address_chosen", %{address_id: "pad_1", via: "tailscale", hostname: "symphony.example.com", account_id: "pac_1"}},
      {"infrastructure.address_checked", %{address_id: "pad_1", hostname: "symphony.example.com", result: "ok", checks: %{"reachable" => true}}},
      {"infrastructure.address_failed", %{address_id: "pad_1", hostname: "symphony.example.com", reason: "Funnel isn't on."}},
      {"infrastructure.address_activated", %{address_id: "pad_1", hostname: "symphony.example.com"}},
      {"infrastructure.address_consumers_moved", %{address_id: "pad_1", hostname: "symphony.example.com", github: "failed", linear: "moved", hosts: "moved", reason: "GitHub refused."}},
      {"infrastructure.address_retired", %{address_id: "pad_1", hostname: "symphony.example.com"}},
      {"infrastructure.address_step", %{address_id: "pad_1", hostname: "symphony.example.com", step: "Waiting for DNS"}},
      {"infrastructure.provider_account_checked",
       %{account_id: "pac_1", provider_id: "prv_magalu", name: "Magalu · main", result: "refused", reason: "The API key was refused (401).", checked_at: "2026-12-03T06:10:02Z"}},
      {"infrastructure.domain_provider_account_checked",
       %{account_id: "dpa_1", domain_provider_id: "dpv_cloudflare", name: "Cloudflare", result: "ok", checked_at: "2026-12-03T06:10:02Z", zones: ["mayor.com.br"]}},
      {"infrastructure.enrolment_token_minted", %{secret_id: "sec_1", owner_id: "pac_owned", expires_at: "2026-12-03T18:00:00Z"}},
      {"infrastructure.host_enrolled", %{host_id: "hst_1", provider_account_id: "pac_owned", name: "windows-vm", secret_id: "sec_1"}},
      {"infrastructure.environment_saved", %{environment_id: "env_1", repository_id: "mayor", name: "production", revision_id: "enr_1", number: 3, host_id: "hst_1"}},
      {"infrastructure.deploy_started",
       %{deploy_id: "dep_1", environment_id: "env_1", repository_id: "storefront", name: "production", host_id: "hst_1", commit: "8c1f2ab9d3e4f5a6b7c8", state: "running"}},
      {"infrastructure.deploy_step",
       %{deploy_id: "dep_1", environment_id: "env_1", repository_id: "storefront", name: "production", host_id: "hst_1", commit: "8c1f2ab9d3e4f5a6b7c8", state: "running"}},
      {"infrastructure.deploy_finished",
       %{deploy_id: "dep_1", environment_id: "env_1", repository_id: "storefront", name: "production", host_id: "hst_1", commit: "8c1f2ab9d3e4f5a6b7c8", state: "live"}},
      {"infrastructure.deploy_trouble",
       %{deploy_id: "dep_1", environment_id: "env_1", repository_id: "storefront", name: "production", host_id: "hst_1", deploy_state: "live", cause: "Cloudflare answered 500."}},
      {"infrastructure.deploy_trouble_over", %{deploy_id: "dep_1", environment_id: "env_1", repository_id: "storefront", name: "production", host_id: "hst_1"}},
      {"infrastructure.move_started",
       %{
         move_id: "mov_1",
         environment_id: "env_1",
         repository_id: "storefront",
         name: "production",
         from_host_id: "hst_1",
         to_host_id: "hst_2",
         to: "sites-1",
         state: "running",
         stage: "start_beside"
       }},
      {"infrastructure.move_step",
       %{
         move_id: "mov_1",
         environment_id: "env_1",
         repository_id: "storefront",
         name: "production",
         from_host_id: "hst_1",
         to_host_id: "hst_2",
         to: "sites-1",
         state: "running",
         stage: "stop_writes"
       }},
      {"infrastructure.move_finished",
       %{
         move_id: "mov_1",
         environment_id: "env_1",
         repository_id: "storefront",
         name: "production",
         from_host_id: "hst_1",
         to_host_id: "hst_2",
         to: "sites-1",
         state: "done"
       }},
      {"infrastructure.environment_adopted", %{deploy_id: "dep_1", environment_id: "env_1", repository_id: "storefront", name: "production", host_id: "hst_1", project: "by-hand"}},
      {"infrastructure.environment_removing", %{environment_id: "env_1", repository_id: "shop", name: "preview", state: "failed", cause: "volume is in use"}},
      {"infrastructure.environment_removed", %{environment_id: "env_1", repository_id: "shop", name: "preview"}},
      {"infrastructure.published_images_read", %{registry: "ghcr.io"}},
      {"infrastructure.versions_changed", %{repository_id: "web"}},
      {"infrastructure.version_rerun", %{repository_id: "web", commit: "abb05cf1234567", refusal: "GitHub refused: Not Found (HTTP 404)."}},
      {"infrastructure.host_manifest_rendered", %{host_manifest_id: "hmf_1", host_id: "hst_1", environment_revision_ids: []}},
      {"infrastructure.host_reported", %{host_report_id: "hrp_1", host_id: "hst_1", status: "failed"}},
      {"infrastructure.secret_put", %{secret_id: "sec_1", kind: "opentofu_state", owner_id: "hst_1"}},
      {"infrastructure.secret_refused", %{secret_id: "sec_1", name: "@symphony/image-pull:ghcr.io", host_id: "hst_1"}},
      {"infrastructure.secret_removed", %{secret_id: "sec_1", name: "@symphony/CLAUDE_CODE_OAUTH_TOKEN"}},
      {"infrastructure.host_vm_added", %{host_id: "hst_2", machine_id: "hst_1", name: "symphony-host"}},
      {"infrastructure.host_vm_recovery", %{host_id: "hst_2", machine_id: "hst_1", step: "recreate", by: "director", reason: "The Director asked to recreate the host."}},
      {"infrastructure.host_vm_step_failed", %{host_id: "hst_2", machine_id: "hst_1", step: "recreate", error: "the cloud image: offline"}},
      {"infrastructure.host_vm_kept", %{host_id: "hst_2", machine_id: "hst_1", reason: "symphony-host holds app (1 container)."}},
      {"infrastructure.sandbox_not_removed", %{host_id: "hst_2", sandbox: "web-issue-1", run_id: "issue-1-10-1"}},
      {"infrastructure.github_job_not_rerun", %{github_job_id: 7, repository_id: "web", cause: "GitHub's answer could not be read"}},
      {"infrastructure.github_runners_failing", %{host_id: "hst_2", name: "linux-2", repository_id: "web", failures: 3, cause: "It could not start: its disks: no such volume"}},
      {"infrastructure.github_job_changed", %{github_job_id: 7, repository_id: "web", state: "completed"}},
      {"infrastructure.github_runner_changed", %{runner_id: "rnr_1", host_id: "hst_2", repository_id: "web", state: "ended"}},
      {"infrastructure.host_vm_erase_allowed", %{host_id: "hst_2", machine_id: "hst_1", lost_run_ids: []}},
      {"infrastructure.host_vm_attached", %{host_id: "hst_2", machine_id: "hst_1", previous_machine_id: "hst_0", name: "symphony-host"}},
      {"infrastructure.host_recovered", %{host_id: "hst_2", step: "recreate"}},
      {"infrastructure.host_vm_replace", %{host_id: "hst_2", machine_id: "hst_1", by: "Tony"}},
      {"infrastructure.host_vm_replace_stopped", %{host_id: "hst_2", machine_id: "hst_1", by: "Tony", why: "A site is on it."}},
      {"infrastructure.host_vm_replaced", %{host_id: "hst_2", machine_id: "hst_1", by: "Tony"}},
      {"infrastructure.agent_update",
       %{
         host_id: "hst_2",
         from: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
         to: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
         outcome: "failed",
         error: "timed out"
       }},
      {"infrastructure.pairing_code_minted", %{owner_id: "pac_owned", expires_at: "2026-12-08T12:10:00Z"}},
      {"infrastructure.machine_paired", %{host_id: "hst_1", provider_account_id: "pac_owned", name: "tony-pc"}},
      {"infrastructure.machine_credential_reissued", %{host_id: "hst_1", name: "tony-mac"}},
      {"infrastructure.host_vm_settings_changed", %{machine_id: "hst_1", by: "machine_page", cpu_cores: 8, memory_gb: 16, disk_gb: 200}},
      {"infrastructure.host_limits_changed", @host_limits},
      {"infrastructure.host_renamed", %{host_id: "hst_1", name: "Studio VM", previous_name: "symphony-host", by: "tony"}},
      {"infrastructure.job_vm_changed", %{host_id: "hst_1", cpu: 8, memory_mb: 6144, slots: 2}},
      {"infrastructure.ticket_vm_changed", %{host_id: "hst_1", cpu: 4, memory_mb: 12_288}},
      {"infrastructure.macos_vms_changed", %{host_id: "hst_1", name: "symphony-job-web", asked_by: "Tony"}},
      {"infrastructure.host_vm_deleted", %{host_id: "hst_2", machine_id: "hst_1", name: "macos-2"}},
      {"infrastructure.host_vm_settings_applied", %{machine_id: "hst_1", cpu_cores: 8, memory_gb: 16, disk_gb: 200}},
      {"infrastructure.host_vm_settings_failed", %{machine_id: "hst_1", error: "Resize-VHD failed"}},
      {"infrastructure.operator_session_started", %{host_id: "hst_2", session_id: "ssh_1", person: "tony", command: "interactive"}},
      {"infrastructure.operator_session_ended", %{host_id: "hst_2", session_id: "ssh_1", exit_status: 255}},
      {"infrastructure.host_silent", %{host_id: "hst_1", last_reported_at: "2026-12-09T10:00:00Z"}},
      {"infrastructure.host_heard_again", %{host_id: "hst_1", silent_at: "2026-12-09T10:04:00Z"}},
      {"infrastructure.host_vm_state_changed", %{machine_id: "hst_1", state: "running"}},
      {"infrastructure.host_desktop_changed", %{host_id: "hst_1"}},
      {"infrastructure.usage_warning", %{host_id: "hst_1", warning: "cpu_full", sentence: "Processor full for 10 minutes or more", since: "2026-12-24T09:00:00Z", until: "2026-12-24T09:12:00Z"}},
      {"infrastructure.vm_diagnostics_kept", %{host_id: "hst_1", vm: "symphony-job-web", names: ["mds_stores_job.diag"]}},
      {"note.read", %{note_id: "evt_1", run_id: "run_4"}},
      {"run.dispatched", %{run_id: "run_4", host_id: "hst_1", kind: "implementation"}},
      {"run.placed_on_old_agent", %{run_id: "run_4", host_id: "hst_1", host_name: "lab-1"}},
      {"reach.traced", %{head: "abc", parts: [], passes: [], decision: "skip"}},
      {"qa_pass.judged", %{head: "abc", run_id: "qa-1-cli", part: "cli", verdict: "pass"}},
      {"run.removed", %{run_id: "run_4", host_id: "hst_1"}},
      {"run.prepared", %{run_id: "run_4", image: "ghcr.io/symphony/sandbox:abc"}},
      {"run.setup_step", %{run_id: "run_4", step: "Pull the run image", state: "running", started_at: "2026-12-09T10:00:00Z"}},
      {"runtime.added", %{run_id: "run_4", runtime: "python@3.12"}},
      {"runtime.not_added", %{run_id: "run_4", runtime: "python@3.9", error: "no"}},
      {"service.started", %{run_id: "run_4", service: "redis", image: "redis:7-alpine", by: "agent"}},
      {"work.save_asked", %{run_id: "run-4", host_id: "hst-1"}},
      {"desktop.control_taken", %{run_id: "run-4", host_id: "hst-1", session_id: "vms_1"}},
      {"desktop.control_released", %{run_id: "run-4", host_id: "hst-1", session_id: "vms_1", why: "ended"}},
      {"work.saved", %{run_id: "run-4", head: "abc", pieces: []}},
      {"work.save_failed", %{run_id: "run-4", error: "the upload failed"}},
      {"tool.crashed", %{run_id: "run-4", tool: "run_tests", reference: "63A1A1B3", error: "** (EXIT) gone"}},
      {"work.restored", %{run_id: "run-5", saved_by: "run-4", continuation: "new_session", why: "No session file was saved."}},
      {"agent.event", %{run_id: "run_4", kind: "message", text: "Reading the failing test."}},
      {"run.finished", %{run_id: "run_4", outcome: "failed", error: "The build step failed."}},
      {"run.awaiting", %{run_id: "run_4", handed_off: true, head: @sha, reason: "CI runs on the run's head"}},
      {"run.decided", %{run_id: "run_4", result: "failed", error: "{:raised, \"boom\"}"}},
      {"git.pushed", %{run_id: "run_4", branch: "sy-1", head: "abc"}},
      {"git.push_failed", %{run_id: "run_4", branch: "sy-1", head: "abc", error: "denied"}},
      {"message.sent", %{text: "Keep the button."}},
      {"message.read", %{message_id: "evt_1", run_id: "run_4"}},
      {"note", %{text: @old_note}},
      {"ask.recorded", %{text: "Show the plan.", source: "parent", from: "TP-1"}},
      {"plan.drafted", %{summary: "Two parts."}},
      {"plan.traced", %{gaps: [], earlier: []}},
      {"heavy_step.waiting", %{run_id: "run_4", name: "tests", waiting_for: "SY-12's build"}},
      {"heavy_step.started", %{run_id: "run_4", name: "tests", waited_ms: 900}},
      {"plan.trace_read", %{gaps: [], earlier: []}},
      {"plan.publish_refused", %{reason: "Its split leaves out MT-2."}},
      {"plan.written", %{version: 2, reason: "A sub-ticket ended.", by: "recalibration", shape: "split", summary: "Two parts."}},
      {"check.proved", %{check_id: "c1", by: "attached", evidence: "evt_1"}},
      {"check.waived", %{check_id: "c1", reason: "Nothing can test it."}},
      {"check.waiver_requested", %{check_id: "c1", reason: "Only a real build shows it."}},
      {"check.waiver_refused", %{check_id: "c1", request_id: "evt_1", reason: "Test the script."}},
      {"check.waiver_unanswered", %{check_id: "c1", request_id: "evt_1", cause: "turn_failed"}},
      {"check.reopened", %{check_id: "c1", reason: "skipped", text: "Its test was skipped."}},
      {"item.recorded", %{item_id: "i1", run_kind: "qa", text: "Walk the empty list."}},
      {"item.answered", %{item_id: "i1", answer: "It shows the empty state.", evidence: "step 2"}},
      {"conductor.intervention", %{action: "replanned", reason: "The ask changed.", by: "TP-1", target: "TP-2"}},
      {"design.stored", %{files: [%{title: "screens.html", extension: ".html", artifact: "a1"}], identifier: "TP-1"}},
      {"files.attached", %{name: "prototype", about: "The design to build.", files: [%{path: "index.html", artifact: "a1", bytes: 3}]}}
    ]

    @log_words [~r/\bR\d+[a-z]?\b/, ~r/\b[a-z0-9]+_[a-z0-9_]+\b/, ~r/\b[0-9a-f]{40}\b/, ~r/claude-/]

    test "every type's line is a sentence: no rule number, code, full hash or model id" do
      assert @coded |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Types.catalog() |> Map.keys() |> Enum.sort()

      for {type, payload} <- @coded,
          summary = render(type, payload),
          line <- [summary.title, summary.detail],
          is_binary(line),
          pattern <- @log_words do
        refute line =~ pattern, "#{type}: #{line}"
      end
    end

    test "an infrastructure line leaves out what its payload lacks" do
      assert %{title: "Deploy live"} = render("infrastructure.deploy_finished", %{state: "live"})
      assert render("infrastructure.environment_saved", %{name: "staging"}) == %{title: "Environment saved", detail: "staging"}
      assert render("infrastructure.secret_put", %{secret_id: "sec_1", kind: "something_else"}) == %{title: "Secret stored", detail: nil}
      assert render("infrastructure.enrolment_token_minted", %{secret_id: "sec_1"}) == %{title: "Enrolment token minted", detail: nil}
      assert render("infrastructure.provider_account_checked", %{name: "Locaweb", result: "refused"}) == %{title: "Provider credential checked", detail: "Locaweb · refused"}
      assert render("infrastructure.provider_account_checked", %{name: "Locaweb"}) == %{title: "Provider credential checked", detail: "Locaweb"}

      assert render("infrastructure.github_job_changed", %{github_job_id: 7, repository_id: "web", state: "queued"}).title == "GitHub job 7 queued"
      assert render("infrastructure.github_job_changed", %{github_job_id: 7, repository_id: "web", state: "held"}).title == "GitHub job 7 changed"

      assert render("infrastructure.github_job_not_rerun", %{github_job_id: 7, repository_id: "web", cause: "GitHub's answer could not be read"}) ==
               %{title: "GitHub job 7 was not run again", detail: "GitHub could not show its workflow run: GitHub's answer could not be read"}

      full = %{github_job_id: 7, repository_id: "web", name: "images", run_attempt: 2, cause: "The job's Docker disk was full: 17.0 of 17.0 GB."}

      assert render("infrastructure.github_job_not_rerun", full) ==
               %{title: "images was not run again", detail: "It had been run again already. The job's Docker disk was full: 17.0 of 17.0 GB."}

      refused = %{github_job_id: 7, repository_id: "web", name: "images", http_status: 403, cause: "gh: Must have admin rights (HTTP 403)"}

      assert render("infrastructure.github_job_not_rerun", refused) ==
               %{title: "images was not run again", detail: "GitHub refused (HTTP 403): gh: Must have admin rights (HTTP 403)"}
    end

    test "the design files kept at filing are counted and named" do
      assert render("design.stored", %{files: [%{title: "screens.html", extension: ".html", artifact: "a1"}]}) ==
               %{title: "Kept 1 design file from Linear", detail: "screens.html"}

      two = [%{title: "a.png", extension: ".png", artifact: "a1"}, %{title: "b.png", extension: ".png", artifact: "a2"}]
      assert render("design.stored", %{files: two}).title == "Kept 2 design files from Linear"
    end

    test "a file a person attached is named with what it is for, and a folder with its count" do
      file = %{path: "index.html", artifact: "a1", bytes: 3}
      assert render("files.attached", %{name: "index.html", files: [file]}) == %{title: "Attached index.html", detail: nil}
      assert %{title: "Attached prototype", detail: detail} = render("files.attached", %{name: "prototype", about: "The design to build.", files: [file, file]})
      assert detail =~ "2 files"
      assert detail =~ "The design to build."
    end

    test "an old machine note reads in the same words, and a commit by its short hash" do
      assert render("note", %{text: @old_note}).detail ==
               "QA waits on the PR watcher · head 2c8b252 · reason the PR watcher: Checks are running on PR tonypine/symphony#894's head · status running"
    end

    test "a note a signal wrote says the signal's words and its reason" do
      note = %{text: @old_note, signal: "qa_head_not_green", signal_details: %{"head" => @sha, "reason" => @watcher_reason}}

      assert render("note", note) == %{title: "QA waits on the PR watcher", detail: "the PR watcher: Checks are running on PR tonypine/symphony#894's head"}
      assert render("note", %{text: "x", signal: "ci_flake", signal_details: "none"}) == %{title: "CI failed and then passed on the same commit, a flake", detail: nil}
      merged = %{text: "x", signal: "base_merged_before_push", signal_details: %{"reason" => "main had moved.", "files" => ["a.md"]}}
      assert render("note", merged) == %{title: "Symphony merged the base branch in before the push", detail: "main had moved."}

      assert render("note", %{text: "x", signal: "base_conflict_before_push"}).title ==
               "The base branch conflicts with the work: the agent resolves it before the push"

      assert render("note", %{text: "x", signal: "dispatch_loop"}).title == "Symphony noted dispatch loop"
    end

    test "a review's move to Rework is a send-back; any other move enters its phase" do
      assert render("phase.entered", %{to: "Rework", from: "QA", reason: "1 finding"}) == %{title: "Sent back to Rework by QA", detail: "1 finding"}
      assert render("phase.entered", %{to: "Rework", from: "Code Review"}).title == "Sent back to Rework by Code Review"
      assert render("phase.entered", %{to: "Rework", from: "In Progress"}).title == "Entered Rework from In Progress"
      assert render("phase.entered", %{to: "Merging", from: "QA", via: "qa_pass"}) == %{title: "Entered Merging from QA", detail: nil}
    end

    test "what a run changed counts its files and commits, from the lists when no count is kept" do
      one_file = %{run_id: "r", start_head: "a", head: "b", files: [%{path: "a", status: "added"}]}
      assert render("run.changed", one_file) == %{title: "Changed 1 file", detail: nil}

      assert render("run.changed", %{run_id: "r", start_head: "a", head: "b", commits: [%{sha: "b", subject: "Empty"}, %{sha: "c"}]}) ==
               %{title: "Made 2 commits", detail: "Empty"}

      assert render("run.changed", %{run_id: "r", start_head: "a", head: "b"}).title == "Made no change"
    end

    test "a code a run, verdict, finding or hold carries reads as words" do
      assert render("run.ended", %{run_id: "r", exit: "handoff_missing"}).title == "Run ended: handoff missing"
      assert render("verdict.recorded", %{kind: "qa", outcome: "changes_requested"}).title == "QA verdict: changes requested"
      assert render("finding.recorded", %{class: "visual_mismatch"}).title == "QA found visual mismatch"
      assert render("hold.cleared", %{kind: "blocked", by: "hold_cleared"}).detail == "by hold cleared"
      assert render("step.completed", %{step_id: "b", title: "Build", mode: "machine", outcome: "failed", returns_to: "write_code"}).title == "Build failed: back to step write code"
    end

    test "a Conductor lookup that read a file names the file and the ref" do
      assert Summary.render(event("code.looked", %{tool: "code_read", path: "lib/queue.ex", ref: "tp-1-work", found: 40})) ==
               %{title: "The Conductor read `lib/queue.ex`", detail: "tp-1-work"}
    end

    test "only Symphony's bookkeeping is bookkeeping" do
      bookkeeping? = fn type, payload -> Summary.bookkeeping?(event(type, payload)) end

      assert bookkeeping?.("note", %{text: "x", signal: "qa_head_not_green"})
      assert bookkeeping?.("note", %{text: "x", signal: "code_review_head_not_green"})
      assert bookkeeping?.("note", %{text: "x", signal: "stale_check"})
      refute bookkeeping?.("note", %{text: "x", signal: "ci_flake"})
      refute bookkeeping?.("note", %{text: "A person's note"})
      assert bookkeeping?.("workspace.synced", %{action: "none"})
      assert bookkeeping?.("workspace.synced", %{})
      assert bookkeeping?.("run.changed", %{run_id: "r", start_head: "a", head: "b"})
      assert bookkeeping?.("code.looked", %{tool: "code_read", ref: "origin/main", found: 1})
      refute bookkeeping?.("workspace.synced", %{action: "reset"})
      refute bookkeeping?.("phase.entered", %{to: "QA"})
    end

    test "a rule is named by what it does, a PR watcher row by what the row did" do
      rule = fn type, payload -> Summary.rule_name(event(type, payload)) end

      assert rule.("rule.action", %{rule: "PR watcher R29", action: "auto_merge"}) == "Merging lands with auto-merge"
      assert rule.("rule.action", %{rule: "PR watcher R22", action: "updated_branch"}) == "keep the branch current"
      assert rule.("rule.action", %{rule: "PR watcher R7b", action: "other"}) == "the PR watcher"
      assert rule.("rule.action", %{rule: "Self-heal", action: "filed_ticket"}) == "a broken tool gets a fix ticket"
      assert rule.("rule.action", %{rule: "Night shift (R3)", action: "other"}) == "Night shift"
      assert rule.("rule.action", %{action: "other"}) == nil
      assert rule.("pause.set", %{set_by: %{kind: :rule, name: "Blocked-by links"}}) == "blockers first"
      assert rule.("pause.cleared", %{"by" => %{"kind" => "rule", "name" => "CI wait"}}) == "a red or running check holds the ticket"
      assert rule.("pause.set", %{set_by: %{kind: :person, name: "Tony"}}) == nil
      assert rule.("pause.set", %{}) == nil
      assert rule.("phase.entered", %{to: "QA"}) == nil
    end

    test "a run names its model as a person reads it" do
      assert Summary.model_name(%{model: "claude-opus-5-5"}) == "Claude Opus 5.5"
      assert Summary.model_name(%{"model" => "claude-haiku-4-5-20251001"}) == "Claude Haiku 4.5"
      assert Summary.model_name(%{}) == nil
    end
  end
end
