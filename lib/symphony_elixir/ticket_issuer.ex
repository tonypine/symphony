defmodule SymphonyElixir.TicketIssuer do
  @moduledoc """
  Issues a ticket's identity in Symphony's own numbering: a new internal ticket id (a ULID, made
  here and derived from no external system's id) and the next readable identifier of its repo, the
  repo's effective prefix (`SymphonyElixir.RepoPrefix`), a dash and the next number of the repo's
  sequence in the run store (`SY-1`, `SY-2`).

  The sequence belongs to the repo, not to the prefix: after a prefix change the numbers continue
  (`SY-2`, then `NEW-3`), and identifiers already issued are kept as they were issued. A number is
  never issued twice (`SymphonyElixir.RunStore.issue_ticket_number/3`).

  The prefix is checked against the repo's Linear team keys as `SymphonyElixir.RepoTeams` finds
  them, including the teams of the projects a repo is routed by, which the settings alone do not
  name: a prefix equal to one is refused with the reason, and nothing is issued.
  """

  alias SymphonyElixir.{Config, RepoPrefix, RepoTeams, RunStore}
  alias SymphonyElixir.TicketEvents.Event

  @typedoc "An issued identity: the internal id, the readable identifier and the number behind it."
  @type issued :: %{
          ticket_id: String.t(),
          repo_key: String.t(),
          number: pos_integer(),
          identifier: String.t(),
          issued_at: DateTime.t()
        }

  @typedoc "Reads a repo's Linear team keys; `RepoTeams.routed_teams/1` by default."
  @type team_keys_fun :: (map() -> [String.t()])

  @doc """
  Issues the next identity of `repo_key`. Options: `:team_keys`, a `t:team_keys_fun/0`.

  `{:error, {:prefix_refused, reason}}` when the repo's prefix is one of its Linear team keys.
  """
  @spec issue(String.t(), keyword()) :: {:ok, issued()} | {:error, term()}
  def issue(repo_key, opts \\ []) when is_binary(repo_key) do
    with {:ok, prefix} <- prefix(repo_key, opts) do
      RunStore.issue_ticket_number(repo_key, new_ticket_id(), prefix)
    end
  end

  @doc """
  The prefix `repo_key` issues identifiers with now, checked as `issue/2` checks it, without issuing
  anything. Options: `:team_keys`, a `t:team_keys_fun/0`. `{:error, {:prefix_refused, reason}}` when
  the repo's prefix is one of its Linear team keys.
  """
  @spec prefix(String.t(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def prefix(repo_key, opts \\ []) when is_binary(repo_key) do
    with {:ok, repo} <- Config.repo(repo_key),
         {:ok, team_keys} <- team_keys(Keyword.get(opts, :team_keys, &RepoTeams.routed_teams/1)) do
      usable_prefix(repo, team_keys)
    end
  end

  @doc "A new internal ticket id: a ULID made now, derived from no external system's id."
  @spec new_ticket_id() :: String.t()
  def new_ticket_id, do: Event.ulid(DateTime.utc_now())

  @doc """
  The Linear team keys of every configured repo, by repo key, as `issue/2` checks prefixes against:
  the ones the settings name and the ones `fun` finds (`RepoTeams.routed_teams/1` by default).
  """
  @spec team_keys(team_keys_fun()) :: {:ok, RepoPrefix.team_keys()} | {:error, term()}
  def team_keys(fun \\ &RepoTeams.routed_teams/1) when is_function(fun, 1) do
    with {:ok, repos} <- Config.repos() do
      {:ok, for(repo <- repos, into: %{}, do: {repo.name, fun.(repo)})}
    end
  end

  defp usable_prefix(repo, team_keys) do
    with {:ok, repos} <- Config.repos() do
      case RepoPrefix.refusal(repo.name, repo.prefix, repos, team_keys) do
        nil -> Config.repo_prefix(repo.name, team_keys)
        reason -> {:error, {:prefix_refused, reason}}
      end
    end
  end
end
