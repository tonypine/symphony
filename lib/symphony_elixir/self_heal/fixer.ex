defmodule SymphonyElixir.SelfHeal.Fixer do
  @moduledoc """
  Files and updates the fix tickets the self-heal lane opens, through Symphony's record
  (`SymphonyElixir.TicketCreation.file/2`): the ticket exists in the record, with a Symphony
  identifier, the moment it is filed, and its Linear issue is created from the record afterwards
  (`SymphonyElixir.LinearCopy`), so a Linear that fails or is slow never stops a filing.

  A fix ticket is created in **Todo**: it is work the machine is already waiting on. It is filed at
  the affected ticket's priority when that is more urgent than High (an Urgent ticket's fix is
  Urgent, so `tickets.priorities` dispatches it like the ticket it unblocks), else at High. Its
  Linear issue goes to the affected ticket's Linear team (else the team of the repo the scope rule
  names, `SymphonyElixir.SelfHeal.scope/3`, as `SymphonyElixir.RepoTeams.routed_teams/2` resolves it:
  its `route.team`, else its routed projects' team, else its polled tickets') and to the affected
  ticket's project when the fix belongs to its own repo, else the scope repo's first routed project:
  both are held on the record, which the Linear copy sends. The affected ticket waits on it through
  its pause (`SymphonyElixir.SelfHeal`), with no Linear blocker link, and a recurring failure
  attaches its evidence as a comment on the fix ticket it already has. A reused fix ticket keeps the
  priority it was filed at.

  The fix ticket is assigned to the user the scope repo's route polls with (its `assignee`, else
  `issues.linear.assignee`, `me` being the API key's user), so Symphony dispatches it as it does a
  polled ticket. With no assignee configured, or when it cannot be resolved, it takes the affected
  ticket's assignee.

  The same filer files the Conductor's tickets (`SymphonyElixir.SelfHeal.file_ticket/3`): those
  carry `team: :scope`, so a ticket for another repo goes to that repo's team rather than the
  affected ticket's, `labels` (set on the Linear issue once it exists), the dependencies stored with
  the record (`depends_on`), the ask recorded on it (`ask_opts`) and where it came from
  (`filed_from`). A follow-up is linked as related to the ticket it came from by the Linear copy,
  once both tickets' issues exist.

  `SymphonyElixir.SelfHeal` takes this module through `opts[:fixer]`, so tests use a fake.
  `opts[:creation]` is passed to `SymphonyElixir.TicketCreation.file/2`.
  """

  require Logger

  alias SymphonyElixir.{Config, RepoTeams, RunStore, TicketCreation, TicketRecord}
  alias SymphonyElixir.Linear.{Client, Issue}
  alias SymphonyElixirWeb.ObservabilityPubSub

  # Linear's priority scale: 0 none, 1 urgent, 2 high, 3 medium, 4 low.
  @priority 2

  @doc """
  Files the fix ticket `attrs` (a `scope`, a `component`, a `title` and a `description`), under the
  ticket `parent_id` names when it has one (the affected `issue`), with the `labels`, `depends_on`,
  `after_parent`, `ask_opts`, `filed_from` and place in the queue (`place`, `:end` by default, as
  `SymphonyElixir.TicketCreation.file/2` takes it) it names. `{:ok, %{id, identifier, url}}`: the new ticket's Symphony id
  and identifier, and no URL while its Linear copy is behind.
  """
  @spec create(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def create(%{scope: scope} = attrs, opts) do
    with {:ok, repo} <- repo(scope, opts),
         {:ok, team, project} <- target(attrs, repo, opts) do
      fields = %{
        repo: scope,
        title: attrs.title,
        ask: attrs.description,
        priority: Keyword.get(opts, :priority, priority(Map.get(attrs, :issue))),
        team: %{key: team},
        project: project,
        assignee: assignee_id(scope, repo, Map.get(attrs, :issue), opts),
        labels: Map.get(attrs, :labels, []),
        parent: parent(attrs),
        depends_on: Map.get(attrs, :depends_on, []),
        after_parent: Map.get(attrs, :after_parent, false),
        ask_opts: Map.get(attrs, :ask_opts),
        filed_from: Map.get(attrs, :filed_from),
        place: Map.get(attrs, :place, :end)
      }

      case TicketCreation.file(fields, Keyword.get(opts, :creation, [])) do
        {:ok, record} -> {:ok, %{id: record.issue_id, identifier: record.issue_identifier, url: nil}}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # The parent the ticket is filed under, as its record names it: the affected ticket it names by id.
  defp parent(%{parent_id: parent_id, issue: %Issue{id: parent_id, identifier: identifier} = issue}) when is_binary(parent_id),
    do: %{identifier: identifier, title: issue.title}

  defp parent(_attrs), do: nil

  @doc """
  Attaches `body` as a comment on the fix ticket named `identifier`, found by its record in Symphony
  (`SymphonyElixir.TicketRecord`, `opts[:store]`).
  """
  @spec attach(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def attach(identifier, body, opts) when is_binary(identifier) and is_binary(body) do
    with {:ok, issue} <- TicketRecord.fetch(identifier, Keyword.take(opts, [:store])) do
      tracker(opts).create_comment(issue.id, body)
    end
  end

  @doc """
  Gives the fix ticket named `identifier` the title `title`: its record in Symphony (the store
  `opts[:store]`, `SymphonyElixir.RunStore` by default) takes it at once, and the change is announced
  (`SymphonyElixirWeb.ObservabilityPubSub.broadcast_ticket_record_changed/3`); then its Linear copy
  takes it after the identifier, as the copy was created (`SY-12 Title`). A copy still behind takes
  it from the record when it is created. The record is the truth: a Linear write that fails marks
  the title's projection (`:title`, `SymphonyElixir.TicketState.mark_projection/4`), which the
  repo poll's reconcile writes again until Linear holds it, and the retitle is `:ok`.
  """
  @spec retitle(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def retitle(identifier, title, opts) when is_binary(identifier) and is_binary(title) do
    store = Keyword.get(opts, :store, RunStore)

    with {:ok, issue} <- TicketRecord.fetch(identifier, Keyword.take(opts, [:store])),
         :ok <- store.update_ticket_state(issue.id, %{title: title, updated_at: DateTime.utc_now()}) do
      :ok = ObservabilityPubSub.broadcast_ticket_record_changed(issue.repo_key, issue.id, [:title])
      project_title(issue, title, store, opts)
    end
  end

  defp project_title(issue, title, store, opts) do
    case tracker(opts).update_issue_title(issue.id, "#{issue.identifier} #{title}") do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Self-heal: the Linear title write failed, the reconcile writes it again issue_identifier=#{issue.identifier}: #{inspect(reason)}")
        store.mark_ticket_projection(issue.repo_key, issue.id, :title, reason)
    end
  end

  # The team and project the fix ticket goes to. The team is the affected ticket's own Linear team,
  # else the scope repo's first routed team, which a repo routed only by project finds through its
  # projects. The project is the affected ticket's when the fix belongs to its own repo, so Symphony
  # picks it up there, else the scope repo's first routed project. With no team at all the lane
  # reports it rather than filing somewhere arbitrary.
  defp target(%{scope: scope} = attrs, repo, opts) do
    issue = Map.get(attrs, :issue)
    own_repo? = scope == Map.get(attrs, :repo_key)
    team = if Map.get(attrs, :team) == :scope and not own_repo?, do: repo_team(repo, opts), else: present(issue_team(issue)) || repo_team(repo, opts)

    case team do
      nil -> {:error, {:self_heal_team_unknown, scope}}
      team -> {:ok, team, (own_repo? && issue_project(issue)) || repo_project(repo)}
    end
  end

  defp repo_project(repo) do
    case present(List.first(Map.get(repo, :projects) || [])) do
      nil -> nil
      slug -> %{slug_id: slug}
    end
  end

  defp repo_team(repo, opts) do
    repo |> Keyword.get(opts, :routed_teams, &RepoTeams.routed_teams/1).() |> List.first() |> present()
  end

  # The user the scope repo's route polls with, read from its issue filter (`me` already resolved to
  # the API key's user), else the affected ticket's assignee. `nil` leaves the ticket unassigned,
  # which only happens when neither names anyone.
  defp assignee_id(scope, repo, issue, opts) do
    routed =
      case Keyword.get(opts, :scope_filter, &Client.repo_scope_filter/1).(repo) do
        {:ok, filter} ->
          filter |> get_in(["assignee", "id", "in"]) |> List.wrap() |> List.first()

        {:error, reason} ->
          Logger.warning(
            "Self-heal could not resolve the fix ticket's assignee #{issue_context(issue)} repo=#{scope} reason=#{inspect(reason)}; " <>
              "using the affected ticket's assignee"
          )

          nil
      end

    present(routed) || present(issue_assignee_id(issue))
  end

  # High, unless the affected ticket is more urgent: its fix must be dispatched wherever it is.
  defp priority(%Issue{priority: priority}) when priority in 1..@priority, do: priority
  defp priority(_issue), do: @priority

  defp issue_team(%Issue{team: %{key: key}}), do: key
  defp issue_team(_issue), do: nil

  defp issue_project(%Issue{project: %{} = project}) do
    if Enum.any?(Map.values(Map.take(project, [:id, :name, :slug_id])), &present/1), do: project
  end

  defp issue_project(_issue), do: nil

  defp issue_assignee_id(%Issue{assignee_id: assignee_id}), do: assignee_id
  defp issue_assignee_id(_issue), do: nil

  defp issue_context(%Issue{id: id, identifier: identifier}), do: "issue_id=#{id} issue_identifier=#{identifier}"
  defp issue_context(_issue), do: "issue_id= issue_identifier="

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil

  defp repo(scope, opts) do
    case Keyword.get(opts, :repo, &Config.repo/1).(scope) do
      {:ok, repo} -> {:ok, repo}
      {:error, reason} -> {:error, reason}
    end
  end

  defp tracker(opts), do: Keyword.get(opts, :tracker, SymphonyElixir.Tracker)
end
