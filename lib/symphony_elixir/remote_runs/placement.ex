defmodule SymphonyElixir.RemoteRuns.Placement do
  @moduledoc """
  Picks the host a ticket's next remote run goes to (`SymphonyElixir.RemoteRuns.Dispatcher`).

  Placement is sticky: the host the ticket's last run was dispatched to (its last `run.dispatched`
  event) comes first while it is still enrolled and takes runs of the kind, since the ticket's
  sandbox lives there and already holds its slot. Any other ticket goes to the enrolled host of the
  kind with the most free slots, the oldest first on a tie.

  A host takes runs of the kind its agent last reported (`last_report["capacity"]["host_kind"]`,
  `linux` or `macos`). Its used slots are the larger of what it reported and the runs Symphony keeps
  a spec for on it (`SymphonyElixir.RunStore.list_run_specs/0`): a spec lives until its run
  finished, so a ticket waiting on a question keeps its slot.
  """

  alias SymphonyElixir.{Infrastructure, RunStore, TicketEvents}

  @type host_kind :: :linux | :macos
  @type refusal :: :no_host | :no_free_slot

  @doc """
  The host for the next run of `ticket` (`issue_id`) on a host of `host_kind`: the ticket's last
  host, else the host of the kind with the most free slots. `:no_host` when no enrolled host takes
  runs of the kind, `:no_free_slot` when every one is full.
  """
  @spec pick(%{issue_id: String.t()}, host_kind()) :: {:ok, String.t()} | {:error, refusal()}
  def pick(%{issue_id: issue_id}, host_kind) when host_kind in [:linux, :macos] do
    hosts = Enum.filter(Infrastructure.list_hosts(), &takes?(&1, host_kind))
    previous = previous_host(issue_id)

    cond do
      hosts == [] -> {:error, :no_host}
      Enum.any?(hosts, &(&1.id == previous)) -> {:ok, previous}
      true -> roomiest(hosts)
    end
  end

  defp takes?(%{enrolled_at: enrolled_at, last_report: %{"capacity" => %{"host_kind" => kind}}}, host_kind) when is_binary(enrolled_at),
    do: kind == Atom.to_string(host_kind)

  defp takes?(_host, _host_kind), do: false

  defp previous_host(issue_id) do
    case TicketEvents.query(issue_id, types: ["run.dispatched"]) do
      [_ | _] = events -> List.last(events).payload[:host_id]
      _none -> nil
    end
  end

  defp roomiest(hosts) do
    live = live_runs_by_host()
    {host, free} = hosts |> Enum.map(&{&1, free_slots(&1, live)}) |> Enum.max_by(&elem(&1, 1))

    if free > 0, do: {:ok, host.id}, else: {:error, :no_free_slot}
  end

  defp free_slots(%{id: id, last_report: %{"capacity" => capacity}}, live),
    do: capacity["slots_total"] - max(capacity["slots_used"], Map.get(live, id, 0))

  defp live_runs_by_host do
    for %{host_id: host_id} when is_binary(host_id) <- RunStore.list_run_specs(), reduce: %{} do
      counts -> Map.update(counts, host_id, 1, &(&1 + 1))
    end
  end
end
