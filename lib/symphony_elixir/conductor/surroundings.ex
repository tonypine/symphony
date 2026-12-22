defmodule SymphonyElixir.Conductor.Surroundings do
  @moduledoc """
  What a step of Grooming (a draft of a ticket's plan, or the trace of one) may plan on beyond the
  ticket's own repository: every repository Symphony manages, with where its code can be read, and
  what runs now: the hosts, the environments and the public address. No secret is in it.

  Reading it fetches every repository, all at once and each for a bounded time, so it is built for a
  turn, never for a reader of the facts.
  """

  alias SymphonyElixir.{Config, Infrastructure, Workspace}
  alias SymphonyElixir.Infrastructure.Address
  alias SymphonyElixir.RemoteRuns.{Placement, Places, RepoClone}
  alias SymphonyElixir.Repo.Fetcher

  @repository_timeout_ms 30_000
  @stale "Symphony could not fetch it just now: the base is as it was last fetched"

  @doc """
  The facts: `repositories`, one for each repository Symphony manages (`key`, `clone`, the `base` ref to
  read its files at, and `stale`, why, when its clone could not be fetched just now; or `unreadable`,
  why there is no clone), and `live` (`hosts`, `environments`, `address`). A part that cannot be
  read says so in its place. `opts[:repository_timeout_ms]` is how long one repository may take (30
  seconds by default); one that takes longer is `stale`.
  """
  @spec facts(keyword()) :: map()
  def facts(opts \\ []),
    do: %{repositories: repositories(Keyword.get(opts, :repository_timeout_ms, @repository_timeout_ms)), live: %{hosts: hosts(), environments: environments(), address: Address.public_url()}}

  defp repositories(timeout_ms) do
    case Config.repos() do
      {:ok, repos} -> repos |> Enum.map(& &1.name) |> read_repositories(timeout_ms)
      {:error, _reason} -> "Symphony could not read its repositories"
    end
  end

  # One that runs over goes on by itself: its fetch is stopped by its own timeout, and a first clone
  # is there for the next turn.
  defp read_repositories(keys, timeout_ms) do
    reads = Map.new(keys, &{&1, Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> repository(&1, timeout_ms) end)})
    outcomes = reads |> Map.values() |> Task.yield_many(timeout_ms) |> Map.new(fn {task, outcome} -> {task.ref, outcome || Task.ignore(task)} end)

    for key <- keys do
      case outcomes[reads[key].ref] do
        {:ok, repository} -> repository
        _over_or_crashed -> unfetched(key)
      end
    end
  end

  defp repository(key, timeout_ms), do: read_clone(key, [clone_if_missing: true], &fetched(&1, timeout_ms))

  defp unfetched(key), do: read_clone(key, [], &Map.put(&1, :stale, @stale))

  defp read_clone(key, opts, read) do
    case RepoClone.path(key, opts) do
      {:ok, clone} -> read.(%{key: key, clone: clone, base: "origin/" <> Config.base_branch(key)})
      {:error, :no_clone} -> %{key: key, unreadable: "its settings name no clone"}
      {:error, {:clone_missing, _folder, why}} -> %{key: key, unreadable: why}
    end
  end

  # Fetched beneath `RepoClone.fetch_base/2`, which does not say when a fetch failed.
  defp fetched(%{clone: clone, base: "origin/" <> base_branch = base} = repository, timeout_ms) do
    args = ["-C", clone, "fetch", "--quiet", "origin", "+refs/heads/#{base_branch}:refs/remotes/#{base}"]

    case Fetcher.fetch(clone, fn -> Workspace.safe_git(args, network_timeout_ms: timeout_ms) end) do
      {_output, 0} -> repository
      _failed -> Map.put(repository, :stale, @stale)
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
    %{name: name, kind: capacity["host_kind"], reporting: reporting?(host, now), free_slots: free_slots(host, capacity)}
  end

  defp reporting?(%{last_reported_at: reported_at}, now) when is_binary(reported_at) do
    {:ok, at, _offset} = DateTime.from_iso8601(reported_at)
    DateTime.diff(now, at) <= Placement.silent_after_seconds()
  end

  defp reporting?(_host, _now), do: false

  # The GitHub runners hold places too: while they can't be read, no host's free places are known.
  defp free_slots(host, %{"slots_total" => _total}) do
    case Places.fetch_holders() do
      {:ok, held} -> host |> Places.free(:ticket, held) |> elem(0)
      {:error, _reason} -> "Symphony could not read its GitHub runners"
    end
  end

  defp free_slots(_host, _no_capacity), do: nil

  defp environments do
    case Infrastructure.environments(:all) do
      {:error, _reason} -> "Symphony could not read its environments"
      environments -> Enum.map(environments, &environment/1)
    end
  end

  defp environment(%{environment: environment, revision: revision, host: host}) do
    addresses = for {_web_app, %{"name" => name}} <- Enum.sort((revision && revision.addresses) || %{}), do: name
    running = %{repository: environment.repository_id, name: environment.name, status: environment.status}
    Map.merge(running, %{addresses: addresses, host: host && host.name})
  end
end
