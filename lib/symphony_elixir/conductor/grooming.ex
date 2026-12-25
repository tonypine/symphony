defmodule SymphonyElixir.Conductor.Grooming do
  @moduledoc """
  Grooming: the Conductor's first turn on a ticket (`SymphonyElixir.Conductor`, junction
  `grooming`), before any run works on it. The turn reads what was asked and writes the ticket's
  plan (`SymphonyElixir.TicketPlan`); this module holds what Symphony does around it.

  It is due (`due?/2`) when the run about to start is a ticket's first (an implementation run), the
  ticket holds no `plan.written` (a sub-ticket holds a first draft from its birth when the turn that split its
  parent wrote its plan, and its first step is then the trace) and no run
  other than the Conductor's ever started or ended on it. A ticket
  that has a run or a plan is never groomed, so one in flight keeps the behaviour it had. The same
  turn also runs before any dispatch, as soon as a person writes a message on a ticket it is due
  on, once every ticket it depends on is done (`SymphonyElixir.Conductor.groom_now/3`): the message is answered once the plan exists, and
  the first dispatch then finds the plan written and grooms nothing.

  The turn does not write the plan: it writes a draft (`write_draft/4`), which a fresh reviewer
  traces and Grooming drafts again until no major gap is left, or once more when the traces stop
  converging (`SymphonyElixir.Conductor.PlanTrace`).
  Symphony then publishes the draft (`publish/4`).

  Before the turn Symphony records the ask (`record_ask/4`): the ticket's description, word for
  word but for Symphony's own blocks, once. The turn runs in the ticket's workspace
  (`workspace/3`), created as the run's would be, with read-only tools, so it may read the code.

  A published draft is the plan's version 1 (`write_plan/4`, `by: grooming`). A `split` is
  carried out once it is written (`split/3`, `SymphonyElixir.Conductor.Tree`): its sub-tickets are
  created, and the ticket waits on them with no run of its own. A first run about to start on a
  ticket whose plan is a split carries the split out again instead (`split_due?/2`), creating only
  what is missing. Where the waiting state is off, a split plan is recorded as a `single` one. A
  ticket labelled `plan` or `breakdown` is groomed like any other: once its plan is written the
  label is taken off (`take_over/3`), in the tracker and on the record.

  A step that wrote nothing and asked nothing (the turn timed out, failed, or answered outside the
  schema) is counted (`failed/3`), as a status note on the ticket that says why, written under the
  key `grooming.try:<n>`: the notes under that key are the count (`tries/1`). It is tried again at
  the ticket's next dispatch, and the second failure in a row asks the Director. No failure starts
  a run without a plan; only an ask too long to record does.
  """

  require Logger

  alias SymphonyElixir.Conductor.{Facts, Tree}
  alias SymphonyElixir.{Config, DesignAttachments, RunStore, TicketEvents, TicketPlan, TicketProjection, TicketRecord}
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.TicketEvents.Event
  alias SymphonyElixir.{Tracker, Workspace, WorkspaceCleanup}

  # The kind of a ticket's first run.
  @first_kinds ["implementation"]
  @try_key "grooming.try:"
  @ask_key "ask.recorded:linear"
  @unplanned_key "grooming.unplanned"
  @reason "Grooming"
  # What a draft holds besides the plan (`plan.drafted`).
  @draft_fields [:began_at, :answers, :update, :services]

  @doc """
  Whether Grooming comes before a run of `next_kind` on the ticket whose `events` (oldest first)
  these are: the run is a ticket's first, the ticket has no plan and no run but the Conductor's,
  and its ask was not too long to record (`record_ask/4`). It stays due until the plan is written,
  however many of its steps failed (`SymphonyElixir.Conductor.PlanTrace` asks the Director then).
  It also takes what `Facts.read_events/1` read: events that
  could not be read say nothing about the ticket, which may be in flight, so Grooming is not due.
  """
  @spec due?(atom() | String.t(), [Event.t()] | {:ok, [Event.t()]} | {:error, term()}) :: boolean()
  def due?(_next_kind, {:error, _reason}), do: false
  def due?(next_kind, {:ok, events}), do: due?(next_kind, events)

  def due?(next_kind, events) when is_list(events) do
    to_string(next_kind) in @first_kinds and not Enum.any?(events, &(plan?(&1) or worked?(&1) or unplanned?(&1)))
  end

  # The note of a ticket whose ask was too long to record: it runs without a plan.
  defp unplanned?(%Event{type: type, idempotency: key}), do: type == "note" and key == @unplanned_key

  defp plan?(%Event{type: type}), do: type == "plan.written"

  @doc """
  Whether a run of `next_kind` about to start on the ticket whose `events` these are meets a split
  instead: it is a first run, and the ticket's plan is a `split`. Such a ticket gets no run: its
  split is carried out (`split/3`), which leaves it waiting on its sub-tickets.
  """
  @spec split_due?(atom() | String.t(), [Event.t()]) :: boolean()
  def split_due?(next_kind, events) when is_list(events) do
    to_string(next_kind) in @first_kinds and match?(%{shape: "split"}, TicketPlan.current(events))
  end

  defp worked?(%Event{type: type} = event) when type in ["run.started", "run.ended"], do: payload(event, :run_kind) != "conductor"
  defp worked?(_event), do: false

  @doc "How many steps of Grooming failed on the ticket whose `events` these are (`failed/3`)."
  @spec tries([Event.t()]) :: non_neg_integer()
  def tries(events) when is_list(events), do: Enum.count(events, &try?/1)

  @doc "Whether `event` counts a step of Grooming that failed (`failed/3`)."
  @spec try?(Event.t()) :: boolean()
  def try?(%Event{type: "note", idempotency: @try_key <> _number}), do: true
  def try?(_event), do: false

  @doc """
  Counts a step of Grooming that failed (a draft or a trace), with `why` in plain words, as a status
  note on `repo_key`'s ticket `issue_id`: the step is tried again at the ticket's next dispatch, and
  after two the Director is asked (`SymphonyElixir.Conductor.PlanTrace`). `{:error, reason}` when
  the count could not be read or written, so a step never repeats uncounted: the ticket waits.
  """
  @spec failed(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def failed(repo_key, issue_id, why) when is_binary(why) do
    with {:ok, events} <- Facts.read_events(issue_id),
         note = %{text: fit("Grooming did not finish: #{why}."), status: true},
         {:ok, _note} <- TicketEvents.record(repo_key, issue_id, "note", note, idempotency: "#{@try_key}#{tries(events) + 1}") do
      :ok
    end
  end

  defp fit(text), do: String.slice(text, 0, 4_000)

  @doc """
  The ends of the Grooming drafts that a limit cut before they answered, oldest first: the `run.ended` of a
  turn at `grooming` whose `signal_details.cut_by` names the limit (`time_limit`, `answer_length`). Once there is
  one, a split's draft leaves its sub-tickets' plans out (`SymphonyElixir.Conductor.Facts`), so it is shorter:
  each is then drafted by that sub-ticket's own Grooming.
  """
  @spec cut_drafts([Event.t()]) :: [Event.t()]
  def cut_drafts(events) do
    drafting = for %Event{type: "run.started", run_id: run_id} = started <- events, payload(started, :junction) == "grooming", into: MapSet.new(), do: run_id

    for %Event{type: "run.ended", payload: %{signal_details: %{cut_by: _limit}}} = ended <- events,
        ended.run_id in drafting and payload(ended, :exit) != "answered",
        do: ended
  end

  @doc """
  Records what was asked on `issue`, once: its description (the issue's, else the `record`'s) with
  Symphony's own blocks taken out, or its title when the description is blank, as an `ask.recorded`
  from Linear. Nothing when `events` already hold an ask. The words are never cut. Once the ask is
  recorded, the ticket's design attachments are kept on its record too
  (`SymphonyElixir.DesignAttachments.store/3`, given `opts`); one that cannot be kept never stops it.

  `:ok` when the ticket's ask is on its record. `{:error, reason}` when it is not, and the turn must
  not run then, since its plan would stand in Linear in place of words Symphony does not hold:

    * `{:error, :ask_too_long}`: the ask is longer than `SymphonyElixir.TicketPlan.ask_max/0`
      characters. The ticket runs without a plan, and one status note says why; with that note on
      its record Grooming is never due on it again (`due?/2`), so the run starts.
    * any other reason: the store refused the ask. The try failed (`failed/3`).
  """
  @spec record_ask(String.t(), Issue.t(), map(), [Event.t()], keyword()) :: :ok | {:error, :ask_too_long | term()}
  def record_ask(repo_key, %Issue{id: issue_id} = issue, record, events, opts \\ []) when is_list(events) do
    with [] <- TicketPlan.ask(events),
         text when is_binary(text) <- ask_text(issue.description || Map.get(record, :description)) || ask_text(issue.title || Map.get(record, :title)),
         :ok <- record_ask_text(repo_key, issue_id, text) do
      _stored = DesignAttachments.store(repo_key, issue, opts)
      :ok
    else
      {:error, _reason} = error -> error
      _recorded_or_none -> :ok
    end
  end

  defp record_ask_text(repo_key, issue_id, text) do
    if String.length(text) > TicketPlan.ask_max() do
      note = "What was asked is longer than #{TicketPlan.ask_max()} characters, so Symphony wrote no plan for it. This ticket starts without a plan."
      _ = TicketEvents.record(repo_key, issue_id, "note", %{text: note, status: true}, idempotency: @unplanned_key)
      {:error, :ask_too_long}
    else
      case TicketPlan.record_ask(repo_key, issue_id, text, idempotency: @ask_key) do
        {:ok, _ask} ->
          :ok

        {:error, reason} ->
          Logger.warning("Grooming could not record the ask issue_id=#{issue_id} repo_key=#{repo_key}: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp ask_text(text) when is_binary(text) do
    case TicketProjection.person_text(text) do
      "" -> nil
      ask -> ask
    end
  end

  defp ask_text(_text), do: nil

  @doc """
  The ticket's workspace, the turn's working directory: created as the run's would be
  (`SymphonyElixir.Workspace.create_for_issue/4`), which the run then reuses. `opts`:
  `worker_host` (a run on another host has no local workspace, and none is made),
  `active_workspace_identifiers` (as the run passes them) and `create_workspace` (the creator).
  """
  @spec workspace(Issue.t(), String.t(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def workspace(%Issue{} = issue, repo_key, opts) do
    case Keyword.get(opts, :worker_host) do
      nil ->
        WorkspaceCleanup.await(issue.identifier)
        create = Keyword.get(opts, :create_workspace, &Workspace.create_for_issue/4)
        create.(issue, nil, repo_key, Keyword.take(opts, [:active_workspace_identifiers]))

      worker_host ->
        {:error, {:remote_worker, worker_host}}
    end
  end

  @doc """
  Records `plan` as the first version of the plan of `issue` (`by: grooming`).
  `{:error, why}`, in plain words, for a plan `SymphonyElixir.TicketPlan.write/4` refuses, and for
  a `split` whose sub-tickets Symphony refuses (`SymphonyElixir.Conductor.Tree.refusal/4`: an
  unmanaged repo, or an `identifier` that is not one of the ticket's sub-tickets), and for a
  `split` that leaves out a sub-ticket the ticket already has and that has not ended: it names
  every one of them by `identifier`, and the reason names the ones it left out. A split is
  carried out after it is recorded (`split/3`); where it can't be (the waiting state is off), the
  plan is recorded as a `single` one. `opts[:repo]` is `Tree.refusal/4`'s; the others are
  `TicketPlan.write/4`'s; `opts[:map]`, the repository's architecture map the plan is checked
  against, is read from its base branch when left out (`SymphonyElixir.RepoManifest.read_at_base/1`).
  """
  @spec write_plan(String.t(), Issue.t(), map(), keyword()) :: {:ok, Event.t()} | {:error, String.t()}
  def write_plan(repo_key, %Issue{} = issue, plan, opts \\ []),
    do: (&TicketPlan.write/4) |> record_plan(repo_key, issue, plan, opts) |> why_only()

  @doc """
  Records a Grooming turn's `plan`, with a draft's own fields (`SymphonyElixir.TicketPlan.draft/4`),
  as the next draft of the plan of `issue`, refused as `write_plan/4` refuses a plan. A ticket too
  deep in its tree to get sub-tickets is never split: its draft is a `single` one (`Tree.fit/3`).
  """
  @spec write_draft(String.t(), Issue.t(), map(), keyword()) :: {:ok, Event.t()} | {:error, String.t()}
  def write_draft(repo_key, %Issue{id: issue_id} = issue, plan, opts),
    do: (&TicketPlan.draft/4) |> record_plan(repo_key, issue, Tree.fit(repo_key, issue_id, plan), opts) |> why_only()

  defp why_only({:error, {_kind, why}}), do: {:error, why}
  defp why_only(recorded), do: recorded

  @doc """
  Records `draft` (a `plan.drafted`) as the plan of `issue` (`write_plan/4`), its checks under the
  ids the draft gave them. It may be refused by now (`{:error, {:refused, why}}`): the ticket's
  sub-tickets can have changed. `{:error, {:unrecorded, why}}` says nothing of the draft: the store
  did not take it.
  """
  @spec publish(String.t(), Issue.t(), Event.t(), keyword()) ::
          {:ok, Event.t()} | {:error, {:refused | :unrecorded, String.t()}}
  def publish(repo_key, %Issue{} = issue, %Event{type: "plan.drafted", payload: draft, id: id}, opts),
    do: record_plan(&TicketPlan.write/4, repo_key, issue, draft |> Map.drop(@draft_fields) |> TicketPlan.without_sub_ticket_plans(), [idempotency: "plan.written:#{id}", ids_kept: true] ++ opts)

  defp record_plan(record, repo_key, %Issue{id: issue_id} = issue, plan, opts) do
    {split_opts, opts} = Keyword.split(opts, [:repo])
    # The plan is checked against the repository's map, as its base branch holds it.
    opts = Keyword.put_new_lazy(opts, :map, fn -> RepoManifest.read_at_base(repo_key) end)

    with {:ok, plan} <- shaped(repo_key, issue, plan, split_opts),
         {:ok, event} <- record.(repo_key, issue_id, Map.merge(plan, %{reason: @reason, by: "grooming"}), opts) do
      {:ok, event}
    else
      {:error, {:invalid_plan, reasons}} -> {:error, {:refused, "its plan was refused: " <> Enum.join(reasons, "; ")}}
      {:error, {:refused, why}} -> {:error, {:refused, "its plan was refused: " <> why}}
      # A payload the ledger refuses is refused again however often it is written.
      {:error, {:invalid_payload, _fields} = reason} -> {:error, {:refused, unrecorded(reason)}}
      {:error, reason} -> {:error, {:unrecorded, unrecorded(reason)}}
    end
  end

  defp unrecorded(reason), do: "its plan could not be recorded: #{FailureCause.describe(reason)}"

  defp shaped(repo_key, issue, %{shape: "split"} = plan, opts) do
    entries = Map.get(plan, :sub_tickets, [])

    cond do
      not Tree.supported?(repo_key) ->
        Logger.warning(
          "Grooming planned a split issue_id=#{issue.id} issue_identifier=#{issue.identifier} repo_key=#{repo_key} " <>
            "sub_tickets=#{length(entries)}; the waiting state is off, so the ticket goes on as a single one"
        )

        {:ok, plan |> Map.put(:shape, "single") |> Map.delete(:sub_tickets)}

      why = Tree.refusal(entries, repo_key, Enum.map(sub_tickets(issue), & &1.identifier), opts) ->
        {:error, {:refused, why}}

      (left_out = left_out(entries, sub_tickets(issue), repo_key)) != [] ->
        {:error, {:refused, "its split leaves out #{Enum.join(left_out, ", ")}, which the ticket already has as sub-tickets: a split names each of them by its `identifier`"}}

      true ->
        {:ok, plan}
    end
  end

  defp shaped(_repo_key, _issue, plan, _opts), do: {:ok, plan}

  # The sub-tickets the ticket already has that are not ended and that no entry names: a split
  # that left one out would plan the whole ask beside work somebody already cut out of it.
  defp left_out(entries, existing, repo_key) do
    named = for %{identifier: identifier} <- entries, do: identifier
    terminal = terminal_states(repo_key)
    for %{identifier: identifier} = sub <- existing, identifier not in named, not ended?(sub, terminal), do: identifier
  end

  defp ended?(%{state: state}, terminal) when is_binary(state), do: normalize(state) in terminal
  defp ended?(_sub_ticket, _terminal), do: false

  # The repo's settings read: its waiting state is on (`Tree.supported?/1`).
  defp terminal_states(repo_key), do: Enum.map(Config.settings_for_repo!(repo_key).tracker.terminal_states, &normalize/1)

  defp normalize(state), do: state |> String.trim() |> String.downcase()

  # The sub-tickets the ticket already has, each once: the issue's, and the ones the records name
  # now, from one read of the store (`TicketRecord.record_and_sub_tickets/2`).
  defp sub_tickets(%Issue{id: issue_id, sub_issues: sub_issues}) do
    {_record, recorded} = TicketRecord.record_and_sub_tickets(issue_id)

    listed = List.wrap(if(is_list(sub_issues), do: sub_issues)) ++ recorded
    for(%{identifier: identifier} = sub <- listed, is_binary(identifier), do: sub) |> Enum.uniq_by(& &1.identifier)
  end

  @doc """
  Carries out the `split` plan `issue` holds (`SymphonyElixir.Conductor.Tree.split/3`): one
  sub-ticket per `sub_tickets` entry that names none yet, after which the ticket waits on them and
  no run starts on it. `:ok` once it waits; `{:error, why}` when a step failed, with what was
  created kept on the plan, so the next call creates only what is missing.
  """
  @spec split(String.t(), Issue.t(), keyword()) :: :ok | {:error, String.t()}
  def split(repo_key, %Issue{} = issue, opts \\ []), do: Tree.split(repo_key, issue, opts)

  @doc """
  Takes the `plan` (or `breakdown`) label off a groomed `issue`, in the tracker (`opts[:tracker]`,
  default `SymphonyElixir.Tracker`) and on its record, and a status note says so: the label marked
  an epic parent before Grooming, which a groomed ticket is not. `:taken_over` then, `:unchanged`
  for a ticket with no such label.
  """
  @spec take_over(String.t(), Issue.t(), keyword()) :: :taken_over | :unchanged
  def take_over(repo_key, %Issue{id: issue_id, labels: labels} = issue, opts \\ []) do
    if Issue.breakdown?(issue) do
      tracker = Keyword.get(opts, :tracker, Tracker)
      {plan_labels, kept} = Enum.split_with(labels, &(is_binary(&1) and Issue.breakdown_label?(&1)))

      for label <- plan_labels, {:error, reason} <- [tracker.remove_issue_label(issue_id, label)] do
        Logger.warning("Grooming could not take the label off issue_id=#{issue_id} issue_identifier=#{issue.identifier} label=#{label}: #{inspect(reason)}")
      end

      _ = RunStore.update_ticket_state(issue_id, %{labels: kept, updated_at: DateTime.utc_now()})
      text = "Grooming wrote this ticket's plan, so Symphony took the #{Enum.join(plan_labels, " and ")} label off."
      _ = TicketEvents.record(repo_key, issue_id, "note", %{text: text, status: true}, idempotency: "grooming.took_over")
      :taken_over
    else
      :unchanged
    end
  end

  defp payload(%Event{payload: payload}, key), do: Map.get(payload, key, Map.get(payload, Atom.to_string(key)))
end
