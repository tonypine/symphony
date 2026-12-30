defmodule SymphonyElixir.Conductor.Facts do
  @moduledoc """
  The facts the Conductor reads at a junction of a ticket's life (`SymphonyElixir.Conductor`), in one
  deterministic document built only from what Symphony already holds: the ticket's record
  (`SymphonyElixir.TicketState`) and its events (`SymphonyElixir.TicketEvents`), and, when the
  ticket's workspace exists, its git diff stat. `GET /api/v1/tickets/:issue_identifier/facts` serves
  it (`read/3`).

  The document (`schema: "symphony.conductor.facts/1"`):

    * `junction`: the junction it is shaped for, and `focus`, what the turn there is for;
    * `ticket`: identifier, title, URL, the description's `problem`, `acceptance` and `walkthrough`
      sections, the walkthrough steps recorded as proved by a test (`proved_steps`: each step's
      number and test, the newest proof of a step; the step is proved as recorded and QA does not
      walk it), the newest brief, the person's decisions, notes and messages, and answers to
      questions;
    * `standing`: phase, coding attempt (the implementation and rework runs started), the pull
      request with its head's `ci` as the watcher last read it, and its head;
    * `last_run`: the newest run that ended, other than the Conductor's own: its kind, model, exit,
      tokens, steps and their results (each step's `outcome` is its one word,
      `SymphonyElixir.TicketEvents.StepWord`: a QA check reads what it judged), the files it
      changed with a diff stat (only when the workspace exists), and the findings it marked
      resolved;
    * `findings`: every finding with its state (`open`, `resolved`, `reopened`, `confirmed`), class,
      severity, description, evidence, its resolution, and how many times its class was recorded on
      this ticket (`class_count`);
    * `verdicts`: the newest verdicts;
    * `failed_runs` (at `after_run_failed` only): the runs that failed in a row up to the last one,
      oldest first (the newest 5), each with its `exit`, the `error` its host or its runner gave,
      the `work` it left in the ticket's workspace and the `failed_setup_step` (its name and error)
      when it failed before its agent started;
    * `qa_passes` (at `after_qa_blocked` only): the ticket's QA verdicts, oldest first, each with
      its outcome, head and reason, whether it was a block on CI, and the steps of its pass that
      ended blocked: a stepped pass's step answers (`status`, `expected`, `actual`) and the steps
      the pass's verdict named blocked;
    * `conductor`: the Conductor's earlier updates, instructions (with the route Symphony took on
      them, at `after_qa_blocked`) and the guidance its watch gave running runs on this ticket;
    * `budget`: tokens used against the cap (`execution.limits.tokens_per_issue`), QA passes and
      rework runs so far;
    * `filings`: the Conductor's `ticket` route on this ticket (`SymphonyElixir.Conductor.Filing.facts/3`):
      whether it is open, the tickets it already filed or linked from this ticket, how many filings
      remain, and the repos a ticket may be filed in.

  At `grooming` the ticket is new and no run has worked on it, so the document is another one
  (same `schema`, `junction` and `focus`): `ticket` (identifier, title, URL, `repo` and labels),
  `asks` (what is asked now, `SymphonyElixir.TicketPlan.standing_ask/1`, oldest first, word for word:
  its `source` and where it came `from`; the same at every junction), the person's `decisions`, `notes` and `answers`, `parent` (when the ticket has one
  Symphony tracks: its identifier, title, current `plan` and the notes a run tagged), `sub_tickets`
  (the sub-tickets the ticket already has, made by hand or by an earlier split: each one's
  identifier, title and state, for a split to adopt), `siblings`
  (the parent's other sub-tickets that hold a tagged note, with those notes), `layers` (the layer
  vocabulary a plan names, each with what it means; a plan may name none), `conductor` (what earlier
  turns wrote), `earlier_tries` (each Grooming try on the ticket that wrote no plan, oldest first:
  the `try`'s number and the `reason` Symphony gave, such as why it refused the answer; empty on a
  first try) and `budget`, and on a red main's fix ticket, at every junction, `main_runs` (what its workflow did on
  `main` since it was filed, `SymphonyElixir.MainWorkflows.RunNote`). When the repository has an architecture map (`SymphonyElixir.RepoManifest`),
  `map` holds its parts (each one's id, kind, platforms, paths, what it uses and runs in, and how it
  ships), connections and scenarios, which the plan names its `parts` from; once a draft names them,
  `slice` is the slice of the map they cut (`SymphonyElixir.RepoManifest.Slice`).

  At `sub_ticket_ended` and `final_check`, on a groomed ticket, the document is the tree's (same
  `schema`, `junction` and `focus`): `ticket` (identifier, title, URL, `repo`, `phase` and its own
  `pull_request`: `merged`, `unmerged` or `none`), `asks`, the ticket's current `plan` and its
  `checks` with where each stands, `sub_tickets` (each one's identifier, title and state, and for
  one Symphony tracks its `phase`, its plan's `summary`, its `checks`, the notes a run tagged, its
  `asks`, whether its `pull_request` merged and, when it was split in turn, its own `sub_tickets`,
  at any depth: a deeper level is compact, without asks and notes, and a ticket already on the path
  is not entered again), `rounds` (how many the final check `made`, the
  `limit` and how many are `left`), the person's `decisions`, `notes` and `answers`, `conductor`,
  `earlier_tries` (`turn_tries/1`) and `budget`.

  At `message` and `child_message`, on a groomed ticket, the document is the conversation's (same
  `schema`, `junction` and `focus`): `ticket` (as the tree's, with its `parent`'s identifier),
  `conversation` (the asks that stand and every `message.sent`, oldest first: an ask with its
  `source` and where it came `from`, a message (one an ask holds only says so) with who wrote it and the `reply` the Conductor
  gave it, null while it has none), the current `plan` and its `checks`, `standing`, `last_run`,
  `sub_tickets` (as the tree's, when the ticket has any), the person's `decisions` and `answers`,
  `conductor`, `earlier_tries` (`turn_tries/1`) and `budget`. `SymphonyElixir.Conductor` adds which
  message the turn answers, whose text reaches it whole (a message holds as much as an ask).

  On a groomed ticket the other junctions' `ticket` is read through `SymphonyElixir.TicketJourney`
  (`problem` is what was asked, `acceptance` the plan's outcome checks, `walkthrough` its QA
  checks, `proved_steps` the checks a test proved), and the document also holds `checks` (each
  check of the plan with where it stands, how a proved one was proved, the reason of a waived one, and for an open one whose proof Symphony found not to hold, why, as `reopened`), `check_notes` (the
  newest notes the runs wrote and the waivers they asked for, which is where a run says a check cannot be proved) and `waive`
  (the rule for waiving one). Every other junction's document also holds `earlier_tries`
  (`turn_tries/1`), and, on a ticket with sub-tickets, its `sub_tickets` as the tree's, since every
  turn on such a ticket may change them.

  At every junction after Grooming, a groomed ticket's document holds `map` too when the repository
  has one: its parts only (each one's id, kind, platforms and what it uses), what a turn that writes
  the plan again names the plan's `parts` and a new QA check's client and platform by.

  At Grooming, on a groomed ticket's tree and in its conversation, `files` lists what a person attached to
  the ticket and to the tickets it is a part of (`SymphonyElixir.TicketFiles`): each one's `name`, what it is
  for (`about`), the ticket it came `from` when it is a parent's, how many files and their first `paths`.
  Every run of the ticket and of its sub-tickets finds them in its sandbox and is told so, so a plan names
  the ones a piece of work follows. A message sent with files names them (`files`).

  Every document holds `reachable_hosts`, what the runs' sandboxes reach
  (`SymphonyElixir.RemoteRuns.ReachableHosts.facts/2`): `always`, the hosts every run reaches, in words; `hosts`,
  the ones the repository names; and its `internet_access` (`open`: any public host).

  Every document, and what a plan's reviewer reads, holds `protected_paths`
  (`SymphonyElixir.PathUnlock.facts/1`): `paths`, the ones no run may change unless the person allows it,
  and `unlocked`, the ones the person already allowed this ticket to change.

  Every check in the document (the ticket's and each sub-ticket's) carries, once proved, how it was
  proved (`proved_by`: `by`, the `test` or `details`, and the proof's `event_id`); a split ticket
  whose final check passed has its checks proved `by: sub_tickets` (`SymphonyElixir.Conductor.Tree`).

  Each fact read from an event carries the event's id (`event_id`), so a claim built on it can be
  traced. Long texts are cut with a marker (`#{inspect(" [cut by Symphony]")}`), lists keep their
  newest entries, and no transcript is read, so a normal ticket's document stays well under 20,000
  tokens.
  """

  alias SymphonyElixir.Conductor.{Filing, Grooming, PlanTrace, Tree}
  alias SymphonyElixir.Config
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.FailingTests
  alias SymphonyElixir.MainWorkflows.RunNote
  alias SymphonyElixir.{Messages, RunStore, SubIssueWait, TicketBrief, TicketChecks, TicketEvents, TicketItems}
  alias SymphonyElixir.{PathUnlock, QaPages, RepoManifest}
  alias SymphonyElixir.RemoteRuns.{QaProducts, ReachableHosts}
  alias SymphonyElixir.RepoManifest.Slice
  alias SymphonyElixir.TicketEvents.{Event, StepWord}
  alias SymphonyElixir.{TicketFiles, TicketJourney, TicketPlan, TicketState, Walkthrough, Workspace}
  alias SymphonyElixir.TicketPlan.Opening

  @schema "symphony.conductor.facts/1"
  @cut_marker " [cut by Symphony]"
  @section_max 3_000
  @text_max 1_000
  @max_findings 30
  @verdicts_shown 10
  @max_notes 10
  @max_conductor 10
  @max_files 40
  @max_qa_passes 10
  @max_failed_runs 5
  @max_blocked_steps 4
  @step_text_max 500
  @coding_kinds ["implementation", "rework", "review_feedback"]
  @qa_blocked "after_qa_blocked"
  @grooming "grooming"
  @tree_junctions ["sub_ticket_ended", "final_check"]
  # The steps of a QA pass the facts before the merge or the park carry.
  @max_pass_steps 40
  @message_junctions ["message", "child_message"]
  # A message holds as much as an ask (`message.sent`'s bound), and reaches the turn whole.
  @message_text_max 100_000
  # The keys a turn that Symphony refused, or whose operations it did not carry out, is said under.
  @try_keys ["conductor.try:", "message.try:", "final_check.try:"]
  @max_tries 5
  @max_check_notes 5
  @waive_rule "Never waive a check for the person to verify later, by hand or on their promise: a ticket's life ends at its " <>
                "delivery, and a waiver never leaves a debt on the person. When a check cannot be proved the way the plan says, " <>
                "it is proved another way now (a test, or what the record shows) or the plan no longer holds it: the waiver's " <>
                "reason says which, and how it is proved or why the plan does not need it. An outcome that rested on such a " <>
                "check is settled the same way in this turn: proved another way, or dropped from the plan written again, with " <>
                "the plan's `reason` saying why. It is never carried to the final check."
  @plan_rule "Write every outcome and every check so that it can be proved inside the ticket's life, before its work " <>
               "ends (a test, a QA or design verdict, a merge): never one that only use of the installed app after the " <>
               "merge can settle. What a person does with the app once the work shipped is not the ticket's business; " <>
               "when something is wrong later, they file a ticket."
  @waive "A check that is open and that nobody can prove the way the plan says (a `test` check for something no test can " <>
           "reach, a `removed` check for text that has to stay) holds the handoff for good. When a run's notes or its " <>
           "failed `plan_checks` step say so and you agree, waive it: " <>
           ~s(`waive: [{"check_id": ..., "reason": ...}]`, ) <>
           "with the reason in plain words. Never waive a check only because it is hard or still unproved. " <>
           @waive_rule <>
           " " <>
           "A check of kind `outcome` is what the person asked for: Symphony refuses its waiver in `waive`, and only the " <>
           "person can waive it. Dropping or changing an outcome is not a waiver: it is the plan written again, with the " <>
           "plan's `reason` saying why."
  @open_checks "These checks of the plan are still open, and the pull request merges next. A merge does not prove them. " <>
                 "Say so in your update. Waive one that nobody can prove the way the plan says, with its reason " <>
                 "(never a check of kind `outcome`: only the person waives one), or send the ticket back with instructions " <>
                 "that name the checks to prove, or ask the person."

  @doc """
  The rule every turn that may waive a check is told (its prompt's `{{waive_rule}}`, and the facts'
  `waive`): a check is never waived for the person to verify later; one the plan's way cannot prove is
  proved another way now, or the plan no longer holds it, and an outcome that rested on it is settled
  in the same turn.
  """
  @spec waive_rule() :: String.t()
  def waive_rule, do: @waive_rule

  @doc """
  The rule every turn that writes a plan or its checks is told (its prompt's `{{plan_rule}}`): no
  outcome and no check is written so that only use of the installed app after the merge can settle it.
  """
  @spec plan_rule() :: String.t()
  def plan_rule, do: @plan_rule

  # What was asked and the plan reach a turn whole: at least as long as both may be.
  @plan_text_max 100_000
  # What the conversation holds in place of a message's words when an ask of it holds them.
  @said_in_ask "Its words are the ask that came `from` this message."
  @max_siblings 20
  # The key `SymphonyElixir.Conductor.Grooming` counts a failed try under: `grooming.try:<n>`.
  @grooming_try_key "grooming.try:"
  # The layers a plan names (`SymphonyElixir.Conductor.Answer.layers/0`), each with what it means.
  @layers [
    screen: "something a person sees or does in the app changes: a screen, a view, a control",
    gallery: "a reusable component of the app's design system, or its preview or catalog entry, changes",
    api: "an interface other code or programs call changes: an HTTP route, a command, a tool, a public function",
    logic: "what the code does behind the screens changes: its rules, its data, its state, its background work",
    config: "a setting, its schema or its default changes",
    tests: "only tests change: a test is added, fixed or made stable, and what the code does stays the same",
    tooling: "the build, CI, a script or a developer tool changes",
    docs: "documentation changes"
  ]
  @focus %{
    "grooming" => "The ticket is new and no run has worked on it; you write its plan from what was asked.",
    "message" => "A person sent a message on the ticket; you answer it.",
    "sub_ticket_ended" => "A sub-ticket of this ticket ended; you look at what is left of its plan.",
    "final_check" => "The last sub-ticket ended; you check that the plan was delivered, and close the ticket when it was.",
    "child_message" => "A person sent a message on a sub-ticket of this ticket.",
    "after_coding" => "The implementation run handed off; Code Review or QA judges it next.",
    "after_qa_fail" =>
      "The ticket went back to Rework: QA failed, or another route sent it there (Code Review's request for changes, Symphony's own check before QA, a CI fix, a person's move), as the newest verdicts and moves say. A rework run answers what sent it back next.",
    "after_qa_blocked" =>
      "QA could not judge the change: its newest pass ended blocked or inconclusive. You decide how the ticket gets a real QA result; `qa_passes` holds every pass and why each was blocked.",
    "after_rework" => "The rework run handed off; Code Review or QA judges it again next.",
    "after_run_failed" =>
      "The ticket's last run failed. `failed_runs` holds each run that failed in a row, with its error and the setup step it failed in. You decide what happens next: another run starts unless you hold the ticket, move it, or ask.",
    "before_merge" =>
      "QA passed or was skipped; the pull request merges next. When checks of the plan are still open (`open_checks`), prove each one the record of a QA pass already proves (`prove`, naming the QA event it rests on), and say in your instructions what is still missing for the others: the ticket goes to Rework with them.",
    "before_park" =>
      "The run changed nothing, or its end waited on GitHub past its hour, and Symphony is about to pause the ticket and ask the person (`parking` says the stage and why). Route it when you can: move it to the stage it belongs in, have its stage run again with your instructions (`rerun`), or prove a check QA's own record proves (`prove`). Leave it, and the person is asked.",
    "during_run" => "A run is working on the ticket now; its live state is under `live`."
  }
  @problem_heading ~r/\A(problem|why|context|background|summary|goal|what)\b/i
  @acceptance_heading ~r/acceptance/i

  @typedoc """
  `build/3`'s options: `events:` (the ticket's events, oldest first), `token_cap:`, `diff_stat:`
  (`(record -> [map()] | nil)`), `conductor:` (the `conductor` settings, default
  `Config.conductor_settings/0`), `repos:` (the managed repo keys, as `Filing.facts/3` takes them)
  `records:` (every ticket record, where `grooming` finds the parent and its other sub-tickets) and
  `map:` (the repository's architecture map `grooming` gives, read from its base branch when left out).
  """
  @type opt ::
          {:events, [Event.t()]}
          | {:token_cap, pos_integer() | nil}
          | {:diff_stat, (map() -> [map()] | nil)}
          | {:conductor, Schema.Conductor.t()}
          | {:repos, [String.t()]}
          | {:records, [map()]}
          | {:map, RepoManifest.t() | nil}

  @doc "The junctions a document may be shaped for: the Conductor's, `during_run` for a watch turn and `before_park` for the turn before the idle park."
  @spec junctions() :: [String.t()]
  def junctions, do: Schema.Conductor.junctions() ++ ["during_run", "before_park"]

  @doc """
  The document for the ticket `name` (its identifier, in any case, or its id) at `junction` (nil for
  none): `{:error, :not_found}` for a ticket Symphony keeps no record of, `{:error, {:invalid,
  message}}` for a junction that is not one.
  """
  @spec read(String.t(), String.t() | nil, [opt()]) :: {:ok, map()} | {:error, :not_found | {:invalid, String.t()}}
  def read(name, junction, opts \\ []) when is_binary(name) do
    with :ok <- check_junction(junction),
         {:ok, record} <- find(name) do
      {:ok, build(record, junction, opts)}
    end
  end

  defp check_junction(junction) when junction in [nil, ""], do: :ok

  defp check_junction(junction) do
    if junction in junctions(), do: :ok, else: {:error, {:invalid, "junction must be one of: #{Enum.join(junctions(), ", ")}"}}
  end

  defp find(name) do
    name = String.trim(name)

    # A store that can't be read lists no record, so its tickets read as unknown.
    with({:error, _reason} <- RunStore.list_all_ticket_states(), do: [])
    |> List.wrap()
    |> Enum.map(&TicketState.normalize/1)
    |> Enum.find(&named?(&1, name))
    |> case do
      nil -> {:error, :not_found}
      record -> {:ok, record}
    end
  end

  defp named?(%{issue_id: id, issue_identifier: identifier}, name),
    do: is_binary(id) and (id == name or (is_binary(identifier) and String.upcase(identifier) == String.upcase(name)))

  @doc "The document for the ticket `record` at `junction` (see the module doc and `t:opt/0`)."
  @spec build(map(), String.t() | nil, [opt()]) :: map()
  def build(record, junction, opts \\ []) do
    record = TicketState.normalize(record)
    events = Keyword.get_lazy(opts, :events, fn -> events(record.issue_id) end)

    # Read once: the map the document names its parts from says what the runs reach too.
    map = map(record, opts)
    opts = Keyword.put(opts, :map, map)

    cond do
      junction == @grooming -> grooming(record, events, opts)
      junction in @tree_junctions and TicketPlan.groomed?(events) -> tree(record, junction, events, opts)
      junction in @message_junctions and TicketPlan.groomed?(events) -> conversation(record, junction, events, opts)
      true -> junction_facts(record, junction, events, opts)
    end
    |> Map.put(:reachable_hosts, ReachableHosts.facts(record.repo_key, map))
    |> Map.put(:protected_paths, protected_paths(record))
    |> put_present(:main_runs, main_runs(events))
    |> put_failing_tests(record)
  end

  # The tests that fail on the ticket's pull request, and those it was filed for or fixed; nothing when there is none.
  defp put_failing_tests(facts, record) do
    case FailingTests.facts(record.repo_key, record) do
      [] -> facts
      tests -> Map.put(facts, :failing_tests, tests)
    end
  end

  defp protected_paths(record), do: PathUnlock.facts(%{id: record.issue_id, identifier: record.issue_identifier})

  # A groomed ticket and its sub-tickets: what was planned, where each piece stands, what merged.
  defp tree(record, junction, events, opts) do
    records = Keyword.get_lazy(opts, :records, &records/0)
    made = Tree.rounds(events)
    limit = Tree.round_limit(events, Keyword.get_lazy(opts, :conductor, &Config.conductor_settings/0))

    %{
      schema: @schema,
      junction: junction,
      focus: Map.fetch!(@focus, junction),
      ticket: Map.merge(family_ticket(record), %{url: record.url, repo: record.repo_key}),
      asks: asks(events),
      files: files(record),
      plan: plan_facts(TicketPlan.current(events)),
      checks: checks(events),
      sub_tickets: family(record, records),
      rounds: %{made: made, limit: limit, left: max(limit - made, 0)},
      decisions: Enum.map(record.decisions, &%{title: &1.title, answer: cut(&1.answer, @text_max)}),
      notes: person_notes(events),
      answers: answers(events),
      conductor: conductor(events),
      earlier_tries: turn_tries(events),
      budget: budget(record, events, opts)
    }
    |> put_plan_map(record, events, opts)
  end

  # The tickets under `record`, at any depth: its sub-tickets, each with its own sub-tickets. The
  # first level is whole; a deeper one is compact (no asks, no notes) to keep the document small.
  # A ticket already on the path is not entered again, so a cycle in the records ends.
  defp family(record, records), do: family(record, TicketState.sub_ticket_records(records), MapSet.new([record.issue_identifier]))

  # `children` are the records under each parent (`TicketState.sub_ticket_records/1`), indexed once.
  defp family(record, children, path) when is_map(children) do
    for sub <- Map.get(children, record.issue_identifier, []), do: sub_ticket(sub, children, path)
  end

  # A groomed ticket's conversation with the person: what was asked, each message and its reply.
  defp conversation(record, junction, events, opts) do
    parent = get_in(record, [:parent, :identifier])

    %{
      schema: @schema,
      junction: junction,
      focus: Map.fetch!(@focus, junction),
      ticket: record |> family_ticket() |> Map.merge(%{url: record.url, repo: record.repo_key, parent: parent}) |> drop_nil(),
      conversation: said(events),
      files: files(record),
      plan: plan_facts(TicketPlan.current(events)),
      checks: checks(events),
      standing: standing(record, events),
      last_run: last_run_facts(last_run(events), events, record, opts),
      sub_tickets: family(record, Keyword.get_lazy(opts, :records, &records/0)),
      decisions: Enum.map(record.decisions, &%{title: &1.title, answer: cut(&1.answer, @text_max)}),
      answers: answers(events),
      conductor: conductor(events),
      earlier_tries: turn_tries(events),
      budget: budget(record, events, opts)
    }
    |> put_plan_map(record, events, opts)
  end

  @doc """
  What Symphony did not take from the Conductor's earlier turns on the ticket, from its `events`
  (oldest first): each answer it refused and each operation it left out or could not carry out, as
  the status note that says it, the newest #{@max_tries}. Every turn but Grooming (whose own tries
  are its `earlier_tries`) reads them as `earlier_tries`, so a turn that runs again does not give
  the answer Symphony refused again.
  """
  @spec turn_tries([Event.t()]) :: [map()]
  def turn_tries(events) when is_list(events) do
    events
    |> Enum.filter(fn
      %Event{type: "note", idempotency: key} when is_binary(key) -> Enum.any?(@try_keys, &String.starts_with?(key, &1))
      _event -> false
    end)
    |> Enum.take(-@max_tries)
    |> Enum.map(&%{event_id: &1.id, at: iso8601(&1.at), reason: cut(payload(&1, :text), @text_max)})
  end

  # A message the ask holds is written there, whole, and here with the reply it got.
  defp said(events) do
    standing = events |> TicketPlan.standing_ask() |> MapSet.new(& &1.event_id)
    in_ask = TicketPlan.messages_in_ask(events)

    for event <- events, event.type != "ask.recorded" or MapSet.member?(standing, event.id), said <- said(event, events) do
      if MapSet.member?(in_ask, event.id), do: %{said | text: @said_in_ask}, else: said
    end
  end

  defp said(%Event{type: "ask.recorded"} = ask, _events) do
    [drop_nil(%{event_id: ask.id, kind: "ask", at: iso8601(ask.at), source: payload(ask, :source), from: payload(ask, :from), text: cut(payload(ask, :text), @plan_text_max)})]
  end

  defp said(%Event{type: "message.sent", id: id} = message, events) do
    reply = Enum.find(events, &match?(%Event{type: "conductor.update", parent: ^id}, &1))
    reply = reply && %{event_id: reply.id, text: cut(payload(reply, :text), @text_max)}

    [
      %{
        event_id: id,
        kind: "message",
        at: iso8601(message.at),
        by: Messages.writer(message.actor),
        text: cut(payload(message, :text), @message_text_max),
        files: payload(message, :files) || [],
        reply: reply
      }
    ]
  end

  defp said(_event, _events), do: []

  # What a person attached to the ticket, and to the tickets it is a part of: every run of it, and of its
  # sub-tickets, has them.
  defp files(record), do: record.issue_id |> TicketFiles.for_run() |> TicketFiles.summary()

  defp family_ticket(record) do
    pull_request = Atom.to_string(SubIssueWait.pull_request(record.issue_id))
    %{identifier: record.issue_identifier, title: record.title, phase: record.phase, pull_request: pull_request}
  end

  # A sub-ticket (a record that names the ticket as parent), with what its record and events hold.
  defp sub_ticket(%{issue_id: issue_id} = record, children, path) do
    plan = TicketPlan.current(issue_id)
    whole = if MapSet.size(path) == 1, do: %{notes: tagged_notes(issue_id), asks: asks(issue_id)}, else: %{}

    record
    |> family_ticket()
    |> Map.merge(%{state: record.phase, plan: plan && plan.summary, checks: checks(issue_id)})
    |> Map.merge(whole)
    |> put_sub_tickets(record, children, path)
  end

  defp put_sub_tickets(facts, %{issue_identifier: identifier} = record, children, path) do
    if MapSet.member?(path, identifier) or not Map.has_key?(children, identifier),
      do: facts,
      else: Map.put(facts, :sub_tickets, family(record, children, MapSet.put(path, identifier)))
  end

  defp asks(ticket), do: for(ask <- TicketPlan.standing_ask(ticket), do: drop_nil(%{event_id: ask.event_id, source: ask.source, from: ask.from, text: cut(ask.text, @plan_text_max)}))

  defp checks(ticket) do
    for check <- TicketChecks.list(ticket) do
      drop_nil(%{
        id: check.id,
        kind: check.kind,
        statement: check.statement,
        type: Map.get(check, :type),
        search: Map.get(check, :search),
        path: Map.get(check, :path),
        # Where a QA check is walked and on what state, so a turn writing the checks again keeps them;
        # a page from a plan written before it, free text, is given as the data it reads as.
        setting: QaPages.started(Map.get(check, :setting)),
        walked_on: Map.get(check, :walked_on),
        # How it is walked: `needs` is the app state it needs, `state` above where the check stands.
        needs: Map.get(check, :needs),
        action: Map.get(check, :action),
        expect: Map.get(check, :expect),
        size: Map.get(check, :size),
        story: Map.get(check, :story),
        part: Map.get(check, :part),
        platform: Map.get(check, :platform),
        state: Atom.to_string(check.state),
        proved_by: proved_by(check.proved_by),
        waived: check.waived && check.waived.reason,
        # Why Symphony found the proof of an open check not to hold (`SymphonyElixir.CheckProof`).
        reopened: check.reopened && drop_nil(%{reason: check.reopened.reason, text: cut(check.reopened.text, @text_max)})
      })
    end
  end

  # How a proved check was proved, and by which event: `by` (a `test`, `qa`, the `design`, an
  # `attached` file, or the `sub_tickets` the ticket finished through).
  defp proved_by(nil), do: nil
  defp proved_by(proof), do: drop_nil(%{by: proof.by, test: cut(proof.test, @text_max), details: cut(proof.details, @text_max), event_id: proof.event_id})

  defp junction_facts(record, junction, events, opts) do
    last_run = last_run(events)

    %{
      schema: @schema,
      junction: blank_to_nil(junction),
      focus: Map.get(@focus, junction),
      ticket: ticket(record, events),
      standing: standing(record, events),
      last_run: last_run_facts(last_run, events, record, opts),
      findings: findings(events),
      verdicts: verdicts(events),
      conductor: conductor(events),
      earlier_tries: turn_tries(events),
      budget: budget(record, events, opts),
      filings: Filing.facts(events, Keyword.get_lazy(opts, :conductor, &Config.conductor_settings/0), Keyword.take(opts, [:repos]))
    }
    |> put_family(record, opts)
    |> put_qa_passes(junction, events)
    |> put_failed_runs(junction, events)
    |> put_checks(events)
    |> put_open_checks(junction)
    |> put_qa_pass(junction, events)
    |> put_plan_map(record, events, opts)
    |> put_items(events)
  end

  # The items the Conductor recorded for later runs (`SymphonyElixir.TicketItems`), with where each
  # stands, so a turn never records one again. Nothing when there is none.
  defp put_items(facts, events) do
    case TicketItems.list(events) do
      [] ->
        facts

      items ->
        Map.put(
          facts,
          :items,
          for(item <- items, do: drop_nil(%{id: item.id, run_kind: item.run_kind, text: item.text, state: item.state, answer: item.answered && cut(item.answered.answer, @text_max)}))
        )
    end
  end

  # Before the merge or the park, the newest QA pass that ended `pass`, with what each of its steps
  # recorded (their events, so a turn can prove a check from one): the record a check QA proved
  # rests on.
  defp put_qa_pass(facts, junction, events) when junction in ["before_merge", "before_park"] do
    case events |> Enum.filter(&qa_pass?/1) |> List.last() do
      %Event{run_id: run_id} = verdict when is_binary(run_id) ->
        steps = events |> Enum.filter(&(&1.run_id == run_id)) |> Enum.flat_map(&pass_step/1) |> Enum.take(@max_pass_steps)
        Map.put(facts, :qa_pass, %{event_id: verdict.id, run_id: run_id, head: payload(verdict, :head), steps: steps})

      _none ->
        facts
    end
  end

  defp put_qa_pass(facts, _junction, _events), do: facts

  defp qa_pass?(event), do: event.type == "verdict.recorded" and payload(event, :kind) == "qa" and is_nil(payload(event, :signal)) and payload(event, :outcome) == "pass"

  defp pass_step(%Event{type: "step.completed"} = step) do
    case payload(step, :result) do
      %{} = result -> [drop_nil(%{event_id: step.id, step_id: payload(step, :step_id), title: payload(step, :title), result: step_result(result)})]
      _none -> []
    end
  end

  defp pass_step(%Event{type: "evidence"} = evidence) do
    result = payload(evidence, :result) || %{}
    [drop_nil(%{event_id: evidence.id, step: payload(evidence, :step), status: field(result, :status), details: cut(field(result, :actual), @step_text_max)})]
  end

  defp pass_step(_event), do: []

  # A ticket with sub-tickets: every turn on it may change them, so it sees them as the tree's turn does.
  defp put_family(facts, record, opts) do
    case family(record, Keyword.get_lazy(opts, :records, &records/0)) do
      [] -> facts
      family -> Map.put(facts, :sub_tickets, family)
    end
  end

  # Before the merge of a groomed ticket's own pull request, the checks nobody proved or waived.
  defp put_open_checks(facts, junction) when junction in ["before_merge", "before_park"] do
    case for(%{state: "open"} = check <- Map.get(facts, :checks, []), do: Map.take(check, [:id, :kind, :statement, :type])) do
      [] -> facts
      open -> Map.put(facts, :open_checks, %{rule: @open_checks, checks: open})
    end
  end

  defp put_open_checks(facts, _junction), do: facts

  # A groomed ticket's plan and checks, what the runs said in their newest notes, and the rule for
  # waiving one. The plan is there so that a turn can write it again without an outcome that rested
  # on a check nobody can prove (`@waive_rule`).
  defp put_checks(facts, events) do
    if TicketPlan.groomed?(events),
      do: Map.merge(facts, %{plan: plan_facts(TicketPlan.current(events)), checks: checks(events), check_notes: run_notes(events), waive: @waive}),
      else: facts
  end

  defp run_notes(events) do
    events
    |> Enum.filter(&(&1.type in ["note", "check.waiver_requested"] and match?(%{kind: :agent}, &1.actor)))
    |> Enum.take(-@max_check_notes)
    |> Enum.map(&drop_nil(%{event_id: &1.id, run_id: &1.run_id, at: iso8601(&1.at), text: cut(note_text(&1), @text_max)}))
  end

  defp note_text(%Event{type: "check.waiver_requested"} = event), do: "Asked to waive #{payload(event, :check_id)}: #{payload(event, :reason)}"
  defp note_text(event), do: payload(event, :text)

  @doc """
  The events of the ticket `issue_id`, oldest first; none when the store can't read them. A caller
  that reads "no events" as a fact about the ticket (it never ran, it has no plan) reads them with
  `read_events/1`, which tells a read that failed from a ticket that holds none.
  """
  @spec events(String.t() | nil) :: [Event.t()]
  def events(issue_id) do
    case read_events(issue_id) do
      {:ok, events} -> events
      {:error, _reason} -> []
    end
  end

  @doc "The events of the ticket `issue_id`, oldest first, or why the store could not read them."
  @spec read_events(String.t() | nil) :: {:ok, [Event.t()]} | {:error, term()}
  def read_events(issue_id) do
    case TicketEvents.query(issue_id, limit: :all) do
      events when is_list(events) -> {:ok, events}
      {:error, reason} -> {:error, reason}
    end
  end

  # Grooming: what was asked, and what the ticket's family already knows.

  defp grooming(record, events, opts) do
    records = Keyword.get_lazy(opts, :records, &records/0)
    parent = parent_record(record, records)

    %{
      schema: @schema,
      junction: @grooming,
      focus: Map.fetch!(@focus, @grooming),
      ticket: %{identifier: record.issue_identifier, title: record.title, url: record.url, repo: record.repo_key, labels: record.labels},
      asks: for(ask <- TicketPlan.standing_ask(events), do: drop_nil(%{event_id: ask.event_id, source: ask.source, from: ask.from, text: ask.text})),
      files: files(record),
      decisions: Enum.map(record.decisions, &%{title: &1.title, answer: cut(&1.answer, @text_max)}),
      messages: messages(events),
      notes: person_notes(events),
      answers: answers(events),
      parent: parent && Map.merge(parent_facts(parent), parent_trace(parent, record)),
      sub_tickets: sub_tickets(record, records),
      siblings: siblings(record, parent, records),
      layers: for({name, means} <- @layers, do: %{name: Atom.to_string(name), means: means}),
      conductor: conductor(events),
      earlier_tries: earlier_tries(events),
      budget: budget(record, events, opts)
    }
    |> put_present(:leave_sub_ticket_plans_out, if(Grooming.cut_drafts(events) != [], do: true))
    |> Map.merge(drafted(PlanTrace.draft(events), events))
    |> put_map(map(record, opts), PlanTrace.draft(events))
  end

  # The repository's architecture map, which the plan names its parts from, and the slice the last
  # draft's parts cut from it.
  defp put_map(facts, %RepoManifest{} = map, draft) do
    if RepoManifest.places_changes?(map), do: put_placing_map(facts, map, draft), else: facts
  end

  # No map, one Symphony cannot read (the plan's write refuses then) or one that places no change.
  defp put_map(facts, _none, _draft), do: facts

  defp put_placing_map(facts, map, draft) do
    facts = Map.put(facts, :map, map_facts(map))

    case draft && payload(draft, :parts) do
      [_ | _] = parts -> Map.put(facts, :slice, Slice.build_from_parts(map, parts))
      _none -> facts
    end
  end

  # A turn after Grooming may write the plan again: it reads the parts of the repository's map, to
  # name the plan's `parts` and the client and platform of a new QA check by.
  defp put_plan_map(facts, record, events, opts) do
    with true <- TicketPlan.groomed?(events),
         %RepoManifest{} = map <- map(record, opts),
         true <- RepoManifest.places_changes?(map) do
      parts =
        for part <- map.parts do
          %{id: part.id, kind: Atom.to_string(part.kind), platforms: Enum.map(part.platforms, &Atom.to_string/1), uses: part.uses}
          |> Map.merge(Opening.declared(map, part))
        end

      Map.put(facts, :map, %{parts: parts, qa_tools: qa_tools(map)})
    else
      _none -> facts
    end
  end

  defp map(record, opts), do: Keyword.get_lazy(opts, :map, fn -> RepoManifest.read_at_base(record.repo_key) end)

  # The tools QA has on each platform the map's clients run on, by which a plan knows what a QA check may ask.
  defp qa_tools(%RepoManifest{parts: parts}) do
    platforms = for %{kind: :client, platforms: platforms} <- parts, platform <- platforms, uniq: true, do: platform
    for platform <- platforms, (tools = QaProducts.tools_on(platform)) != [], into: %{}, do: {platform, tools}
  end

  defp map_facts(%RepoManifest{} = map) do
    %{
      parts:
        for part <- map.parts do
          drop_nil(%{
            id: part.id,
            kind: Atom.to_string(part.kind),
            platforms: Enum.map(part.platforms, &Atom.to_string/1),
            paths: part.paths,
            uses: part.uses,
            runs_in: part.runs_in,
            ships_with: part.ships_with,
            delivery: part.delivery && Atom.to_string(part.delivery)
          })
          |> Map.merge(Opening.declared(map, part))
        end,
      qa_tools: qa_tools(map),
      connections: for(connection <- map.connections, do: Map.put(connection, :id, "#{connection.from}>#{connection.to}")),
      scenarios: for(scenario <- map.scenarios, do: drop_nil(%{id: scenario.id, covers: scenario.covers, run: scenario.run, workflow: scenario.workflow}))
    }
  end

  @doc """
  What the reviewer of `draft` (a `plan.drafted`) reads of the ticket `record` with these `events`
  (`SymphonyElixir.Conductor.PlanTrace`): what was asked, what the Director said since, and the draft's
  plan, with the protected paths (`protected_paths`). With the repository's architecture map (`opts[:map]`, else read from its base branch,
  `SymphonyElixir.RepoManifest.read_at_base/1`) and a draft that names its parts, also the `slice`
  of the map those parts cut (`SymphonyElixir.RepoManifest.Slice`), the segments the trace walks.

  When an earlier draft was traced and the slice is the same, `earlier_round` holds that trace's
  `segments`, each with its evidence and `flagged` when a gap was found on it (never the gap's
  words: they are asked about once the trace is written, `SymphonyElixir.Conductor`), and
  what the redraft `changed`, down to the passages of its text (none are given when most of it is new),
  so the trace re-checks only those and the flagged segments. A changed
  slice, or a second trace of the same draft (the Director asked for one), gets a whole fresh read:
  no `earlier_round`.
  """
  @spec plan_trace(map(), Event.t(), [Event.t()], keyword()) :: map()
  def plan_trace(record, %Event{payload: draft} = drafted, events, opts \\ []) do
    record = TicketState.normalize(record)
    map = map(record, opts)
    slice = slice(map, draft)

    %{
      ticket: %{identifier: record.issue_identifier, title: record.title, repo: record.repo_key},
      asks: for(ask <- TicketPlan.labelled_ask(events), do: ask.text),
      messages: Enum.map(messages(events), & &1.text) ++ loop_words(events),
      decisions: Enum.map(record.decisions, &%{title: &1.title, answer: cut(&1.answer, @text_max)}),
      answers: for(answer <- events |> own_answers() |> answers(), do: Map.take(answer, [:question, :answer])),
      plan: draft |> TicketPlan.without_sub_ticket_plans() |> Map.take([:shape, :layers, :summary, :text, :checks, :sub_tickets, :parts, :limits, :services]),
      protected_paths: protected_paths(record)
    }
    |> put_present(:main_runs, main_runs(events))
    |> put_present(:slice, slice)
    |> put_present(:earlier_round, earlier_round(drafted, events, map, slice))
  end

  defp slice(%RepoManifest{} = map, draft) do
    case payload_field(draft, :parts) do
      [_ | _] = parts -> Slice.build_from_parts(map, parts)
      _none -> nil
    end
  end

  defp slice(_no_map, _draft), do: nil

  # The newest trace of an earlier draft, when the slice did not change since it.
  defp earlier_round(%Event{id: id} = drafted, events, map, slice) do
    traced = events |> Enum.reverse() |> Enum.find(&trace_before?(&1, id))
    earlier = traced && Enum.find(events, &(&1.type == "plan.drafted" and &1.id == payload(traced, :draft_id)))

    if slice && earlier && earlier.id != id && slice(map, earlier.payload) == slice do
      [before, now] = for draft <- [earlier, drafted], do: TicketPlan.without_sub_ticket_plans(draft.payload)
      %{segments: flagged_segments(traced.payload), changed: changed(before, now)}
    end
  end

  # A trace that was only read counts once its draft was changed: until then it is the one being marked.
  defp trace_before?(%Event{type: "plan.trace_read"} = read, draft_id), do: payload(read, :draft_id) != draft_id
  defp trace_before?(event, _draft_id), do: event.type == "plan.traced"

  defp flagged_segments(traced) do
    flagged = for gap <- payload_field(traced, :gaps) || [], into: MapSet.new(), do: payload_field(gap, :segment)

    for segment <- payload_field(traced, :segments) || [] do
      segment |> Map.new(fn {key, value} -> {to_string(key), value} end) |> Map.put("flagged", MapSet.member?(flagged, payload_field(segment, :id)))
    end
  end

  # What the redraft changed: the plan's fields, its checks by id, and the passages of its text and of
  # each sub-ticket's ask.
  defp changed(before, now) do
    fields =
      for field <- [:shape, :summary, :text, :parts, :limits, :services, :sub_tickets],
          payload_field(before, field) != payload_field(now, field),
          do: Atom.to_string(field)

    checks_before = Map.new(payload_field(before, :checks) || [], &{payload_field(&1, :id), &1})
    checks_now = Map.new(payload_field(now, :checks) || [], &{payload_field(&1, :id), &1})
    changed_checks = for {id, check} <- checks_now, Map.get(checks_before, id) != check, do: id
    removed_checks = for id <- Map.keys(checks_before), not Map.has_key?(checks_now, id), do: id

    %{fields: fields, checks: Enum.sort(changed_checks), removed_checks: Enum.sort(removed_checks)}
    |> put_present(:text, changed_passages(payload_field(before, :text), payload_field(now, :text)))
    |> put_present(:sub_tickets, changed_sub_tickets(before, now))
  end

  # By their keys: a sub-ticket that is `new`, one that is `removed`, and one that stands with what of it changed.
  defp changed_sub_tickets(before, now) do
    [held, now] = for draft <- [before, now], do: Map.new(payload_field(draft, :sub_tickets) || [], &{payload_field(&1, :key), &1})
    changed = for {key, sub_ticket} <- now, held[key] != sub_ticket, do: changed_sub_ticket(held[key], sub_ticket)
    removed = for key <- Map.keys(held), not Map.has_key?(now, key), do: %{key: key, removed: true}
    if changed ++ removed != [], do: changed ++ removed
  end

  defp changed_sub_ticket(nil, now), do: %{key: payload_field(now, :key), new: true}

  defp changed_sub_ticket(before, now) do
    fields = for {field, value} <- now, Map.get(before, field) != value, do: to_string(field)
    ask = changed_passages(payload_field(before, :ask), payload_field(now, :ask))
    put_present(%{key: payload_field(now, :key), fields: Enum.sort(fields)}, :ask, ask)
  end

  # The sentences that went and the ones that came in their place, in the text's order; nil when none
  # changed, and when more than half of the text is new: it is then read whole.
  defp changed_passages(same, same), do: nil

  defp changed_passages(before, now) do
    passages =
      sentences(before)
      |> List.myers_difference(sentences(now))
      |> Enum.chunk_by(&(elem(&1, 0) == :eq))
      |> Enum.reject(&match?([{:eq, _sentences} | _rest], &1))
      |> Enum.map(fn edits -> %{was: joined(edits, :del), now: joined(edits, :ins)} end)

    came = passages |> Enum.map(&String.length(&1.now)) |> Enum.sum()
    if passages != [] and came * 2 <= String.length(now), do: passages
  end

  defp sentences(text), do: String.split(text || "", ~r/(?<=[.;:!?])\s+|\n+/, trim: true)
  defp joined(edits, kind), do: for({^kind, sentences} <- edits, sentence <- sentences, do: sentence) |> Enum.join(" ")

  defp payload_field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  # The answers to the questions other than the loop's own, whose words would tell of its rounds.
  defp own_answers(events) do
    asked = loop_questions(events)
    Enum.reject(events, &(&1.type == "question.answered" and payload(&1, :question_id) in asked))
  end

  # What the Director answered the loop in words of their own: part of what is asked.
  defp loop_words(events) do
    asked = loop_questions(events)

    for %Event{type: "question.answered"} = answered <- events,
        payload(answered, :question_id) in asked,
        is_nil(payload(answered, :option)),
        text = payload(answered, :answer),
        do: cut(text, @message_text_max)
  end

  defp loop_questions(events) do
    for %Event{type: "question.asked"} = asked <- events, PlanTrace.loop_question?(asked.payload), do: payload(asked, :question_id)
  end

  # On a red main's fix ticket, what its workflow did on main since it was filed, oldest first; nil for none.
  defp main_runs(events) do
    case Enum.filter(events, &RunNote.note?/1) do
      [] -> nil
      notes -> for note <- notes, do: %{event_id: note.id, at: iso8601(note.at), text: payload(note, :text)}
    end
  end

  defp messages(events) do
    for message <- Messages.outside_ask(events), do: %{event_id: message.id, at: iso8601(message.at), text: cut(payload(message, :text), @message_text_max)}
  end

  # The newest draft of the plan, its trace, the major gaps open now, and why Symphony did not
  # publish it, when it did not.
  defp drafted(nil, _events), do: %{}

  defp drafted(%Event{id: id} = draft, events) do
    # A trace that was read and never marked is the freshest reading of the draft all the same.
    trace = events |> Enum.reverse() |> Enum.find(&(&1.type in ["plan.traced", "plan.trace_read"] and payload(&1, :draft_id) == id))
    refused = Enum.find(events, &(&1.type == "plan.publish_refused" and payload(&1, :draft_id) == id))

    drop_nil(%{
      last_draft: draft |> last_draft() |> drafted_again(events),
      last_trace: trace && Map.take(trace.payload, [:segments, :gaps]),
      open_gaps: PlanTrace.found_majors(events),
      publish_refused: refused && payload(refused, :reason)
    })
  end

  @doc """
  The plan of `draft` (a `plan.drafted`) as Grooming reads it back (`last_draft`), in the words an answer
  gives a plan in, so what a `plan_change` names of it is what the turn saw
  (`SymphonyElixir.Conductor.PlanChange`).
  """
  @spec last_draft(Event.t()) :: map()
  def last_draft(%Event{payload: draft}) do
    draft
    |> Map.take([:shape, :layers, :parts, :summary, :text, :checks, :limits, :size, :sub_tickets, :answers])
    |> Map.replace_lazy(:checks, &draft_checks/1)
    |> Map.replace_lazy(:sub_tickets, fn entries -> Enum.map(entries, &Map.replace_lazy(&1, :plan, fn plan -> %{plan | checks: draft_checks(plan.checks)} end)) end)
  end

  @doc "The `last_draft` as the next draft changes it: without its sub-tickets' plans once a limit cut a draft (`Grooming.cut_drafts/1`)."
  @spec drafted_again(map(), [Event.t()]) :: map()
  def drafted_again(last_draft, events), do: if(Grooming.cut_drafts(events) == [], do: last_draft, else: TicketPlan.without_sub_ticket_plans(last_draft))

  # A draft's checks in the words an answer gives them in: the app state a check needs is its `needs`.
  defp draft_checks(checks) do
    for check <- checks do
      {needs, check} = Map.pop(check, :state)
      put_present(check, :needs, needs)
    end
  end

  # The parts of the parent's traced plan this ticket owns, with the segments beside them.
  defp parent_trace(parent, record) do
    with {%Event{payload: %{segments: segments}}, key} <- traced_for(parent, record),
         [_ | _] = owned <- beside(segments, key) do
      %{segments: owned}
    else
      _none -> %{}
    end
  end

  @doc """
  The segments of its parent's newest trace that the sub-ticket `record` owns, with the `commit` that trace
  read the code at (nil for an older one), the repository it is of and the ids a gap was `flagged` on;
  nil when it owns none (`SymphonyElixir.Conductor.InheritedTrace`).
  """
  @spec inherited(map()) ::
          %{segments: [map()], flagged: [String.t()], commit: String.t() | nil, repo_key: String.t()} | nil
  def inherited(record) do
    with %{} = parent <- parent_record(record, records()),
         {%Event{payload: %{segments: segments} = traced}, key} <- traced_for(parent, record),
         [_ | _] = owned <- Enum.filter(segments, &owned?(&1, key)) do
      %{segments: owned, flagged: Enum.map(traced.gaps, & &1.segment), commit: traced[:commit], repo_key: parent.repo_key}
    else
      _none -> nil
    end
  end

  # The parent's newest trace, with the key it knows the sub-ticket `record` by.
  defp traced_for(parent, record) do
    events = events(parent.issue_id)

    with %Event{} = traced <- PlanTrace.trace(events),
         key when is_binary(key) <- events |> TicketPlan.current() |> entry_key(record) |> traced_key(traced, events),
         do: {traced, key}
  end

  # The key the parent's plan gives this ticket: its entry names it, or has its title.
  defp entry_key(nil, _record), do: nil

  defp entry_key(plan, record) do
    entries = Map.get(plan, :sub_tickets) || []

    entry =
      Enum.find(entries, &(is_binary(Map.get(&1, :identifier)) and &1.identifier == record.issue_identifier)) ||
        Enum.find(entries, &(is_nil(Map.get(&1, :identifier)) and &1.title == record.title))

    entry && entry.key
  end

  # The key the draft that was traced gives the sub-ticket the plan calls `key`: a closing draft
  # (`SymphonyElixir.Conductor.PlanTrace`) is the plan with no trace of its own, and may number its
  # sub-tickets another way than the draft before it.
  defp traced_key(key, traced, events) do
    traced_id = payload(traced, :draft_id)
    drafted = for %Event{type: "plan.drafted", id: id, payload: draft} <- events, sub_ticket <- Map.get(draft, :sub_tickets) || [], do: {id, sub_ticket}

    with %Event{id: newest_id} <- PlanTrace.draft(events),
         {_id, %{title: title}} <- Enum.find(drafted, fn {id, sub_ticket} -> id == newest_id and sub_ticket.key == key end),
         {_id, %{key: traced_key}} <- Enum.find(drafted, fn {id, sub_ticket} -> id == traced_id and sub_ticket.title == title end),
         do: traced_key
  end

  # The segments `key` owns, each with the one before and the one after it, in the path's order.
  defp beside(segments, key) do
    owned = for {segment, at} <- Enum.with_index(segments), owned?(segment, key), near <- [at - 1, at, at + 1], into: MapSet.new(), do: near
    for {segment, at} <- Enum.with_index(segments), MapSet.member?(owned, at), do: segment
  end

  defp owned?(segment, key), do: key in String.split(segment[:owner] || "", ~r/\W+/)

  # The Grooming tries that wrote no plan, each with the note that says why: the next try reads the
  # reason, so it does not give the answer Symphony refused again.
  defp earlier_tries(events) do
    for %Event{type: "note", idempotency: @grooming_try_key <> try} = event <- events do
      %{event_id: event.id, try: try, at: iso8601(event.at), reason: cut(payload(event, :text), @text_max)}
    end
  end

  defp records do
    with({:error, _reason} <- RunStore.list_all_ticket_states(), do: []) |> List.wrap() |> Enum.map(&TicketState.normalize/1)
  end

  # The sub-tickets the ticket already has, each with the title its own record holds.
  defp sub_tickets(record, records) do
    for sub <- records |> TicketState.sub_ticket_records() |> Map.get(record.issue_identifier, []),
        do: %{identifier: sub.issue_identifier, title: sub.title, state: sub.phase}
  end

  defp parent_record(%{parent: %{identifier: identifier}}, records), do: Enum.find(records, &(&1.issue_identifier == identifier and is_binary(&1.issue_id)))
  defp parent_record(_record, _records), do: nil

  defp parent_facts(parent) do
    %{identifier: parent.issue_identifier, title: parent.title, plan: plan_facts(TicketPlan.current(parent.issue_id)), notes: tagged_notes(parent.issue_id)}
  end

  defp plan_facts(nil), do: nil

  defp plan_facts(plan) do
    %{
      event_id: plan.event_id,
      version: plan.version,
      shape: plan.shape,
      layers: plan.layers,
      summary: plan.summary,
      text: cut(plan.text, @plan_text_max),
      size: Map.get(plan, :size),
      sub_tickets: Enum.map(Map.get(plan, :sub_tickets, []), &planned_sub_ticket/1),
      parts: Map.get(plan, :parts),
      limits: Map.get(plan, :limits)
    }
    |> drop_nil()
  end

  # A sub-ticket of the plan: `filed` once it exists as a ticket, under its `identifier`. The ask of
  # one not filed yet is only here, so a turn that writes it again reads it.
  defp planned_sub_ticket(%{identifier: _identifier} = entry), do: entry |> Map.take([:key, :title, :after, :identifier]) |> Map.put(:filed, true)
  defp planned_sub_ticket(entry), do: entry |> Map.take([:key, :title, :after, :ask]) |> Map.put(:filed, false)

  # The parent's other sub-tickets that hold a note a run tagged.
  defp siblings(_record, nil, _records), do: []

  defp siblings(record, parent, records) do
    for %{parent: %{identifier: identifier}, issue_id: issue_id} = sibling <- records,
        identifier == parent.issue_identifier and is_binary(issue_id) and issue_id != record.issue_id,
        notes = tagged_notes(issue_id),
        notes != [] do
      %{identifier: sibling.issue_identifier, title: sibling.title, phase: sibling.phase, notes: notes}
    end
    |> Enum.take(@max_siblings)
  end

  defp tagged_notes(issue_id) do
    for note <- issue_id |> TicketPlan.notes() |> Enum.take(-@max_notes), do: %{event_id: note.event_id, tag: note.tag, text: cut(note.text, @text_max)}
  end

  # The ticket.

  defp ticket(record, events) do
    %{
      identifier: record.issue_identifier,
      title: record.title,
      url: record.url
    }
    |> Map.merge(asked(record, events, TicketPlan.groomed?(events)))
    |> Map.merge(ticket_history(record, events))
  end

  # What a groomed ticket asks for is its ask and its plan's checks (`SymphonyElixir.TicketJourney`),
  # never its description, which Symphony writes itself.
  defp asked(record, events, true = _groomed?) do
    numbered = events |> TicketChecks.list() |> Enum.with_index(1)

    %{
      problem: events |> TicketPlan.labelled_ask() |> Enum.map_join("\n\n", &to_string(&1.text)) |> cut(@section_max),
      acceptance: record.issue_id |> TicketJourney.acceptance() |> Enum.join("\n") |> cut(@section_max),
      walkthrough: record.issue_id |> TicketJourney.steps() |> Enum.map_join("\n", & &1.text) |> cut(@section_max),
      proved_steps: Enum.flat_map(numbered, &proved_step/1)
    }
  end

  defp asked(record, events, false) do
    sections = sections(record.description)

    %{
      problem: sections |> section(@problem_heading) |> Kernel.||(untitled(sections)) |> cut(@section_max),
      acceptance: sections |> section(@acceptance_heading) |> cut(@section_max),
      walkthrough: record.description |> Walkthrough.section() |> cut(@section_max),
      proved_steps: proved_steps(events)
    }
  end

  defp proved_step({%{proved_by: %{by: "test", test: test, event_id: id}}, step}) when is_binary(test),
    do: [%{step: step, test: cut(test, @step_text_max), event_id: id}]

  defp proved_step(_check), do: []

  defp ticket_history(record, events) do
    %{
      brief: brief(events),
      decisions: Enum.map(record.decisions, &%{title: &1.title, answer: cut(&1.answer, @text_max)}),
      notes: person_notes(events),
      answers: answers(events)
    }
  end

  # The description's sections by heading, in order; the text before the first heading is untitled.
  defp sections(description) when is_binary(description) do
    description
    |> String.split("\n")
    |> Enum.reduce([{nil, []}], fn line, [{heading, lines} | rest] = acc ->
      case Regex.run(~r/^\s*\#{1,6}\s+(.+?)\s*:?\s*$/, line) do
        [_line, title] -> [{title, []} | acc]
        nil -> [{heading, [line | lines]} | rest]
      end
    end)
    |> Enum.map(fn {heading, lines} -> {heading, lines |> Enum.reverse() |> Enum.join("\n") |> String.trim()} end)
    |> Enum.reverse()
  end

  defp sections(_description), do: []

  defp section(sections, pattern) do
    Enum.find_value(sections, fn
      {heading, body} when is_binary(heading) and body != "" -> if Regex.match?(pattern, heading), do: body
      _other -> nil
    end)
  end

  defp untitled([{nil, body} | _rest]) when body != "", do: body
  defp untitled(_sections), do: nil

  # The newest recorded proof of each walkthrough step, by step number (`Walkthrough.proofs_of/1`).
  defp proved_steps(events) do
    events
    |> Enum.flat_map(fn event -> for proof <- Walkthrough.proofs_of([event]), do: Map.put(proof, :event_id, event.id) end)
    |> Enum.reduce(%{}, &Map.put(&2, &1.step, &1))
    |> Map.values()
    |> Enum.sort_by(& &1.step)
    |> Enum.map(&%{&1 | test: cut(&1.test, @step_text_max)})
  end

  defp brief(events) do
    case TicketBrief.current(events) do
      %Event{} = event -> %{event_id: event.id, text: cut(payload(event, :text), @text_max), walkthrough: cut(payload(event, :walkthrough), @section_max)}
      nil -> nil
    end
  end

  defp person_notes(events) do
    events
    |> Enum.filter(&(&1.type in ["note", "message.sent"] and person?(&1)))
    |> Enum.take(-@max_notes)
    |> Enum.map(&%{event_id: &1.id, at: iso8601(&1.at), text: cut(payload(&1, :text), @text_max)})
  end

  defp answers(events) do
    titles =
      for %Event{type: "question.asked"} = asked <- events, into: %{}, do: {payload(asked, :question_id), payload(asked, :title)}

    events
    |> Enum.filter(&(&1.type == "question.answered"))
    |> Enum.take(-@max_notes)
    |> Enum.map(fn answered ->
      %{
        event_id: answered.id,
        question: payload(answered, :title) || Map.get(titles, payload(answered, :question_id)),
        answer: cut(payload(answered, :answer), @message_text_max),
        option: payload(answered, :option)
      }
    end)
  end

  defp person?(%Event{actor: %{kind: :person}}), do: true
  defp person?(_event), do: false

  # Where it stands.

  defp standing(record, events) do
    pull_request = record.pull_request
    # A merge of Symphony's own is known before the watcher reads the pull request again.
    merged? = is_map(pull_request) and SubIssueWait.pr_merged?(record.issue_id)
    pull_request = if merged?, do: Map.put(pull_request, :state, "merged"), else: pull_request

    %{
      phase: record.phase,
      attempt: Enum.count(events, &(&1.type == "run.started" and payload(&1, :run_kind) in @coding_kinds)),
      pull_request: pull_request_facts(pull_request, TicketState.pr_watch(record)),
      head: pull_request && Map.get(pull_request, :head_sha)
    }
  end

  defp pull_request_facts(%{} = pull_request, watch) do
    %{number: Map.get(pull_request, :number), url: Map.get(pull_request, :url), state: Map.get(pull_request, :state)}
    |> Map.merge(ci_facts(watch, Map.get(pull_request, :head_sha)))
  end

  defp pull_request_facts(_none, _watch), do: nil

  # The head's CI as the watcher decided on it; a head it has not read yet gives none.
  defp ci_facts(%{head_sha: head, facts: %{ci: ci, failing_check: failing_check}}, head) when is_binary(head),
    do: drop_nil(%{ci: Atom.to_string(ci), failing_check: if(ci == :red, do: failing_check)})

  defp ci_facts(_watch, _head), do: %{}

  # The last run.

  @doc """
  The newest `run.ended` among `events` (oldest first) of a run other than the Conductor's own, nil
  when no such run ended.
  """
  @spec last_run([Event.t()]) :: Event.t() | nil
  def last_run(events) do
    events
    |> Enum.filter(&(&1.type == "run.ended" and payload(&1, :run_kind) != "conductor"))
    |> List.last()
  end

  defp last_run_facts(nil, _events, _record, _opts), do: nil

  defp last_run_facts(%Event{} = ended, events, record, opts) do
    run_id = payload(ended, :run_id)
    started = Enum.find(events, &(&1.type == "run.started" and payload(&1, :run_id) == run_id))

    %{
      event_id: ended.id,
      started_event_id: started && started.id,
      run_id: run_id,
      kind: payload(ended, :run_kind),
      model: payload(ended, :model) || (started && payload(started, :model)),
      exit: payload(ended, :exit),
      duration_ms: payload(ended, :duration_ms),
      tokens: tokens(payload(ended, :tokens)),
      steps: steps(events, run_id),
      resolved_findings: resolved(events, run_id)
    }
    |> put_files_changed(record, opts)
  end

  defp steps(events, run_id) do
    for %Event{type: "step.completed", run_id: ^run_id} = step <- events do
      %{
        event_id: step.id,
        step_id: payload(step, :step_id),
        title: payload(step, :title),
        mode: payload(step, :mode),
        outcome: StepWord.word(step.payload),
        returns_to: payload(step, :returns_to),
        reason: payload(step, :reason),
        result: result(payload(step, :result)),
        answer: answer(payload(step, :answer)),
        verdict_summary: payload(step, :verdict_summary)
      }
      |> drop_nil()
    end
  end

  # A QA step's answer, as the pass put it on the step's `step.completed`.
  defp result(%{} = result) do
    field = fn key -> Map.get(result, key, Map.get(result, Atom.to_string(key))) end
    %{status: field.(:status), expected: cut(field.(:expected), @text_max), actual: cut(field.(:actual), @text_max)}
  end

  defp result(_none), do: nil

  # A step's structured answer (`SymphonyElixir.PhaseSteps.StepAnswer`), each value cut for the facts.
  defp answer([_ | _] = entries) do
    for %{} = entry <- entries do
      field = fn key -> Map.get(entry, key, Map.get(entry, Atom.to_string(key))) end
      %{label: field.(:label), value: cut(field.(:value), @text_max)}
    end
  end

  defp answer(_none), do: nil

  defp resolved(events, run_id) do
    for %Event{type: "finding.resolved", run_id: ^run_id} = resolution <- events do
      %{event_id: resolution.id, finding_id: payload(resolution, :finding_id), how: cut(payload(resolution, :how), @text_max)}
    end
  end

  # The files the workspace changed against its base, when the workspace exists; left out otherwise.
  defp put_files_changed(facts, record, opts) do
    case Keyword.get(opts, :diff_stat, &workspace_diff_stat/1).(record) do
      files when is_list(files) -> Map.put(facts, :files_changed, Enum.take(files, @max_files))
      _none -> facts
    end
  end

  defp workspace_diff_stat(%{issue_identifier: identifier, repo_key: repo_key}) when is_binary(identifier) and is_binary(repo_key) do
    with {:ok, workspace} <- Workspace.local_path_for_issue(identifier, repo_key),
         true <- File.exists?(Path.join(workspace, ".git")),
         {output, 0} <- Workspace.safe_git(["-C", workspace, "diff", "--numstat", "origin/HEAD...HEAD"]) do
      numstat(output)
    else
      _missing -> nil
    end
  end

  defp workspace_diff_stat(_record), do: nil

  @doc "The files a `git diff --numstat` lists, each with its lines added and removed (nil for a binary file)."
  @spec numstat(String.t()) :: [%{path: String.t(), added: non_neg_integer() | nil, removed: non_neg_integer() | nil}]
  def numstat(output) when is_binary(output) do
    for line <- String.split(output, "\n", trim: true), [added, removed, path] <- [String.split(line, "\t", parts: 3)] do
      %{path: path, added: count(added), removed: count(removed)}
    end
  end

  defp count(text) do
    case Integer.parse(text) do
      {count, ""} -> count
      _binary -> nil
    end
  end

  # Findings.

  defp findings(events) do
    classes = events |> Enum.filter(&(&1.type == "finding.recorded")) |> Enum.frequencies_by(&payload(&1, :class))

    events
    |> TicketEvents.findings()
    |> Enum.take(-@max_findings)
    |> Enum.map(fn %{finding: finding, state: state, resolution: resolution, reopened_by: reopened_by} ->
      class = payload(finding, :class)

      %{
        event_id: finding.id,
        state: Atom.to_string(state),
        class: class,
        class_count: Map.get(classes, class, 1),
        severity: payload(finding, :severity),
        step: payload(finding, :step),
        description: cut(payload(finding, :description), @text_max),
        evidence: finding |> payload(:evidence) |> List.wrap() |> Enum.map(&cut(&1, 300)),
        resolution: resolution && %{event_id: resolution.id, how: cut(payload(resolution, :how), @text_max)},
        reopened_by: reopened_by && reopened_by.id
      }
      |> drop_nil()
    end)
  end

  defp verdicts(events) do
    events
    |> Enum.filter(&(&1.type == "verdict.recorded" and is_nil(payload(&1, :signal))))
    |> Enum.take(-@verdicts_shown)
    |> Enum.map(&drop_nil(%{event_id: &1.id, kind: payload(&1, :kind), outcome: payload(&1, :outcome), head: payload(&1, :head), reason: cut(verdict_reason(&1), @text_max)}))
  end

  # A QA verdict keeps its reason in its details.
  defp verdict_reason(verdict), do: payload(verdict, :reason) || field(payload(verdict, :details) || %{}, :reason)

  # Every QA verdict with the steps of its pass that ended blocked, read from the events its run
  # recorded: a stepped pass's `step.completed` answers, and the `evidence` of each step the pass's
  # verdict named.
  # After a failed run, the runs that failed in a row up to it, oldest first, so a turn sees whether
  # the same thing failed again.
  defp put_failed_runs(facts, "after_run_failed", events), do: Map.put(facts, :failed_runs, failed_runs(events))
  defp put_failed_runs(facts, _junction, _events), do: facts

  @doc "How many of the runs that failed in a row `failed_runs/1` reads."
  @spec max_failed_runs() :: pos_integer()
  def max_failed_runs, do: @max_failed_runs

  @doc """
  The runs that failed in a row up to the ticket's last one, from its `events` (oldest first), the
  newest #{@max_failed_runs}, oldest first; none when the last run did not fail.
  """
  @spec failed_runs([Event.t()]) :: [map()]
  def failed_runs(events) when is_list(events) do
    events
    |> Enum.filter(&(&1.type == "run.ended" and payload(&1, :run_kind) != "conductor"))
    |> Enum.reverse()
    |> Enum.take_while(&(payload(&1, :failed) == true))
    |> Enum.take(@max_failed_runs)
    |> Enum.reverse()
    |> Enum.map(&failed_run(&1, events))
  end

  defp failed_run(ended, events) do
    run_id = payload(ended, :run_id)
    finished = newest_of_run(events, "run.finished", run_id, fn _finished -> true end)

    %{
      event_id: ended.id,
      run_id: run_id,
      kind: payload(ended, :run_kind),
      ended_at: iso8601(ended.at),
      exit: payload(ended, :exit),
      duration_ms: payload(ended, :duration_ms),
      error: error_text(finished),
      work: finished && payload(finished, :workspace),
      failed_setup_step: failed_setup_step(events, run_id)
    }
    |> drop_nil()
  end

  defp failed_setup_step(events, run_id) do
    case newest_of_run(events, "run.setup_step", run_id, &(to_string(payload(&1, :state)) == "failed")) do
      nil -> nil
      step -> drop_nil(%{event_id: step.id, step: payload(step, :step), error: error_text(step), host_id: payload(step, :host_id)})
    end
  end

  defp newest_of_run(events, type, run_id, keep?),
    do: events |> Enum.filter(&(&1.type == type and payload(&1, :run_id) == run_id and keep?.(&1))) |> List.last()

  defp error_text(nil), do: nil
  defp error_text(event), do: cut(payload(event, :error), @text_max)

  defp put_qa_passes(facts, @qa_blocked, events), do: Map.put(facts, :qa_passes, qa_passes(events))
  defp put_qa_passes(facts, _junction, _events), do: facts

  defp qa_passes(events) do
    events
    |> Enum.filter(&(&1.type == "verdict.recorded" and payload(&1, :kind) == "qa" and is_nil(payload(&1, :signal))))
    |> Enum.take(-@max_qa_passes)
    |> Enum.map(fn verdict ->
      details = payload(verdict, :details) || %{}

      %{
        event_id: verdict.id,
        run_id: verdict.run_id,
        outcome: payload(verdict, :outcome),
        head: payload(verdict, :head),
        reason: cut(verdict_reason(verdict), @text_max),
        on_ci: if(field(details, :component) == "ci", do: true),
        blocked_steps: blocked_steps(events, verdict.run_id)
      }
      |> drop_nil()
    end)
  end

  defp blocked_steps(_events, nil), do: []

  defp blocked_steps(events, run_id) do
    events
    |> Enum.filter(&(&1.run_id == run_id))
    |> Enum.flat_map(&blocked_step/1)
    |> Enum.take(@max_blocked_steps)
  end

  defp blocked_step(%Event{type: "step.completed"} = step) do
    case payload(step, :result) do
      %{} = result ->
        if field(result, :status) == "blocked",
          do: [drop_nil(%{event_id: step.id, step_id: payload(step, :step_id), title: payload(step, :title), result: step_result(result)})],
          else: []

      _none ->
        []
    end
  end

  # A QA step's evidence carries its answer as `result`; one written before, as `status` and `details`.
  defp blocked_step(%Event{type: "evidence"} = evidence) do
    {status, details} =
      case payload(evidence, :result) do
        %{} = result -> {field(result, :status), field(result, :actual)}
        _none -> {payload(evidence, :status), payload(evidence, :details)}
      end

    if status == "blocked",
      do: [drop_nil(%{event_id: evidence.id, step: payload(evidence, :step), details: cut(details, @step_text_max)})],
      else: []
  end

  defp blocked_step(_event), do: []

  defp step_result(result) do
    %{
      status: field(result, :status),
      expected: cut(field(result, :expected), @step_text_max),
      actual: cut(field(result, :actual), @step_text_max)
    }
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp conductor(events) do
    events
    |> Enum.filter(&(&1.type in ["conductor.update", "conductor.instructions", "conductor.steer"]))
    |> Enum.take(-@max_conductor)
    |> Enum.map(fn event ->
      %{
        event_id: event.id,
        type: String.replace_prefix(event.type, "conductor.", ""),
        junction: payload(event, :junction),
        at: iso8601(event.at),
        text: cut(payload(event, :text), @text_max)
      }
      |> Map.merge(drop_nil(%{route: payload(event, :route), when: payload(event, :when), trigger: payload(event, :trigger), undelivered: payload(event, :undelivered)}))
    end)
  end

  # Budget. The limit is one run's (`Orchestrator` stops a run when its own tokens reach it), so it
  # stands beside the last run's tokens; the ticket has no limit, only a total.

  defp budget(record, events, opts) do
    last_run = last_run(events)
    started = Enum.filter(events, &(&1.type == "run.started"))

    %{
      ticket_tokens: events |> Enum.filter(&(&1.type == "run.ended")) |> Enum.map(&(&1 |> payload(:tokens) |> tokens() || 0)) |> Enum.sum(),
      last_run_tokens: last_run && tokens(payload(last_run, :tokens)),
      tokens_limit_per_run: Keyword.get_lazy(opts, :token_cap, fn -> token_cap(record.repo_key) end),
      qa_passes: Enum.count(started, &(payload(&1, :run_kind) == "qa")),
      rework_runs: Enum.count(started, &(payload(&1, :run_kind) == "rework"))
    }
  end

  defp token_cap(repo_key) when is_binary(repo_key) do
    case Config.settings_for_repo(repo_key) do
      {:ok, settings} -> settings.execution.max_tokens_per_issue
      _error -> nil
    end
  end

  defp token_cap(_repo_key), do: nil

  @doc "A run's tokens as its `run.ended` records them: a count, or a map with `total_tokens`; nil when unknown."
  @spec tokens(term()) :: non_neg_integer() | nil
  def tokens(count) when is_integer(count), do: count
  def tokens(%{total_tokens: count}) when is_integer(count), do: count
  def tokens(%{"total_tokens" => count}) when is_integer(count), do: count
  def tokens(_tokens), do: nil

  # Helpers.

  @doc "`text` cut to `max` characters with a marker, nil for a missing or blank text."
  @spec cut(term(), pos_integer()) :: String.t() | nil
  def cut(text, max) when is_binary(text) do
    text = String.trim(text)

    cond do
      text == "" -> nil
      String.length(text) > max -> String.slice(text, 0, max) <> @cut_marker
      true -> text
    end
  end

  def cut(_text, _max), do: nil

  @doc """
  `text` (trimmed) fitted to `max` characters: whole when it fits, else cut at the last sentence end
  (or, failing that, the last word end) that leaves room for the marker, with the marker, so the
  result never goes over `max`.
  """
  @spec fit(String.t(), pos_integer()) :: String.t()
  def fit(text, max) when is_binary(text) do
    text = String.trim(text)

    if String.length(text) <= max do
      text
    else
      room = max - String.length(@cut_marker)
      head = String.slice(text, 0, room)
      kept = boundary(head, ~r/[.!?](?=\s)|\n/u, 1) || boundary(head, ~r/\s/u, 0) || head
      String.trim_trailing(kept) <> @cut_marker
    end
  end

  # `head` up to its last match of `pattern` (plus `extra` characters of it) when that keeps at least
  # half of it.
  defp boundary(head, pattern, extra) do
    case pattern |> Regex.scan(head, return: :index) |> List.last() do
      [{start, length}] when start > div(byte_size(head), 2) -> binary_part(head, 0, start + min(extra, length))
      _none -> nil
    end
  end

  defp payload(%Event{payload: payload}, key), do: Map.get(payload, key, Map.get(payload, Atom.to_string(key)))

  defp drop_nil(map), do: map |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value

  defp iso8601(at), do: at && DateTime.to_iso8601(at)
end
