defmodule SymphonyElixir.TicketEvents.Summary do
  @moduledoc """
  Renders the `summary` (`%{title, detail}`) of a ticket event (`SymphonyElixir.TicketEvents.Event`)
  from its type and payload. Symphony writes it, never an agent, and readers show it as is.

  The title says what happened, to what, in at most 120 characters. The detail is one line of at
  most 200 characters, cut with an ellipsis: the payload's free text, which an agent may have
  written (a finding's description, a decision's question and answer, a delegated step's title and
  reason, a note), goes there and never in the title. A QA finding's title is the exception the
  wording asks for: its class, viewport and step, which the catalog bounds, say what QA found where.
  A machine or orchestrated step's title and a skip's reason are Symphony's words (its step list),
  so its line says them: "Build failed after 4 min: back to writing the code", "Tests passed in 2
  min", "Paused on your answer", "Checks skipped: no Elixir changed".

  A run's start and end name its model (`model`) first in their detail, as the run's profile
  resolved it. Numbers come from the payload only (`run_number`, `attempt`, `class_count`, `duration_ms`,
  `tokens`). An event of a type the catalog does not name, such as a legacy record, renders its type
  as the title and no detail; a known type with a malformed payload renders what it can, so a reader
  never crashes on a stored event.
  """

  alias SymphonyElixir.{CheckProof, ModelNames, TicketSignals, TraceRecord}
  alias SymphonyElixir.TicketEvents.Event

  @title_max 120
  @detail_max 200
  @ellipsis "…"
  @separator " · "
  @first_words 8

  @type t :: %{title: String.t(), detail: String.t() | nil}

  @kind_names %{"qa" => "QA", "ci_fix" => "CI Fix", "pre_push_review" => "Pre-push Review"}
  # A run kind's short name, as every place a run is titled says it (`Code #2`).
  @run_kind_names %{
    "implementation" => "Code",
    "rework" => "Rework",
    "code_review" => "Code review",
    "qa" => "QA",
    "ci_fix" => "CI fix",
    "review_feedback" => "Feedback",
    "landing" => "Landing",
    "epic_review" => "Epic review",
    "conductor" => "Conductor",
    "plan_revision" => "Plan",
    "pre_push_review" => "Pre-push review"
  }
  # The step modes whose title is Symphony's words (the step list's), so a title may say it.
  @symphony_steps ["machine", "orchestrated"]
  # Where a failed step's `returns_to` says the run ends there (`SymphonyElixir.PhaseSteps`).
  @run_ends "end"
  @github_job_state_words %{"queued" => "queued", "in_progress" => "running", "completed" => "finished"}
  @step_types ["step.started", "step.completed"]
  # The phases a review sends a ticket back from, and where it sends it.
  @review_phases ["Code Review", "QA"]
  @send_back "Rework"
  # The machine notes that only record Symphony's bookkeeping: a review waiting on the PR watcher,
  # GitHub showing a stale check.
  @bookkeeping_signals ["qa_head_not_green", "code_review_head_not_green", "stale_check"]

  # How a check was proved, and what the Conductor of a ticket did to this one, as a line says them.
  @proved_by %{
    "test" => " by a test",
    "qa" => " by QA",
    "design" => " against the design",
    "attached" => " by an attachment",
    "search" => " by a search that found nothing",
    "sub_tickets" => " by its sub-tickets"
  }
  @intervened %{
    "stopped" => "Run stopped",
    "replanned" => "Plan changed",
    "canceled" => "Canceled",
    "replaced" => "Replaced",
    "added" => "Added",
    "reordered" => "Moved in the queue",
    "rewired" => "Dependencies set"
  }
  # What an `infrastructure.secret_put` line says, by the secret's kind.
  @secret_kinds %{
    "provider_credential" => "Provider credential stored",
    "enrolment_token" => "Enrolment token stored",
    "application_secret" => "Application secret stored",
    "opentofu_state" => "OpenTofu state stored"
  }

  @doc """
  The summary of `event` (an `Event` or a stored record `Event.normalize/1` reads): its title and its
  detail, or nil when the payload has nothing to add.
  """
  @spec render(Event.t() | map()) :: t()
  def render(%Event{type: type, payload: payload} = event) when is_binary(type) do
    case summary(type, map_or_empty(payload), event) do
      {title, detail} -> finish(title, detail)
      :unknown -> %{title: type, detail: nil}
    end
  end

  def render(%Event{}), do: %{title: "unknown event", detail: nil}
  def render(record) when is_map(record), do: record |> Event.normalize() |> render()

  @doc """
  The line of a run's group in the timeline, from the run's `run.started`, `run.ended` and step
  events in the order they were written: once the run ended, its `run.ended`'s summary; while it
  runs, the step it is on ("Code #2 running: Build"), or the Question its newest step
  paused on ("Code #2 paused on your answer"); between steps, its `run.started`'s. Nil
  for a run with neither a start nor an end.
  """
  @spec run_group([Event.t()]) :: t() | nil
  def run_group(events) when is_list(events) do
    started = Enum.find(events, &(&1.type == "run.started"))
    ended = events |> Enum.filter(&(&1.type == "run.ended")) |> List.last()

    cond do
      ended -> render(ended)
      started -> running(started, events |> Enum.filter(&(&1.type in @step_types)) |> List.last())
      true -> nil
    end
  end

  @doc """
  How an ended run came out, in a few words for the end of its meta line ("Claude Opus 5.5 · 12 min ·
  0.6M tokens · Asked you a question"), from its `run.started`, `run.ended` and step events in the
  order they were written and its `verdict.recorded` (or nil): a question its last step paused on,
  else its verdict, else how it ended. Nil while it runs, and for an end with nothing to add.

  "Pushed and handed off" is said only of a run whose kind pushes (implementation, rework, review
  feedback, CI fix), read from its `run.ended` or `run.started`: a review run on the head another run
  handed off ends with the same `handoff` exit, and pushed nothing.
  """
  @spec run_outcome([Event.t()], Event.t() | nil) :: String.t() | nil
  def run_outcome(events, verdict) when is_list(events) do
    ended = events |> Enum.filter(&(&1.type == "run.ended")) |> List.last()
    last_step = events |> Enum.filter(&(&1.type in @step_types)) |> List.last()

    cond do
      is_nil(ended) -> nil
      paused?(last_step) -> "Asked you a question"
      outcome = verdict_outcome(verdict) -> outcome
      true -> ended.payload |> map_or_empty() |> text(:exit) |> exit_outcome(run_kind(events))
    end
  end

  # The run kinds that push their work: only their `handoff` exit was a push of their own.
  @pushing_kinds ~w(implementation rework review_feedback ci_fix)

  defp run_kind(events) do
    Enum.find_value(events, fn
      %Event{type: type, payload: %{} = payload} when type in ["run.ended", "run.started"] -> text(payload, :run_kind)
      _event -> nil
    end)
  end

  defp paused?(%Event{type: "step.completed", payload: %{} = step}), do: text(step, :outcome) == "paused"
  defp paused?(_step), do: false

  @verdict_outcomes %{
    {"code_review", "approve"} => "Approved",
    {"code_review", "request_changes"} => "Sent back to Rework",
    {"code_review", "rework"} => "Sent back to Rework",
    {"code_review", "block"} => "Raised a decision for you",
    {"qa", "pass"} => "Every walkthrough step passed",
    {"qa", "fail"} => "Sent back to Rework",
    {"qa", "skip"} => "QA skipped"
  }

  defp verdict_outcome(%Event{payload: %{} = payload}), do: Map.get(@verdict_outcomes, {text(payload, :kind), text(payload, :outcome)})
  defp verdict_outcome(_verdict), do: nil

  # The run's exit, as `Orchestrator` writes it: "handoff", "ended normally", "stopped: …", "failed (…)".
  defp exit_outcome("handoff", kind) when kind in @pushing_kinds, do: "Pushed and handed off"
  defp exit_outcome("usage limit", _kind), do: "Stopped at the usage limit"
  defp exit_outcome("model API unreachable", _kind), do: "Couldn't reach the model"
  defp exit_outcome("waiting for CI", _kind), do: "Ended to wait for CI"
  defp exit_outcome("stopped: " <> why, _kind), do: "Stopped: " <> why
  defp exit_outcome("failed" <> _why, _kind), do: "Failed"
  defp exit_outcome("token budget spent" <> _spent, _kind), do: "Stopped: its token budget was spent"
  defp exit_outcome(_exit, _kind), do: nil

  defp running(started, %Event{payload: %{} = step} = last) do
    run = run_name(map_or_empty(started.payload))

    cond do
      last.type == "step.completed" and text(step, :outcome) == "paused" ->
        finish("#{run} paused on your answer", [text(step, :title)])

      last.type == "step.started" ->
        {title, detail} = step_name(step, "#{run} running: ", "#{run} running a step")
        finish(title, detail)

      true ->
        render(started)
    end
  end

  defp running(started, _no_step), do: render(started)

  defp finish(title, detail), do: %{title: title |> plain() |> bound(@title_max), detail: detail |> join() |> plain() |> bound(@detail_max)}

  # A review's move back to Rework is a send-back: "Sent back to Rework by QA". The move's `via` is
  # Symphony's code for what made it, so it stays in the payload.
  defp summary("phase.entered", payload, _event) do
    {to, from} = {text(payload, :to), text(payload, :from)}

    title =
      if to == @send_back and from in @review_phases,
        do: "Sent back to #{to} by #{from}",
        else: Enum.join(["Entered", to || "a phase"] ++ prefixed("from", from), " ")

    {title, [words(text(payload, :reason))]}
  end

  defp summary("hold.set", payload, _event), do: {"Blocked hold set", [text(payload, :reason)]}
  defp summary("hold.cleared", payload, _event), do: {"Blocked hold cleared", prefixed("by", words(text(payload, :by)))}

  defp summary("run.started", payload, _event) do
    where = prefixed("in", text(payload, :state)) ++ prefixed("at", short_sha(text(payload, :head)))
    {"#{run_name(payload)} started", [model_name(payload) | where]}
  end

  # The run a person started at once (`Orchestrator.start_issue/3`), by the Director with their
  # note (`prefixed("by", ...)` would double the by-line the title already carries).
  defp summary("run.started_by_person", payload, _event) do
    {"#{run_name(payload)} started by #{text(payload, :by) || "you"}", [text(payload, :note)]}
  end

  defp summary("run.dispatched", payload, _event), do: {"Run sent to a host", [words(text(payload, :kind))]}

  defp summary("run.placed_on_old_agent", payload, _event),
    do: {"Run sent to #{text(payload, :host_name)} on its old agent build", [text(payload, :error)]}

  defp summary("run.removed", _payload, _event), do: {"Sandbox removed from its host", []}
  defp summary("run.prepared", payload, _event), do: {"Run prepared", [text(payload, :image)]}
  defp summary("run.setup_step", payload, _event), do: {text(payload, :step) || "Setup step", [text(payload, :state), text(payload, :error)]}
  defp summary("runtime.added", payload, _event), do: {"Runtime added", [text(payload, :runtime)]}
  defp summary("runtime.not_added", payload, _event), do: {"Runtime not added", [text(payload, :runtime), text(payload, :error)]}
  defp summary("service.started", payload, _event), do: {"Service started", [text(payload, :image), started_by(text(payload, :by))]}
  defp summary("work.save_asked", _payload, _event), do: {"Saving the work before its sandbox is removed", []}
  defp summary("desktop.control_taken", _payload, %Event{actor: actor}), do: {"#{person_name(actor)} took control of the VM's desktop", []}
  defp summary("desktop.control_released", payload, %Event{actor: actor}), do: {"#{person_name(actor)} gave the VM's desktop back", [released_why(text(payload, :why))]}
  defp summary("work.saved", _payload, _event), do: {"Work saved", []}
  defp summary("work.save_failed", payload, _event), do: {"Work not saved", [text(payload, :error)]}

  defp summary("tool.crashed", payload, _event) do
    reference = prefixed_text("reference", text(payload, :reference))
    {"Symphony failed while it ran an agent's tool", [words(text(payload, :tool)), reference, first_line(text(payload, :error))]}
  end

  defp summary("work.restored", %{continuation: "resume"} = payload, _event), do: {"Work put back, same session", [text(payload, :why)]}
  defp summary("work.restored", payload, _event), do: {"Work put back, new session", [text(payload, :why)]}
  defp summary("heavy_step.waiting", payload, _event), do: {"Waiting for #{text(payload, :waiting_for)}", [text(payload, :name)]}
  defp summary("heavy_step.started", %{without_turn: why} = payload, _event) when is_binary(why), do: {"Started without its turn", [text(payload, :name), why]}
  defp summary("heavy_step.started", payload, _event), do: {"Started after waiting", [text(payload, :name)]}
  defp summary("agent.event", %{kind: "test_command_refused"} = payload, _event), do: {"Test command refused in the agent's shell", [text(payload, :text)]}
  defp summary("agent.event", %{kind: "test_commands_not_wrapped"} = payload, _event), do: {"The agent's shell refuses no test command", [text(payload, :text)]}
  defp summary("agent.event", %{kind: "session_not_resumed"} = payload, _event), do: {"Started a new session", [text(payload, :text)]}
  defp summary("agent.event", %{kind: "transcript"}, _event), do: {"Agent's session kept", []}
  defp summary("agent.event", payload, _event), do: {"Agent event", [text(payload, :kind), text(payload, :text)]}
  defp summary("git.pushed", payload, _event), do: {"Branch pushed to GitHub", [text(payload, :branch)]}
  defp summary("git.push_failed", payload, _event), do: {text(payload, :reason) || "Branch push to GitHub failed", [text(payload, :branch)]}
  defp summary("run.finished", payload, _event), do: {"Run finished" <> suffix(": ", words(text(payload, :outcome))), [text(payload, :error)]}
  defp summary("run.awaiting", payload, _event), do: {"Waiting on GitHub after the run", [text(payload, :reason), short_sha(text(payload, :head))]}
  defp summary("run.decided", %{result: "failed"}, _event), do: {"Symphony could not decide after the run", []}
  defp summary("run.decided", _payload, _event), do: {"Symphony decided after the run", []}

  defp summary("run.ended", payload, _event) do
    title = "#{run_name(payload)} ended" <> suffix(": ", words(text(payload, :exit)))
    transcript = if text(payload, :transcript), do: "transcript"
    usage = [duration(count(payload, :duration_ms)), tokens(field(payload, :tokens)), transcript]
    {title, [model_name(payload) | usage]}
  end

  # What a run changed, from git: how many files and commits, the commits' subjects as the detail.
  defp summary("run.changed", payload, _event) do
    files = count(payload, :file_count) || length(list(field(payload, :files)))
    commits = count(payload, :commit_count) || length(list(field(payload, :commits)))
    title = changed_title(files, plural(commits, "commit"))
    subjects = for %{} = commit <- list(field(payload, :commits)), subject = text(commit, :subject), do: subject
    {title, [Enum.join(subjects, " · ")]}
  end

  defp summary("attempt.pushed", payload, _event) do
    title = Enum.join(["Attempt", count(payload, :attempt), "pushed", short_sha(text(payload, :head))] |> Enum.reject(&is_nil/1), " ")
    {title, [text(payload, :intent) || text(payload, :pr_url)]}
  end

  # A review round's verdict counts its findings and the ones missed earlier, so the ticket page
  # tells three rounds of one finding each from one round that found three (TP-1516).
  defp summary("verdict.recorded", payload, _event) do
    title = "#{kind_name(text(payload, :kind)) || "Review"} verdict" <> suffix(": ", words(text(payload, :outcome)))
    counts = round_counts(map_or_empty(field(payload, :details)))
    {title, [counts, text(payload, :reason) | prefixed("on", short_sha(text(payload, :head)))]}
  end

  defp summary("decision.requested", payload, _event) do
    {"Decision needed from the Director", [Enum.join(present([text(payload, :title), text(payload, :question)]), ": ")]}
  end

  defp summary("decision.recorded", payload, _event) do
    title = if text(payload, :request), do: "The Director decided", else: "The Director ruled"
    {title, [text(payload, :answer)]}
  end

  defp summary("decision.withdrawn", payload, _event), do: {"Decision request withdrawn", [text(payload, :title)]}

  defp summary("person.action", payload, _event) do
    subject = text(payload, :blocker) || text(payload, :label) || text(payload, :to) || text(payload, :move)
    title = person_action(text(payload, :action), subject)
    {title, prefixed("from", text(payload, :from))}
  end

  # A machine step's command stays in the payload, for Diagnostics: the line says the step.
  defp summary("step.started", payload, _event) do
    {title, detail} = step_name(payload, "", "Step")
    {title <> " started", detail}
  end

  defp summary("step.completed", payload, event) do
    output = if Map.get(event, :artifacts, []) != [], do: "output kept"
    {title, detail} = step_outcome(text(payload, :outcome), payload)
    {title, detail ++ [output]}
  end

  # A stored `step.skipped`, from before it was folded into `step.completed`.
  defp summary("step.skipped", payload, _event), do: {"Step skipped", [text(payload, :title)]}

  # An evidence's files are the event's artifacts; one written before kept their ids in its payload too.
  defp summary("evidence", payload, event) do
    files = with [] <- strings(Map.get(event, :artifacts)), do: strings(field(payload, :artifacts))
    title = "Evidence recorded" <> suffix(" with ", plural(length(files), "file"))
    {title <> suffix(", ", environment(text(payload, :environment))), [text(payload, :caption)]}
  end

  # A run's test result, from the counts it recorded: the failures first, as they are what a person acts on.
  defp summary("tests.ran", payload, _event) do
    counts = [
      failed_count(count(payload, :failed)),
      "#{count(payload, :passed) || 0} passed",
      skipped_count(count(payload, :skipped)),
      coverage_gap(field(payload, :coverage_gap)),
      command_failure(payload),
      if((field(payload, :failed_then_skipped) || []) != [], do: "a test that failed is now skipped"),
      repeats(count(payload, :repeat), count(payload, :repeats_passed), count(payload, :failed_repeat))
    ]

    {"Tests ran: " <> Enum.join(present(counts), ", "), [duration(count(payload, :duration_ms))]}
  end

  # One `run_checks` call, from the counts it recorded.
  defp summary("checks.ran", payload, _event) do
    title =
      case count(payload, :findings) || 0 do
        0 -> "Checks ran: no findings"
        findings -> "Checks ran: " <> plural(findings, "finding")
      end

    {title, [formatted_count(count(payload, :formatted))]}
  end

  # One lookup of the Conductor's code tools: what it looked for, and where.
  defp summary("code.looked", payload, _event) do
    case text(payload, :tool) do
      "code_search" -> {"The Conductor searched the code for `#{text(payload, :pattern)}`", [text(payload, :path), text(payload, :ref)]}
      _read -> {"The Conductor read `#{text(payload, :path) || ""}`", [text(payload, :ref)]}
    end
  end

  defp summary("finding.recorded", payload, event) do
    class = finding_class(words(text(payload, :class)))
    found = if is_binary(Map.get(event, :supersedes)), do: "QA reopened #{class}", else: "QA found #{class}"
    title = found <> suffix(" at ", text(payload, :viewport)) <> suffix(": ", text(payload, :step))

    case present([class_count(count(payload, :class_count)), plural(length(strings(field(payload, :evidence))), "screenshot")]) do
      [] -> {title, [text(payload, :description)]}
      counts -> {title, counts}
    end
  end

  defp summary("finding.resolved", payload, _event), do: {"Finding marked resolved", [text(payload, :how) | prefixed("on", short_sha(text(payload, :head)))]}
  defp summary("finding.confirmed", payload, _event), do: {"QA confirmed a finding fixed", prefixed("on", short_sha(text(payload, :head)))}

  defp summary("checklist.answered", payload, _event) do
    {"Checklist item answered", [Enum.join(present([text(payload, :item), text(payload, :answer)]), ": ")]}
  end

  defp summary("drift.detected", payload, _event) do
    {"Moved to #{linear_phase(payload)} in Linear by hand", ["Symphony's record holds #{record_phase(payload)}"]}
  end

  defp summary("ticket.cancelled", payload, _event), do: {"Cancelled" <> suffix(" from ", text(payload, :from)), [text(payload, :note)]}

  defp summary("ticket.moved", payload, _event),
    do: {"Moved to #{text(payload, :to)}" <> suffix(" from ", text(payload, :from)), [text(payload, :note)]}

  defp summary("drift.reverted", payload, _event) do
    {"Moved back to #{record_phase(payload)}: it was moved to #{linear_phase(payload)} in Linear by hand", []}
  end

  defp summary("drift.revert_failed", payload, _event) do
    {"Could not move back to #{record_phase(payload)} from #{linear_phase(payload)}", [text(payload, :error), "tried again at the next read of Linear"]}
  end

  defp summary("pause.set", payload, _event), do: {"Paused" <> suffix(": ", waiting(payload)), []}
  defp summary("pause.reason_added", payload, _event), do: {"Also paused" <> suffix(": ", waiting(payload)), []}
  defp summary("pause.reason_cleared", payload, _event), do: {"Pause reason cleared" <> suffix(": ", waiting(payload)), []}

  defp summary("pause.cleared", payload, _event) do
    {"Moving again", for(%{} = reason <- list(field(payload, :cleared)), do: text(reason, :text))}
  end

  defp summary("question.asked", payload, _event), do: {"Asked you" <> suffix(": ", text(payload, :title)), [text(payload, :question)]}

  defp summary("question.answered", payload, _event) do
    {"You answered" <> suffix(": ", text(payload, :option) || first_words(text(payload, :answer))), [text(payload, :title)]}
  end

  defp summary("question.withdrawn", payload, _event), do: {"Question withdrawn" <> suffix(": ", text(payload, :reason)), [text(payload, :title)]}
  defp summary("question.reopened", payload, _event), do: {"You took back your answer" <> suffix(": ", text(payload, :title)), []}
  defp summary("question.answer_delivered", _payload, _event), do: {"The run took your answer", []}
  defp summary("question.answer_corrected", _payload, _event), do: {"The run took your changed answer and redoes what depended on it", []}
  defp summary("question.not_asked", payload, _event), do: {"Not asked, the run reached its limit of questions" <> suffix(": ", text(payload, :title)), [text(payload, :question)]}

  defp summary("park.backfilled", payload, _event) do
    added = strings(field(payload, :added))
    question = if "question" in added, do: "asked you whether to run it again"
    reason = if "releasable_reason" in added, do: "paused it until you unblock it"
    push = if "push" in added, do: "pushed its work to #{text(payload, :branch) || "its branch"}"
    {"Park brought up to date at start-up", present([question, reason, push])}
  end

  # The heads each side held stay in the payload, for Diagnostics: the line says what Symphony did.
  defp summary("workspace.synced", payload, _event) do
    {synced_title(text(payload, :action), short_sha(text(payload, :head))), [text(payload, :reason)]}
  end

  defp summary("workspace.rebuilt", payload, _event) do
    title = rebuilt_title(text(payload, :winner), short_sha(text(payload, :head)))
    orphaned = if text(payload, :orphaned_head), do: "Its local work is kept aside"
    {title, [rebuilt_reason(text(payload, :reason)), orphaned]}
  end

  defp summary("workspace.removed", payload, _event), do: {"Workspace removed", [removed_reason(text(payload, :reason))]}

  defp summary("situation.changed", payload, _event), do: {text(payload, :word) || "Situation changed", [text(payload, :cause)]}
  # The rule is who did it (`rule_name/1`), so the line says what it did: "Reran the failed checks".
  defp summary("rule.action", payload, _event), do: {capitalize(rule_did(payload)), [text(payload, :text)]}

  defp summary("ticket.filed", payload, _event) do
    identifier = text(payload, :identifier)

    title =
      case text(payload, :kind) do
        "follow_up" -> "Follow-up #{identifier || "ticket"} filed"
        _split_off -> "Split off #{identifier || "a ticket"}"
      end

    {title, [text(payload, :title)]}
  end

  defp summary("ticket.filed_from", payload, _event), do: {"Filed by the Conductor from #{text(payload, :from) || "another ticket"}", []}

  defp summary("design.stored", payload, _event) do
    titles = for file <- List.wrap(Map.get(payload, :files)), is_map(file), title = text(file, :title), do: title
    {"Kept #{length(titles)} design #{if length(titles) == 1, do: "file", else: "files"} from Linear", [Enum.join(titles, ", ")]}
  end

  defp summary("files.attached", payload, _event) do
    count = payload |> Map.get(:files) |> List.wrap() |> length()
    {"Attached #{text(payload, :name) || "a file"}", [if(count > 1, do: "#{count} files"), text(payload, :about)]}
  end

  # A machine note a signal wrote says the signal's words (`TicketSignals.note_title/1`) and the reason it
  # was recorded with; the facts it lists after them are Symphony's codes, kept for Diagnostics.
  defp summary("note", payload, _event) do
    case text(payload, :signal) do
      nil -> {"Note added", [text(payload, :text)]}
      signal -> {TicketSignals.note_title(signal), [signal_reason(field(payload, :signal_details))]}
    end
  end

  defp summary("note.read", _payload, _event), do: {"Note read by a run", []}
  # The person using the app is the Director, whom the control API names; another writer is named.
  defp summary("message.sent", payload, %Event{actor: actor}), do: {message_writer(actor), [text(payload, :text)]}
  defp summary("message.read", _payload, _event), do: {"Message read by a run", []}
  defp summary("brief.written", payload, _event), do: {"Brief written", [text(payload, :text)]}
  defp summary("conductor.update", payload, _event), do: {"Update", [text(payload, :text)]}
  defp summary("services.attached", payload, _event), do: {"Services attached to the ticket's runs", [Enum.join(List.wrap(field(payload, :services)), ", ")]}

  defp summary("conductor.instructions", payload, _event), do: {"Conductor instructions", [text(payload, :text)]}
  defp summary("conductor.steer", payload, _event), do: {"Conductor steered", [text(payload, :text)]}
  defp summary("report.published", payload, _event), do: {"Report published", [text(payload, :text)]}
  defp summary("infrastructure.provider_account_added", payload, _event), do: {"Provider account added", [text(payload, :name)]}
  defp summary("infrastructure.provider_account_removed", payload, _event), do: {"Provider account removed", [text(payload, :name)]}
  defp summary("infrastructure.domain_provider_account_added", payload, _event), do: {"Domain provider account added", [text(payload, :name)]}
  defp summary("infrastructure.domain_provider_account_removed", payload, _event), do: {"Domain provider account removed", [text(payload, :name)]}
  defp summary("infrastructure.provider_account_checked", payload, _event), do: {"Provider credential checked", [text(payload, :name), check_result(payload)]}
  defp summary("infrastructure.domain_provider_account_checked", payload, _event), do: {"Domain provider credential checked", [text(payload, :name), check_result(payload)]}
  defp summary("infrastructure.enrolment_token_minted", payload, _event), do: {"Enrolment token minted", [suffix("Expires at ", text(payload, :expires_at))]}
  defp summary("infrastructure.host_enrolled", payload, _event), do: {"Host enrolled", [text(payload, :name)]}
  defp summary("infrastructure.deploy_started", payload, _event), do: {"Deploy started", [environment_at_commit(payload)]}
  defp summary("infrastructure.deploy_step", payload, _event), do: {"Deploy moved on", [environment_at_commit(payload)]}
  defp summary("infrastructure.deploy_finished", %{state: "live"} = payload, _event), do: {"Deploy live", [environment_at_commit(payload)]}
  defp summary("infrastructure.deploy_finished", payload, _event), do: {"Deploy failed", [environment_at_commit(payload), text(payload, :cause)]}
  defp summary("infrastructure.deploy_trouble", payload, _event), do: {"Deploy needs a look", ["#{text(payload, :repository_id)} #{text(payload, :name)}", text(payload, :cause)]}
  defp summary("infrastructure.deploy_trouble_over", payload, _event), do: {trouble_over_title(text(payload, :outcome)), ["#{text(payload, :repository_id)} #{text(payload, :name)}"]}
  defp summary("infrastructure.move_started", payload, _event), do: {"Moving to #{text(payload, :to)}", [site(payload)]}
  defp summary("infrastructure.move_finished", %{state: "done"} = payload, _event), do: {"Moved to #{text(payload, :to)}", [site(payload)]}
  defp summary("infrastructure.move_finished", payload, _event), do: {"Move to #{text(payload, :to)} failed", [site(payload), text(payload, :cause)]}
  defp summary("infrastructure.move_step", %{not_back: not_back} = payload, _event) when is_binary(not_back), do: {"Site did not come back", [site(payload), not_back]}

  defp summary("infrastructure.move_step", %{maintenance_restarted: said} = payload, _event) when is_binary(said),
    do: {"Maintenance page started again", [site(payload), said]}

  defp summary("infrastructure.move_step", payload, _event), do: {move_title(payload), [site(payload)]}

  defp summary("infrastructure.environment_removing", %{state: "failed"} = payload, _event),
    do: {"Environment not removed", ["#{text(payload, :repository_id)} #{text(payload, :name)}", text(payload, :cause)]}

  defp summary("infrastructure.environment_removing", payload, _event), do: {"Environment being removed", ["#{text(payload, :repository_id)} #{text(payload, :name)}"]}
  defp summary("infrastructure.environment_removed", payload, _event), do: {"Environment removed", ["#{text(payload, :repository_id)} #{text(payload, :name)}"]}
  defp summary("infrastructure.published_images_read", payload, _event), do: {"Published images read", [text(payload, :problem) || text(payload, :registry)]}
  defp summary("infrastructure.versions_changed", payload, _event), do: {"Versions changed", [text(payload, :repository_id)]}

  defp summary("infrastructure.version_rerun", payload, _event) do
    refusal = text(payload, :refusal)
    title = ["#{text(payload, :workflow) || "Build"} #{if refusal, do: "not run again", else: "run again"}" | prefixed("on", short_sha(text(payload, :commit)))]
    {Enum.join(title, " "), [text(payload, :repository_id), refusal]}
  end

  defp summary("infrastructure.environment_adopted", payload, _event), do: {"Site taken over", ["#{text(payload, :repository_id)} #{text(payload, :name)}", text(payload, :project)]}
  defp summary("infrastructure.host_manifest_rendered", payload, _event), do: {"Host manifest rendered", [plural(length(list(field(payload, :environment_revision_ids))), "environment")]}
  defp summary("infrastructure.host_reported", payload, _event), do: {"Host reported", [text(payload, :status)]}
  defp summary("infrastructure.host_vm_added", payload, _event), do: {"Host VM added", [text(payload, :name)]}
  defp summary("infrastructure.host_vm_recovery", payload, _event), do: {host_vm_step_title(text(payload, :step), text(payload, :by)), [text(payload, :reason)]}
  defp summary("infrastructure.host_vm_step_failed", payload, _event), do: {host_vm_failure_title(text(payload, :step)), [text(payload, :error)]}
  defp summary("infrastructure.host_vm_kept", payload, _event), do: {"Host silent after its restart, and not recreated", [text(payload, :reason)]}

  defp summary("infrastructure.sandbox_not_removed", payload, _event) do
    {"Sandbox #{text(payload, :sandbox)} was not removed from its host", ["The host took the removal of run #{text(payload, :run_id)} and still lists the sandbox"]}
  end

  defp summary("infrastructure.github_job_not_rerun", payload, _event) do
    job = text(payload, :name) || "GitHub job #{field(payload, :github_job_id)}"

    why =
      cond do
        field(payload, :run_attempt) -> "It had been run again already."
        field(payload, :http_status) -> "GitHub refused (HTTP #{field(payload, :http_status)}):"
        true -> "GitHub could not show its workflow run:"
      end

    {"#{job} was not run again", ["#{why} #{text(payload, :cause)}"]}
  end

  defp summary("infrastructure.github_runners_failing", payload, _event) do
    {"#{field(payload, :failures)} GitHub runners in a row failed on #{text(payload, :name)} for the same reason", [text(payload, :cause)]}
  end

  defp summary("infrastructure.github_job_changed", payload, _event),
    do: {"GitHub job #{field(payload, :github_job_id)} #{Map.get(@github_job_state_words, text(payload, :state), "changed")}", []}

  defp summary("infrastructure.github_runner_changed", payload, _event), do: {"GitHub runner #{text(payload, :state)}", []}

  defp summary("infrastructure.host_vm_erase_allowed", payload, _event),
    do: {"Host VM erased to be made again", [suffix("Ended as lost: ", plural(length(list(field(payload, :lost_run_ids))), "run"))]}

  defp summary("infrastructure.host_vm_attached", payload, _event), do: {"Host VM kept through a new pairing", [text(payload, :name)]}
  defp summary("infrastructure.host_recovered", _payload, _event), do: {"Host reporting again", []}
  defp summary("infrastructure.host_vm_replace", payload, _event), do: {"Host VM replace asked", [text(payload, :by)]}
  defp summary("infrastructure.host_vm_replace_stopped", payload, _event), do: {"Host VM replace stopped", [text(payload, :why)]}
  defp summary("infrastructure.host_vm_replaced", _payload, _event), do: {"Host VM replaced", []}
  defp summary("infrastructure.operator_session_started", payload, _event), do: {"SSH session by #{text(payload, :person)}", [text(payload, :command)]}
  defp summary("infrastructure.operator_session_ended", payload, _event), do: {"SSH session ended", ["Exit status #{count(payload, :exit_status)}"]}

  defp summary("infrastructure.host_silent", payload, _event) do
    still_reporting = payload |> field(:reporting_vms) |> list() |> Enum.join(", ")
    {"Host silent", [suffix("Last reported at ", text(payload, :last_reported_at)), if(still_reporting != "", do: "Its VMs still report: " <> still_reporting)]}
  end

  defp summary("infrastructure.usage_warning", %{until: until} = payload, _event), do: {"VM warning over", [text(payload, :sentence), suffix("Until ", until)]}
  defp summary("infrastructure.usage_warning", payload, _event), do: {"VM warning", [text(payload, :sentence), text(payload, :vm)]}
  defp summary("infrastructure.vm_diagnostics_kept", payload, _event), do: {"A deleted VM's diagnostics kept", [text(payload, :vm)]}
  defp summary("infrastructure.host_heard_again", payload, _event), do: {"Host heard again", [suffix("Silent since ", text(payload, :silent_at)), text(payload, :cause)]}
  defp summary("infrastructure.host_desktop_changed", %{held_by: held_by}, _event), do: {"Host desktop held", [held_by]}
  defp summary("infrastructure.host_desktop_changed", %{turn: turn}, _event), do: {"Host desktop in use", [turn]}
  defp summary("infrastructure.host_desktop_changed", _payload, _event), do: {"Host desktop free again", []}
  defp summary("infrastructure.host_vm_state_changed", payload, _event), do: {"Host VM " <> (text(payload, :state) || "changed"), [suffix("Was ", text(payload, :previous_state))]}
  defp summary("infrastructure.agent_update", payload, _event), do: {agent_update_title(text(payload, :outcome)), [text(payload, :error)]}
  defp summary("infrastructure.pairing_code_minted", payload, _event), do: {"Pairing code minted", [suffix("Expires at ", text(payload, :expires_at))]}
  defp summary("infrastructure.machine_paired", payload, _event), do: {"Machine paired", [text(payload, :name)]}
  defp summary("infrastructure.machine_credential_reissued", payload, _event), do: {"Machine credential reissued", [text(payload, :name)]}
  defp summary("infrastructure.host_vm_settings_changed", payload, _event), do: {"Host VM settings changed", [vm_settings_line(payload)]}

  defp summary("infrastructure.host_renamed", payload, _event),
    do: {"Host renamed", ["#{text(payload, :previous_name)} to #{text(payload, :name)}", text(payload, :by)]}

  defp summary("infrastructure.host_limits_changed", payload, _event),
    do: {"Host limits changed", ["#{count(payload, :places)} places · #{count(payload, :tickets)} tickets · #{count(payload, :github_jobs)} GitHub jobs", text(payload, :reason)]}

  defp summary("infrastructure.job_vm_changed", payload, _event),
    do: {"Job VM settings changed", ["#{count(payload, :cpu)} cores · #{count(payload, :memory_mb)} MB · #{count(payload, :slots)} jobs at once"]}

  defp summary("infrastructure.ticket_vm_changed", payload, _event), do: {"Ticket VM settings changed", ["#{count(payload, :cpu)} cores · #{count(payload, :memory_mb)} MB"]}

  defp summary("infrastructure.macos_vms_changed", payload, _event) do
    case {text(payload, :name), text(payload, :error)} do
      {nil, _error} -> {"A Mac's VMs changed", []}
      {name, nil} -> {"Delete of a Mac's VM asked by you", [name]}
      {name, error} -> {"A Mac's VM was not deleted", [name, error]}
    end
  end

  defp summary("infrastructure.host_vm_deleted", payload, _event), do: {"Host VM deleted", [text(payload, :name)]}
  defp summary("infrastructure.host_vm_settings_applied", payload, _event), do: {"Host VM settings applied", [vm_settings_line(payload)]}
  defp summary("infrastructure.host_vm_settings_failed", payload, _event), do: {"Host VM settings failed", [text(payload, :error)]}
  defp summary("infrastructure.environment_saved", payload, _event), do: {"Environment saved", [text(payload, :name), revision(count(payload, :number))]}

  defp summary("infrastructure.secret_refused", payload, _event), do: {"Secret refused", [text(payload, :name)]}
  defp summary("infrastructure.secret_removed", payload, _event), do: {"Secret removed", [text(payload, :name)]}
  defp summary("infrastructure.address_chosen", payload, _event), do: {"Address chosen", [text(payload, :hostname)]}
  defp summary("infrastructure.address_checked", payload, _event), do: {"Address checked", [text(payload, :hostname), text(payload, :reason)]}
  defp summary("infrastructure.address_failed", payload, _event), do: {"Address failed", [text(payload, :hostname), text(payload, :reason)]}
  defp summary("infrastructure.address_activated", payload, _event), do: {"Address active", [text(payload, :hostname)]}
  defp summary("infrastructure.address_consumers_moved", payload, _event), do: {"Webhooks and hosts moved", [text(payload, :hostname), text(payload, :reason)]}
  defp summary("infrastructure.address_step", payload, _event), do: {"Address step", [text(payload, :hostname), text(payload, :step)]}
  defp summary("infrastructure.address_retired", payload, _event), do: {"Address taken down", [text(payload, :hostname)]}
  defp summary("infrastructure.secret_put", payload, _event), do: {Map.get(@secret_kinds, text(payload, :kind), "Secret stored"), [text(payload, :name)]}
  defp summary("ask.recorded", payload, _event), do: {ask_title(text(payload, :source), text(payload, :from)), [text(payload, :text)]}

  defp summary("plan.written", payload, _event) do
    if (count(payload, :version) || 1) > 1,
      do: {"Plan changed", [text(payload, :reason)]},
      else: {"Plan written", [text(payload, :summary)]}
  end

  defp summary("plan.drafted", payload, _event), do: {"Plan drafted", [text(payload, :summary)]}
  defp summary("plan.traced", payload, _event), do: {"Plan traced", [traced(payload)]}
  defp summary("reach.traced", payload, _event), do: {reach_title(list(field(payload, :passes))), [reach_parts(list(field(payload, :parts)))]}
  defp summary("qa_pass.judged", payload, _event), do: {"QA pass on #{reach_pass(payload)}: #{text(payload, :verdict)}", [text(payload, :summary)]}
  defp summary("plan.trace_read", _payload, _event), do: {"Plan read by its reviewer", ["The gaps found before are marked next"]}
  defp summary("plan.publish_refused", payload, _event), do: {"Plan not published", [text(payload, :reason)]}

  defp summary("check.proved", payload, _event) do
    {"Check proved" <> Map.get(@proved_by, text(payload, :by), ""), [text(payload, :check_id), CheckProof.text(payload), text(payload, :details)]}
  end

  defp summary("check.reopened", payload, _event), do: {"Check not proved", [text(payload, :check_id), text(payload, :text)]}
  defp summary("check.waived", payload, _event), do: {"Check waived", [text(payload, :check_id), text(payload, :reason)]}
  defp summary("check.waiver_requested", payload, _event), do: {"Asked the Conductor to waive a check", [text(payload, :check_id), text(payload, :reason)]}
  defp summary("check.waiver_refused", payload, _event), do: {"The Conductor did not waive a check", [text(payload, :check_id), text(payload, :reason)]}

  defp summary("check.waiver_unanswered", payload, _event) do
    why = if text(payload, :cause) == "watch_off", do: "The Conductor does not watch runs.", else: "The Conductor's turn ended without an answer."
    {"No answer on waiving a check", [text(payload, :check_id), why]}
  end

  defp summary("item.recorded", payload, _event),
    do: {"Item for #{String.replace(text(payload, :run_kind) || "a run", "_", " ")}", [text(payload, :item_id), text(payload, :text)]}

  defp summary("item.answered", payload, _event), do: {"Item answered", [text(payload, :item_id), text(payload, :answer), text(payload, :evidence)]}

  defp summary("conductor.intervention", payload, _event) do
    {Map.get(@intervened, text(payload, :action), "Changed") <> " by the Conductor" <> suffix(" of ", text(payload, :by)), [text(payload, :reason)]}
  end

  defp summary(_type, _payload, _event), do: :unknown

  defp reach_title([]), do: "The change reaches no client"
  defp reach_title(passes), do: "The change reaches " <> Enum.map_join(passes, ", ", &reach_pass/1)

  defp reach_pass(pass) do
    shown = if list(field(pass, :catalogs)) == [], do: "", else: " (shown in #{Enum.join(field(pass, :catalogs), ", ")})"
    on = if is_binary(field(pass, :platform)), do: " on #{field(pass, :platform)}", else: ""
    "#{field(pass, :part)}#{on}#{shown}"
  end

  defp reach_parts([]), do: "no part of the map"
  defp reach_parts(parts), do: "Parts: " <> Enum.join(parts, ", ")

  defp traced(payload) do
    case length(TraceRecord.open_majors(payload)) do
      0 -> "No major gap left"
      1 -> "1 major gap"
      majors -> "#{majors} major gaps"
    end
  end

  defp ask_title("message", _from), do: "Ask changed by a message"
  defp ask_title("parent", from), do: "Ask given by #{from || "the parent ticket"}"
  defp ask_title(_source, _from), do: "Ask recorded"

  defp person_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp person_name(_actor), do: "A person"

  defp released_why("closed"), do: "The Watch window closed"
  defp released_why("connection"), do: "The Watch window's connection was lost"
  defp released_why("ended"), do: "The session ended"
  defp released_why("refused"), do: "The VM could not give it"
  defp released_why(_person), do: nil

  defp message_writer(%{name: name}) when is_binary(name) and name not in ["", "the Director"], do: "#{name} wrote"
  defp message_writer(_actor), do: "You wrote"

  # What a rule did, as its line says it: "reran the failed checks", "filed TP-1501".
  @rule_did %{
    "rerun" => "reran the failed checks",
    "paused" => "paused the ticket",
    "parked" => "parked the ticket",
    "lifted_pause" => "lifted a pause",
    "moved" => "moved the ticket",
    "updated_branch" => "updated the branch",
    "auto_merge" => "changed auto-merge",
    "asked" => "asked you"
  }

  defp rule_did(payload) do
    case text(payload, :action) do
      "filed_ticket" -> "filed " <> (text(payload, :filed) || "a fix ticket")
      action -> Map.get(@rule_did, action, "acted")
    end
  end

  # A step's outcome: "Build failed after 4 min: back to writing the code", "Build failed after 4 min:
  # the run ends here", "Tests passed in 2 min",
  # "Paused on your answer", "Checks skipped: no Elixir changed". A delegated step's title, reason
  # and the step it returns to are the agent's words, so they go in the detail and the title says
  # "Step".
  defp step_outcome("passed", payload) do
    {name, detail} = step_name(payload, "", "Step")
    took = suffix(" in ", duration(count(payload, :duration_ms)))
    {name <> " passed" <> took, detail ++ step_answer(payload) ++ [text(payload, :reason)]}
  end

  defp step_outcome("failed", payload) do
    {name, detail} = step_name(payload, "", "Step")
    failed = name <> " failed" <> suffix(" after ", duration(count(payload, :duration_ms)))

    why = [failed_again(payload), text(payload, :reason)]

    # The step it returns to is the agent's words for a delegated step, so it joins the detail.
    if text(payload, :mode) in @symphony_steps,
      do: {failed <> suffix(": ", goes_on(payload)), detail ++ why},
      else: {failed, detail ++ [goes_on(payload) | why]}
  end

  defp step_outcome("paused", payload), do: {"Paused on your answer", [text(payload, :title)]}

  defp step_outcome("empty", payload) do
    {name, detail} = step_name(payload, "", "Step")
    {name <> " had nothing to run" <> suffix(": ", text(payload, :reason)), detail}
  end

  defp step_outcome("skipped", payload) do
    case step_name(payload, "", "Step") do
      {name, []} -> {name <> " skipped" <> suffix(": ", text(payload, :reason)), []}
      {name, detail} -> {name <> " skipped", detail ++ [text(payload, :reason)]}
    end
  end

  # A step completed before its outcome was recorded.
  defp step_outcome(_outcome, payload) do
    {name, detail} = step_name(payload, "", "Step")
    {name <> " completed", detail}
  end

  # Where the run goes after a step that failed.
  defp goes_on(payload) do
    if text(payload, :returns_to) == @run_ends,
      do: "the run ends here",
      else: prefixed_text("back to", text(payload, :returns_to_title) || prefixed_text("step", words(text(payload, :returns_to))))
  end

  defp failed_again(payload) do
    details = field(payload, :signal_details) || %{}
    if field(details, :failed_on_same_inputs) == true, do: "it failed twice on the same inputs"
  end

  # What the step answered, on its own `step.completed`: a QA check's result, a step's `answer` entries
  # and a review's summary, each line cut for a summary.
  defp step_answer(payload) do
    result =
      case field(payload, :result) do
        %{} = result -> [join([text(result, :status), text(result, :actual)])]
        _none -> []
      end

    results =
      for %{} = result <- List.wrap(field(payload, :results)) do
        cut_line(join(["Step #{field(result, :step)}: #{text(result, :status)}", text(result, :actual)]))
      end

    entries =
      for %{} = entry <- List.wrap(field(payload, :answer)), label = text(entry, :label), value = text(entry, :value) do
        cut_line("#{label}: #{value}")
      end

    result ++ results ++ entries ++ [text(payload, :verdict_summary)]
  end

  defp cut_line(line), do: if(String.length(line) > 300, do: String.slice(line, 0, 299) <> "…", else: line)

  # The step's title in the title when Symphony's step list wrote it (after `prefix`), else
  # `generic` with the title in the detail.
  defp step_name(payload, prefix, generic) do
    case {text(payload, :mode) in @symphony_steps, text(payload, :title)} do
      {true, title} when is_binary(title) -> {prefix <> title, []}
      {_delegated, title} -> {generic, [title]}
    end
  end

  defp first_line(nil), do: nil
  defp first_line(lines), do: lines |> String.split("\n", parts: 2) |> hd()

  defp prefixed_text(_word, nil), do: nil
  defp prefixed_text(word, value), do: "#{word} #{value}"

  # A reason's line as the rest of a title: "Waiting for your answer" reads "waiting for your
  # answer"; a line opening on a name ("TP-12 has to finish", "GitHub is down") keeps its capitals.
  defp waiting(payload) do
    case text(payload, :text) do
      nil -> nil
      text -> if text =~ ~r/^\p{Lu}\p{Ll}*(\s|$)/u, do: String.downcase(String.first(text)) <> String.slice(text, 1..-1//1), else: text
    end
  end

  # A free-text answer's opening words, for a title: the rest is cut with an ellipsis.
  defp first_words(nil), do: nil

  defp first_words(text) do
    case String.split(text) do
      words when length(words) > @first_words -> Enum.join(Enum.take(words, @first_words), " ") <> @ellipsis
      words -> Enum.join(words, " ")
    end
  end

  @doc """
  Whether `event` only records Symphony's bookkeeping: a review waiting on the PR watcher, GitHub
  showing a stale check, a workspace already on the PR head, what a run changed, the Conductor's
  lookups of the code. The timeline leaves it out of its
  default view; the feed keeps it for Diagnostics.
  """
  @spec bookkeeping?(Event.t()) :: boolean()
  def bookkeeping?(%Event{type: "note", payload: %{} = payload}), do: text(payload, :signal) in @bookkeeping_signals
  def bookkeeping?(%Event{type: "workspace.synced", payload: %{} = payload}), do: text(payload, :action) in [nil, "none"]
  # What a run changed is the run view's to draw (its own ticket), not a line of the default timeline.
  def bookkeeping?(%Event{type: "run.changed"}), do: true
  # The Conductor's lookups of the code back its answers; the turn's own update says what it found.
  def bookkeeping?(%Event{type: "code.looked"}), do: true
  def bookkeeping?(%Event{}), do: false

  # What each of Symphony's rules does, as a person names it: "Rule: blockers first".
  @rule_does %{
    "App update hold" => "work waits for the app's update",
    "Blocked-by links" => "blockers first",
    "CI wait" => "a red or running check holds the ticket",
    "Competing pull requests" => "one pull request at a time on the same files",
    "Dispatch-loop guard" => "a ticket that keeps restarting is paused",
    "Empty change check" => "a run that changed nothing is checked",
    "Idle park" => "a run that changes nothing is held",
    "Instructions update hold" => "work waits for the new instructions",
    "No-progress pause" => "a ticket that makes no progress is paused",
    "QA build hold" => "QA waits for its build",
    "Quality gate" => "a run's work passes the quality gate",
    "Release build watch" => "a red release build holds its tickets",
    "Run-not-started pause" => "a run that cannot start is paused",
    "Self-heal" => "a broken tool gets a fix ticket"
  }
  # What the PR watcher's rows do, by what the row did.
  @watcher_does %{
    "rerun" => "a failed check runs again once",
    "moved" => "the pull request's state moves the ticket",
    "updated_branch" => "keep the branch current",
    "auto_merge" => "Merging lands with auto-merge",
    "asked" => "a check that keeps failing asks you",
    "paused" => "the PR watcher holds the ticket"
  }
  @watcher_row ~r/^PR watcher R\d+[a-z]?$/

  @doc """
  The rule that did `event`, named by what it does, as its timeline line says who did it
  ("blockers first"): a `rule.action`'s rule, or the rule a pause names as who set or lifted it. A PR
  watcher row is named by what the row did, never by its number. Nil when no rule did it.
  """
  @spec rule_name(Event.t()) :: String.t() | nil
  def rule_name(%Event{type: "rule.action", payload: %{} = payload}), do: rule_does(text(payload, :rule), text(payload, :action))

  def rule_name(%Event{type: "pause." <> _change, payload: %{} = payload}) do
    case field(payload, :set_by) || field(payload, :by) do
      %{} = setter -> if to_string(field(setter, :kind)) == "rule", do: rule_does(text(setter, :name), "paused")
      _none -> nil
    end
  end

  def rule_name(%Event{}), do: nil

  defp rule_does(nil, _action), do: nil

  defp rule_does(rule, action) do
    cond do
      Map.has_key?(@rule_does, rule) -> Map.fetch!(@rule_does, rule)
      rule =~ @watcher_row -> Map.get(@watcher_does, action, "the PR watcher")
      true -> plain(rule)
    end
  end

  @doc "The model's name as a person reads it, from a run event's payload: \"Claude Opus 5.5\"."
  @spec model_name(map()) :: String.t() | nil
  def model_name(payload) when is_map(payload), do: ModelNames.display_name(text(payload, :model))

  @doc "A run as a person reads it, from its event's payload: `Code #2`, `Run` with no kind."
  @spec run_name(map()) :: String.t()
  def run_name(payload) do
    name = run_kind_name(text(payload, :run_kind))
    name <> suffix(" #", count(payload, :run_number))
  end

  defp run_kind_name(nil), do: "Run"

  defp run_kind_name(kind) do
    Map.get_lazy(@run_kind_names, kind, fn -> kind |> String.replace("_", " ") |> String.capitalize() end)
  end

  defp record_phase(payload), do: text(payload, :record_phase) || "its phase"
  defp linear_phase(payload), do: text(payload, :linear_phase) || "another state"

  defp kind_name(nil), do: nil

  defp kind_name(kind) do
    Map.get_lazy(@kind_names, kind, fn ->
      kind |> String.split("_", trim: true) |> Enum.map_join(" ", &String.capitalize/1)
    end)
  end

  defp person_action("stop", _to), do: "The Director stopped the run"
  defp person_action("move", to), do: "The Director moved the ticket" <> suffix(" to ", to)
  # Forcing is gone (TP-1611); a ticket's history still holds the forces it was given before.
  defp person_action("force", _to), do: "The Director forced a dispatch"
  defp person_action("unblock", _to), do: "The Director unblocked the ticket"
  defp person_action("restart", _to), do: "The Director restarted the ticket"
  defp person_action("restart_host", _to), do: "The Director asked to restart the host"
  defp person_action("recreate_host", _to), do: "The Director asked to recreate the host"
  defp person_action("replace_host", _to), do: "The Director asked to replace the host"
  defp person_action("create_vm", _to), do: "The Director asked for another VM"
  defp person_action("stop_host", _to), do: "The Director asked to stop the host"
  defp person_action("start_host", _to), do: "The Director asked to start the host"
  defp person_action("rename_host", _to), do: "The Director renamed the host"
  defp person_action("attach_host_vm", _to), do: "The Director gave the machine its earlier host VM"
  defp person_action("change_host_vm_settings", _to), do: "The Director changed the host VM's settings"
  defp person_action("change_host_limits", _to), do: "The Director changed how much work the host takes"
  defp person_action("change_job_vm", _to), do: "The Director changed the Mac's job VM"
  defp person_action("change_ticket_vm", _to), do: "The Director changed the Mac's ticket VMs"
  defp person_action("delete_host", _to), do: "The Director deleted a host VM"
  defp person_action("delete_macos_vm", _to), do: "The Director deleted a VM of a Mac"
  defp person_action("add_blocker", blocker), do: "The Director added " <> (blocker || "a ticket") <> " as a blocker"
  defp person_action("add_dependency", on), do: "The Director made the ticket depend on " <> (on || "a ticket")
  defp person_action("remove_dependency", on), do: "The Director removed the ticket's dependency on " <> (on || "a ticket")
  defp person_action("set_priority", to), do: "The Director set the priority to " <> (to || "another priority")
  defp person_action("add_label", label), do: "The Director added " <> label_name(label)
  defp person_action("remove_label", label), do: "The Director removed " <> label_name(label)
  defp person_action("remove_blocker", blocker), do: "The Director removed " <> (blocker || "a ticket") <> " as a blocker"
  defp person_action(action, _to), do: "The Director acted" <> suffix(": ", words(action))

  defp label_name(nil), do: "a label"
  defp label_name(label), do: "the " <> label <> " label"

  # A finding QA has not classified yet (until the findings model, `unclassified`) is a defect.
  defp finding_class(class) when class in [nil, "unclassified"], do: "a defect"
  defp finding_class(class), do: class

  defp class_count(nil), do: nil
  defp class_count(0), do: nil
  defp class_count(count), do: "#{ordinal(count)} finding of this class on this ticket"

  defp ordinal(n) when rem(n, 100) in 11..13, do: "#{n}th"
  defp ordinal(n) when rem(n, 10) == 1, do: "#{n}st"
  defp ordinal(n) when rem(n, 10) == 2, do: "#{n}nd"
  defp ordinal(n) when rem(n, 10) == 3, do: "#{n}rd"
  defp ordinal(n), do: "#{n}th"

  defp round_counts(details) do
    missed = if (count(details, :missed_earlier) || 0) > 0, do: "#{count(details, :missed_earlier)} missed earlier"
    join([plural(count(details, :findings_count) || 0, "finding"), missed])
  end

  defp changed_title(files, commits) when files > 0, do: "Changed " <> plural(files, "file") <> suffix(" in ", commits)
  defp changed_title(_files, commits), do: "Made " <> (commits || "no change")

  defp failed_count(failed) when is_integer(failed) and failed > 0, do: "#{failed} failed"
  defp failed_count(_failed), do: nil

  defp skipped_count(skipped) when is_integer(skipped) and skipped > 0, do: "#{skipped} skipped"
  defp skipped_count(_skipped), do: nil

  # A run whose coverage check of what changed failed with every test passed did not pass.
  defp coverage_gap([_ | _]), do: "coverage below 100%"
  defp coverage_gap(_none), do: nil

  # A command that timed out, did not start, or failed with no failing test: its counts alone would read as a pass.
  defp command_failure(payload) do
    cond do
      (field(payload, :files_without_result) || field(payload, :tests_without_result) || []) != [] -> "some tests gave no result"
      (field(payload, :command_errors) || []) != [] -> "a test command failed"
      true -> nil
    end
  end

  # What a call that repeated its files came to, after the counts of its last repeat.
  defp repeats(nil, _passed, _failed), do: nil
  defp repeats(repeat, _passed, failed) when is_integer(failed), do: "repeat #{failed} of #{repeat} failed"
  defp repeats(repeat, passed, nil), do: "#{passed || 0} of #{repeat} repeats passed"

  defp formatted_count(formatted) when is_integer(formatted) and formatted > 0, do: plural(formatted, "file") <> " formatted"
  defp formatted_count(_formatted), do: nil

  defp plural(0, _noun), do: nil
  defp plural(1, noun), do: "1 #{noun}"
  defp plural(n, noun), do: "#{n} #{noun}s"

  defp duration(nil), do: nil
  defp duration(ms) when ms < 60_000, do: "#{div(ms, 1_000)} s"

  defp duration(ms) do
    case round(ms / 60_000) do
      minutes when minutes < 60 -> "#{minutes} min"
      minutes -> "#{div(minutes, 60)} h" <> suffix(" ", if(rem(minutes, 60) > 0, do: "#{rem(minutes, 60)} min"))
    end
  end

  defp tokens(tokens) when is_integer(tokens) and tokens >= 0, do: "#{compact(tokens)} tokens"
  defp tokens(%{} = tokens), do: tokens(Map.get(tokens, :total_tokens, Map.get(tokens, "total_tokens")))
  defp tokens(_tokens), do: nil

  defp compact(n) when n >= 1_000_000, do: decimal(n / 1_000_000) <> "M"
  defp compact(n) when n >= 1_000, do: decimal(n / 1_000) <> "K"
  defp compact(n), do: Integer.to_string(n)

  defp decimal(value), do: value |> :erlang.float_to_binary(decimals: 1) |> String.trim_trailing(".0")

  defp synced_title("reset", head), do: "Workspace reset to the PR head" <> suffix(" ", head)
  defp synced_title("pushed", head), do: "Workspace's unpushed head" <> suffix(" ", head) <> " pushed to the PR"
  defp synced_title("reset_and_pushed", head), do: "Workspace reset to a run's unpushed head" <> suffix(" ", head) <> " and pushed"
  defp synced_title("blocked", _head), do: "Workspace not synced: it holds local work"
  defp synced_title("failed", _head), do: "Workspace could not be synced"
  defp synced_title(_none, head), do: "Workspace already on the PR head" <> suffix(" ", head)

  defp rebuilt_title("pull_request", head), do: "Workspace rebuilt on the PR head" <> suffix(" ", head)
  defp rebuilt_title("branch", head), do: "Workspace rebuilt on the branch head" <> suffix(" ", head)
  defp rebuilt_title("recorded", head), do: "Workspace rebuilt on a run's unpushed head" <> suffix(" ", head)
  defp rebuilt_title("local", head), do: "Workspace rebuilt on its local branch head" <> suffix(" ", head)
  defp rebuilt_title(_main, _head), do: "Workspace rebuilt from main: the ticket has no branch yet"

  defp rebuilt_reason("reclaim"), do: "Its old workspace was reclaimed"
  # An event stored before a stop kept the workspace (TP-1648) still reads.
  defp rebuilt_reason("stop"), do: "Its workspace was removed when its run was stopped"
  defp rebuilt_reason("terminal"), do: "Its workspace was removed when it reached a terminal state"
  defp rebuilt_reason("cleanup"), do: "Symphony removed its workspace"
  defp rebuilt_reason("host_change"), do: "Its last run was on another host"
  defp rebuilt_reason(_missing), do: "Its workspace folder was missing"

  defp removed_reason("age_gc"), do: "It went unused too long"
  # An event stored before a stop kept the workspace (TP-1648) still reads.
  defp removed_reason("stop"), do: "Its run was stopped"
  defp removed_reason("terminal"), do: "The ticket reached a terminal state"
  defp removed_reason(_cleanup), do: "Symphony cleaned it up"

  # A reason a signal was recorded with, from its details.
  defp signal_reason(%{} = details), do: text(details, :reason)
  defp signal_reason(_details), do: nil

  # A code's words: `handoff_missing` reads "handoff missing".
  defp words(nil), do: nil
  defp words(code), do: String.replace(code, "_", " ")

  defp capitalize(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  # The words a person reads, whoever wrote them: a commit by its short hash, a markdown link by its
  # text, a PR watcher row without its number, and no code in brackets after a sentence ("(qa_pass)").
  @full_hash ~r/\b([0-9a-f]{7})[0-9a-f]{33}\b/
  @markdown_link ~r/\[([^\]]+)\]\([^)\s]+\)/
  @rule_ref ~r/\s*\(R\d+[a-z]?\)/
  @watcher_ref ~r/\bPR watcher R\d+[a-z]?\b/
  @code_ref ~r/\s*\((?:[a-z0-9]+_)+[a-z0-9]+\)/

  defp plain(nil), do: nil

  defp plain(line) do
    line
    |> String.replace(@full_hash, "\\1")
    |> String.replace(@markdown_link, "\\1")
    |> String.replace(@rule_ref, "")
    |> String.replace(@watcher_ref, "PR watcher")
    |> String.replace(@code_ref, "")
  end

  defp short_sha(nil), do: nil
  defp short_sha(sha), do: String.slice(sha, 0, 7)

  defp prefixed(_word, nil), do: []
  defp prefixed(word, value), do: ["#{word} #{value}"]

  defp environment("live"), do: "on the live server"
  defp environment("fixture"), do: "on the fixtures"
  defp environment("host"), do: "on the host's sandbox"
  defp environment(_environment), do: nil

  defp check_result(payload) do
    case text(payload, :result) do
      "ok" -> "accepted"
      "refused" -> text(payload, :reason) || "refused"
      _other -> nil
    end
  end

  defp revision(nil), do: nil
  defp revision(number), do: "revision #{number}"

  defp suffix(_separator, nil), do: ""
  defp suffix(separator, value), do: "#{separator}#{value}"

  defp present(values), do: Enum.reject(values, &(is_nil(&1) or &1 == ""))

  defp join(parts) do
    case present(parts) do
      [] -> nil
      parts -> Enum.join(parts, @separator)
    end
  end

  # One line, at most `max` characters: whitespace runs collapse to one space, and a longer line is
  # cut so it ends with the ellipsis.
  defp bound(nil, _max), do: nil

  defp bound(value, max) do
    line = value |> String.split() |> Enum.join(" ")

    if String.length(line) > max do
      String.trim_trailing(String.slice(line, 0, max - 1)) <> @ellipsis
    else
      line
    end
  end

  # A payload validated on write has atom keys; a legacy record may have kept them as strings.
  defp field(payload, key), do: Map.get(payload, key, Map.get(payload, Atom.to_string(key)))

  # Who asked for a run's service (`service.started`).
  defp started_by(by), do: Map.get(%{"manifest" => "named by the manifest", "agent" => "started by the agent", "conductor" => "attached by the Conductor"}, by)

  defp text(payload, key) do
    case field(payload, key) do
      value when is_binary(value) -> if String.trim(value) == "", do: nil, else: String.trim(value)
      _value -> nil
    end
  end

  defp count(payload, key) do
    case field(payload, key) do
      value when is_integer(value) and value >= 0 -> value
      _value -> nil
    end
  end

  defp list(value) when is_list(value), do: value
  defp list(_value), do: []

  defp strings(value) when is_binary(value), do: [value]
  defp strings(value) when is_list(value), do: Enum.filter(value, &is_binary/1)
  defp strings(_value), do: []

  defp map_or_empty(map) when is_map(map), do: map
  defp map_or_empty(_value), do: %{}

  defp site(payload), do: "#{text(payload, :repository_id)} #{text(payload, :name)}"

  # What happens of a site that moves, by the stage it came to; one that ended says what became of the old host.
  defp move_title(%{state: "running"} = payload) do
    case text(payload, :stage) do
      "stop_writes" -> "Saving turned off"
      "copy" -> "Copying the data to #{text(payload, :to)}"
      "check" -> "Checking the copy on #{text(payload, :to)}"
      "switch" -> "Sending visitors to #{text(payload, :to)}"
      "check_public" -> "Checking that the site answers"
      _allow_writes -> "The site is on #{text(payload, :to)}"
    end
  end

  defp move_title(%{old_copy: "removed"}), do: "Old copy of the data removed"
  defp move_title(%{state: "done"}), do: "Removing the old copy of the data"
  defp move_title(_failed), do: "Saving again on the old host"

  defp environment_at_commit(payload), do: "#{text(payload, :repository_id)} #{text(payload, :name)} at #{String.slice(text(payload, :commit) || "", 0, 7)}"

  defp trouble_over_title("address_put_back"), do: "Address put back"
  defp trouble_over_title("put_right"), do: "Deploy put right"
  defp trouble_over_title(_changed), do: "Environment status changed"

  defp host_vm_step_title("create", _by), do: "VM asked by you"
  defp host_vm_step_title("recreate", "director"), do: "Host recreate asked by you"
  defp host_vm_step_title("recreate", _by), do: "Host recreate asked by Symphony"
  defp host_vm_step_title("stop", _by), do: "Host stop asked by you"
  defp host_vm_step_title("delete", _by), do: "Host delete asked by you"
  defp host_vm_step_title("start", _by), do: "Host start asked by you"
  defp host_vm_step_title(_step, "director"), do: "Host restart asked by you"
  defp host_vm_step_title(_step, _by), do: "Host restart asked by Symphony"

  defp host_vm_failure_title("create"), do: "Making the VM failed"
  defp host_vm_failure_title("recreate"), do: "Host recreate failed"
  defp host_vm_failure_title("stop"), do: "Host stop failed"
  defp host_vm_failure_title("delete"), do: "Host delete failed"
  defp host_vm_failure_title("start"), do: "Host start failed"
  defp host_vm_failure_title(_step), do: "Host restart failed"

  defp agent_update_title("sent"), do: "Agent update sent"
  defp agent_update_title("updated"), do: "Agent updated"
  defp agent_update_title("refused"), do: "Agent update refused"
  defp agent_update_title(_failed), do: "Agent update failed"

  # "6 cores · 16 GB memory · 100 GB disk".
  defp vm_settings_line(payload),
    do: "#{count(payload, :cpu_cores)} cores · #{count(payload, :memory_gb)} GB memory · #{count(payload, :disk_gb)} GB disk"
end
