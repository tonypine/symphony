defmodule SymphonyElixir.Infrastructure.VmLimitsMigration do
  @moduledoc """
  Brings the limits a person set on a macOS VM to what this version takes (`SymphonyElixir.Infrastructure.VmLimits`): a
  Mac VM takes no GitHub job, as the Mac runs them in a job VM of their own. One whose limits take any keeps the tickets it
  really took, the fewer of `tickets` and the places `kept_for_github` left them: `places` and `tickets` become that
  number, `github_jobs` and `kept_for_github` go to 0, and `infrastructure.host_limits_changed` records the new limits
  with the reason. A VM that took GitHub jobs alone (no ticket had a place on it) takes no work at all from then on
  (`places` 0): nobody chose it for tickets, and while it runs beside the Mac's tickets VM the Mac can make no job VM. Its
  reason says to stop it, and so does its row from then on, from its limits
  (`SymphonyElixir.Infrastructure.HostVm.status/1`). Symphony's store runs it at every start (`SymphonyElixir.RunStore`),
  in one transaction with its events. A VM whose limits already fit, a Linux VM, and one nobody set limits on are left as
  they are.
  """

  alias SymphonyElixir.Infrastructure.{Host, HostVm, Store, VmLimits}
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketEvents.Event

  @reason "Symphony stopped this Mac VM taking GitHub jobs: the Mac runs them in a job VM of their own."

  @reason_jobs_alone "Symphony stopped this Mac VM taking GitHub jobs, its only work: the Mac runs them in a job VM of their own, which it can make once this VM is stopped."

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
    # A ticket took a place only among those not kept for GitHub jobs.
    tickets = limits.tickets |> min(limits.places - limits.kept_for_github) |> max(0)
    fields = VmLimits.to_map(struct!(limits, github_jobs: 0, kept_for_github: 0, places: tickets, tickets: tickets))
    reason = if tickets == 0, do: @reason_jobs_alone, else: @reason
    {:ok, host} = Store.update(Host, host.id, %{vm_limits: fields}, at)
    payload = for {field, value} <- fields, into: %{host_id: host.id, reason: reason}, do: {String.to_existing_atom(field), value}
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, "infrastructure.host_limits_changed", payload, at: at)
    event
  end
end
