defmodule SymphonyElixir.Dispatch.Candidates do
  @moduledoc """
  The dispatch candidates of one repo computed from its ticket records (`SymphonyElixir.TicketState`)
  instead of the poll cache: the same filter the cache path's issues go through before the gates
  (assigned to the worker, in an active state, not terminal), over issues rebuilt from what the
  records observed of Linear (`SymphonyElixir.TicketObservation`).

  A record that was never filed (no `observed_at`) is left out, so a half-populated store
  cannot dispatch from guesswork, and so is one a webhook said was removed. Every record left out is
  counted under the reason it was left out, so the counts explain each ticket missing from the
  candidates.

  The rebuilt issue carries the record's priority, labels, parent and creation time, and its
  sub-issues (each with its id and state) derived from the records that name it as parent
  (`SymphonyElixir.TicketState.sub_tickets_by_parent/1`), so the dispatch gates (a plan parent's wait on its sub-tickets,
  the priority filter; a ticket's stored dependencies are read from its record by the gate itself) and the dispatch order (the stored queue order, `SymphonyElixir.Dispatch.Queue`, by its creation
  time for a ticket with no place yet) read it as they read a polled issue: the priority filter
  stays a gate because a retry waiting for a slot bypasses it. It also carries the record's description, team and project, equal to the polled
  issue's, for the readers that rebuild a ticket from its record.

  `from_records/4` and `issue_from_record/1` are pure: no store read, no Linear read, no process. The
  orchestrator calls them every poll cycle, to dispatch from them. The PR and CI watcher takes its watched tickets from them too, with its watched states in place of the
  active ones, and the PR review poller and the CI poller take theirs from `issues_in_phases/2`, which
  reads every repo's records from the store.
  """

  alias SymphonyElixir.{Config, Orchestrator, RunStore, TicketState}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Linear.{Client, Issue}

  @typedoc "How many records each reason left out."
  @type excluded :: %{
          removed: non_neg_integer(),
          unobserved: non_neg_integer(),
          incomplete: non_neg_integer(),
          unassigned: non_neg_integer(),
          terminal: non_neg_integer(),
          inactive: non_neg_integer()
        }

  @type result :: %{candidates: [Issue.t()], excluded: excluded()}

  @doc """
  The candidates among `records` (the repo's ticket records) for `repo_key` under `settings` (the
  repo's `SymphonyElixir.Config.Schema`), sorted by identifier as the cache path's buckets are, and how
  many records each reason left out:

  - `removed`: a webhook said the ticket was removed (`removed_at`);
  - `unobserved`: it was never filed from a read of Linear (`observed_at` is nil);
  - `incomplete`: it has no identifier, title or state, which a polled issue needs to be a candidate;
  - `unassigned`: its assignee is not the worker's;
  - `terminal`: its state is one of the terminal states;
  - `inactive`: its state is not one of the active states (`opts[:states]` when given).

  A record is counted under the first reason, in that order, that leaves it out. `opts`:

  - `:route` — the repo's route as the poll reads it (`SymphonyElixir.Config.SystemSchema.Repo`). Its
    `assignee`, when set, names the worker instead of `tracker.assignee`, as the poll's assignee
    filter does (`SymphonyElixir.Linear.Client.repo_scope_filter/1`). Without it, the tracker's counts.
  - `:assignee_ids` — the ids that count as the worker, or nil when any assignee does. It defaults to
    the configured assignee (the route's, else the tracker's): none means any assignee, an id means
    that one. `me` names the API key's user, whose id only Linear knows, so the caller passes it;
    without it no record counts as assigned.
  - `:states` — the state names a candidate's state must be one of, in place of the active states:
    the PR and CI watcher passes its watched states (`SymphonyElixir.PrWatch.Repo`).
  - `:sub_tickets` — every ticket's sub-tickets by its identifier
    (`SymphonyElixir.TicketState.sub_tickets_by_parent/1`), indexed once by a caller that reads several
    repos, so a sub-ticket in another repo counts. Without it, the sub-tickets among `records`.
  """
  @spec from_records(String.t(), [map()], Schema.t(), keyword()) :: result()
  def from_records(repo_key, records, %Schema{} = settings, opts \\ []) when is_binary(repo_key) and is_list(records) do
    filter = %{
      assignee_ids: assignee_ids(settings, opts),
      active: state_set(Keyword.get(opts, :states), settings),
      terminal: Orchestrator.terminal_state_set(settings)
    }

    records = Enum.map(records, &TicketState.normalize/1)
    children = Keyword.get_lazy(opts, :sub_tickets, fn -> TicketState.sub_tickets_by_parent(records) end)

    {candidates, excluded} =
      Enum.reduce(records, {[], empty_excluded()}, fn record, {candidates, excluded} ->
        case exclusion(record, filter) do
          nil -> {[%{with_children(issue_from_record(record), children) | repo_key: repo_key} | candidates], excluded}
          reason -> {candidates, Map.update!(excluded, reason, &(&1 + 1))}
        end
      end)

    %{candidates: Enum.sort_by(candidates, &{&1.identifier, &1.id}), excluded: excluded}
  end

  @doc """
  The issues `issue_from_record/1` gives for `records`, each with its sub-issues as its sub-tickets'
  records say them (`with_sub_issues/2`): the records are indexed once for all of them.
  """
  @spec issues_from_records([map()]) :: [Issue.t()]
  def issues_from_records(records) when is_list(records) do
    records = Enum.map(records, &TicketState.normalize/1)
    children = TicketState.sub_tickets_by_parent(records)
    Enum.map(records, &with_children(issue_from_record(&1), children))
  end

  @doc """
  `issue` with its sub-issues derived from `records`: the tickets whose record names `issue` as
  parent, each in the phase its own record holds (`SymphonyElixir.TicketState.sub_tickets/2`). Nothing
  about a ticket's sub-tickets is stored on its own record, so this is what fills `sub_issues` on
  every issue read from the records.
  """
  @spec with_sub_issues(Issue.t(), [map()]) :: Issue.t()
  def with_sub_issues(%Issue{} = issue, records) when is_list(records),
    do: %{issue | sub_issues: TicketState.sub_tickets(records, issue.identifier)}

  defp with_children(%Issue{} = issue, children), do: %{issue | sub_issues: Map.get(children, issue.identifier, [])}

  @doc """
  The tickets of every configured repo whose records are in one of `phases`, rebuilt as issues: what
  the Linear read of those states (`SymphonyElixir.Tracker.fetch_issues_by_states_with_failures/1`) returns, without
  a Linear request. Each repo's records go through `from_records/4` with its route, its settings and
  `phases` in place of the active states, so a record a webhook marked removed, one never observed and
  one assigned to someone else are left out as the Linear read leaves them out.

  An error when a repo's records or settings can't be read, and `{:error, :linear_viewer_unknown}` when
  a repo is assigned to `me` before any Linear read learned whose key it is: a missing answer never
  reads as tickets that left those states. `opts[:store]` is the store the records are read from
  (`SymphonyElixir.RunStore`).
  """
  @spec issues_in_phases([String.t()], keyword()) :: {:ok, [Issue.t()]} | {:error, term()}
  def issues_in_phases(phases, opts \\ []) when is_list(phases) and is_list(opts) do
    if phases == [], do: {:ok, []}, else: read_issues_in_phases(phases, Keyword.get(opts, :store, RunStore))
  end

  # Every repo's records are read once, then each repo's tickets take their sub-tickets from all of
  # them: a sub-ticket in another repo counts.
  defp read_issues_in_phases(phases, store) do
    with {:ok, repos} <- Config.repos(),
         {:ok, read} <- read_repos(repos, store) do
      sub_tickets = read |> Enum.flat_map(& &1.records) |> TicketState.sub_tickets_by_parent()

      {:ok,
       Enum.flat_map(read, fn %{route: route, settings: settings, records: records, assignee_opts: assignee_opts} ->
         from_records(route.name, records, settings, [route: route, states: phases, sub_tickets: sub_tickets] ++ assignee_opts).candidates
       end)}
    end
  end

  defp read_repos(repos, store) do
    repos
    |> Enum.reduce_while({:ok, []}, fn route, {:ok, acc} ->
      case read_repo(route, store) do
        {:ok, read} -> {:cont, {:ok, [read | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, read} -> {:ok, Enum.reverse(read)}
      error -> error
    end
  end

  defp read_repo(%{name: repo_key} = route, store) do
    with {:ok, settings} <- Config.settings_for_repo(repo_key),
         {:ok, assignee_opts} <- viewer_assignee_opts(route, settings),
         records when is_list(records) <- store.list_ticket_states(repo_key) do
      {:ok, %{route: route, settings: settings, assignee_opts: assignee_opts, records: records}}
    end
  end

  # `me` names the API key's user, whose id only a Linear read learns: the client keeps it once read.
  defp viewer_assignee_opts(route, settings) do
    case String.trim(route_assignee(route) || settings.tracker.assignee || "") do
      "me" -> viewer_ids(Client.known_viewer_id())
      _assignee -> {:ok, []}
    end
  end

  defp viewer_ids(nil), do: {:error, :linear_viewer_unknown}
  defp viewer_ids(viewer_id), do: {:ok, [assignee_ids: [viewer_id]]}

  @doc """
  The `SymphonyElixir.Linear.Issue` a ticket record describes: its id, identifier, title, description,
  team, project, state (the record's `phase`), labels, priority, assignee, parent, URL,
  repo, creation time and Linear's `updatedAt`. It carries no sub-issue, which no record stores: they
  are derived from the sub-tickets' records (`with_sub_issues/2`, `issues_from_records/1`). It carries no blocker: a
  ticket's dependencies are the ones Symphony stores on its record (`depends_on`), which the dispatch
  gate reads (`SymphonyElixir.Dispatch.DependsOn`).
  """
  @spec issue_from_record(map()) :: Issue.t()
  def issue_from_record(record) when is_map(record) do
    record = TicketState.normalize(record)

    %Issue{
      id: record.issue_id,
      identifier: record.issue_identifier,
      title: record.title,
      description: record.description,
      team: record.team,
      project: record.project,
      state: record.phase,
      labels: record.labels,
      priority: record.priority,
      assignee_id: record.assignee,
      parent: record.parent,
      url: record.url,
      repo_key: record.repo_key,
      created_at: record.created_at,
      updated_at: record.source_updated_at
    }
  end

  defp exclusion(record, filter) do
    cond do
      record.removed_at != nil -> :removed
      record.observed_at == nil -> :unobserved
      Enum.any?([record.issue_id, record.issue_identifier, record.title, record.phase], &is_nil/1) -> :incomplete
      not assigned?(record.assignee, filter.assignee_ids) -> :unassigned
      MapSet.member?(filter.terminal, normalize_state(record.phase)) -> :terminal
      not MapSet.member?(filter.active, normalize_state(record.phase)) -> :inactive
      true -> nil
    end
  end

  defp state_set(nil, settings), do: Orchestrator.active_state_set(settings)
  defp state_set(states, _settings), do: MapSet.new(states, &normalize_state/1)

  defp assigned?(_assignee, nil), do: true
  defp assigned?(assignee, assignee_ids), do: is_binary(assignee) and assignee in assignee_ids

  defp assignee_ids(settings, opts) do
    case Keyword.fetch(opts, :assignee_ids) do
      {:ok, nil} -> nil
      {:ok, ids} -> Enum.to_list(ids)
      :error -> configured_assignee_ids(route_assignee(Keyword.get(opts, :route)) || settings.tracker.assignee)
    end
  end

  defp route_assignee(%{assignee: assignee}), do: assignee
  defp route_assignee(_route), do: nil

  defp configured_assignee_ids(assignee) when is_binary(assignee) do
    case String.trim(assignee) do
      "" -> nil
      "me" -> []
      id -> [id]
    end
  end

  defp configured_assignee_ids(_assignee), do: nil

  defp normalize_state(state), do: state |> String.trim() |> String.downcase()

  defp empty_excluded, do: %{removed: 0, unobserved: 0, incomplete: 0, unassigned: 0, terminal: 0, inactive: 0}
end
