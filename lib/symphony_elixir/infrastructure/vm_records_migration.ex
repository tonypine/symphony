defmodule SymphonyElixir.Infrastructure.VmRecordsMigration do
  @moduledoc """
  Moves what a machine's row keeps for its one host VM to that VM's own row: the size it has (`vm_settings`) and the
  change of it on its way (`vm_settings_change`), as `vm_size` and `vm_size_change`, and its name on the machine
  (`vm_name`, `symphony-host`). Symphony's store runs it at every start (`SymphonyElixir.RunStore`), in one transaction.

  It sends no command and changes nothing of the VM: a change that was sent stays sent, and a VM being made goes on being
  made (`vm_making` is the VM's own already). The machine keeps its fields, where the version before this one reads them,
  and this version writes them with every change of its first VM's size (`SymphonyElixir.Infrastructure.HostVm`). So the
  two differ only after the version before this one changed them, and then the machine's are the ones that hold. A run that
  finds them equal writes no row. A machine with no VM yet keeps its size until its first VM has a row.

  That version also ends a stop when the VM's agent reports, and knows no `stopped_by`: a VM whose stop it ended is no
  longer stopped.
  """

  alias SymphonyElixir.Infrastructure.{Host, HostVm, HostVmReports, Store}

  @doc "Brings every host VM's row up to its machine's, at `at`. Runs inside a transaction."
  @spec run(DateTime.t()) :: :ok
  def run(%DateTime{} = at) do
    for machine <- Store.where(Host, :kind, "machine"), host = known_before(HostVm.children(machine.id)), do: move(host, HostVm.first_vm_fields(machine), at)
    :ok
  end

  # The one VM the version before this one knows: the oldest with no name of its own yet, or the first one.
  defp known_before(children), do: Enum.find(children, &(Map.get(&1, :vm_name) in [nil, HostVmReports.first_name()]))

  defp move(host, fields, at) do
    fields = if stop_ended?(host), do: Map.put(fields, :stopped_by, nil), else: fields
    if Enum.any?(fields, fn {field, value} -> Map.get(host, field) != value end), do: {:ok, _host} = Store.update(Host, host.id, fields, at)
  end

  defp stop_ended?(host), do: Map.get(host, :stopped_by) != nil and not match?(%{"step" => step} when step in ["stop", "delete"], Map.get(host, :recovery))
end
