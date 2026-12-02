defmodule SymphonyElixir.SelfHeal.Fixer do
  @moduledoc """
  Files and updates the fix tickets the self-heal lane opens, through the machine-side Linear
  adapter (`SymphonyElixir.Linear.Adapter`).

  A fix ticket is created in **Todo** — not Backlog: it is work the machine is already waiting on
  (only a ticket the Conductor files to do after its parent names another `state`: `Backlog`, until
  its dependency on its parent is stored) —
  at the affected ticket's priority when that is more urgent than High (an Urgent ticket's fix is
  Urgent, so `tickets.priorities` dispatches it like the ticket it unblocks), else at High, in the
  affected ticket's Linear team (else the team of the repo the scope rule names,
  `SymphonyElixir.SelfHeal.scope/3`, as `SymphonyElixir.RepoTeams.routed_teams/2` resolves it: its
  `route.team`, else its routed projects' team, else its polled tickets') and in the affected
  ticket's project when
  the fix belongs to its own repo, else the scope repo's first routed project. The affected
  ticket waits on it through its pause (`SymphonyElixir.SelfHeal`), with no Linear blocker link,
  and a recurring failure attaches its evidence as a comment on the fix ticket it already has. A reused fix ticket keeps the priority it was filed at.

  The fix ticket is assigned to the user the scope repo's route polls with (its `assignee`, else
  `issues.linear.assignee`, `me` being the API key's user), so Symphony dispatches it: an unassigned
  ticket falls outside an assignee-filtered poll. With no assignee configured, or when it cannot be
  resolved, it takes the affected ticket's assignee.

  A filed ticket is put on Symphony's records at once, under the scope repo, built from what was
  sent and the create's answer (`SymphonyElixir.TicketObservation.file_created/4`), with its parent
  and the labels set on it: nothing reads it back from Linear, and the lanes that read it from its
  record next find it before any webhook or poll.

  The same filer files the Conductor's tickets (`SymphonyElixir.SelfHeal.file_ticket/3`): those
  carry `team: :scope`, so a ticket for another repo goes to that repo's team rather than the
  affected ticket's, and `labels`, set once the ticket exists (a label that cannot be set is
  logged, never undoes the filing); a follow-up is linked as related (`relate/3`).

  `SymphonyElixir.SelfHeal` takes this module through `opts[:fixer]`, so tests use a fake and no
  Linear call is made.
  """

  require Logger

  alias SymphonyElixir.{Config, Linear, RepoTeams, TicketObservation, TicketRecord}
  alias SymphonyElixir.Linear.{Client, Issue}

  # Linear's priority scale: 0 none, 1 urgent, 2 high, 3 medium, 4 low.
  @priority 2
  @todo_state "Todo"

  @doc """
  Files the fix ticket `attrs` (a `scope`, a `component`, a `title` and a `description`), under
  the ticket `parent_id` names when it has one, in the `state` it names when it names one.
  """
  @spec create(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def create(%{scope: scope} = attrs, opts) do
    with {:ok, repo} <- repo(scope, opts),
         {:ok, team, project} <- target(attrs, repo, opts) do
      sent = %{
        title: attrs.title,
        description: attrs.description,
        priority: Keyword.get(opts, :priority, priority(Map.get(attrs, :issue))),
        team: team,
        project: project,
        assignee_id: assignee_id(scope, repo, Map.get(attrs, :issue), opts),
        state: Map.get(attrs, :state) || @todo_state,
        parent_id: Map.get(attrs, :parent_id)
      }

      sent
      |> Linear.Adapter.create_issue()
      |> labelled(Map.get(attrs, :labels, []))
      |> recorded(scope, sent, parent(attrs))
    end
  end

  # The ticket just filed goes on Symphony's records now, under the scope repo, from what was sent,
  # the labels set on it and the create's answer: the lanes that filed it read it from its record from
  # here on (a reused fix ticket, its evidence, its move to Todo), with no read of Linear, webhook or
  # poll in between. A record that can't be written leaves the ticket filed: it is logged, and the
  # ticket's first delivery or poll records it.
  defp recorded({:ok, %{identifier: identifier} = created, labels}, scope, sent, parent) do
    with {:error, reason} <- TicketObservation.file_created(scope, created, Map.put(sent, :labels, labels), parent),
         do: Logger.warning("Could not put #{identifier} on Symphony's records once filed: #{inspect(reason)}")

    {:ok, created}
  end

  defp recorded(other, _scope, _sent, _parent), do: other

  # The parent the ticket is filed under, as its record names it: the affected ticket it names by id.
  defp parent(%{parent_id: parent_id, issue: %Issue{id: parent_id, identifier: identifier} = issue}) when is_binary(parent_id),
    do: %{identifier: identifier, title: issue.title}

  defp parent(_attrs), do: nil

  # The labels the ticket carries once filed: the ones set on it.
  defp labelled({:ok, %{id: id, identifier: identifier} = created}, labels) do
    set =
      for label <- labels,
          :ok <- [label(id, identifier, label)],
          do: label

    {:ok, created, set}
  end

  defp labelled(other, _labels), do: other

  defp label(id, identifier, label) do
    case Linear.Adapter.add_issue_label(id, label) do
      :ok ->
        :ok

      {:error, reason} = error ->
        Logger.warning("Could not label #{identifier} #{inspect(label)}: #{inspect(reason)}")
        error
    end
  end

  @doc "Records that `issue` and `ticket` are related: a follow-up the Conductor filed, which holds nothing."
  @spec relate(Issue.t(), map(), keyword()) :: :ok | {:error, term()}
  # Each side is addressed by its ticket's linear reference (`TicketRecord.linear_id/2`): a side
  # with none is not in Linear, so there is no link to make.
  def relate(%Issue{id: issue_id}, %{identifier: identifier}, opts) when is_binary(issue_id) and is_binary(identifier) do
    store_opts = Keyword.take(opts, [:store])

    with {:ok, linear_related} <- TicketRecord.linear_id(identifier, store_opts),
         {:ok, linear_issue} <- TicketRecord.linear_id(issue_id, store_opts) do
      Linear.Adapter.add_related(linear_related, linear_issue)
    else
      :none -> :ok
    end
  end

  def relate(_issue, _ticket, _opts), do: {:error, :invalid_related}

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
      team -> {:ok, team, (own_repo? && present(issue_project(issue))) || List.first(Map.get(repo, :projects) || [])}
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

  defp issue_project(%Issue{project: %{name: name}}), do: name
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
