defmodule SymphonyElixir.LinearCopy do
  @moduledoc """
  Creates the Linear issue of a ticket created in Symphony (`SymphonyElixir.TicketCreation`) from
  its record, after the record exists: the one place Symphony creates a Linear issue. Every ticket
  Symphony creates comes here, the control route's and Symphony's own filing alike (a Conductor's
  sub-ticket, a run's sub-ticket, an epic review's follow-up, a self-heal fix ticket).

  A created ticket holds a `linear` reference with the id Symphony chose for its issue (a UUID) and
  no key, and a `:linear_issue` mark (`SymphonyElixir.TicketState.linear_behind?/1`): its Linear copy
  is behind. `create/2` sends that id, the title after Symphony's identifier (`SY-12 Title`), the
  ask as the description, the record's priority and phase as its state, the record's Linear team and
  project (the ones the filing chose, else the repo's first routed ones), the record's assignee
  (else the user the repo's route polls with) and the parent's Linear issue as its parent. Once
  Linear answers, the issue's id, key and URL are stored as the ticket's `linear` reference and the
  mark is dropped; then what the record holds that the create could not carry is written: its phase
  when it is no longer the state sent, the labels the filing set, a related link between a follow-up
  and the ticket it was filed from (the new ticket's `ticket.filed_from` of kind `follow_up`, and the
  Conductor's follow-ups this ticket filed while its own copy was behind), and the pause projector's
  labels, comments and description (`SymphonyElixir.Pauses.Projector.project_now/2`), which wrote
  nothing while the copy was behind. A write that fails is logged and never undoes the copy.

  Because the id is chosen in Symphony and stored before the create is sent, a webhook delivery or
  a poll that reports the new issue finds the ticket by its `linear` reference before the answer is
  stored (`SymphonyElixir.TicketRecord.ticket_id_for_linear/2`), and a create sent again cannot make
  a second issue: Linear refuses an id it already holds. A create that fails is read back by that
  id, so an issue Linear made while its answer was lost is stored, not created again.

  A create that fails (Linear down, slow or refusing) keeps the mark, with the error, and the
  ticket is worked meanwhile. The repo poll's reconcile (`SymphonyElixir.TicketObservation.reconcile_all/3`)
  calls `create/2` again for each marked record, at every poll and at the first poll after a
  start, until it succeeds. A parent whose own Linear copy is behind holds the create until it is
  created, so the issue lands under it.

  `opts`: `:tracker` (default `SymphonyElixir.Tracker`), `:repo` (default `SymphonyElixir.Config.repo/1`),
  `:routed_teams` (default `SymphonyElixir.RepoTeams.routed_teams/1`) and `:scope_filter` (default
  `SymphonyElixir.Linear.Client.repo_scope_filter/1`).
  """

  require Logger

  alias SymphonyElixir.{Config, RepoTeams, RunStore, TicketEvents, TicketSignals, TicketState, Tracker}
  alias SymphonyElixir.Linear.{Client, Issue}
  alias SymphonyElixir.Pauses.Projector

  @linear "linear"

  @doc "A new id chosen in Symphony for what it creates in Linear (an issue, a comment): a random UUID (version 4), the form Linear takes."
  @spec new_linear_id() :: String.t()
  def new_linear_id do
    <<a::48, _version::4, b::12, _variant::2, c::62>> = :crypto.strong_rand_bytes(16)
    <<a::48, 4::4, b::12, 2::2, c::62>> |> Base.encode16(case: :lower) |> dashed()
  end

  defp dashed(<<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>>), do: Enum.join([a, b, c, d, e], "-")

  @doc """
  Creates the Linear issue of the ticket `issue_id` when its Linear copy is behind, as the moduledoc
  says. `:ok` when the issue is created and stored, or when there is nothing to create (no record,
  or a copy that is not behind); `{:error, reason}` when the create failed, the mark kept with it.
  """
  @spec create(String.t(), keyword()) :: :ok | {:error, term()}
  def create(issue_id, opts \\ []) when is_binary(issue_id) do
    with %{} = stored <- RunStore.get_ticket_state(issue_id),
         record = TicketState.normalize(stored),
         %{} = mark <- Enum.find(record.pending_projection, &(&1.type == :linear_issue)) do
      record |> send_create(opts) |> created(record, mark, opts)
    else
      # No record (or one the store can't read now), or a copy that is not behind: nothing to create.
      _none -> :ok
    end
  end

  defp send_create(record, opts) do
    tracker = Keyword.get(opts, :tracker, Tracker)
    reference = TicketState.reference(record, @linear)

    with {:ok, repo} <- Keyword.get(opts, :repo, &Config.repo/1).(record.repo_key),
         {:ok, team} <- team(record, repo, opts),
         {:ok, parent_id} <- parent_linear_id(record) do
      sent = %{
        id: reference.id,
        title: "#{record.issue_identifier} #{record.title}",
        description: record.description || "",
        priority: record.priority,
        team: team,
        project: project(record, repo),
        assignee_id: record.assignee || assignee_id(repo, opts),
        state: record.phase || "Todo",
        parent_id: parent_id
      }

      send_issue(tracker, sent)
    end
  end

  defp send_issue(tracker, sent) do
    case call(fn -> tracker.create_issue(sent) end) do
      {:ok, %{id: id, identifier: key} = issue} -> {:ok, %{id: id, key: key, url: Map.get(issue, :url)}, sent}
      {:error, reason} -> read_back(tracker, sent.id, reason)
    end
  end

  # A create whose answer was lost may still have made the issue: Linear holds it under the id
  # Symphony chose, so a read by that id stores it instead of sending the create again.
  defp read_back(tracker, linear_id, reason) do
    case call(fn -> tracker.fetch_issue_states_by_ids([linear_id]) end) do
      {:ok, issues} when is_list(issues) ->
        case Enum.find(issues, &match?(%Issue{id: ^linear_id, identifier: key} when is_binary(key), &1)) do
          %Issue{} = issue -> {:ok, %{id: issue.id, key: issue.identifier, url: issue.url}, nil}
          nil -> {:error, reason}
        end

      _failed ->
        {:error, reason}
    end
  end

  defp created({:ok, reference, sent}, record, mark, opts) do
    references = put_linear(record.references, Map.put(reference, :system, @linear))

    with :ok <- RunStore.update_ticket_state(record.issue_id, %{references: references, url: reference.url}),
         :ok <- TicketSignals.clear_projection(record.repo_key, record.issue_id, mark) do
      Logger.info("Linear copy created issue_id=#{record.issue_id} issue_identifier=#{record.issue_identifier} linear_key=#{reference.key}")
      catch_up(record.issue_id, sent, opts)
    end
  end

  defp created({:error, reason}, record, _mark, _opts) do
    Logger.warning("Linear copy not created yet issue_id=#{record.issue_id} issue_identifier=#{record.issue_identifier}: #{inspect(reason)}")
    :ok = TicketSignals.mark_projection(record.repo_key, record.issue_id, :linear_issue, reason)
    {:error, reason}
  end

  # What the record changed while the copy was behind: its phase, and the pause projector's writes.
  defp catch_up(issue_id, sent, opts) do
    # A record deleted meanwhile has nothing to catch up.
    with %{} = stored <- RunStore.get_ticket_state(issue_id), do: catch_up_record(stored, sent, opts)
    :ok
  end

  defp catch_up_record(stored, sent, opts) do
    record = TicketState.normalize(stored)
    tracker = Keyword.get(opts, :tracker, Tracker)
    sent_state = if sent, do: sent.state

    if is_binary(record.phase) and record.phase != sent_state,
      do: log_write(record.issue_id, call(fn -> tracker.update_issue_state(record.issue_id, record.phase) end))

    for label <- record.labels,
        do: log_write(record.issue_id, call(fn -> tracker.add_issue_label(record.issue_id, label) end))

    for {related, issue_id} <- related(record),
        do: log_write(record.issue_id, call(fn -> tracker.add_related(related, issue_id) end))

    log_write(record.issue_id, Projector.project_now({:ticket, record.repo_key, record.issue_id}, Keyword.take(opts, [:tracker])))
  end

  # A follow-up is linked as related to the ticket it was filed from: the new ticket's
  # `ticket.filed_from` of kind `follow_up`, and each follow-up this ticket filed while its own copy
  # was behind (its `ticket.filed`). The tracker skips a side whose own copy is still behind; that
  # side's copy writes the link once it is created. Events that cannot be read give no link, so a
  # failing read never fails the copy nor the filing.
  defp related(record) do
    events = with({:error, _reason} <- TicketEvents.query(record.issue_id, limit: :all), do: [])
    Enum.flat_map(events, &related_pair(&1, record))
  end

  defp related_pair(%{type: "ticket.filed_from", payload: payload}, record) do
    from = field(payload, :from)
    if field(payload, :kind) == "follow_up" and is_binary(from), do: [{record.issue_id, from}], else: []
  end

  defp related_pair(%{type: "ticket.filed", payload: payload}, record) do
    identifier = field(payload, :identifier)
    conductor_follow_up? = field(payload, :kind) == "follow_up" and field(payload, :by) == "conductor"

    if conductor_follow_up? and field(payload, :existing) != true and is_binary(identifier),
      do: [{identifier, record.issue_id}],
      else: []
  end

  defp related_pair(_event, _record), do: []

  defp field(payload, key), do: Map.get(payload, key, Map.get(payload, Atom.to_string(key)))

  defp log_write(_issue_id, :ok), do: :ok
  defp log_write(issue_id, other), do: Logger.warning("Linear copy catch-up write failed issue_id=#{issue_id}: #{inspect(other)}")

  defp put_linear(references, reference), do: [reference | Enum.reject(references, &(&1.system == @linear))]

  # The parent's Linear issue: none for a ticket with no parent, or a parent with no Linear issue;
  # a parent whose own copy is behind holds the create until it exists.
  defp parent_linear_id(%{parent: %{identifier: identifier}}) when is_binary(identifier) do
    records = List.wrap(with({:error, _reason} <- RunStore.list_all_ticket_states(), do: []))

    case Enum.find(Enum.map(records, &TicketState.normalize/1), &TicketState.known_as?(&1, identifier)) do
      nil -> {:ok, nil}
      parent -> parent_issue(parent, identifier)
    end
  end

  defp parent_linear_id(_record), do: {:ok, nil}

  defp parent_issue(parent, identifier) do
    if TicketState.linear_behind?(parent),
      do: {:error, {:parent_linear_behind, identifier}},
      else: {:ok, TicketState.linear_id(parent)}
  end

  # The team and project the filing chose for the issue, held on the record, else the repo's first
  # routed ones.
  defp team(%{team: %{key: key}}, _repo, _opts) when is_binary(key) and key != "", do: {:ok, key}

  defp team(_record, repo, opts) do
    case repo |> Keyword.get(opts, :routed_teams, &RepoTeams.routed_teams/1).() |> List.first() do
      team when is_binary(team) and team != "" -> {:ok, team}
      _none -> {:error, {:linear_team_unknown, Map.get(repo, :name)}}
    end
  end

  defp project(%{project: %{} = project}, repo) do
    Enum.find([project.id, project.slug_id, project.name], &(is_binary(&1) and &1 != "")) || project(nil, repo)
  end

  defp project(_record, repo), do: repo |> Map.get(:projects) |> List.wrap() |> List.first()

  # The user the repo's route polls with, so the poll returns the issue; nil leaves it unassigned.
  defp assignee_id(repo, opts) do
    case Keyword.get(opts, :scope_filter, &Client.repo_scope_filter/1).(repo) do
      {:ok, filter} -> filter |> get_in(["assignee", "id", "in"]) |> List.wrap() |> List.first()
      {:error, _reason} -> nil
    end
  end

  defp call(fun) do
    fun.()
  catch
    kind, reason -> {:error, {kind, reason}}
  end
end
