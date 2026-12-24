defmodule SymphonyElixir.Infrastructure.HostVmReports do
  @moduledoc """
  What a machine's agent says of each VM the machine holds, as the machine's `last_report` keeps it.

  An agent that keeps several VMs reports `host_vms`, an entry for each: its `name` on the hypervisor, the
  `host_id` of the host it was made for, its state and its figures. It also reports the first one alone as `host_vm`,
  as the agents from before did, which know that one VM only. Both are kept, so a Symphony one version back
  reads the one it knows. An entry of a VM another pairing made (state `Foreign`) names that pairing
  (`owner_machine_id`, `owner_host_id`) and no `host_id`.

  A VM the agent deletes says so (`deleting`), and has an entry once it is gone too, `deleted`, while Symphony names it. That a machine's first VM was deleted the
  agent keeps for good and says of the machine itself (`first_vm_deleted?/1`).

  The VM those earlier agents know is the one called #{inspect("symphony-host")} (`first_name/0`): it keeps
  that name on every machine, and any other VM has another.
  """

  @first_name "symphony-host"
  @text_fields ~w(host_id name state heartbeat address owner_machine_id owner_host_id)
  # The VM's settings now and, on a Mac, the least disk a VM made now has (its image's, `image_disk_gb`).
  @whole_number_fields ~w(cpu_cores memory_gb disk_gb image_disk_gb)
  @yes_or_no_fields ~w(guest_reachable stopped making deleting deleted)
  @steps ~w(create restart recreate reconfigure stop start delete)
  @command_types Enum.map(@steps, &("vm." <> &1))

  @typedoc "What an agent says of one VM: string keys, only the ones above."
  @type vm :: %{String.t() => term()}

  @typedoc "How the last command the agent was sent for a VM ended."
  @type command :: %{type: String.t(), ok: boolean(), error: String.t() | nil, step_id: String.t() | nil}

  @typedoc """
  One VM of a report, how the last command for it ended (nil for none), and the earlier commands for it that failed
  and that a later one came after before a report carried them, oldest first.
  """
  @type entry :: %{vm: vm(), command: command() | nil, earlier_failures: [command()]}

  @doc "The name of a machine's first VM, the only one an agent from before several VMs knows."
  @spec first_name() :: String.t()
  def first_name, do: @first_name

  @doc "The name on its machine of the VM `host` is. A row that says none is of the one VM there was before they had names."
  @spec name_of(map()) :: String.t()
  def name_of(host), do: Map.get(host, :vm_name) || @first_name

  @doc """
  The VMs the raw report's `host_vms` names, or its one `host_vm` from an agent that reports no list. An
  entry of the list with no name is left out: it can't be told from another.
  """
  @spec read(term(), term()) :: [entry()]
  def read(host_vms, _host_vm) when is_list(host_vms), do: for(%{} = said <- host_vms, %{"name" => _name} = vm <- [read_vm(said)], do: entry(vm, said))
  def read(_none, %{} = host_vm), do: [host_vm |> read_vm() |> Map.put("name", @first_name) |> entry(host_vm)]
  def read(_none, _host_vm), do: []

  @doc "The fields of one VM Symphony keeps; nil for none."
  @spec read_vm(term()) :: vm() | nil
  def read_vm(%{} = said) do
    for {field, value} <- said, field = to_string(field), kept?(field, value), into: %{}, do: {field, value}
  end

  def read_vm(_none), do: nil

  defp kept?(field, value) when field in @text_fields, do: is_binary(value) and (value != "" or field not in ~w(name host_id))
  defp kept?(field, value) when field in @whole_number_fields, do: is_integer(value) and value > 0
  defp kept?(field, value) when field in @yes_or_no_fields, do: is_boolean(value)
  defp kept?(_field, _value), do: false

  @doc """
  How the last command for a VM ended (`last_command`): its type, whether it was carried out and the error that
  stopped it; nil for none or one that does not read.
  """
  @spec read_command(term()) :: command() | nil
  def read_command(%{} = vm) do
    case field(vm, :last_command) do
      %{} = said -> command(field(said, :type), field(said, :ok), field(said, :error), field(said, :step_id))
      _none -> nil
    end
  end

  def read_command(_none), do: nil

  defp read_failure(failure), do: read_command(%{last_command: failure})

  defp entry(vm, said), do: %{vm: vm, command: read_command(said), earlier_failures: read_earlier_failures(said)}

  @doc """
  The earlier failures of a VM (`earlier_failures`): commands that failed and that a later one came after before a
  report carried them, oldest first. One that does not read, or did not fail, is left out.
  """
  @spec read_earlier_failures(map()) :: [command()]
  def read_earlier_failures(%{} = vm) do
    case field(vm, :earlier_failures) do
      said when is_list(said) -> said |> Enum.map(&read_failure/1) |> Enum.filter(&match?(%{ok: false}, &1))
      _none -> []
    end
  end

  defp command(type, ok, error, step_id) when type in @command_types and is_boolean(ok) do
    %{type: type, ok: ok, error: error_text(error, ok), step_id: if(is_binary(step_id) and step_id != "", do: step_id)}
  end

  defp command(_type, _ok, _error, _step_id), do: nil

  defp error_text(error, ok) do
    cond do
      is_binary(error) and String.trim(error) != "" -> error
      ok -> nil
      true -> "The machine gave no reason."
    end
  end

  defp field(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  @doc "Every VM `machine`'s last report names."
  @spec vms(map()) :: [vm()]
  def vms(machine), do: machine |> last_report() |> vms_in()

  @doc "Every VM a `last_report` names."
  @spec vms_in(map()) :: [vm()]
  def vms_in(%{"host_vms" => vms}) when is_list(vms), do: vms
  def vms_in(%{"host_vm" => %{} = vm}), do: [Map.put(vm, "name", @first_name)]
  def vms_in(_none), do: []

  @doc "What `machine`'s last report says of the VM of `host`: the one made for it, else the one of its name; nil for neither."
  @spec of_host(map(), map()) :: vm() | nil
  def of_host(machine, host), do: machine |> vms() |> Enum.find(&made_for?(&1, host)) || machine |> vms() |> Enum.find(&named?(&1, host))

  @doc "How the last command for the VM of `host` ended, among a report's `entries`; nil for none."
  @spec command_for([entry()], map()) :: command() | nil
  def command_for(entries, host) do
    entry = entry_for(entries, host)
    entry && entry.command
  end

  @doc "The earlier failures of the VM of `host`, among a report's `entries` (`read_earlier_failures/1`)."
  @spec earlier_failures_for([entry()], map()) :: [command()]
  def earlier_failures_for(entries, host) do
    entry = entry_for(entries, host)
    if entry, do: entry.earlier_failures, else: []
  end

  defp entry_for(entries, host), do: Enum.find(entries, &made_for?(&1.vm, host)) || Enum.find(entries, &named?(&1.vm, host))

  defp made_for?(vm, host), do: is_map_key(vm, "host_id") and vm["host_id"] == Map.get(host, :id)
  defp named?(vm, host), do: not is_map_key(vm, "host_id") and vm["name"] == name_of(host)

  @doc """
  Whether the agent of `machine` tells one VM from another: it reports `host_vms`. One that does not takes any command
  as meant for its one VM, so it is sent none for another.
  """
  @spec tells_vms_apart?(map()) :: boolean()
  def tells_vms_apart?(machine), do: is_list(last_report(machine)["host_vms"])

  @doc "Whether the agent of `machine` deletes a VM when asked (`deletes_vms`); one from before says nothing, and is asked for none."
  @spec deletes_vms?(map()) :: boolean()
  def deletes_vms?(machine), do: last_report(machine)["deletes_vms"] == true

  @doc "Whether `machine`'s agent keeps that a person deleted the machine's first VM (`first_vm_deleted`)."
  @spec first_vm_deleted?(map()) :: boolean()
  def first_vm_deleted?(machine), do: last_report(machine)["first_vm_deleted"] == true

  defp last_report(machine), do: Map.get(machine, :last_report) || %{}
end
