defmodule SymphonyElixir.RemoteRuns.Places do
  @moduledoc """
  How many of a host's places are free: the one count of what it holds, for tickets and GitHub jobs alike, against the
  limits it works by (`SymphonyElixir.Infrastructure.VmLimits`), and no more than the memory promised to the sites on it
  leaves (`SymphonyElixir.Infrastructure.HostMemory`).

  It stores nothing. A place is held by anything in the union, by what holds it (a ticket's sandbox, a GitHub job), of:

  - the run specs Symphony keeps (`SymphonyElixir.RunStore.list_run_specs/0`): a spec lives until its run finished;
  - the GitHub runners Symphony started that have not ended (`SymphonyElixir.GitHubRunners.Runners.list_unended/0`), whatever
    GitHub says of their jobs: a place is free once the host's agent said that its runner is gone;
  - the dispatches on their way, which reserve their place until the spec is kept (`reserve/4`). A reservation goes
    with the process that made it;
  - the sandboxes the host's agent reports (`capacity.sandboxes`), whether or not a run is in them: a ticket that waits
    for an answer keeps its sandbox, and so its place.

  The same ticket in two of them holds one place, and two tickets hold two, though only one of them is in each. An agent
  from before it listed its sandboxes says how many it holds (`slots_used`); the larger of that and what Symphony knows
  of is taken then, which counts too few when they are not the same tickets.

  A host whose limits a person set also takes nothing while its memory is low: the memory its agent reports available,
  less a place's reserve for each place held that the report did not know yet (a sandbox it did not list, a runner it
  did not say runs), has to hold one more reserve and the memory to be kept free.
  """

  require Logger

  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure.{HostMemory, Store, VmLimits}
  alias SymphonyElixir.RunStore

  # The registry the remote runs' tasks register in, whose entries go with the process that made them.
  @reservations SymphonyElixir.RemoteRuns.HostRun

  @type kind :: :ticket | :github_job
  @typedoc "What holds the places of each host, by host id: the kind of work, and which."
  @type holders :: %{String.t() => MapSet.t({kind(), term()})}
  @typedoc "Why a host has no free place: every one is held, the free ones are kept for GitHub, or too little memory is free (in MB: what is, and what is needed)."
  @type reason :: :no_free_slot | :kept_for_github | {:low_memory, integer(), pos_integer()}

  @doc """
  How many more of `kind` `host` takes now, and why none when it is none. `held` is `list_holders/0`'s answer, read once for
  several hosts. A host whose agent reported no capacity takes none.
  """
  @spec free(map(), kind(), holders()) :: {non_neg_integer(), reason() | nil}
  def free(host, kind, held \\ list_holders()) when kind in [:ticket, :github_job] do
    with %VmLimits{} = limits <- limits(host),
         {:room, places} <- room(limits, kind, taken(host, held)),
         nil <- low_memory(host, held) do
      {places, nil}
    else
      nil -> {0, :no_free_slot}
      reason -> {0, reason}
    end
  end

  # The host's limits, its places no more than the memory promised to the sites on it leaves.
  defp limits(host) do
    with %VmLimits{} = limits <- VmLimits.of(host) do
      case Store.read(fn -> HostMemory.promises(host.id) end) do
        promises when is_list(promises) -> %{limits | places: HostMemory.places_at_once(host, limits, promises)}
        {:error, _unread} -> limits
      end
    end
  end

  defp room(limits, kind, %{ticket: tickets, github_job: github_jobs}) do
    free = limits.places - tickets - github_jobs
    unkept = limits.places - limits.kept_for_github - tickets

    case kind do
      _any when free <= 0 -> :no_free_slot
      :ticket when unkept <= 0 -> :kept_for_github
      :ticket when limits.tickets <= tickets -> :no_free_slot
      :ticket -> {:room, Enum.min([free, unkept, limits.tickets - tickets])}
      :github_job when limits.github_jobs <= github_jobs -> :no_free_slot
      :github_job -> {:room, min(free, limits.github_jobs - github_jobs)}
    end
  end

  # How many tickets and GitHub jobs hold a place of the host.
  defp taken(host, held) do
    known = Map.get(held, host.id, MapSet.new())

    case capacity(host) do
      %{"sandboxes" => _listed} ->
        all = MapSet.union(known, sandboxes(host))
        %{ticket: count(all, :ticket), github_job: count(all, :github_job)}

      capacity ->
        %{ticket: max(capacity["slots_used"] || 0, count(known, :ticket)), github_job: count(known, :github_job)}
    end
  end

  defp count(holders, kind), do: Enum.count(holders, &(elem(&1, 0) == kind))

  defp sandboxes(host), do: for(key <- capacity(host)["sandboxes"] || [], into: MapSet.new(), do: {:ticket, key})

  defp capacity(host), do: get_in(host, [:last_report, "capacity"]) || %{}

  @doc "The memory `host` has for one more place and the memory that needs, in MB, when it is too little; nil when it is enough, or is not known, or nobody set the host's limits."
  @spec low_memory(map(), holders()) :: {:low_memory, integer(), pos_integer()} | nil
  def low_memory(host, held \\ list_holders()) do
    with %VmLimits{} = limits <- VmLimits.read(host),
         available when is_integer(available) <- capacity(host)["memory_available_mb"] do
      reported = MapSet.union(sandboxes(host), list_running_runners(host))
      unreported = held |> Map.get(host.id, MapSet.new()) |> MapSet.difference(reported) |> MapSet.size()
      free = available - unreported * limits.place_reserve_mb
      needed = limits.place_reserve_mb + limits.free_memory_floor_mb
      if free < needed, do: {:low_memory, free, needed}
    else
      _not_set_or_known -> nil
    end
  end

  # The runners the host's agent said run: their memory is out of what it reports available. One that can't be read is
  # not known to run.
  defp list_running_runners(host) do
    for %{host_id: host_id, state: state, id: id} <- Runners.list_unended(), host_id == host.id, state in ["waiting", "busy"], into: MapSet.new(), do: {:github_job, id}
  end

  @doc """
  What holds the places of each host, as Symphony knows it: the runs it keeps a spec for, the dispatches on their way and
  the GitHub runners. Runners that can't be read count none: placement asks `fetch_holders/0`, which says so.
  """
  @spec list_holders() :: holders()
  def list_holders, do: build_holders(Runners.list_unended())

  @doc "`list_holders/0`'s answer, or why the GitHub runners, which hold places, could not be read: then nothing is placed."
  @spec fetch_holders() :: {:ok, holders()} | {:error, term()}
  def fetch_holders do
    with {:ok, runners} <- Runners.fetch_unended(), do: {:ok, build_holders(runners)}
  end

  defp build_holders(runners) do
    reserved = for {_id, {host_id, kind, key}} <- reservations(), do: {host_id, {kind, key}}
    runners = for %{id: id, host_id: host_id} <- runners, do: {host_id, {:github_job, id}}

    for {host_id, holder} <- reserved ++ held_by_specs() ++ runners, reduce: %{} do
      held -> Map.update(held, host_id, MapSet.new([holder]), &MapSet.put(&1, holder))
    end
  end

  # A run store that can't be read counts no spec: what each host reports still holds.
  defp held_by_specs do
    case RunStore.list_run_specs() do
      {:error, reason} ->
        Logger.warning("Placement could not read the runs on hosts; counting what each host reports only reason=#{inspect(reason)}")
        []

      specs ->
        for %{host_id: host_id} = spec when is_binary(host_id) <- specs, do: {host_id, {:ticket, spec_sandbox(spec)}}
    end
  end

  # A spec that names no run still holds its place, under a key of its own.
  defp spec_sandbox(%{subject: %{type: "pull_request"}, run_id: run_id}), do: own_sandbox(run_id)
  defp spec_sandbox(%{ticket: %{repo_key: repo_key, issue_id: issue_id}}), do: ticket_sandbox(repo_key, issue_id)
  defp spec_sandbox(spec), do: Map.get(spec, :run_id) || make_ref()

  @doc "The name a host's agent gives the sandbox of ticket `issue_id` of `repo_key`, which the ticket's runs share (`sandbox.Spec.SandboxKey` in the agent)."
  @spec ticket_sandbox(String.t(), String.t()) :: String.t()
  def ticket_sandbox(repo_key, issue_id), do: "#{repo_key}-#{issue_id}"

  @doc "The name a host's agent gives the sandbox made for run `run_id` alone, a pull request's."
  @spec own_sandbox(String.t()) :: String.t()
  def own_sandbox(run_id), do: "run-#{run_id}"

  @doc """
  Reserves a place of host `host_id` for `holder` (the kind of work, and which), under `id`, by the calling process:
  until `release/1` or the process ends.
  """
  @spec reserve(String.t(), String.t(), kind(), String.t()) :: :ok
  def reserve(id, host_id, kind, holder) do
    {:ok, _owner} = Registry.register(@reservations, {:placing, id}, {host_id, kind, holder})
    :ok
  end

  @doc "Releases the place reserved under `id` (its run's spec is kept, or its dispatch gave up)."
  @spec release(String.t()) :: :ok
  def release(id) when is_binary(id), do: Registry.unregister(@reservations, {:placing, id})

  @doc "The runs whose dispatch reserved a place of host `host_id` and whose spec is not kept yet."
  @spec reserved_on(String.t()) :: [String.t()]
  def reserved_on(host_id) when is_binary(host_id), do: for({id, {^host_id, _kind, _holder}} <- reservations(), do: id)

  # The registry drops the entries of a process that ended a moment after it did.
  defp reservations do
    for {id, pid, reserved} <- Registry.select(@reservations, [{{{:placing, :"$1"}, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}]), Process.alive?(pid), do: {id, reserved}
  end
end
