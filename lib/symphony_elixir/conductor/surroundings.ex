defmodule SymphonyElixir.Conductor.Surroundings do
  @moduledoc """
  What a step of Grooming (a draft of a ticket's plan, or the trace of one) may plan on beyond the
  ticket's own repository: every repository Symphony manages, with where its code can be read, and
  what runs now: the hosts, the environments and the public address. No secret is in it.

  Reading it fetches every repository, so it is built for a turn, never for a reader of the facts.
  """

  alias SymphonyElixir.{Config, Infrastructure, Workspace}
  alias SymphonyElixir.Infrastructure.Address
  alias SymphonyElixir.RemoteRuns.{Placement, RepoClone}
  alias SymphonyElixir.Repo.Fetcher

  @doc """
  The facts: `repositories`, one for each repository Symphony manages (`key`, `clone`, the `base` ref to
  read its files at, and `stale`, why, when its clone could not be fetched just now; or `unreadable`,
  why there is no clone), and `live` (`hosts`, `environments`, `address`). A part that cannot be
  read says so in its place.
  """
  @spec facts() :: map()
  def facts, do: %{repositories: repositories(), live: %{hosts: hosts(), environments: environments(), address: Address.public_url()}}

  defp repositories do
    case Config.repos() do
      {:ok, repos} -> Enum.map(repos, &repository(&1.name))
      {:error, _reason} -> "Symphony could not read its repositories"
    end
  end

  defp repository(key) do
    case RepoClone.path(key, clone_if_missing: true) do
      {:ok, clone} -> fetched(key, clone, Config.base_branch(key))
      {:error, :no_clone} -> %{key: key, unreadable: "its settings name no clone"}
      {:error, {:clone_missing, _folder, why}} -> %{key: key, unreadable: why}
    end
  end

  # Fetched beneath `RepoClone.fetch_base/2`, which does not say when a fetch failed.
  defp fetched(key, clone, base_branch) do
    repository = %{key: key, clone: clone, base: "origin/" <> base_branch}
    refspec = "+refs/heads/#{base_branch}:refs/remotes/origin/#{base_branch}"

    case Fetcher.fetch(clone, fn -> Workspace.safe_git(["-C", clone, "fetch", "--quiet", "origin", refspec]) end) do
      {_output, 0} -> repository
      _failed -> Map.put(repository, :stale, "Symphony could not fetch it just now: the base is as it was last fetched")
    end
  end

  defp hosts do
    case Infrastructure.list_hosts() do
      {:error, _reason} -> "Symphony could not read its hosts"
      hosts -> Enum.map(hosts, &host(&1, DateTime.utc_now()))
    end
  end

  defp host(host, now) do
    capacity = get_in(host, [:last_report, "capacity"]) || %{}
    name = Infrastructure.host_name(host.id) || host.name
    %{name: name, kind: capacity["host_kind"], reporting: reporting?(host, now), free_slots: free_slots(capacity)}
  end

  defp reporting?(%{last_reported_at: reported_at}, now) when is_binary(reported_at) do
    {:ok, at, _offset} = DateTime.from_iso8601(reported_at)
    DateTime.diff(now, at) <= Placement.silent_after_seconds()
  end

  defp reporting?(_host, _now), do: false

  defp free_slots(%{"slots_total" => total, "slots_used" => used}) when is_integer(total) and is_integer(used), do: max(total - used, 0)
  defp free_slots(_capacity), do: nil

  defp environments do
    case Infrastructure.environments(:all) do
      {:error, _reason} -> "Symphony could not read its environments"
      environments -> Enum.map(environments, &environment/1)
    end
  end

  defp environment(%{environment: environment, revision: revision, host: host}) do
    domain = revision && Map.get(revision, :domain)
    running = %{repository: environment.repository_id, name: environment.name, status: environment.status}
    Map.merge(running, %{domain: domain, host: host && host.name})
  end
end
