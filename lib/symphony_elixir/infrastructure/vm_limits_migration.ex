defmodule SymphonyElixir.Infrastructure.VmLimitsMigration do
  @moduledoc """
  Brings the limits a person set on a macOS VM to what this version takes (`SymphonyElixir.Infrastructure.VmLimits`): a
  Mac VM takes no GitHub job, as the Mac runs them in a job VM of their own. One whose limits take any keeps its tickets:
  `github_jobs` and `kept_for_github` go to 0, a VM that took GitHub jobs alone takes as many tickets as it has places, and
  `infrastructure.host_limits_changed` records the new limits with the reason. Symphony's store runs it at every start
  (`SymphonyElixir.RunStore`), in one transaction with its events. A VM whose limits already fit, a Linux VM, and one
  nobody set limits on are left as they are.
  """

  alias SymphonyElixir.Infrastructure.{Host, HostVm, Store, VmLimits}
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketEvents.Event

  @reason "Symphony stopped this Mac VM taking GitHub jobs: the Mac runs them in a job VM of their own."

  @doc "Takes GitHub jobs off every macOS VM that takes any, at `at`, and the events that say so. Runs inside a transaction."
  @spec run(DateTime.t()) :: {:ok, :ok, [Event.t()]}
  def run(%DateTime{} = at) do
    events = for host <- Store.where(Host, :kind, "host"), jobs_on_mac?(host), do: tickets_only(host, at)
    {:ok, :ok, events}
  end

  defp jobs_on_mac?(host) do
    case VmLimits.read(host) do
      %VmLimits{github_jobs: jobs} when jobs > 0 -> HostVm.system_of(host) == :macos
      _fits -> false
    end
  end

  defp tickets_only(host, at) do
    limits = VmLimits.read(host)
    tickets = if limits.tickets == 0, do: limits.places, else: limits.tickets
    fields = limits |> struct!(github_jobs: 0, kept_for_github: 0, tickets: tickets) |> VmLimits.to_map()
    {:ok, host} = Store.update(Host, host.id, %{vm_limits: fields}, at)
    payload = for {field, value} <- fields, into: %{host_id: host.id, reason: @reason}, do: {String.to_existing_atom(field), value}
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, "infrastructure.host_limits_changed", payload, at: at)
    event
  end
end
