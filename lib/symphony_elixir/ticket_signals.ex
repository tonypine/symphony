defmodule SymphonyElixir.TicketSignals do
  @moduledoc """
  Best-effort recording of the machine's transitions into a ticket's event stream
  (`SymphonyElixir.TicketEvents`), the only place a signal or a verdict is kept.

  Every recording here is a side effect next to an already-decided move. A store failure is logged
  and swallowed, so it can never change a transition, a board move or a label.

  A signal is the event `signal_event/2` makes of it, which every reader reads back
  (`SymphonyElixir.TicketState.signals/1`): the event `event/2` maps it to, carrying the signal's
  name (`signal`) and the details it was recorded with (`signal_details`). A signal written next to
  a pause or a decision request
  (`:mirrored`: `SymphonyElixir.Pauses` records the `pause.*` events for the same change, and
  `SymphonyElixir.Questions` the `question.*` events) is a machine `note` naming it, since its readers
  (the CI wait, the merge confirmation, an escalation, the idle park) need it on the event stream
  too. A verdict's `verdict.recorded` carries the verdict's `details` the same way.

  A signal that maps to `phase.entered` is a move, so it also asks the orchestrator for a cycle on
  the ticket's repo at once (`SymphonyElixir.Orchestrator.request_refresh/2`), and writes the phase it
  entered on the ticket's record before its event (`record_phase/3`), the one place a move writes the
  record's phase. `SymphonyElixir.TransitionGuard` and `SymphonyElixir.DirectorMoves` call it before
  Linear is asked, so the record holds a move before Linear's board shows it. A phase written that way may be put back
  (`restore_phase/3`), so writing it ends nothing: a mover that may put it back writes it with `record_phase_ahead/3`,
  which marks the record as not settled in that phase in the same write, and drops the mark with the tracker's answer
  (`settle_phase/2`, `restore_phase/3`). What follows a ticket's end (its sandboxes on hosts and its saved work,
  `SymphonyElixir.RemoteRuns.SandboxRemoval`) is each mover's to call once its move was made, and no other trigger
  takes a ticket not settled in a terminal state for ended.

  An event that ends what a question belonged to withdraws the questions nobody needs any more once
  it is written (`SymphonyElixir.Questions.withdraw_lapsed/3`): a `merge settled` move, a move into
  one of the repo's terminal states, and a `run.ended` once the ticket is no longer in the phase the
  run started in.
  """

  require Logger

  alias SymphonyElixir.{Config, Orchestrator, Questions, RunStore, TicketEvents, TicketState}
  alias SymphonyElixir.Pauses.{Dependencies, Projector}
  alias SymphonyElixirWeb.ObservabilityPubSub

  @phase_signals ["claim", "ci fix return", "rework answered", "review verdict", "merge settled", "restart"]
  @mirrored_signals ["decision requested", "unblocked", "dispatch_loop", "ci_wait"]
  @review_signals ["code_review", "qa", "epic_review"]
  # A review's move signal that pauses the ticket on a decision instead of moving it.
  @decision_moves ["merge_confirmation", "code_review_escalate"]
  @kind_phases %{
    "code_review" => "Code Review",
    "qa" => "QA",
    "epic_review" => "Epic Review",
    "ci_fix" => "CI Fix"
  }
  @notes %{
    "ci_wait_started" => "Waiting for CI",
    "update_wait" => "Its next agent turn waits for the update",
    "handoff_missing" => "The run ended without its handoff",
    "code_review_carried" => "Code Review carried its approval to a new head",
    "code_review_approved_on_red" => "Code Review approved a red head: CI's state comes next",
    "code_review_reviewer_disabled" => "Code Review's reviewer is turned off",
    "code_review_head_not_green" => "Code Review waits on the PR watcher",
    "qa_head_not_green" => "QA waits on the PR watcher",
    "qa_head_unreadable" => "QA could not read the workspace head",
    "ci_rerun" => "Symphony reran the failed CI",
    "ci_flake" => "CI failed and then passed on the same commit, a flake",
    "stale_check" => "GitHub still shows a check as running after it finished",
    "fixes_written" => "Symphony applied the repository's format and lint fixes",
    "base_merged_after_failure" => "Symphony merged the base branch in and gave the failure to the agent",
    "base_merged_before_push" => "Symphony merged the base branch in before the push",
    "base_conflict_before_push" => "The base branch conflicts with the work: the agent resolves it before the push",
    "passed_over" => "Passed over: a ticket lower in the queue took the free slot"
  }
  @note_max 4_000

  @typedoc "What a signal maps to: an event's type, payload and `TicketEvents.record/5` options, or none."
  @type mapping :: {String.t(), map(), keyword()} | :mirrored

  @doc """
  Records the signal `name` with `details` as its event (`signal_event/2`). No-ops when the ticket
  carries no repo key, so a move made outside a configured repo records nothing rather than
  failing.
  """
  @spec record(String.t() | nil, String.t() | nil, String.t(), map()) :: :ok
  def record(repo_key, issue_id, name, details) when is_binary(repo_key) and is_binary(issue_id),
    do: record_mapped(repo_key, issue_id, signal_event(name, details))

  def record(_repo_key, _issue_id, _name, _details), do: :ok

  @doc """
  Records the signal `name` with `details` as its event (`signal_event/2`), as `record/4` does, and
  says whether the store kept it: `:ok`, or the store's `{:error, reason}`, for a writer that must
  not act unless its signal is kept (`SymphonyElixir.EpicReview.CiRerun` never reruns a commit's CI
  twice). `{:error, :no_ticket}` without a repo key or an issue id. For a signal that is no move: a
  `phase.entered` written here asks no cycle and writes no phase.
  """
  @spec record_kept(String.t() | nil, String.t() | nil, String.t(), map()) :: :ok | {:error, term()}
  def record_kept(repo_key, issue_id, name, details) when is_binary(repo_key) and is_binary(issue_id) do
    {type, payload, opts} = signal_event(name, details)
    with {:ok, _event} <- TicketEvents.record(repo_key, issue_id, type, payload, opts), do: :ok
  end

  def record_kept(_repo_key, _issue_id, _name, _details), do: {:error, :no_ticket}

  @doc """
  Writes `phase` as the record's phase (`TicketState.put_phase/4`), owned by Symphony
  (`phase_owner: :symphony`), creating the record when none exists, and leaves every other field as it
  is. Its parent, whose sub-tickets are derived from records like this one, is announced as changed
  (`announce_parent/1`). A phase
  written is announced as a change of the record's `phase`
  (`SymphonyElixirWeb.ObservabilityPubSub.broadcast_ticket_record_changed/3`), so the PR watcher
  re-decides the ticket at once, and the waits other tickets' pauses hold on it are lifted in the
  same call once it no longer holds them (`SymphonyElixir.Pauses.Dependencies.lift_waiting_on/2`: a
  cancel, a merge, a Done). A record already in `phase` only takes the
  ownership, keeping when its phase was written, and is announced as nothing new. Best-effort like every
  recording here: a store failure is logged and swallowed. No-ops without a repo key, an issue id or
  a phase.
  """
  @spec record_phase(String.t() | nil, String.t() | nil, String.t() | nil) :: :ok
  def record_phase(repo_key, issue_id, phase) when is_binary(repo_key) and is_binary(issue_id) and is_binary(phase),
    do: write_phase(repo_key, issue_id, phase)

  def record_phase(_repo_key, _issue_id, _phase), do: :ok

  @doc """
  `record_phase/3` for a mover that writes its target before the tracker is asked and puts the phase back when the move
  is not made (`SymphonyElixir.TransitionGuard`, `SymphonyElixir.AgentTools.Linear`): the same write marks the record
  as not settled in that phase (`SymphonyElixir.TicketState.put_phase_ahead/3`), with the phase it held before. The
  mover drops the mark with the tracker's answer: `settle_phase/2` when the phase stands, `restore_phase/3` when it is
  put back. Until then nothing reads the ticket as ended for good (`SymphonyElixir.RemoteRuns.SandboxRemoval`). A
  record that already holds `phase` is marked nothing: the ticket was there before the move.
  """
  @spec record_phase_ahead(String.t() | nil, String.t() | nil, String.t() | nil) :: :ok
  def record_phase_ahead(repo_key, issue_id, phase) when is_binary(repo_key) and is_binary(issue_id) and is_binary(phase),
    do: write_phase(repo_key, issue_id, phase, :ahead)

  def record_phase_ahead(_repo_key, _issue_id, _phase), do: :ok

  @doc """
  Settles the record's phase: the tracker answered the move that wrote it ahead (`record_phase_ahead/3`) and the phase
  stands, so the mark goes and the ticket is where its record says. A record that holds no mark is left as it is.
  Best-effort like `record_phase/3`.
  """
  @spec settle_phase(String.t() | nil, String.t() | nil) :: :ok
  def settle_phase(repo_key, issue_id) when is_binary(repo_key) and is_binary(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      %{phase_unsettled: %{}} -> issue_id |> RunStore.update_ticket_state(%{phase_unsettled: nil}) |> log_error("settle the record's phase on issue_id=#{issue_id}")
      {:error, _reason} = error -> log_error(error, "settle the record's phase on issue_id=#{issue_id}")
      _settled_or_no_record -> :ok
    end
  end

  def settle_phase(_repo_key, _issue_id), do: :ok

  @doc """
  Tells the readers of the ticket `issue_id`'s parent that its sub-tickets changed: the parent's
  record is announced as a change of its `sub_issues`
  (`SymphonyElixirWeb.ObservabilityPubSub.broadcast_ticket_record_changed/3`), so dispatch considers
  it at once when a sub-ticket ends. Nothing is written on the parent: its sub-tickets are derived
  from the records that name it (`SymphonyElixir.TicketState.sub_tickets/2`), which this ticket's
  record is one of. A ticket with no parent, or whose parent Symphony holds no record of, announces
  nothing. Best-effort like every recording here.

  The parent is the ticket whose own identifier is the one the child's record names, else the one
  holding it as an external reference's key (Linear's key of a ticket with a Symphony identifier).
  """
  @spec announce_parent(String.t()) :: :ok
  def announce_parent(issue_id) when is_binary(issue_id) do
    with %{} = stored <- RunStore.get_ticket_state(issue_id),
         %{parent: %{identifier: parent_identifier}} <- TicketState.normalize(stored),
         records when is_list(records) <- RunStore.list_all_ticket_states(),
         %{issue_id: parent_id} = parent when is_binary(parent_id) <- parent_record(records, parent_identifier) do
      ObservabilityPubSub.broadcast_ticket_record_changed(Map.get(parent, :repo_key), parent_id, [:sub_issues])
    end

    :ok
  end

  defp parent_record(records, key) do
    Enum.find(records, &(Map.get(&1, :issue_identifier) == key)) || Enum.find(records, &TicketState.known_as?(&1, key))
  end

  @doc """
  Names the ticket `issue_id` by its own identifier on its sub-tickets' records: a sub-ticket filed
  before it names its parent by the parent's Linear key (what the sub-ticket's read said), which a
  ticket with a Symphony identifier holds only as its `linear` reference's key. Each such record's
  parent takes the ticket's own identifier, so its sub-tickets list under it. A ticket whose
  identifier is its Linear key changes nothing. Best-effort like every recording here.
  """
  @spec adopt_sub_tickets(String.t()) :: :ok
  def adopt_sub_tickets(issue_id) when is_binary(issue_id) do
    with %{} = stored <- RunStore.get_ticket_state(issue_id),
         %{issue_identifier: identifier} = parent when is_binary(identifier) <- TicketState.normalize(stored),
         [_ | _] = keys <- for(%{key: key} <- parent.references, is_binary(key), key != identifier, do: key),
         records when is_list(records) <- RunStore.list_all_ticket_states() do
      for record <- records,
          %{parent: %{identifier: named} = link} = child <- [TicketState.normalize(record)],
          named in keys do
        name_parent(child.issue_id, %{link | identifier: identifier})
      end
    end

    :ok
  end

  defp name_parent(issue_id, link) do
    action = "name the parent #{link.identifier} on the record of issue_id=#{issue_id}"
    issue_id |> RunStore.update_ticket_state(%{parent: link}) |> log_error(action)
  end

  @parents_marker "ticket_signals.parents_backfilled"

  @doc """
  Puts the sub-ticket `child` (its `id` and `identifier`) under `parent` (its `identifier`, and its
  `title` when known) on the sub-ticket's own record, the one place that says so, and announces the
  parent as changed (`announce_parent/1`): what `backfill_parents/0` and `backfill_listed_parents/1` do for a sub-ticket Symphony filed before its record
  named its parent. (A sub-ticket filed now has its parent on the record it is created with,
  `SymphonyElixir.TicketCreation.file/2`.) The record is created when the ticket has none
  yet: the read that files it keeps the parent already there. Linear is never read for it.
  Best-effort like every recording here. No-ops without a repo key, an id or a parent's identifier.
  """
  @spec record_parent(String.t() | nil, map(), map()) :: :ok
  def record_parent(repo_key, %{id: child_id} = child, %{identifier: parent_identifier} = parent)
      when is_binary(repo_key) and is_binary(child_id) and is_binary(parent_identifier) do
    link = %{identifier: parent_identifier, title: Map.get(parent, :title)}

    case write_parent(repo_key, child_id, Map.get(child, :identifier), link) do
      :ok -> announce_parent(child_id)
      :unchanged -> :ok
      error -> log_error(error, "write the parent #{parent_identifier} on the record of issue_id=#{child_id}")
    end
  end

  def record_parent(_repo_key, _child, _parent), do: :ok

  defp write_parent(repo_key, child_id, child_identifier, link) do
    case RunStore.get_ticket_state(child_id) do
      {:error, _reason} = error ->
        error

      nil ->
        repo_key
        |> TicketState.new(child_id, %{issue_identifier: child_identifier, parent: link})
        |> RunStore.put_ticket_state()

      record ->
        if same_parent?(record, link.identifier),
          do: :unchanged,
          else: RunStore.update_ticket_state(child_id, %{parent: link})
    end
  end

  defp same_parent?(record, parent_identifier), do: match?(%{parent: %{identifier: ^parent_identifier}}, TicketState.normalize(record))

  @doc """
  Once: every sub-ticket Symphony filed before it wrote the parent on the sub-ticket's record
  (`record_parent/3`) gets it now, from the `ticket.filed` events of kind `split_off` its parent's
  history holds. A sub-ticket with no record yet, or one that already names a parent, is left as it
  is. Returns how many records took a parent.
  """
  @spec backfill_parents() :: non_neg_integer()
  def backfill_parents do
    case RunStore.get_marker(@parents_marker) do
      nil ->
        linked = link_filed_sub_tickets()
        _ = RunStore.put_marker(@parents_marker, DateTime.utc_now())
        Logger.info("Put #{linked} sub-ticket(s) Symphony filed under their parent on their records")
        linked

      _done_or_unreadable ->
        0
    end
  end

  defp link_filed_sub_tickets do
    records = for record <- List.wrap(with({:error, _reason} <- RunStore.list_all_ticket_states(), do: [])), do: TicketState.normalize(record)
    by_id = Map.new(records, &{&1.issue_id, &1})
    by_identifier = Map.new(records, &{&1.issue_identifier, &1})
    filed = List.wrap(with({:error, _reason} <- RunStore.list_all_ticket_events(types: ["ticket.filed"]), do: []))

    Enum.count(filed, fn event ->
      with %{kind: "split_off", identifier: identifier} <- event.payload,
           %{issue_identifier: parent_identifier} = parent when is_binary(parent_identifier) <- Map.get(by_id, event.issue_id),
           %{parent: nil, issue_id: child_id, repo_key: repo_key} <- Map.get(by_identifier, identifier) do
        :ok = record_parent(repo_key, %{id: child_id, identifier: identifier}, %{identifier: parent_identifier, title: parent.title})
        true
      else
        _not_a_sub_ticket_to_link -> false
      end
    end)
  end

  @listed_parents_marker "ticket_signals.listed_parents_backfilled"

  @doc """
  Once: every sub-ticket a parent's record lists (the `sub_issues` a read of Linear once copied onto
  it, which no build keeps any more) and whose own record names no parent gets it (the parent's
  identifier and title, `record_parent/3`): a sub-ticket a person filed in Linear under a parent
  never had it. A listed sub-ticket Symphony holds no record of gets one that names its parent, so
  the parent's sub-tickets and their count do not shrink. An open one is filed by the next poll's
  reconcile from a by-id read (`SymphonyElixir.TicketObservation`). One the list says ended (a state
  in `opts[:terminal_states]`, default the settings') is no new work: its record takes that state
  as its phase and counts as filed (`observed_at`), so no read of Linear is made for it, dispatch
  leaves it out as terminal, and it holds no place in the queue. A sub-ticket whose record already
  names a parent keeps it; one listed with neither a record nor an id can get no record. After this, a ticket's sub-tickets are derived from the sub-tickets' records alone
  (`SymphonyElixir.TicketState.sub_tickets/2`) and the stored list is read by nothing. Returns how
  many records took a parent.
  """
  @spec backfill_listed_parents(keyword()) :: non_neg_integer()
  def backfill_listed_parents(opts \\ []) do
    case RunStore.get_marker(@listed_parents_marker) do
      nil ->
        terminal = opts |> Keyword.get_lazy(:terminal_states, fn -> Config.settings!().tracker.terminal_states end) |> MapSet.new(&normalize/1)
        linked = link_listed_sub_tickets(terminal)
        _ = RunStore.put_marker(@listed_parents_marker, DateTime.utc_now())
        Logger.info("Put #{linked} sub-ticket(s) a parent's record listed under their parent on their own records")
        linked

      _done_or_unreadable ->
        0
    end
  end

  defp link_listed_sub_tickets(terminal) do
    records = for record <- List.wrap(with({:error, _reason} <- RunStore.list_all_ticket_states(), do: [])), do: TicketState.normalize(record)

    listed =
      for %{issue_identifier: parent_identifier} = parent when is_binary(parent_identifier) <- records,
          sub <- parent.sub_issues,
          do: {parent, sub, listed_record(records, sub)}

    # In the order the sub-tickets hold in the queue now (then by identifier), which each keeps among
    # the sub-tickets of its parent as its record joins them.
    listed
    |> Enum.sort_by(fn {_parent, sub, record} ->
      sort_key = record && record.sort_key
      {is_nil(sort_key), sort_key, sub.identifier}
    end)
    |> Enum.count(&link_listed(&1, terminal))
  end

  # The listed sub-ticket's own record; nil when Symphony holds none. The list holds what a read of
  # Linear said: Linear's id and key, which a ticket with a Symphony-issued id and identifier holds
  # as its `linear` reference. So it is found by that reference's id or its own id, else by its own
  # identifier or a key it is known as.
  defp listed_record(records, sub), do: listed_by_id(records, sub.id) || listed_by_key(records, sub.identifier)

  defp listed_by_id(_records, nil), do: nil
  defp listed_by_id(records, id), do: Enum.find(records, &(TicketState.linear_id(&1) == id)) || Enum.find(records, &(&1.issue_id == id))

  defp listed_by_key(_records, nil), do: nil
  defp listed_by_key(records, key), do: Enum.find(records, &(&1.issue_identifier == key)) || Enum.find(records, &TicketState.known_as?(&1, key))

  # Its record names no parent: it takes this one.
  defp link_listed({parent, _sub, %{parent: nil} = record}, _terminal),
    do: put_listed_parent(record.repo_key, record.issue_id, record.issue_identifier, parent)

  # Symphony holds no record of it: it gets one that names its parent. An open one is left for the
  # reconcile to file; an ended one is filed here, in the state the list says.
  defp link_listed({parent, %{id: id} = sub, nil}, terminal) when is_binary(id) do
    if MapSet.member?(terminal, normalize(sub.state)),
      do: file_ended(parent, sub),
      else: put_listed_parent(parent.repo_key, id, sub.identifier, parent)
  end

  # It already names a parent, or it has neither a record nor an id.
  defp link_listed(_listed, _terminal), do: false

  defp file_ended(parent, sub) do
    filed = %{issue_identifier: sub.identifier, phase: sub.state, observed_at: DateTime.utc_now()}
    link = %{identifier: parent.issue_identifier, title: parent.title}
    written = parent.repo_key |> TicketState.new(sub.id, Map.put(filed, :parent, link)) |> RunStore.put_ticket_state()
    :ok = if written == :ok, do: announce_parent(sub.id), else: log_error(written, "file the ended sub-ticket issue_id=#{sub.id}")
    written == :ok
  end

  defp put_listed_parent(repo_key, id, identifier, parent) do
    :ok = record_parent(repo_key, %{id: id, identifier: identifier}, %{identifier: parent.issue_identifier, title: parent.title})
    true
  end

  @doc """
  The phase the ticket's record holds, read before a move writes its target (`record_phase/3`) so
  the move can put it back (`restore_phase/3`): `{:ok, nil}` for a ticket with no record or no phase
  yet, `:unknown` when the record can't be read or the ticket carries no repo key.
  """
  @spec recorded_phase(String.t() | nil, String.t() | nil) :: {:ok, String.t() | nil} | :unknown
  def recorded_phase(repo_key, issue_id) when is_binary(repo_key) and is_binary(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      {:error, _reason} -> :unknown
      nil -> {:ok, nil}
      record -> {:ok, record.phase}
    end
  end

  def recorded_phase(_repo_key, _issue_id), do: :unknown

  @doc """
  Puts back the phase `recorded_phase/2` read before a move, for a move whose target the ticket's team
  doesn't have: the ticket never entered it. The same write drops the mark of a phase written ahead
  (`record_phase_ahead/3`). A phase nobody could read (`:unknown`) is left as the move wrote it, and settled
  (`settle_phase/2`). Best-effort like `record_phase/3`.
  """
  @spec restore_phase(String.t() | nil, String.t() | nil, {:ok, String.t() | nil} | :unknown) :: :ok
  def restore_phase(repo_key, issue_id, {:ok, phase}) when is_binary(repo_key) and is_binary(issue_id),
    do: write_phase(repo_key, issue_id, phase)

  def restore_phase(repo_key, issue_id, _unknown), do: settle_phase(repo_key, issue_id)

  @doc """
  Marks a projection of the ticket's record to Linear as failed (`TicketState.mark_projection/4`):
  `:phase` for a move whose Linear write failed, `{:hold_label, kind}` for a hold's label,
  `{:question_comment, question_id}` for a question's request comment,
  `{:question_answer, question_id, comment_id}` for the reply to a question the Director answered,
  `:description` and `:review_brief` for what a run's summary and review brief tools wrote.
  The reconciler projects the
  record again and drops the mark
  (`SymphonyElixir.TicketObservation.reconcile_all/3`). Only the record's marks are written. A
  ticket with no record has nothing to project. Best-effort like `record_phase/3`.
  """
  @spec mark_projection(String.t() | nil, String.t() | nil, TicketState.projection_name(), term()) :: :ok
  def mark_projection(repo_key, issue_id, projection, error) when is_binary(repo_key) and is_binary(issue_id),
    do: repo_key |> RunStore.mark_ticket_projection(issue_id, projection, error) |> projection_written("mark", issue_id)

  def mark_projection(_repo_key, _issue_id, _projection, _error), do: :ok

  @doc """
  Drops `mark`, a mark of `mark_projection/4` projected again: a newer mark of the same projection
  stays (`TicketState.clear_projection/2`). Best-effort.
  """
  @spec clear_projection(String.t(), String.t(), TicketState.projection()) :: :ok
  def clear_projection(repo_key, issue_id, mark),
    do: repo_key |> RunStore.clear_ticket_projection(issue_id, mark) |> projection_written("clear", issue_id)

  @doc """
  Records a verdict of `kind` with `outcome`, bound to the `head_sha` it judged and carrying
  `details`, as its `verdict.recorded` event carrying those `details`, in the kind's phase
  (`SymphonyElixir.TicketState.verdicts/1` reads it back). No-ops
  when the ticket carries no repo key. Verdicts are never collapsed: two inconclusive verdicts on
  one head are two events, as the reviewer counts them.

  `run_id:` in `opts` names the run that gave the verdict, the id its `run.started` event carries,
  so the event sits inside that run. A verdict no run gave (one carried to a new head) names none.
  `reason:` is the verdict's summary in plain words, which the event carries. `facts:` are what
  the review said, in the event's typed fields (`SymphonyElixir.TicketEvents.VerdictFacts`).
  """
  @spec record_verdict(id, id, String.t(), id, String.t(), map(), keyword()) :: :ok when id: String.t() | nil
  def record_verdict(repo_key, issue_id, kind, head_sha, outcome, details \\ %{}, opts \\ []) do
    if is_binary(repo_key) and is_binary(issue_id),
      do: record_mapped(repo_key, issue_id, verdict_event(kind, outcome, head_sha, [details: details] ++ opts)),
      else: :ok
  end

  @doc """
  The `verdict.recorded` event `record_verdict/7` records for a verdict of `kind` with `outcome` on
  `head_sha`, in the run `opts`' `run_id:` names, or in none, with `opts`' `reason:` as its summary
  and `opts`' `details:` (a map, left out when empty) as the details it carries, and `opts`'
  `facts:` (the typed fields of what the review said) merged in.
  """
  @spec verdict_event(String.t(), String.t() | nil, String.t() | nil, keyword()) :: {String.t(), map(), keyword()}
  def verdict_event(kind, outcome, head_sha, opts \\ []) do
    {type, payload, event_opts} = verdict(kind, outcome, head_sha, nil, Keyword.get(opts, :run_id))
    facts = Keyword.get(opts, :facts)
    payload = Map.merge(payload, %{reason: string(Keyword.get(opts, :reason)), details: details_map(Keyword.get(opts, :details))})
    payload = if is_map(facts), do: Map.merge(facts, payload), else: payload
    {type, compact(payload), event_opts}
  end

  @doc """
  The event a signal `name` with `details` is recorded as: the event `event/2` maps it to, its
  payload carrying `signal` (the name) and `signal_details` (`details` as JSON-safe data, an empty
  map when there are none, so an event without them is one recorded before signals carried their
  details: `SymphonyElixir.TicketState.signals_in/1`). A `:mirrored` signal is a machine `note`
  rendered from its name and details, as an unmapped one is.
  """
  @spec signal_event(String.t(), term()) :: {String.t(), map(), keyword()}
  def signal_event(name, details) do
    case event(name, details) do
      :mirrored -> signal_note(name, details)
      mapping -> with_signal(mapping, name, details)
    end
  end

  @doc """
  The machine `note` a signal `name` with `details` is recorded as when no other event says it,
  carrying `signal` and `signal_details` as `signal_event/2` does.
  """
  @spec signal_note(String.t(), term()) :: {String.t(), map(), keyword()}
  def signal_note(name, details), do: name |> note(if(is_map(details), do: details, else: %{})) |> with_signal(name, details)

  defp with_signal({type, payload, opts}, name, details) do
    {type, compact(Map.merge(payload, %{signal: name, signal_details: details_map(details) || %{}})), opts}
  end

  @doc """
  The event a signal `name` with `details` maps to: its type, payload and `TicketEvents.record/5`
  options, or `:mirrored` when a pause or decision event records the same change. Every payload a
  signal maps to carries `signal`, the name it mirrors, except a `note`, whose text names it.

    * A phase move (`claim`, `ci fix return`, `rework answered`, `review verdict`, `merge settled`, `restart`,
      a `handoff` or `decision returned` that moved the ticket, the idle park's
      `blocked`, a review's move after its verdict) is `phase.entered`, in the phase it entered.
    * A tool hook's or the runner's `handoff` is `attempt.pushed`, keyed by its head.
    * `fix verdict` is `verdict.recorded`.
    * A held `blocked` or `handoff_missing`, `unblocked`, `dispatch_loop`, `ci_wait`,
      `decision requested`, a review's merge confirmation or escalation, and a Decide that moved
      nothing are `:mirrored`.
    * Any other signal is a machine `note` rendered from its name and details. A machine note is
      Symphony's own wait or status message: it carries `status: true`, so the Director's timeline
      lists it only under "Show all events".
  """
  @spec event(String.t(), term()) :: mapping()
  def event(name, details) when is_map(details), do: map_signal(name, details)
  def event(name, _details), do: map_signal(name, %{})

  @doc """
  Records an event through `TicketEvents.record/5`, best-effort: a refused or failed write is
  logged and swallowed, so the write it sits next to returns as it would without it. Payload fields
  that are nil or blank are left out. A `run.ended` or `phase.entered` written withdraws the
  questions it ends (`SymphonyElixir.Questions.withdraw_lapsed/3`).
  """
  @spec record_event(String.t(), String.t(), String.t(), map(), keyword()) :: :ok
  def record_event(repo_key, issue_id, type, payload, opts \\ []) do
    case TicketEvents.record(repo_key, issue_id, type, compact(payload), opts) do
      {:ok, event} ->
        withdraw_lapsed(repo_key, issue_id, event)

      {:error, reason} ->
        Logger.warning("Failed to record the #{type} event on issue_id=#{issue_id}: #{inspect(reason)}")
        :ok
    end
  end

  @doc """
  What a machine note of the signal `name` says, in a person's words: "QA waits on the PR watcher".
  A signal with no words of its own reads "Symphony noted <its name in words>".
  """
  @spec note_title(String.t()) :: String.t()
  def note_title(name), do: Map.get_lazy(@notes, name, fn -> "Symphony noted " <> String.replace(name, "_", " ") end)

  @doc """
  Whether two texts say the same thing, ignoring case and spacing; a blank or missing text matches
  nothing.
  """
  @spec same_text?(term(), term()) :: boolean()
  def same_text?(left, right), do: normalize(left) != nil and normalize(left) == normalize(right)

  defp map_signal("handoff", details) do
    if value(details, :move) == true, do: phase_entered("handoff", details), else: attempt("handoff", details)
  end

  defp map_signal("blocked", details) do
    if held?(details) or is_nil(text(details, :to)), do: :mirrored, else: phase_entered("blocked", details)
  end

  defp map_signal("handoff_missing" = name, details), do: if(held?(details), do: :mirrored, else: note(name, details))

  defp map_signal(name, details) when name in @review_signals do
    if text(details, :signal) in @decision_moves, do: :mirrored, else: phase_entered(name, details)
  end

  defp map_signal("fix verdict" = name, details), do: verdict("ci_fix", text(details, :outcome), text(details, :head), name)

  defp map_signal("decision returned" = name, details) do
    if text(details, :move) == "decide" and text(details, :from) == text(details, :to),
      do: :mirrored,
      else: phase_entered(name, details)
  end

  defp map_signal("merge settled" = name, details), do: phase_entered(name, Map.put_new(details, :to, "Done"))
  defp map_signal(name, details) when name in @phase_signals, do: phase_entered(name, details)
  defp map_signal(name, _details) when name in @mirrored_signals, do: :mirrored
  defp map_signal(name, details), do: note(name, details)

  defp phase_entered(name, details) do
    case text(details, :to) || text(details, :target) do
      nil ->
        note(name, details)

      to ->
        reason = if name == "review verdict", do: text(details, :outcome), else: text(details, :reason) || text(details, :outcome)

        via = text(details, :move) || text(details, :signal)
        payload = compact(%{to: to, from: text(details, :from), via: via, reason: reason, signal: name})

        {"phase.entered", payload, compact_opts(phase: to, head_sha: text(details, :head))}
    end
  end

  defp attempt(name, details) do
    case text(details, :head) do
      nil ->
        note(name, details)

      head ->
        payload = compact(%{head: head, pr_url: text(details, :pr_url), signal: name})
        {"attempt.pushed", payload, head_sha: head, idempotency: "attempt.pushed:#{head}"}
    end
  end

  defp verdict(kind, outcome, head, signal, run_id \\ nil) do
    payload = compact(%{kind: kind, outcome: outcome, head: head, signal: signal})
    {"verdict.recorded", payload, compact_opts(phase: Map.get(@kind_phases, kind), head_sha: head, run_id: string(run_id))}
  end

  defp note(name, details) do
    facts =
      details
      |> Enum.flat_map(fn {key, value} -> fact(key, value) end)
      |> Enum.sort()

    text = Enum.join([Map.get(@notes, name, name) | facts], " · ") <> " (#{name})"
    {"note", %{text: String.slice(text, 0, @note_max), status: true}, []}
  end

  defp fact(key, value) when is_binary(value) or is_number(value) or is_boolean(value), do: ["#{key} #{value}"]
  defp fact(key, value) when is_atom(value) and not is_nil(value), do: ["#{key} #{value}"]
  defp fact(_key, _value), do: []

  # A handoff's attempt number counts the ticket's earlier pushes; a second emission for one head is
  # the same event (its key), so the number it would carry is never stored.
  # A push and a verdict each add a line to the summary block's changelog, which the projector's
  # description pass renders from them (`SymphonyElixir.IssueSummary.put_changelog/2`).
  defp record_mapped(repo_key, issue_id, {"attempt.pushed", payload, opts}) do
    repo_key |> record_event(issue_id, "attempt.pushed", Map.put(payload, :attempt, attempts(issue_id) + 1), opts) |> project_changelog(repo_key, issue_id)
  end

  defp record_mapped(repo_key, issue_id, {"verdict.recorded" = type, payload, opts}) do
    repo_key |> record_event(issue_id, type, payload, opts) |> project_changelog(repo_key, issue_id)
  end

  # A move changes what dispatch may start (a merge settled unblocks the next ticket of a chain), so
  # the ticket's repo is polled at once instead of at its next timed poll.
  defp record_mapped(repo_key, issue_id, {"phase.entered" = type, payload, opts}) do
    :ok = record_phase(repo_key, issue_id, payload.to)
    :ok = record_event(repo_key, issue_id, type, payload, opts)
    Orchestrator.request_refresh(repo_key, due: :now)
  end

  defp record_mapped(repo_key, issue_id, {type, payload, opts}), do: record_event(repo_key, issue_id, type, payload, opts)

  # The projection's own failure is logged and retried by the projector; the record's result stands.
  defp project_changelog(recorded, repo_key, issue_id) do
    _ = Projector.project_now({:ticket, repo_key, issue_id})
    recorded
  end

  defp withdraw_lapsed(repo_key, issue_id, event) do
    case lapse(repo_key, issue_id, event) do
      nil -> :ok
      lapse -> with {:ok, _withdrawn} <- Questions.withdraw_lapsed({:ticket, repo_key, issue_id}, lapse), do: :ok
    end
  end

  # What a written event ends (`Questions.lapse/0`), or nil.
  defp lapse(_repo_key, _issue_id, %TicketEvents.Event{type: "phase.entered", payload: %{signal: "merge settled"}}), do: :merged

  defp lapse(repo_key, _issue_id, %TicketEvents.Event{type: "phase.entered", payload: %{to: to}}) do
    if terminal?(repo_key, to), do: {:terminal, to}
  end

  # A run that ended on a ticket now in a terminal state ends every question; otherwise the questions
  # it asked, once the ticket moved on from the phase it started in.
  defp lapse(repo_key, issue_id, %TicketEvents.Event{type: "run.ended", payload: %{run_id: run_id}, at: ended_at}) do
    phase = with {:ok, phase} <- recorded_phase(repo_key, issue_id), do: phase

    cond do
      is_binary(phase) and terminal?(repo_key, phase) -> {:terminal, phase}
      started = run_started(issue_id, run_id) -> {:run_ended, %{run_id: run_id, started_at: started.at, ended_at: ended_at, moved_to: moved_to(started.phase, phase)}}
      true -> nil
    end
  end

  defp lapse(_repo_key, _issue_id, _event), do: nil

  defp run_started(issue_id, run_id) do
    events = RunStore.list_ticket_events(issue_id, types: ["run.started"])
    if is_list(events), do: Enum.find(events, &(&1.payload[:run_id] == run_id))
  end

  # The phase the ticket is in once its run ended, when it is not the one the run started in.
  defp moved_to(started, phase) when is_binary(started) and is_binary(phase) do
    if normalize(started) != normalize(phase), do: phase
  end

  defp moved_to(_started, _phase), do: nil

  defp terminal?(repo_key, state) do
    case Config.settings_for_repo(repo_key) do
      {:ok, settings} -> Enum.any?(settings.tracker.terminal_states, &(normalize(&1) == normalize(state)))
      {:error, _reason} -> false
    end
  end

  defp attempts(issue_id) do
    events = RunStore.list_ticket_events(issue_id, types: ["attempt.pushed"])
    if is_list(events), do: length(events), else: 0
  end

  defp held?(details), do: value(details, :held) == true

  defp value(details, key), do: Map.get(details, key, Map.get(details, Atom.to_string(key)))

  defp text(details, key), do: details |> value(key) |> string()

  defp string(value) when is_binary(value), do: if(String.trim(value) == "", do: nil, else: value)
  defp string(value) when is_atom(value) and value not in [nil, true, false], do: Atom.to_string(value)
  defp string(_value), do: nil

  defp compact(payload), do: payload |> Enum.reject(fn {_key, value} -> is_nil(value) or blank?(value) end) |> Map.new()
  defp blank?(value), do: is_binary(value) and String.trim(value) == ""

  # Details are left out of an event when there are none. An event's payload is served as JSON, so a
  # tuple in them is kept as a list, a struct other than a time as a map, and a pid, a reference, a
  # port or a function as its inspected text.
  defp details_map(details) when is_map(details) and map_size(details) > 0, do: jsonable(details)
  defp details_map(_details), do: nil

  defp jsonable(%module{} = time) when module in [DateTime, Date, NaiveDateTime, Time], do: time
  defp jsonable(%_{} = struct), do: struct |> Map.from_struct() |> jsonable()
  defp jsonable(map) when is_map(map), do: Map.new(map, fn {key, value} -> {key, jsonable(value)} end)
  defp jsonable(list) when is_list(list), do: Enum.map(list, &jsonable/1)
  defp jsonable(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonable()
  defp jsonable(value) when is_pid(value) or is_reference(value) or is_function(value) or is_port(value), do: inspect(value)
  defp jsonable(value), do: value
  defp compact_opts(opts), do: Enum.reject(opts, fn {_key, value} -> is_nil(value) end)

  defp normalize(text) when is_binary(text) do
    case text |> String.split() |> Enum.join(" ") |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize(_text), do: nil

  # `answer` says how the phase stands with the tracker: `:settled`, or written `:ahead` of its answer.
  defp write_phase(repo_key, issue_id, phase, answer \\ :settled) do
    moved =
      case RunStore.get_ticket_state(issue_id) do
        {:error, _reason} = error -> error
        %{phase: ^phase, phase_owner: :symphony} = record -> same_phase(record, issue_id, answer)
        %{phase: ^phase} -> own_phase(issue_id)
        nil -> repo_key |> TicketState.new(issue_id) |> put_phase(phase, answer) |> RunStore.put_ticket_state()
        record -> record |> put_phase(phase, answer) |> update_phase(issue_id)
      end

    case moved do
      :ok ->
        :ok = ObservabilityPubSub.broadcast_ticket_record_changed(repo_key, issue_id, [:phase])
        :ok = announce_parent(issue_id)
        _lifted = Dependencies.lift_waiting_on(issue_id)
        :ok

      unchanged when unchanged in [:unchanged, :owned] ->
        :ok

      error ->
        log_error(error, "write the record's phase #{phase} on issue_id=#{issue_id}")
    end
  end

  defp put_phase(record, phase, :settled), do: TicketState.put_phase(record, phase)
  defp put_phase(record, phase, :ahead), do: TicketState.put_phase_ahead(record, phase)

  # A record already in the phase: a settled write of it drops the mark of a move still waiting for the tracker, since
  # the ticket is there whatever that move comes to; a write ahead changes nothing.
  defp same_phase(%{phase_unsettled: %{}}, issue_id, :settled) do
    with :ok <- RunStore.update_ticket_state(issue_id, %{phase_unsettled: nil}), do: :unchanged
  end

  defp same_phase(_record, _issue_id, _answer), do: :unchanged

  # Only the phase, when it changed and whether it is settled are written, so nothing another writer put on the record
  # is lost.
  defp update_phase(moved, issue_id),
    do: RunStore.update_ticket_state(issue_id, Map.take(moved, [:phase, :phase_at, :phase_owner, :phase_unsettled, :updated_at]))

  # A move into the phase the record already holds (one an observation wrote) makes it Symphony's.
  defp own_phase(issue_id) do
    with :ok <- RunStore.update_ticket_state(issue_id, %{phase_owner: :symphony}), do: :owned
  end

  defp projection_written(:ok, _action, _issue_id), do: :ok
  defp projection_written(error, action, issue_id), do: log_error(error, "#{action} a pending projection on issue_id=#{issue_id}")

  defp log_error(:ok, _action), do: :ok

  defp log_error({:error, reason}, action) do
    Logger.warning("Failed to #{action}: #{inspect(reason)}")
    :ok
  end
end
