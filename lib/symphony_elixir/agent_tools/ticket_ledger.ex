defmodule SymphonyElixir.AgentTools.TicketLedger do
  @moduledoc """
  The agents' tools on the current ticket's event stream (`SymphonyElixir.TicketEvents`):
  `ticket_events` reads it and `ticket_record` appends to it. `ticket_events` gives each finding's
  `finding.recorded` where the finding stands (`SymphonyElixir.TicketEvents.findings/1`).
  `ticket_plan` reads what a groomed ticket works from (`SymphonyElixir.TicketPlan`,
  `SymphonyElixir.TicketChecks`): every ask, the current plan, its checks with where each stands,
  and the tagged notes of the ticket and of its parent. A ticket that is not groomed has no plan
  and no checks.
  `ticket_items` reads the items the run's kind must answer (`SymphonyElixir.TicketItems`), which
  it answers with `ticket_record`'s `item.answered`; an answer to no item of the ticket
  (`unknown_item`), to another run kind's (`not_allowed`) or to one answered already
  (`already_answered`) is refused. A `step.completed` of the step `code` or `handoff` `passed` is
  refused while one of the run kind's items is open (`items_open`, naming them), and one of `handoff`
  while the ticket's branch has commits no pull request carries (`no_pull_request`).
  `ticket_repo` reads the repository the ticket's record belongs to: its key, GitHub repository,
  base branch and workflow (`SymphonyElixir.AgentTools.TicketRepo.attributes/2`).

  The ticket comes from the session context, never from an argument, as
  `SymphonyElixir.AgentTools.Linear` does. Symphony fills what the agent cannot vouch for: the
  event's `seq`, its `actor` (the run and its run kind), its `run_id`, its `phase` (the ticket's)
  and its `head_sha` (the workspace's `HEAD`), and renders its `summary`.

  `ticket_record` takes only the types `SymphonyElixir.TicketEvents.Types.agent_types/1` allows the
  run's kind, and each rejection names its `reason` and returns the type's schema: an unknown type
  (`unknown_type`) or one the run may not record (`not_allowed`, with the types it may), a payload
  the schema refuses (`invalid_payload`, naming the fields), a `finding.resolved` naming no finding
  of the ticket (`unknown_finding`), or a change Code Review asked for (`review_change`), or one already resolved (`already_resolved`, naming the
  resolution), or carrying no head that fixes it (`no_head`), a `check.proved` naming no check of the
  current plan (`unknown_check`, with the ids it `known`s) or proving it another way than the plan
  says (`proved_another_way`), a `check.waiver_requested` for no check of the plan (`unknown_check`),
  one that is not open (`not_open`), one QA proves (`not_this_runs`) or one the run asked for and
  waits on (`already_asked`: `SymphonyElixir.WaiverRequests`), a `step.completed` `paused` on a
  `question_id` that is not a question this run asked, open or answered (`unknown_question`), a
  `step.completed` of the step `code` `passed` while the run's own last `run_tests` of a file in
  the step's round failed or left a coverage gap (`tests_not_passed`,
  `SymphonyElixir.AgentTools.RunTests.handoff_refusal/2`), a proof naming a test the run's checkout
  lacks, or, for a check, naming no test file (`test_not_found`, a `check.proved` with `by: test` or an
  `evidence` with a `proof`, judged as the plan's checks step judges it: `find_tests/3`), a `parent` that is no event of the ticket (`unknown_parent`)
  and an artifact that is not a regular file under the workspace or the run's `$TMPDIR`
  (`invalid_artifact`). Every check runs before anything is written: a refused call ingests no file
  and records no event.

  The answer to a `step.completed` that ends the step `code` `passed` (or `skipped`) carries a `note` while a `test` check
  of the ticket's plan has no proof and no waiver asked for: the words the plan's checks step fails with
  (`SymphonyElixir.TicketJourney.unproved_note/1`), told while the agent's turn can still settle them.
  Nothing is refused for it: that step is what holds the handoff.

  A `step.started` of a step the run has open already records nothing: the answer is the event of its
  start, with a `note` that says so.

  Nothing is accepted and then dropped: every payload field is stored on the event, every file of
  `artifacts` is kept as one of its artifacts, and anything else is refused, an argument the tool
  does not take by `SymphonyElixir.Codex.DynamicTool`. A payload naming `artifacts` or `parent`, the
  tool's own arguments, is refused with where they go. A refusal carries the type's `schema`
  (`SymphonyElixir.TicketEvents.Types.schema/1`) and its one-line `shape`
  (`SymphonyElixir.TicketEvents.Types.shape/1`), and the tool's description lists the shape of every
  type a run may record (`record_shapes/0`), generated from the type catalog, so a run knows it
  before its first call.
  """

  alias SymphonyElixir.AgentTools.FailureAnswer
  alias SymphonyElixir.FailureCause

  alias SymphonyElixir.{
    Artifacts,
    CheckProof,
    CheckType,
    Linear.Issue,
    PathSafety,
    PromptSafety,
    QaPreCheck,
    Questions,
    RunEnd,
    RunStore,
    TicketChecks,
    TicketEvents,
    TicketItems,
    TicketJourney,
    TicketPlan,
    TicketPullRequest,
    WaiverRequests,
    WorkspaceHead
  }

  require Logger

  # The ends of a step the walk goes on from as passed (`SymphonyElixir.Runner.Walk`, `SymphonyElixir.AgentRunner`).
  @handing_off_outcomes ~w(passed skipped)
  # Who proves a check of each type (`SymphonyElixir.CheckType`), as a refusal says it.
  @proved_by %{"test" => "a test", "qa_step" => "QA, which walks it in its own run", "design_match" => "QA, which judges it against its design", "removed" => "Symphony's own search"}

  alias SymphonyElixir.AgentTools.{GitHub, RunTests, TicketRepo}
  alias SymphonyElixir.CodeReview.ChangeRequests
  alias SymphonyElixir.TicketEvents.{Event, Types}

  @max_limit 200
  @screenshot_exts ~w(.png .jpg .jpeg)
  @log_exts ~w(.log .txt)

  @type context :: %{
          optional(:issue) => map() | nil,
          optional(:issue_id) => String.t() | nil,
          optional(:workspace) => Path.t() | nil,
          optional(:workspace_head) => String.t() | nil,
          optional(:run_id) => String.t() | nil,
          optional(:run_kind) => String.t() | nil,
          optional(:agent_tmp_dir) => Path.t() | nil,
          optional(atom()) => term()
        }

  @typedoc ~s|A refusal: `{:ticket_ledger, %{"reason" => …, "message" => …}}`, with the type's `schema` when it has one.|
  @type error :: {:ticket_ledger, map()}

  @doc "The tool's input schemas, as `SymphonyElixir.Codex.DynamicTool` lists them."
  @spec tool_specs() :: [map()]
  def tool_specs do
    [
      %{
        "name" => "ticket_events",
        "description" =>
          "Read the current ticket's history of events (Symphony's ledger), oldest first: findings, steps, evidence, notes, runs, verdicts and moves. " <>
            "What the ticket waited on from moment to moment and its past pauses (#{Enum.map_join(TicketEvents.wait_types(), ", ", &"`#{&1}`")}) are left out unless `types` names them. " <>
            "Each event carries its id, seq, time, type, actor, summary, payload, the head it was recorded on and its artifacts (id, kind, label, url). " <>
            "A finding's `finding.recorded` carries `finding`: its `state` (`open`, `resolved_awaiting_qa`, `reopened`, `confirmed`), its `resolution` and the head it was `resolved_on`, the event that `reopened_by` it and the resolution it `superseded`, and the verdict's `confirmed_by`. " <>
            "`open_findings: true` keeps the findings QA has not confirmed fixed (open, resolved awaiting QA, reopened); `types`, `since` (ISO 8601, exclusive), `run_id` and `limit` (at most #{@max_limit}) narrow the read.",
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "types" => %{"type" => "array", "items" => %{"type" => "string"}},
            "since" => %{"type" => "string", "description" => "An ISO 8601 time: only events after it."},
            "run_id" => %{"type" => "string"},
            "open_findings" => %{"type" => "boolean"},
            "limit" => %{"type" => "integer", "minimum" => 1, "maximum" => @max_limit}
          }
        }
      },
      %{
        "name" => "ticket_record",
        "description" =>
          "Record an event on the current ticket's history. A run records `finding.resolved` (an open or reopened finding it fixed, by `finding_id`; Symphony fills the head that fixes it), " <>
            "a delegated step's `step.completed` (`outcome` `passed`, `failed` with the step it `returns_to`, `paused` with the `question_id` it waits on, or `skipped` with a `reason`; Symphony records every step's start, and machine and orchestrated steps whole), " <>
            "`evidence` (with an optional `proof`: the walkthrough `step` number and the `tests` that prove it; its measured values as `measures`, each a `measure`; " <>
            "and for a QA step the `step` it walked with its answer as `result`, a `step_answer`), " <>
            "`tests.ran` (`{{tool:run_tests}}` records its own; a run that ran tests another way: how many `passed` and `failed`, as numbers it states, never pasted output), `checklist.answered`, " <>
            "`check.proved` (a check of the plan, by its `check_id`, and how: `by` `test` with the `tests` that prove it, one or several, each the `file` and the test's `name` as the file writes it, or, in a QA run, `qa` or `design`), " <>
            "`check.waiver_requested` in a coding run (an open check nothing can prove the way the plan says, by its `check_id`, and why as `reason`: " <>
            "the Conductor decides whether to waive it, and the plan's checks step waits for its answer) and `note` " <>
            "(with an optional `tag`: `discovery` for something found that is not this ticket's to solve, `base_fault` for a fault of the base branch); " <>
            "a QA run also records `finding.recorded`, and an implementation, rework or review-feedback run `brief.written` " <>
            "(the ticket's brief: `text`, what it does and why in a person's words, under 1,200 characters, and `walkthrough`, the steps a person takes, both with no backtick). " <>
            "Verdicts, moves, pauses, questions and runs are Symphony's: ask a question with the question tool. " <>
            "`artifacts` are paths of files in the workspace or your $TMPDIR, kept with the event (a screenshot shows as a thumbnail in the Director); `parent` nests the event under another. " <>
            "Files never go in `payload`: a payload naming a field its type lacks, or a value out of shape, is refused. " <>
            "Symphony fills the run, phase and head. A refusal returns its reason, the type's schema and its shape; nothing is written.\n\n" <>
            record_shapes(),
        "inputSchema" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["type", "payload"],
          "properties" => %{
            "type" => %{"type" => "string", "description" => "One of the types the description lists."},
            "payload" => %{"type" => "object", "description" => "The event's fields, in the shape the description lists for its `type`."},
            "artifacts" => %{"type" => "array", "items" => %{"type" => "string"}},
            "parent" => %{"type" => "string", "description" => "The id of an event of this ticket to nest this one under."}
          }
        }
      },
      %{
        "name" => "ticket_plan",
        "description" =>
          "Read what the current ticket works from: `ask` (what a person asked for, word for word, oldest first; one marked `replaced` is an earlier version of the parent ticket's ask, written again in a later one), `plan` (the current plan: its version, summary, text, shape, layers and size; null when the ticket has none), " <>
            "`checks` (the plan's checks, each with its id, kind, statement, how it is proved and its `state`: `open`, `proved` or `waived`) and `notes` (the tagged notes of this ticket and of its parent). " <>
            "It takes no argument.",
        "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
      },
      %{
        "name" => "ticket_items",
        "description" =>
          "Read the items this run must answer: the points the Conductor recorded on the ticket for this kind of run, each with its `id`, `text`, `state` (`open` or `answered`) and, once answered, the `answered` answer. " <>
            "Answer each open item with `{{tool:ticket_record}}` type `item.answered` (`item_id`, `answer`, and the `evidence` that proves it: a file and line, a test or a command). " <>
            "A review or QA verdict is refused while one of this run's items is open. It takes no argument.",
        "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
      },
      %{
        "name" => "ticket_repo",
        "description" =>
          "Read the repository the current ticket belongs to, from Symphony's record: its `key`, its `github_repository` (`owner/repo`, null when it has none), its `base_branch`, " <>
            "and its `workflow`, the `WORKFLOW.md` Symphony reads for it (`file`, `source` `ref` or `local`, and `read_from`: the remote base branch for `ref`, the file's path for `local`). " <>
            "It takes no argument.",
        "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
      }
    ]
  end

  @doc """
  The types some agent run may record with `ticket_record`, sorted: every run kind's
  `SymphonyElixir.TicketEvents.Types.agent_types/1`. Each run kind's own list is still enforced
  when it records.
  """
  @spec recordable_types() :: [String.t()]
  def recordable_types, do: Types.agent_run_kinds() |> Enum.flat_map(&Types.agent_types/1) |> Enum.uniq() |> Enum.sort()

  @doc """
  The payload shape of each type `recordable_types/0` lists, as `ticket_record`'s description
  carries it: generated from the type catalog (`SymphonyElixir.TicketEvents.Types.shape/1`), never
  written by hand, with the run kinds a type is restricted to and the named shapes it uses.
  """
  @spec record_shapes() :: String.t()
  def record_shapes do
    types =
      for type <- recordable_types() do
        "- `#{type}`#{run_kinds_note(type)}: #{Types.shape(type)}"
      end

    named = for {name, shape} <- Types.named_shapes(), do: "- `#{name}`: #{shape}"

    Enum.join(
      ["Payload shapes, from Symphony's type catalog (`?` marks a field that may be left out; string(N) holds at most N characters; a|b is one of the values):" | types] ++
        ["Named shapes:" | named],
      "\n"
    )
  end

  defp run_kinds_note(type) do
    case Types.catalog()[type].run_kinds do
      :any -> ""
      kinds -> " (#{Enum.join(kinds, ", ")} runs)"
    end
  end

  @doc "The arguments each tool takes."
  @spec tool_arguments() :: %{String.t() => [String.t()]}
  def tool_arguments do
    %{
      "ticket_events" => ["types", "since", "run_id", "open_findings", "limit"],
      "ticket_record" => ["type", "payload", "artifacts", "parent"],
      "ticket_plan" => [],
      "ticket_items" => [],
      "ticket_repo" => []
    }
  end

  @doc """
  `ticket_repo`: the attributes of the repository the current ticket's record belongs to
  (`SymphonyElixir.AgentTools.TicketRepo.attributes/2`), or the `no_ticket` or `no_repo` refusal,
  logged.
  """
  @spec repo(context()) :: {:ok, map()} | {:error, error()}
  def repo(context) do
    case TicketRepo.attributes(context) do
      {:ok, attributes} -> {:ok, attributes}
      {:error, reason} -> repo_refusal(reason)
    end
  end

  @doc "`ticket_events`: the current ticket's events `args` keeps (see the moduledoc)."
  @spec events(context(), map()) :: {:ok, map()} | {:error, error() | term()}
  def events(context, args) do
    with {:ok, %{issue_id: issue_id}} <- ticket(context),
         {:ok, opts} <- query_opts(args),
         events when is_list(events) <- TicketEvents.query(issue_id, without_waits(opts)),
         stored when is_list(stored) <- RunStore.list_ticket_events(issue_id, []) do
      findings = stored |> TicketEvents.findings() |> Map.new(&{&1.finding.id, &1})
      {:ok, %{"events" => Enum.map(events, &(&1 |> event_json() |> put_present("finding", finding_json(findings[&1.id]))))}}
    end
  end

  @doc """
  `ticket_plan`: what the current ticket works from (see the moduledoc). The plan is given without
  its checks, which `checks` lists with where each stands; a note says whether it is the ticket's
  own or its parent's (`on`). A parent's ask that its later one replaced is marked `replaced`. Each ask's `text`, the plan's `text` and each sub-ticket's `ask` come
  wrapped as untrusted text (`<linear_ticket_plan>`), as the prompts carry them.
  """
  @spec plan(context()) :: {:ok, map()} | {:error, error() | term()}
  def plan(context) do
    with {:ok, %{issue_id: issue_id}} <- ticket(context),
         events when is_list(events) <- RunStore.list_ticket_events(issue_id, []) do
      plan = TicketPlan.current(events)

      {:ok,
       %{
         "ask" => asks(events),
         "plan" => plan && plan |> Map.delete(:checks) |> untrusted(:text) |> untrusted_asks(),
         "checks" => TicketChecks.list(events),
         "notes" => notes(events, "ticket") ++ parent_notes(TicketPlan.parent_id(issue_id))
       }}
    end
  end

  # Every ask, a parent's that its later one replaced marked so (`TicketPlan.standing_ask/1`).
  defp asks(events) do
    standing = TicketPlan.standing_ask(events)
    for ask <- TicketPlan.ask(events), do: ask |> untrusted(:text) |> then(&if(ask in standing, do: &1, else: Map.put(&1, :replaced, true)))
  end

  # What a person wrote, and what a turn wrote from it, is data for the run that reads it: wrapped
  # as a prompt wraps a groomed ticket's ask and plan (`PromptSafety.ticket_plan_body/1`).
  defp untrusted(map, key), do: Map.update!(map, key, &PromptSafety.ticket_plan_body/1)

  defp untrusted_asks(plan) do
    if is_map_key(plan, :sub_tickets), do: Map.update!(plan, :sub_tickets, fn entries -> Enum.map(entries, &untrusted(&1, :ask)) end), else: plan
  end

  defp parent_notes(nil), do: []
  defp parent_notes(parent_id), do: notes(parent_id, "parent")

  defp notes(ticket, on), do: ticket |> TicketPlan.notes() |> Enum.map(&Map.put(&1, :on, on))

  # Where a finding stands, on its `finding.recorded` event.
  defp finding_json(nil), do: nil

  defp finding_json(finding) do
    %{
      "state" => finding_state(finding.state),
      "resolution" => finding.resolution && finding.resolution.id,
      "resolved_on" => finding.resolution && Map.get(finding.resolution.payload, :head),
      "reopened_by" => finding.reopened_by && finding.reopened_by.id,
      "superseded" => finding.superseded && finding.superseded.id,
      "confirmed_by" => finding.confirmation && finding.confirmation.id
    }
  end

  defp finding_state(:resolved), do: "resolved_awaiting_qa"
  defp finding_state(state), do: Atom.to_string(state)

  @doc """
  `ticket_items`: the items of the current ticket the session's run kind must answer
  (`SymphonyElixir.TicketItems.for_run_kind/2`), each with where it stands, and the ids still open.
  """
  @spec items(context()) :: {:ok, map()} | {:error, error() | term()}
  def items(context) do
    with {:ok, %{issue_id: issue_id}} <- ticket(context) do
      items = TicketItems.for_run_kind(issue_id, Map.get(context, :run_kind))
      open = for %{state: :open, id: id} <- items, do: id
      {:ok, %{"items" => Enum.map(items, &item_json/1), "open" => open}}
    end
  end

  defp item_json(item) do
    %{"id" => item.id, "text" => item.text, "state" => Atom.to_string(item.state), "junction" => item.junction, "answered" => item.answered && Map.take(item.answered, [:answer, :evidence, :event_id])}
  end

  @doc """
  `ticket_record`: records `args`' event on the current ticket (see the moduledoc). `opts` say how
  GitHub is read (`gh_runner`, `cwd`), as the pull request tools take them.
  """
  @spec record(context(), map(), keyword()) :: {:ok, map()} | {:error, error() | term()}
  def record(context, args, opts \\ []) do
    type = Map.get(args, "type")
    run_kind = Map.get(context, :run_kind)

    head = head(context)

    with {:ok, ticket} <- ticket(context),
         :ok <- allowed(type, run_kind),
         {:ok, payload} <- payload(type, Map.get(args, "payload"), run_kind),
         stored when is_list(stored) <- RunStore.list_ticket_events(ticket.issue_id, []),
         :ok <- finding(type, payload, stored, head),
         :ok <- check(type, payload, stored, run_kind),
         :ok <- not_waiting(type, payload, stored, context),
         :ok <- item(type, payload, stored, run_kind),
         :ok <- paused_on(type, payload, ticket, context),
         :ok <- tests_hold_handoff(type, payload, ticket, context),
         :ok <- items_hold_handoff(type, payload, stored, run_kind),
         :ok <- missing_pull_request_holds_handoff(type, payload, ticket, context, opts),
         :ok <- proof_test(type, payload, context),
         :ok <- not_started_yet(type, payload, args, stored, context),
         {:ok, parent} <- parent(type, Map.get(args, "parent"), stored),
         {:ok, sources} <- sources(type, Map.get(args, "artifacts"), context),
         {:ok, artifact_ids} <- ingest(type, sources, ticket, context),
         {:ok, event} <-
           write(ticket, type, payload,
             actor: {:agent, Map.get(context, :run_id), run_kind},
             head_sha: head,
             parent: parent,
             artifacts: artifact_ids
           ) do
      {:ok, Map.merge(%{"event" => event_json(event)}, recorded_note(type, payload, ticket, context))}
    else
      {:already_started, started} ->
        {:ok, %{"event" => event_json(started), "note" => "The step had started already: this is its start, and nothing was recorded again."}}

      refused ->
        refused
    end
  end

  # Symphony records a step's start when it hands the step to the agent. The start of a step the run
  # has open is that one start: recorded again, it would open a second step on the ticket and begin a
  # new round of the `code` step (`SymphonyElixir.AgentTools.CodeStep`). A start with files or a
  # parent of its own is recorded, so nothing given is dropped.
  defp not_started_yet("step.started", %{step_id: step_id}, args, stored, context) do
    run_id = Map.get(context, :run_id)
    bare? = Map.get(args, "artifacts") in [nil, []] and is_nil(Map.get(args, "parent"))

    newest =
      stored
      |> Enum.filter(&(&1.type in ["step.started", "step.completed"] and &1.run_id == run_id and &1.payload.step_id == step_id))
      |> Enum.max_by(& &1.seq, fn -> nil end)

    if bare? and match?(%{type: "step.started"}, newest), do: {:already_started, newest}, else: :ok
  end

  defp not_started_yet(_type, _payload, _args, _stored, _context), do: :ok

  # A proof is recorded once per check and head (`SymphonyElixir.TicketChecks.prove/4`).
  defp write(ticket, "check.proved", payload, opts), do: TicketChecks.prove(ticket.repo_key, ticket.issue_id, payload, opts)
  defp write(ticket, type, payload, opts), do: TicketEvents.record(ticket.repo_key, ticket.issue_id, type, payload, opts)

  @doc """
  The ticket the session `context` names (its `issue_id`, else its issue's) with the repository its
  record belongs to, or the `no_ticket` (no ticket) or `no_repo` (no configured repository)
  refusal.
  """
  @spec current_ticket(context()) :: {:ok, %{issue_id: String.t(), repo_key: String.t()}} | {:error, error()}
  def current_ticket(context), do: ticket(context)

  # The run's ticket and the repository its record belongs to (`SymphonyElixir.AgentTools.TicketRepo`).
  defp ticket(context) do
    case TicketRepo.ticket(context) do
      {:ok, ticket} -> {:ok, ticket}
      {:error, reason} -> repo_refusal(reason)
    end
  end

  defp repo_refusal(:missing_issue_id), do: refusal("no_ticket", "This session has no current ticket.")
  defp repo_refusal(reason), do: refusal("no_repo", FailureAnswer.words({:ticket_repo, reason}))

  # What the ticket waited on says nothing of its work, so a read that names no types leaves it
  # out; a read that names the types gets them.
  defp without_waits(opts), do: if(Keyword.has_key?(opts, :types), do: opts, else: [except: TicketEvents.wait_types()] ++ opts)

  defp query_opts(args) do
    Enum.reduce_while(args, {:ok, []}, fn {key, value}, {:ok, opts} ->
      case query_opt(key, value) do
        {:ok, opt} -> {:cont, {:ok, opt ++ opts}}
        :error -> {:halt, refusal("invalid_argument", "`#{key}` is not valid: #{inspect(value)}.")}
      end
    end)
  end

  defp query_opt(_key, nil), do: {:ok, []}

  defp query_opt("types", types) when is_list(types) do
    if Enum.all?(types, &is_binary/1), do: {:ok, [types: types]}, else: :error
  end

  defp query_opt("since", since) when is_binary(since) do
    case DateTime.from_iso8601(since) do
      {:ok, at, _offset} -> {:ok, [since: at]}
      {:error, _reason} -> :error
    end
  end

  defp query_opt("run_id", run_id) when is_binary(run_id), do: {:ok, [run_id: run_id]}
  defp query_opt("open_findings", open?) when is_boolean(open?), do: {:ok, [open_findings: open?]}
  defp query_opt("limit", limit) when is_integer(limit) and limit in 1..@max_limit, do: {:ok, [limit: limit]}
  defp query_opt(_key, _value), do: :error

  defp allowed(type, run_kind) do
    may_record = Types.agent_types(run_kind)

    cond do
      type in may_record ->
        :ok

      is_nil(Types.schema(type)) ->
        refusal("unknown_type", "#{inspect(type)} is not an event type. This run may record: #{Enum.join(may_record, ", ")}.", nil, may_record)

      true ->
        refusal("not_allowed", "A #{run_kind} run may not record #{type}. It may record: #{Enum.join(may_record, ", ")}.", type, may_record)
    end
  end

  defp payload(type, payload, run_kind) do
    case Types.validate(type, payload, :agent, run_kind) do
      {:ok, payload} ->
        {:ok, recorded_proof(type, payload)}

      {:error, {:invalid_payload, fields}} ->
        fields = Enum.map(fields, &to_string/1)
        message = "The #{type} payload is not valid: #{Enum.join(fields, ", ")}.#{argument_hint(fields)} Its shape: #{Types.shape(type)}"
        refusal("invalid_payload", message, type, nil, %{"fields" => fields})

      # A value only Symphony records, such as a machine step's mode.
      {:error, {:not_allowed, why}} ->
        refusal("not_allowed", why <> ".", type)
    end
  end

  defp recorded_proof("check.proved", %{by: "test"} = payload), do: CheckProof.recorded(payload)
  defp recorded_proof("evidence", %{proof: proof} = payload), do: %{payload | proof: CheckProof.recorded(proof)}
  defp recorded_proof(_type, payload), do: payload

  # A tool argument given inside the payload, where it would be lost, is named as the argument it is.
  defp argument_hint(fields) do
    if Enum.any?(["artifacts", "parent"], &(&1 in fields)),
      do: " `artifacts` and `parent` are arguments of {{tool:ticket_record}} beside `type` and `payload`, never payload fields: files go in `artifacts`.",
      else: ""
  end

  defp finding("finding.resolved", %{finding_id: id} = payload, stored, head) do
    case TicketEvents.check_resolution(stored, id, Map.get(payload, :head) || head) do
      :ok ->
        :ok

      {:error, {:unknown_finding, _id}} ->
        refuse_unknown_finding(id, stored)

      {:error, {:finding_already_resolved, _id, resolution}} ->
        refusal("already_resolved", "#{inspect(id)} is already resolved by #{resolution}; only an open or reopened finding can be resolved.", "finding.resolved", nil, %{
          "resolution" => resolution
        })

      {:error, {:no_head, _id}} ->
        refusal("no_head", "The workspace has no readable head: pass the commit that fixes #{inspect(id)} as the payload's `head`.", "finding.resolved")
    end
  end

  defp finding(_type, _payload, _stored, _head), do: :ok

  # What Code Review asked for has ids of its own (`r41f2`), and only the next review can close it.
  defp refuse_unknown_finding(id, stored) do
    if Enum.any?(ChangeRequests.open(stored), &(&1.id == id)) do
      message = "#{inspect(id)} is a change Code Review asked for: the next review checks it on the new head, so there is nothing to record for it."
      refusal("review_change", message, "finding.resolved")
    else
      refusal("unknown_finding", "#{inspect(id)} is not a finding of this ticket.", "finding.resolved")
    end
  end

  # A proof names a check of the current plan (a ticket with no plan has none), proved the way the
  # plan says now: a run that still works from the plan before it can't prove by a test what QA is
  # asked to see.
  defp check("check.proved", %{check_id: id} = payload, stored, run_kind) do
    checks = TicketChecks.list(stored)
    known = Enum.map(checks, & &1.id)
    found = Enum.find(checks, &(&1.id == id))

    cond do
      found ->
        proved_as_planned(id, CheckType.of(found), payload, run_kind)

      known == [] ->
        refusal("unknown_check", "This ticket has no plan, so it has no check to prove.", "check.proved", nil, %{"known" => known})

      true ->
        refusal("unknown_check", "#{inspect(id)} is not a check of this ticket's plan. Its checks are: #{Enum.join(known, ", ")}.", "check.proved", nil, %{"known" => known})
    end
  end

  # A run asks to waive an open check of the plan that its own work proves, once until it is answered.
  defp check("check.waiver_requested" = type, %{check_id: id}, stored, _run_kind) do
    checks = TicketChecks.list(stored)

    case Enum.find(checks, &(&1.id == id)) do
      nil ->
        known = Enum.map(checks, & &1.id)
        refusal("unknown_check", "#{inspect(id)} is not a check of this ticket's plan. Read them with {{tool:ticket_plan}}.", type, nil, %{"known" => known})

      %{state: state} when state != :open ->
        refusal("not_open", "Check #{id} is #{state} already, so there is nothing to waive.", type)

      check ->
        if CheckType.of(check) in ["test", "removed"],
          do: :ok,
          else: refusal("not_this_runs", "Check #{id} is proved by #{@proved_by[CheckType.of(check)]}: this run does not have to prove it, and the handoff does not wait for it.", type)
    end
  end

  defp check(_type, _payload, _stored, _run_kind), do: :ok

  defp not_waiting("check.waiver_requested" = type, %{check_id: id}, stored, context) do
    if Enum.any?(WaiverRequests.waiting(stored, Map.get(context, :run_id)), &(&1.check_id == id)),
      do: refusal("already_asked", "You asked the Conductor to waive check #{id} already, and it has not answered yet. End the turn: the plan's checks step waits for its answer.", type),
      else: :ok
  end

  defp not_waiting(_type, _payload, _stored, _context), do: :ok

  defp proved_as_planned(_id, "test", %{by: "test"}, _run_kind), do: :ok
  # A local epic review records as `epic_review` what a host's records as `qa`.
  defp proved_as_planned(_id, type, %{by: by}, run_kind) when run_kind in ["qa", "epic_review"] and type in ["qa_step", "design_match"] and by in ["qa", "design"], do: :ok

  defp proved_as_planned(id, type, _payload, _run_kind) do
    refusal("proved_another_way", "Check #{id} is proved by #{Map.fetch!(@proved_by, type)} in the ticket's plan as it stands. Read it with {{tool:ticket_plan}}.", "check.proved")
  end

  # An answer names an open item of the run's own kind (`SymphonyElixir.TicketItems.answerable/3`).
  defp item("item.answered" = type, %{item_id: id}, stored, run_kind) do
    case TicketItems.answerable(stored, id, run_kind) do
      :ok ->
        :ok

      {:error, :unknown_item} ->
        refusal("unknown_item", "#{inspect(id)} is not an item of this ticket. Read this run's items with {{tool:ticket_items}}.", type)

      {:error, {:not_for_run_kind, kind}} ->
        refusal("not_allowed", "#{inspect(id)} is for a #{kind} run, not this #{run_kind} run. Read this run's items with {{tool:ticket_items}}.", type)

      {:error, {:already_answered, event_id}} ->
        refusal("already_answered", "#{inspect(id)} is already answered by #{event_id}.", type)
    end
  end

  defp item(_type, _payload, _stored, _run_kind), do: :ok

  # A step ends `paused` only on a Question this run asked, open or answered since it asked (the step
  # resumes on it at once): the run waits on that Question's answer, so an id the agent made up
  # would wait for an answer that never comes (SY-17).
  defp paused_on("step.completed" = type, %{outcome: "paused", question_id: id}, ticket, context) do
    case Questions.find({:ticket, ticket.repo_key, ticket.issue_id}, id) do
      # Answered between the ask and this record: the step resumes on it at once.
      %{state: state, asked_by: %{kind: :run} = asked_by} = question when state in [:open, :answered] ->
        if Map.get(asked_by, :run_id) == Map.get(context, :run_id), do: :ok, else: unknown_question(type, id, question)

      question ->
        unknown_question(type, id, question)
    end
  end

  defp paused_on(_type, _payload, _ticket, _context), do: :ok

  # The `code` step ends `passed` (or `skipped`, which the walk takes as passed) only once the
  # run's own last run_tests of each file passed, its coverage check of what changed included
  # (`SymphonyElixir.AgentTools.RunTests.handoff_refusal/2`). A forwarded call holds no workspace:
  # the remote run's runner checks its own record before it forwards the end (`SymphonyElixir.Runner.Mcp`).
  defp tests_hold_handoff("step.completed" = type, %{step_id: "code", outcome: outcome}, ticket, %{workspace: workspace} = context)
       when is_binary(workspace) and outcome in @handing_off_outcomes do
    case RunTests.handoff_refusal(context, ticket) do
      :ok -> :ok
      {:refused, message} -> refusal("tests_not_passed", message, type)
    end
  end

  defp tests_hold_handoff(_type, _payload, _ticket, _context), do: :ok

  # A coding run hands off (its `code` or `handoff` step `passed`, or `skipped`) only once it
  # answered every item of its run kind (`SymphonyElixir.TicketItems`), as a review's or QA's
  # verdict waits on theirs. Read from Symphony's record at the call, so a run on a host is held the
  # same way.
  defp items_hold_handoff("step.completed" = type, %{step_id: step_id, outcome: outcome}, stored, run_kind)
       when step_id in ["code", "handoff"] and outcome in @handing_off_outcomes do
    case TicketItems.open_ids(stored, run_kind) do
      [] ->
        :ok

      open ->
        refusal(
          "items_open",
          "This run's items #{Enum.join(open, ", ")} are still open. Read them with {{tool:ticket_items}}, answer each with {{tool:ticket_record}} `item.answered`, then end the step again.",
          type,
          nil,
          %{"open" => open}
        )
    end
  end

  defp items_hold_handoff(_type, _payload, _stored, _run_kind), do: :ok

  # The `handoff` step ends `passed` (or `skipped`) only once the ticket's pull request is open:
  # Symphony pushes the branch of a run on a host and opens no pull request itself, and a run that ended without
  # one left its ticket waiting for nothing. Read from Symphony's record, then from GitHub, at the call.
  # Nothing is held for a branch with nothing to open one for (`GitHub.owed_pull_request/2`), for a
  # ticket that waits on a person (a question the run asked, dependency changes to approve), or while
  # GitHub cannot be read: the run's end decides then (`SymphonyElixir.RunEnd`).
  defp missing_pull_request_holds_handoff("step.completed" = type, %{step_id: "handoff", outcome: outcome}, ticket, context, opts)
       when outcome in @handing_off_outcomes do
    if recorded_open?(ticket) or waits_on_person?(ticket, context),
      do: :ok,
      else: context |> GitHub.owed_pull_request(opts) |> hold_for_pull_request(type, ticket)
  end

  defp missing_pull_request_holds_handoff(_type, _payload, _ticket, _context, _opts), do: :ok

  defp recorded_open?(ticket), do: match?(%{state: "open"}, TicketPullRequest.get(ticket.repo_key, ticket.issue_id))

  defp waits_on_person?(ticket, context) do
    RunEnd.waiting_on_hold?(%Issue{id: ticket.issue_id}, repo_key: ticket.repo_key, linear_comment_registry: Map.get(context, :comment_registry))
  end

  defp hold_for_pull_request({:ok, :owed}, type, _ticket) do
    refusal(
      "no_pull_request",
      "The ticket's branch has no open pull request, and Symphony does not open it for you. Open it with {{tool:github_create_pull_request}}, then end the step again.",
      type
    )
  end

  # One Symphony had not heard of yet: the run's end reads it from the record.
  defp hold_for_pull_request({:ok, {:open, url, branch}}, _type, ticket) do
    with {:error, reason} <- TicketPullRequest.put(ticket.repo_key, ticket.issue_id, %{pr_url: url, branch: branch, source: "github_lookup"}) do
      Logger.warning("The open pull request #{url} of issue_id=#{ticket.issue_id} could not be recorded: #{inspect(reason)}")
    end

    :ok
  end

  defp hold_for_pull_request({:ok, :none_owed}, _type, _ticket), do: :ok

  defp hold_for_pull_request({:error, reason}, _type, ticket) do
    Logger.warning("The handoff of issue_id=#{ticket.issue_id} was taken without knowing whether its pull request is open: #{inspect(reason)}")
    :ok
  end

  defp unknown_question(type, id, question) do
    why = if question, do: "is not a question this run asked that is still open or answered", else: "is not a question of this ticket"

    refusal(
      "unknown_question",
      "#{inspect(id)} #{why}. Ask the question first with {{tool:linear_request_human_action}}, then end the step `paused` with the `question_id` it returned.",
      type
    )
  end

  defp proof_test(type, payload, context), do: find_tests(context, type, for(proof <- proof_of(type, payload), do: {nil, proof}))

  # What a payload names tests in: a check's proof by a test, or the proof an evidence holds.
  defp proof_of("check.proved", %{by: "test"} = payload), do: [payload]
  defp proof_of("evidence", %{proof: proof}), do: [proof]
  defp proof_of(_type, _payload), do: []

  @doc """
  The payloads of the proofs one call names, before any is recorded, so a refused call records none:
  `payloads` are of `type` (`check.proved` or `evidence`), each with the name its refusal gives it
  (`check c1`), and come back as `record/3` takes them. Refused as `record/3` refuses one.
  """
  @spec check_proofs(context(), String.t(), [{String.t(), map()}]) :: {:ok, [map()]} | {:error, error()}
  def check_proofs(context, type, payloads) do
    with {:ok, checked} <- checked_payloads(type, payloads, Map.get(context, :run_kind)),
         named = for({name, payload} <- checked, proof <- proof_of(type, payload), do: {name, proof}),
         :ok <- find_tests(context, type, named) do
      {:ok, Enum.map(checked, &elem(&1, 1))}
    end
  end

  defp checked_payloads(type, payloads, run_kind) do
    Enum.reduce_while(payloads, {:ok, []}, fn {name, given}, {:ok, checked} ->
      case payload(type, given, run_kind) do
        {:ok, payload} -> {:cont, {:ok, checked ++ [{name, payload}]}}
        refused -> {:halt, refused}
      end
    end)
  end

  @doc """
  Whether each proof of `proofs` holds in the run's checkout (the session's workspace), each with the
  name a refusal gives it (nil for the one event being recorded). The judge is the plan's checks step's own
  (`SymphonyElixir.QaPreCheck.test_fault/3`), so a proof it would refuse is refused here, with the same words
  (`test_not_found`), all at once. A session with no checkout (no workspace, or one that is not
  a git checkout) judges what the proof names alone: the runner of a run on a host looks for the tests
  in its own before it sends the call (`SymphonyElixir.Runner.Mcp`). A walkthrough step's proof (`evidence`) may
  name a test with no file.
  """
  @spec find_tests(context(), String.t(), [{String.t() | nil, map()}]) :: :ok | {:error, error()}
  def find_tests(context, type, proofs) do
    file = if type == "evidence", do: :optional, else: :required
    opts = [manifest: Map.get(context, :manifest), file: file]

    case Enum.flat_map(proofs, &proof_fault(&1, Map.get(context, :workspace), opts)) do
      [] -> :ok
      faults -> refusal("test_not_found", Enum.join(faults, "\n"), type)
    end
  end

  defp proof_fault({name, proof}, workspace, opts) do
    case proof |> CheckProof.tests() |> QaPreCheck.test_fault(workspace, opts) do
      nil -> []
      fault -> [if(name, do: "#{name}: #{fault}", else: fault)]
    end
  end

  defp recorded_note("check.waiver_requested", _payload, _ticket, _context), do: %{"note" => "The Conductor looks at it now. End the turn: the plan's checks step waits for its answer."}

  # A `removed` check is Symphony's own to prove, at the plan's checks step.
  defp recorded_note("step.completed", %{step_id: "code", outcome: outcome}, ticket, context) when outcome in @handing_off_outcomes do
    asked = ticket |> ticket_events() |> WaiverRequests.list(Map.get(context, :run_id)) |> Enum.map(& &1.check_id)

    case Enum.filter(TicketJourney.unproved(ticket.issue_id), &(CheckType.of(&1) == "test" and &1.id not in asked)) do
      [] -> %{}
      checks -> %{"note" => TicketJourney.unproved_note(checks) <> "\nDo it now, before you end this turn: the plan's checks step reads them right after it."}
    end
  end

  defp recorded_note(_type, _payload, _ticket, _context), do: %{}

  defp ticket_events(ticket), do: with({:error, _reason} <- RunStore.list_ticket_events(ticket.issue_id, []), do: [])

  defp parent(_type, nil, _stored), do: {:ok, nil}

  defp parent(type, parent, stored) do
    if is_binary(parent) and Enum.any?(stored, &(&1.id == parent)),
      do: {:ok, parent},
      else: refusal("unknown_parent", "#{inspect(parent)} is not an event of this ticket.", type)
  end

  # Every path is checked before any is ingested, so a refused call keeps no file.
  defp sources(_type, nil, _context), do: {:ok, []}

  defp sources(type, paths, context) when is_list(paths) do
    roots = roots(context)

    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, sources} ->
      case source(path, Map.get(context, :workspace), roots) do
        {:ok, source} -> {:cont, {:ok, sources ++ [source]}}
        {:error, why} -> {:halt, artifact_refusal(type, path, why)}
      end
    end)
  end

  defp source(path, workspace, roots) when is_binary(path) and path != "" do
    expanded = if is_binary(workspace), do: Path.expand(path, workspace), else: Path.expand(path)

    with {:ok, canonical} <- PathSafety.canonicalize(expanded),
         true <- Enum.any?(roots, &under?(canonical, &1)) || {:error, outside(roots)},
         {:ok, %File.Stat{type: :regular}} <- File.lstat(expanded) do
      {:ok, expanded}
    else
      {:ok, %File.Stat{}} -> {:error, "it is not a regular file"}
      {:error, why} when is_binary(why) -> {:error, why}
      {:error, _reason} -> {:error, "it cannot be read"}
    end
  end

  defp source(_path, _workspace, _roots), do: {:error, "it is not a path"}

  # The folders a file may be attached from, named, so the next call can put it there.
  defp outside([]), do: "this session has no workspace or $TMPDIR to attach a file from"
  defp outside(roots), do: "it is outside the workspace and $TMPDIR (#{Enum.join(roots, ", ")})"

  defp roots(context) do
    [Map.get(context, :workspace), Map.get(context, :agent_tmp_dir)]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.flat_map(fn root ->
      case PathSafety.canonicalize(Path.expand(root)) do
        {:ok, canonical} -> [canonical]
        {:error, _reason} -> []
      end
    end)
  end

  defp under?(path, root), do: String.starts_with?(path, String.trim_trailing(root, "/") <> "/")

  defp ingest(type, sources, ticket, context) do
    meta = %{repo_key: ticket.repo_key, issue_id: ticket.issue_id, run_id: Map.get(context, :run_id)}
    roots = roots(context)

    Enum.reduce_while(sources, {:ok, []}, fn path, {:ok, ids} ->
      case ingest_file(path, Map.merge(meta, %{label: Path.basename(path), kind: kind(path)}), roots) do
        {:ok, id} -> {:cont, {:ok, ids ++ [id]}}
        {:error, reason} -> {:halt, artifact_refusal(type, path, "it could not be kept (#{FailureCause.describe(reason)})")}
      end
    end)
  end

  # A `.png` or `.jpg` that is neither is kept as a plain `file`.
  defp ingest_file(path, meta, roots) do
    case Artifacts.ingest(path, meta, roots: roots) do
      {:ok, %{id: id}} -> {:ok, id}
      {:error, :unsupported_mime} when meta.kind == "screenshot" -> ingest_file(path, %{meta | kind: "file"}, roots)
      {:error, reason} -> {:error, reason}
    end
  end

  defp kind(path) do
    ext = path |> Path.extname() |> String.downcase()

    cond do
      ext in @screenshot_exts -> "screenshot"
      ext in @log_exts -> "log"
      true -> "file"
    end
  end

  # A run in a sandbox has its workspace there: its runner reads the head and sends it with the call.
  defp head(context) do
    case Map.get(context, :workspace) do
      workspace when is_binary(workspace) -> WorkspaceHead.read(workspace, nil)
      _none -> Map.get(context, :workspace_head)
    end
  end

  defp event_json(%Event{} = event) do
    %{
      "id" => event.id,
      "seq" => event.seq,
      "at" => event.at && DateTime.to_iso8601(event.at),
      "type" => event.type,
      "actor" => event.actor,
      "run_id" => event.run_id,
      "head_sha" => event.head_sha,
      "parent" => event.parent,
      "summary" => event.summary,
      "payload" => event.payload,
      "artifacts" => Enum.map(event.artifacts, &artifact_json/1)
    }
  end

  defp artifact_json(id) do
    case Artifacts.get(id) do
      {:ok, artifact} -> %{"id" => id, "kind" => artifact.kind, "label" => artifact.label, "url" => "/api/v1/artifacts/" <> id}
      {:error, :not_found} -> %{"id" => id, "kind" => nil, "label" => nil, "url" => nil}
    end
  end

  defp artifact_refusal(type, path, why), do: refusal("invalid_artifact", "The artifact #{inspect(path)} is refused: #{why}.", type, nil, %{"path" => path})

  defp refusal(reason, message, type \\ nil, allowed \\ nil, extra \\ %{}) do
    error =
      %{"reason" => reason, "message" => message}
      |> put_present("schema", Types.schema(type))
      |> put_present("shape", Types.shape(type))
      |> put_present("allowed", allowed)
      |> Map.merge(extra)

    {:error, {:ticket_ledger, error}}
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
