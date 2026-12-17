defmodule SymphonyElixir.RemoteRuns.Placement do
  @moduledoc """
  Picks the host a ticket's next remote run goes to (`SymphonyElixir.RemoteRuns.Dispatcher`).

  Placement is sticky: the host the ticket's last run was dispatched to (its last `run.dispatched`
  event) comes first while it is still enrolled and takes runs of the kind, since the ticket's
  sandbox lives there and already holds its slot. A sandbox removed since (a `run.removed` after
  that `run.dispatched`: the ticket ended or started over) holds nothing there any more, so the
  ticket is placed afresh like any other: on the enrolled host of the kind with the most free slots,
  the oldest first on a tie. A run with a sandbox of its own (a pull request's run, whose sandbox is
  made for it and removed at its end) has no host to go back to, and is placed afresh too.

  A host takes runs of the kind its agent last reported (`last_report["capacity"]["host_kind"]`,
  `linux` or `macos`) while it reports: a host whose last report is older than three minutes (six
  of the agent's 30-second passes) is silent, and takes no run. Its used slots are the larger of
  what it reported and the runs Symphony keeps a spec for on it
  (`SymphonyElixir.RunStore.list_run_specs/0`): a spec lives until its run finished, so a ticket
  waiting on a question keeps its slot. A dispatch's pick reserves its host's slot (`reserve_for`)
  until the run's spec is kept or the dispatch gives up (`release/1`), and the pick and the
  reservation are made under one lock, so dispatches at the same time never take one free slot twice.
  A host VM a person stops is stopped under the same lock (`exclusively/1`).
  """

  require Logger

  alias SymphonyElixir.{Infrastructure, RunStore, TicketEvents}

  # Where a dispatch's pick reserves its host's slot until its run's spec is kept: the registry the
  # remote runs' tasks register in, whose entries go with the process that made them.
  @reservations SymphonyElixir.RemoteRuns.HostRun
  # How long a host may go without reporting before it is silent: six of its agent's 30-second passes.
  @silent_after_seconds 180

  @type host_kind :: :linux | :macos

  @doc "How long a host may go without reporting before it is silent, in seconds."
  @spec silent_after_seconds() :: pos_integer()
  def silent_after_seconds, do: @silent_after_seconds

  @type refusal ::
          :no_host
          | :no_free_slot
          | {:missing, [String.t()]}
          | {:refused, String.t(), String.t()}
          | {:stopped, String.t(), String.t()}

  @typedoc "Host capabilities a run needs, each with the least version it needs or `true` for any."
  @type requirements :: %{String.t() => String.t() | true}

  @typedoc "The ticket a run is placed for: its `issue_id`, with whatever else the caller holds of it."
  @type ticket :: %{required(:issue_id) => String.t(), optional(atom()) => term()}

  @doc """
  The host for the next run of `ticket` (`issue_id`) on a host of `host_kind`: the ticket's last
  host while its sandbox is there, else the host of the kind with the most free slots. `:no_host`
  when no enrolled host that still reports takes runs of the kind (a host VM draining for its
  machine's new settings takes none), `:no_free_slot` when every one
  is full. Options: `now` (the time host reports are measured against, now by default) and
  `own_sandbox` (true for a run whose sandbox is its own, which goes back to no host) and `requires`
  (the host capabilities the run needs, such as a UI adapter's `requires` in its `capabilities.json`:
  a host whose reported `capacity.capabilities` lack one is skipped). `{:missing, capabilities}` when
  hosts of the kind report but none has every capability: the ones the nearest host lacks, which
  `missing_status/1` reads.
  """
  @spec pick(ticket(), host_kind(), keyword()) :: {:ok, String.t()} | {:error, refusal()}
  def pick(%{issue_id: issue_id}, host_kind, opts \\ []) when host_kind in [:linux, :macos] do
    hosts = taking_hosts(host_kind, Infrastructure.list_hosts(), opts)
    requirements = Keyword.get(opts, :requires, %{})
    capable = Enum.filter(hosts, &(lacking(&1, requirements) == []))
    previous = previous_host(issue_id, opts)

    cond do
      hosts == [] -> {:error, :no_host}
      capable == [] -> {:error, {:missing, hosts |> Enum.map(&lacking(&1, requirements)) |> Enum.min_by(&length/1)}}
      Enum.any?(capable, &(&1.id == previous)) -> {:ok, previous}
      true -> roomiest(capable)
    end
  end

  @typedoc "One place a run may go: a host kind and the capabilities a host of it needs (`RepoManifest.placement/2`)."
  @type placement_entry :: {host_kind(), requirements()}

  @doc """
  The host for the next run of `ticket` among `entries`, tried in order
  (`SymphonyElixir.RepoManifest.placement/2`), with the host kind it was found for. The ticket's last
  host comes first while it still meets any entry (its sandbox is there), else the first entry with
  a host that meets it and has a free slot, the roomiest of them. A host meets an entry when it takes
  runs of the entry's kind and offers every capability the entry requires, its `vm_platform` (the
  machine's report: `hyperv`, `orbstack` or `none`) counted as one. `:no_free_slot` when hosts meet
  an entry but every one is full; `:no_host` when no host takes runs of any entry's kind, or when
  the entries share no requirement; else `{:missing, capabilities}` when no host meets any: the
  capabilities every entry requires, by name, which `missing_status/1` reads ("No host with
  android-emulator").
  A host whose agent declined a start permanently refuses runs
  (`SymphonyElixir.Infrastructure.run_start_refusal/1`) and meets no entry, the ticket's last host
  included; when it is a host that would have met one and no other host has room, `{:refused,
  host_name, reason}`, rather than send it a run it declines again. A host VM a person stopped takes no run either,
  however recently it reported; when it would have met an entry and no host does, `{:stopped, host_name, who}`.
  Options are `pick/3`'s, `requires` aside, and `reserve_for`, the run a dispatch picks for: the
  host's slot is reserved for it, by the calling process, until `release/1` or the process ends.
  """
  @spec pick_in_order(ticket(), [placement_entry()], keyword()) :: {:ok, String.t(), host_kind()} | {:error, refusal()}
  def pick_in_order(ticket, [_ | _] = entries, opts \\ []) do
    case Keyword.get(opts, :reserve_for) do
      nil -> choose_in_order(ticket, entries, opts)
      run_id -> exclusively(fn -> ticket |> choose_in_order(entries, opts) |> reserve(run_id) end)
    end
  end

  @doc "Runs `fun` while no dispatch picks a host, and answers what it answers."
  @spec exclusively((-> result)) :: result when result: term()
  def exclusively(fun) when is_function(fun, 0), do: :global.trans({__MODULE__, self()}, fun)

  @doc "The runs whose dispatch reserved a slot of host `host_id` and whose spec is not kept yet."
  @spec run_ids_placed_on(String.t()) :: [String.t()]
  def run_ids_placed_on(host_id) when is_binary(host_id), do: for({run_id, ^host_id} <- reserved_hosts(), do: run_id)

  @doc "Releases the slot `pick_in_order/3` reserved for run `run_id` (its spec is kept, or its dispatch gave up)."
  @spec release(String.t()) :: :ok
  def release(run_id) when is_binary(run_id), do: Registry.unregister(@reservations, {:placing, run_id})

  defp reserve({:ok, host_id, _host_kind} = picked, run_id) do
    {:ok, _owner} = Registry.register(@reservations, {:placing, run_id}, host_id)
    picked
  end

  defp reserve(refused, _run_id), do: refused

  defp choose_in_order(%{issue_id: issue_id}, entries, opts) do
    all_hosts = Infrastructure.list_hosts()

    taking_by_entry =
      for {host_kind, requirements} <- entries do
        {host_kind, requirements, taking_hosts(host_kind, all_hosts, opts)}
      end

    {capable_by_entry, refusing} =
      Enum.map_reduce(taking_by_entry, [], fn {host_kind, requirements, taking}, refusing ->
        {refused, open} = taking |> Enum.filter(&(lacking(&1, requirements) == [])) |> Enum.split_with(&Infrastructure.run_start_refusal/1)
        {{host_kind, open}, refusing ++ refused}
      end)

    previous = previous_host(issue_id, opts)

    case Enum.find(capable_by_entry, fn {_host_kind, capable} -> Enum.any?(capable, &(&1.id == previous)) end) do
      {host_kind, _capable} ->
        {:ok, previous, host_kind}

      nil ->
        capable_by_entry
        |> first_with_room(unmet_refusal(taking_by_entry, entries))
        |> or_refused(refusing)
        |> or_stopped(stopped_host(all_hosts, entries))
    end
  end

  # A host VM a person stopped that would meet an entry.
  defp stopped_host(all_hosts, entries) do
    Enum.find(all_hosts, fn host ->
      Map.get(host, :stopped_by) != nil and Enum.any?(entries, fn {host_kind, requirements} -> takes?(host, host_kind) and lacking(host, requirements) == [] end)
    end)
  end

  # It is why a run no other host could take is held: a start of it lets the run go.
  defp or_stopped({:error, unmet}, %{stopped_by: %{"by" => who}} = host) when unmet == :no_host or elem(unmet, 0) == :missing,
    do: {:error, {:stopped, host.name, who}}

  defp or_stopped(result, _host), do: result

  # A host that refuses runs is why a run that found no room elsewhere is held: it would meet an
  # entry but for its refusal. A full host elsewhere is the nearer cause: a slot comes free.
  defp or_refused({:error, refusal}, [host | _refusing]) when refusal != :no_free_slot,
    do: {:error, {:refused, host.name, Infrastructure.run_start_refusal(host)}}

  defp or_refused(result, _refusing), do: result

  # The refusal when no host meets any entry: `:no_host` when no host takes runs of any entry's kind,
  # or the entries require nothing in common (as `pick/3` refuses); else the capabilities they all
  # require.
  defp unmet_refusal(taking_by_entry, entries) do
    no_taking_host = Enum.all?(taking_by_entry, fn {_host_kind, _requirements, taking} -> taking == [] end)

    case required_by_all(entries) do
      _required when no_taking_host -> {:error, :no_host}
      [] -> {:error, :no_host}
      required -> {:error, {:missing, required}}
    end
  end

  defp first_with_room(capable_by_entry, unmet) do
    Enum.reduce_while(capable_by_entry, unmet, fn
      {_host_kind, []}, refusal ->
        {:cont, refusal}

      {host_kind, capable}, _refusal ->
        case roomiest(capable) do
          {:ok, host_id} -> {:halt, {:ok, host_id, host_kind}}
          full -> {:cont, full}
        end
    end)
  end

  # The capabilities every entry requires, by name: what no host offers in any form the run takes.
  defp required_by_all(entries) do
    entries
    |> Enum.map(fn {_host_kind, requirements} -> requirements |> Map.keys() |> MapSet.new() end)
    |> Enum.reduce(&MapSet.intersection/2)
    |> Enum.sort()
  end

  # The hosts that take runs of `host_kind` now: enrolled, of the kind, reporting, not draining.
  defp taking_hosts(host_kind, all_hosts, opts) do
    reported_since = opts |> Keyword.get_lazy(:now, &DateTime.utc_now/0) |> DateTime.add(-@silent_after_seconds, :second)
    Enum.filter(all_hosts, &(takes?(&1, host_kind) and reporting?(&1, reported_since) and not Infrastructure.host_draining?(&1)))
  end

  @doc "The status of a run held for host capabilities no host has: \"No host with node 22\"."
  @spec missing_status([String.t()]) :: String.t()
  def missing_status(capabilities), do: "No host with " <> Enum.join(capabilities, ", ")

  # The requirements a host's reported capabilities do not meet, each as "<name> <version>" or
  # "<name>", sorted. The platform its machine runs it on (`vm_platform`) counts as a capability.
  defp lacking(host, requirements) do
    capabilities = offered(host)

    for {name, wanted} <- Enum.sort(requirements), not meets?(capabilities[name], wanted) do
      if wanted == true, do: name, else: "#{name} #{wanted}"
    end
  end

  # Only asked of a host that takes runs, which has a report.
  defp offered(%{last_report: %{} = report}) do
    capabilities = get_in(report, ["capacity", "capabilities"]) || %{}

    case report["vm_platform"] do
      platform when is_binary(platform) -> Map.put(capabilities, "vm_platform", platform)
      _unreported -> capabilities
    end
  end

  defp meets?(nil, _wanted), do: false
  defp meets?(_offered, true), do: true

  defp meets?(offered, wanted) do
    case {version(offered), version(wanted)} do
      {[_ | _] = offered_version, [_ | _] = wanted_version} ->
        offered_version >= pad(wanted_version, length(offered_version))

      _not_versions ->
        offered == wanted
    end
  end

  # A version's numbers: "v24.11.0" is [24, 11, 0]; a value that is no version ("lts") has none.
  # Both sides are text: a host's capabilities are kept as text (`Infrastructure`).
  defp version(value) when is_binary(value) do
    numbers = value |> String.trim_leading("v") |> String.split(".")
    if Enum.all?(numbers, &(&1 =~ ~r/\A\d+\z/)), do: Enum.map(numbers, &String.to_integer/1), else: []
  end

  # "22" asks for 22 or later: [22] against [24, 11, 0] compares as [22, 0, 0].
  defp pad(numbers, size), do: numbers ++ List.duplicate(0, max(size - length(numbers), 0))

  defp takes?(%{enrolled_at: enrolled_at, last_report: %{"capacity" => %{"host_kind" => kind}}}, host_kind) when is_binary(enrolled_at),
    do: kind == Atom.to_string(host_kind)

  defp takes?(_host, _host_kind), do: false

  @doc """
  Where the sandbox of ticket `issue_id` is: the host and run of its last `run.dispatched`, unless a
  `run.removed` came after it; nil when the ticket has no sandbox on a host.
  """
  @spec sandbox(String.t()) :: %{run_id: String.t(), host_id: String.t()} | nil
  def sandbox(issue_id) when is_binary(issue_id) do
    case TicketEvents.query(issue_id, types: ["run.dispatched", "run.removed"]) do
      [_ | _] = events -> events |> List.last() |> placed_sandbox()
      _none -> nil
    end
  end

  defp placed_sandbox(%{type: "run.dispatched", payload: %{run_id: run_id, host_id: host_id}}), do: %{run_id: run_id, host_id: host_id}
  defp placed_sandbox(_removed), do: nil

  # Only asked of a host that takes runs, which has reported: Infrastructure stamps every report.
  defp reporting?(%{last_reported_at: reported_at}, reported_since) do
    {:ok, at, _offset} = DateTime.from_iso8601(reported_at)
    DateTime.compare(at, reported_since) != :lt
  end

  # A run with a sandbox of its own has no host to go back to.
  defp previous_host(issue_id, opts) do
    if Keyword.get(opts, :own_sandbox, false), do: nil, else: sandbox_host(issue_id)
  end

  defp sandbox_host(issue_id) do
    case sandbox(issue_id) do
      %{host_id: host_id} -> host_id
      nil -> nil
    end
  end

  defp roomiest(hosts) do
    live = live_runs_by_host()
    {host, free} = hosts |> Enum.map(&{&1, free_slots(&1, live)}) |> Enum.max_by(&elem(&1, 1))

    if free > 0, do: {:ok, host.id}, else: {:error, :no_free_slot}
  end

  defp free_slots(%{id: id, last_report: %{"capacity" => capacity}}, live),
    do: capacity["slots_total"] - max(capacity["slots_used"], Map.get(live, id, 0))

  # The runs on each host: those Symphony keeps a spec for, and the slots dispatches reserved for
  # runs whose spec is not kept yet. A run store that can't be read counts no spec: each host's own
  # report of its used slots still holds.
  defp live_runs_by_host do
    host_by_run = Map.merge(reserved_hosts(), hosts_of_specs())

    for {_run_id, host_id} <- host_by_run, reduce: %{} do
      counts -> Map.update(counts, host_id, 1, &(&1 + 1))
    end
  end

  defp hosts_of_specs do
    case RunStore.list_run_specs() do
      {:error, reason} ->
        Logger.warning("Placement could not read the runs on hosts; counting each host's reported slots only reason=#{inspect(reason)}")
        %{}

      specs ->
        # A spec that names no run still holds its slot, under a key of its own.
        for %{host_id: host_id} = spec when is_binary(host_id) <- specs, into: %{}, do: {Map.get(spec, :run_id) || make_ref(), host_id}
    end
  end

  defp reserved_hosts do
    @reservations |> Registry.select([{{{:placing, :"$1"}, :_, :"$2"}, [], [{{:"$1", :"$2"}}]}]) |> Map.new()
  end
end
