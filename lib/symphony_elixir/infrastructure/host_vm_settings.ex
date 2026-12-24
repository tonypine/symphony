defmodule SymphonyElixir.Infrastructure.HostVmSettings do
  @moduledoc """
  What a machine gives one of its host VMs: `cpu_cores`, `memory_gb` and `disk_gb`. They are chosen when the
  machine pairs (the agent's setup page offers `suggest/1` within `limits/1`), and changed later from
  the machine's page or the Mac app, through one write path
  (`SymphonyElixir.Infrastructure.change_host_vm_settings/3`).

  The limits keep the machine usable: 2 cores, 4 GB of memory and 20 GB of disk stay free for it. The VMs of one
  machine share its memory: what the others have is not there for this one. Its cores are per VM, and may add up to more
  than the machine has. macOS runs two macOS VMs at once (`check_running/2`).
  The VM takes at least 1 core and 4 GB. Its disk only grows (Hyper-V's `Resize-VHD` would cut a
  file system short): from the disk it has, up to that disk plus the machine's free space less 20 GB.
  A VM not made yet starts from 40 GB. On a Mac the disk never goes below the image's (tart clones
  the image and only grows its disk), nor below the disk the VM reports it has: a Reconfigure never
  asks tart to shrink one.

  The machine's facts (`t:facts/0`) are what its agent reports: its cores, its memory, its free disk,
  the size of the VM's disk now (nil before the VM is made), and the least disk a VM has
  (`least_disk_gb`: the larger of the image's and the VM's reported disk; nil where none is known), and what its other
  VMs have of its memory (`siblings_memory_gb`).
  """

  @enforce_keys [:cpu_cores, :memory_gb, :disk_gb]
  defstruct [:cpu_cores, :memory_gb, :disk_gb]

  @type t :: %__MODULE__{cpu_cores: pos_integer(), memory_gb: pos_integer(), disk_gb: pos_integer()}

  @typedoc "What the machine has: cores, memory in GB, free disk in GB, and its VM's disk now (nil before the VM is made)."
  @type facts :: %{
          required(:cpu_cores) => integer(),
          required(:memory_gb) => integer(),
          required(:disk_free_gb) => integer(),
          required(:disk_gb) => integer() | nil,
          optional(:least_disk_gb) => integer() | nil,
          optional(:siblings_memory_gb) => non_neg_integer()
        }

  @typedoc "The values each setting may take."
  @type limits :: %{cpu_cores: Range.t(), memory_gb: Range.t(), disk_gb: Range.t()}

  # What stays free on the machine.
  @kept_cores 2
  @kept_memory_gb 4
  @kept_disk_gb 20
  # The most macOS VMs macOS runs at once.
  @most_macos_vms 2
  # The least a VM runs with, and the disk a new one starts from at least.
  @least_memory_gb 4
  @least_new_disk_gb 40
  @suggested_disk_gb 100
  @fields [:cpu_cores, :memory_gb, :disk_gb]

  @doc "The settings as they are stored and sent: string keys."
  @spec to_map(t()) :: %{String.t() => pos_integer()}
  def to_map(%__MODULE__{} = settings), do: Map.new(@fields, &{Atom.to_string(&1), Map.fetch!(settings, &1)})

  @doc """
  The settings `params` hold (string or atom keys, whole numbers), or what is wrong with them. Nil and
  a map missing a field are refused.
  """
  @spec new(term()) :: {:ok, t()} | {:error, [String.t()]}
  def new(%{} = params) do
    values = Map.new(@fields, &{&1, Map.get(params, Atom.to_string(&1), Map.get(params, &1))})

    case for field <- @fields, not whole_number?(Map.fetch!(values, field)), do: "#{label(field)} must be a whole number." do
      [] -> {:ok, struct!(__MODULE__, values)}
      errors -> {:error, errors}
    end
  end

  def new(_params), do: {:error, ["The settings must name cpu_cores, memory_gb and disk_gb."]}

  defp whole_number?(value), do: is_integer(value) and value > 0

  @doc "The settings stored as `to_map/1` gave them; nil for none or a map that does not read."
  @spec read(term()) :: t() | nil
  def read(stored) do
    case new(stored) do
      {:ok, settings} -> settings
      {:error, _errors} -> nil
    end
  end

  @doc """
  The values each setting may take on a machine with `facts`: cores from 1 to all but 2, memory from
  4 GB to all but 4 and what the machine's other VMs have, the disk from the VM's disk now (#{@least_new_disk_gb} GB for a VM not made
  yet, and never below `least_disk_gb`) to that disk plus the free space less 20 GB. A machine too small for one gives an empty range
  (`first > last`).
  """
  @spec limits(facts()) :: limits()
  def limits(%{cpu_cores: cores, memory_gb: memory, disk_free_gb: free} = facts) do
    current_disk = Map.get(facts, :disk_gb)
    smallest_disk = max(current_disk || @least_new_disk_gb, Map.get(facts, :least_disk_gb) || 0)
    largest_disk = (current_disk || 0) + free - @kept_disk_gb

    %{
      cpu_cores: 1..(cores - @kept_cores)//1,
      memory_gb: @least_memory_gb..(memory - @kept_memory_gb - siblings_memory(facts))//1,
      disk_gb: smallest_disk..largest_disk//1
    }
  end

  defp siblings_memory(facts), do: Map.get(facts, :siblings_memory_gb, 0)

  @doc "Whether one more VM may run beside `running` of the machine's others: macOS (`macos?`) runs two macOS VMs at once."
  @spec check_running(boolean(), non_neg_integer()) :: :ok | {:error, :two_macos_vms}
  def check_running(macos?, running) when is_integer(running), do: if(macos? and running >= @most_macos_vms, do: {:error, :two_macos_vms}, else: :ok)

  @doc """
  What the setup page offers on a machine with `facts`: half its cores, half its memory and a
  #{@suggested_disk_gb} GB disk (never smaller than the VM's disk now), each brought within `limits/1`.
  """
  @spec suggest(facts()) :: t()
  def suggest(facts) do
    limits = limits(facts)

    %__MODULE__{
      cpu_cores: within(div(facts.cpu_cores, 2), limits.cpu_cores),
      memory_gb: within(div(facts.memory_gb, 2), limits.memory_gb),
      disk_gb: within(max(@suggested_disk_gb, Map.get(facts, :disk_gb) || 0), limits.disk_gb)
    }
  end

  @doc """
  `:ok` when `new` fits a machine with `facts` whose VM has `current` (nil before the VM is made),
  else each thing wrong, in words a person reads: a smaller disk is refused with "The disk can grow
  but not shrink".
  """
  @spec validate(t(), t() | nil, facts()) :: :ok | {:error, [String.t()]}
  def validate(%__MODULE__{} = new, current, facts) do
    limits = limits(Map.put(facts, :disk_gb, current && current.disk_gb))

    errors =
      for field <- @fields, error = error(field, Map.fetch!(new, field), limits[field], current, facts), error != nil, do: error

    if errors == [], do: :ok, else: {:error, errors}
  end

  @doc "The limits as JSON answers them: each setting's `min` and `max`."
  @spec limits_json(limits()) :: %{String.t() => %{String.t() => integer()}}
  def limits_json(limits), do: Map.new(limits, fn {field, first..last//_step} -> {Atom.to_string(field), %{"min" => first, "max" => last}} end)

  @doc """
  The facts of `machine` (a machine's host row) for one of its VMs: the cores, memory and free disk its agent last
  reported (or reported when it paired), the VM's disk from its `size` as stored (nil before the VM is made) and from
  what the machine reports of it (`vm`, nil for nothing), and the memory of the `siblings`, the sizes of the machine's
  other VMs as stored. Nil when it has not said what it has.
  """
  @spec facts(map(), map() | nil, map() | nil, [map() | nil]) :: facts() | nil
  def facts(machine, size, vm, siblings) do
    report = Map.get(machine, :last_report) || %{}

    with cores when is_number(cores) <- report["vcpu"],
         memory when is_number(memory) <- report["ram_gb"],
         free when is_number(free) <- free_disk(report) do
      current = read(size)

      %{
        cpu_cores: trunc(cores),
        memory_gb: trunc(memory),
        disk_free_gb: trunc(free),
        disk_gb: current && current.disk_gb,
        least_disk_gb: least_disk(vm),
        siblings_memory_gb: siblings |> Enum.map(&(&1 || %{})["memory_gb"]) |> Enum.filter(&is_integer/1) |> Enum.sum()
      }
    else
      _unknown -> nil
    end
  end

  # The least disk the VM has, from the machine's report: its image's (a Mac's) and the disk it has now.
  defp least_disk(%{} = vm) do
    case Enum.filter([vm["image_disk_gb"], vm["disk_gb"]], &is_integer/1) do
      [] -> nil
      disks -> Enum.max(disks)
    end
  end

  defp least_disk(_none), do: nil

  defp free_disk(%{"disk_free_gb" => free}) when is_number(free), do: free
  defp free_disk(%{"disk_gb" => total, "disk_used_gb" => used}) when is_number(total) and is_number(used), do: total - used
  defp free_disk(_report), do: nil

  defp error(:disk_gb, value, _range, %__MODULE__{disk_gb: current}, _facts) when value < current, do: "The disk can grow but not shrink."

  defp error(:memory_gb, _value, first..last//_step, _current, %{siblings_memory_gb: taken}) when first > last and taken > 0,
    do: "#{max(last, 0)} GB is left beside the machine's other VMs, and a VM takes at least #{first}."

  defp error(_field, _value, first..last//_step, _current, _facts) when first > last, do: "This machine has too little room for the VM."

  defp error(field, value, first..last//_step = range, _current, _facts) do
    if value in range, do: nil, else: "#{label(field)} must be from #{first} to #{last}."
  end

  defp within(value, first..last//_step) when first > last, do: max(value, first)
  defp within(value, first..last//_step), do: value |> max(first) |> min(last)

  defp label(:cpu_cores), do: "CPU cores"
  defp label(:memory_gb), do: "Memory (GB)"
  defp label(:disk_gb), do: "Disk (GB)"
end
