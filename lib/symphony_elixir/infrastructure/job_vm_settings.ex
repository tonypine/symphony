defmodule SymphonyElixir.Infrastructure.JobVmSettings do
  @moduledoc """
  What a Mac's job VM is made with, as a person sets it on the Mac (`job_vm` on its machine's row): its `cpu` cores, its
  `memory_mb`, and its `slots`, how many GitHub jobs of one repository run in it at once.

  A Mac runs the macOS jobs of GitHub workflows in a VM of its own for each repository: made from the Mac's saved copy when
  the repository's first job waits, gone when its last runner is. The Mac's own agent makes it, starts a runner in each slot
  and removes it; nothing in the VM talks to Symphony. macOS runs two macOS VMs at once, and the Mac's tickets VM is one, so a
  Mac holds one job VM at a time: the jobs of a second repository wait until the first's is gone.

  A Mac nobody set them on takes `default/0`. Its agent hears them in the answer to each report: `slots` holds at once, for
  placement and for the agent's next start of a runner, and `cpu` and `memory_mb` from the next job VM the Mac makes. The
  Mac refuses to make one larger than itself (more cores than it has, or more memory than it has less 4 GB), and says so.
  """

  alias SymphonyElixir.Infrastructure.VmLimits

  @fields ~w(cpu memory_mb slots)a
  @enforce_keys @fields
  defstruct @fields

  @type t :: %__MODULE__{cpu: pos_integer(), memory_mb: pos_integer(), slots: pos_integer()}

  @most_slots 4
  @least_memory_mb 4096

  @doc "The names of the settings."
  @spec fields() :: [atom()]
  def fields, do: @fields

  @doc "The most jobs of one repository a job VM runs at once."
  @spec most_slots() :: pos_integer()
  def most_slots, do: @most_slots

  @doc "What a Mac's job VM is made with when nobody set it: 8 cores, 6 GB, one job at a time."
  @spec default() :: t()
  def default, do: %__MODULE__{cpu: 8, memory_mb: 6144, slots: 1}

  @doc "The settings of the Mac `host`: the ones set on it, else `default/0`."
  @spec of(map()) :: t()
  def of(host) do
    case Map.get(host, :job_vm) do
      %{} = stored -> struct!(__MODULE__, Map.new(@fields, &{&1, stored[Atom.to_string(&1)]}))
      nil -> default()
    end
  end

  @doc "The settings as they are stored and sent: string keys."
  @spec to_map(t()) :: %{String.t() => pos_integer()}
  def to_map(%__MODULE__{} = settings), do: Map.new(@fields, &{Atom.to_string(&1), Map.fetch!(settings, &1)})

  @doc "`settings` with the ones `params` names (string keys, whole numbers) in their place, or what is wrong with them."
  @spec change(t(), map()) :: {:ok, t()} | {:error, [String.t()]}
  def change(%__MODULE__{} = settings, params) when is_map(params) do
    changes = for field <- @fields, {:ok, value} <- [Map.fetch(params, Atom.to_string(field))], into: %{}, do: {field, value}

    case for {field, value} <- changes, not (is_integer(value) and value > 0), do: "#{label(field)} must be a whole number above zero." do
      [] -> check(struct!(settings, changes))
      errors -> {:error, errors}
    end
  end

  defp check(settings) do
    errors =
      for {true, error} <- [
            {settings.slots > @most_slots, "A job VM runs #{@most_slots} jobs at once at most."},
            {settings.memory_mb < @least_memory_mb, "A job VM needs #{VmLimits.gigabytes(@least_memory_mb)} GB of memory at least."}
          ],
          do: error

    if errors == [], do: {:ok, settings}, else: {:error, errors}
  end

  defp label(:cpu), do: "Cores"
  defp label(:memory_mb), do: "Memory"
  defp label(:slots), do: "Jobs at once"
end
