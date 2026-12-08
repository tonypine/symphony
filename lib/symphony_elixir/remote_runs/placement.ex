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
  waiting on a question keeps its slot.
  """

  require Logger

  alias SymphonyElixir.{Infrastructure, RunStore, TicketEvents}

  # How long a host may go without reporting before it is silent: six of its agent's 30-second passes.
  @silent_after_seconds 180

  @type host_kind :: :linux | :macos

  @doc "How long a host may go without reporting before it is silent, in seconds."
  @spec silent_after_seconds() :: pos_integer()
  def silent_after_seconds, do: @silent_after_seconds
  @type refusal :: :no_host | :no_free_slot | {:missing, [String.t()]}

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
    reported_since = opts |> Keyword.get_lazy(:now, &DateTime.utc_now/0) |> DateTime.add(-@silent_after_seconds, :second)
    all_hosts = Infrastructure.list_hosts()
    hosts = Enum.filter(all_hosts, &(takes?(&1, host_kind) and reporting?(&1, reported_since) and not Infrastructure.host_draining?(&1, all_hosts)))
    requirements = Keyword.get(opts, :requires, %{})
    capable = Enum.filter(hosts, &(lacking(&1, requirements) == []))
    previous = if Keyword.get(opts, :own_sandbox, false), do: nil, else: previous_host(issue_id)

    cond do
      hosts == [] -> {:error, :no_host}
      capable == [] -> {:error, {:missing, hosts |> Enum.map(&lacking(&1, requirements)) |> Enum.min_by(&length/1)}}
      Enum.any?(capable, &(&1.id == previous)) -> {:ok, previous}
      true -> roomiest(capable)
    end
  end

  @doc "The status of a run held for host capabilities no host has: \"No host with node 22\"."
  @spec missing_status([String.t()]) :: String.t()
  def missing_status(capabilities), do: "No host with " <> Enum.join(capabilities, ", ")

  # The requirements a host's reported capabilities do not meet, each as "<name> <version>" or
  # "<name>", sorted.
  defp lacking(host, requirements) do
    capabilities = get_in(host, [Access.key(:last_report), "capacity", "capabilities"]) || %{}

    for {name, wanted} <- Enum.sort(requirements), not meets?(capabilities[name], wanted) do
      if wanted == true, do: name, else: "#{name} #{wanted}"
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

  defp previous_host(issue_id) do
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

  # A run store that can't be read counts no live run: each host's own report of its used slots
  # still holds.
  defp live_runs_by_host do
    case RunStore.list_run_specs() do
      {:error, reason} ->
        Logger.warning("Placement could not read the runs on hosts; counting each host's reported slots only reason=#{inspect(reason)}")
        %{}

      specs ->
        for %{host_id: host_id} when is_binary(host_id) <- specs, reduce: %{} do
          counts -> Map.update(counts, host_id, 1, &(&1 + 1))
        end
    end
  end
end
