defmodule SymphonyElixir.Setup.Checks.Prefixes do
  @moduledoc """
  Each repo's identifier prefix (`SymphonyElixir.RepoPrefix`) against its Linear team keys, as
  `SymphonyElixir.RepoTeams` resolves them. Loading `symphony.yml` already refuses a prefix equal to
  the team its settings name; this check covers the teams found only through Linear, such as the
  team of the projects a repo is routed by. Such a prefix is an error: Symphony issues no identifier
  under it, and the fix removes it so the repo has its default prefix.
  """

  @behaviour SymphonyElixir.Setup.Check

  alias SymphonyElixir.{RepoPrefix, RepoTeams}
  alias SymphonyElixir.Setup.Problem

  @impl true
  def id, do: "prefixes"

  @impl true
  def title, do: "Each repo's identifier prefix"

  @impl true
  def needs_linear?, do: true

  @impl true
  def run(%{system: nil}), do: []

  def run(%{system: system, team_cache: cache}) do
    opts = [projects: fn -> RepoTeams.cached_projects(cache) end]

    system.repos
    |> Enum.reduce_while({:ok, %{}}, fn repo, {:ok, keys} ->
      case RepoTeams.resolve(repo, opts) do
        {:ok, %{teams: teams}} -> {:cont, {:ok, Map.put(keys, repo.name, teams)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, keys} -> problems(system.repos, keys)
      {:error, reason} -> {:error, reason}
    end
  end

  defp problems(repos, keys) do
    for %{prefix: prefix} = repo when is_binary(prefix) <- repos,
        reason = RepoPrefix.refusal(repo.name, prefix, repos, keys) do
      Problem.new(
        id: "#{id()}:#{repo.name}",
        severity: :error,
        category: :teams,
        title: "#{repo.name}'s prefix #{prefix} is a Linear team key",
        consequence: "Symphony issues no identifier for #{repo.name} until its prefix changes: #{reason}.",
        repos: [repo.name],
        details: [Prefix: prefix, Teams: Enum.join(Map.get(keys, repo.name, []), ", ")],
        fix: Problem.config_edit("repositories[#{repo.name}].prefix", :remove)
      )
    end
  end
end
