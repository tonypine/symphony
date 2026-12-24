defmodule SymphonyElixir.Infrastructure.TicketVmSettings do
  @moduledoc """
  What a Mac's ticket VMs are made with, as a person sets it on the Mac (`ticket_vm` on its machine's row): their `cpu`
  cores and their `memory_mb`.

  A Mac runs each ticket in a VM of its own, which its agent makes from the Mac's saved copy when the ticket's first run
  there starts. How many go at once is the Mac's `vm_limits.tickets` (`SymphonyElixir.Infrastructure.VmLimits`), whose
  memory together must leave the Mac its own (`check_at_once/3`).

  A Mac nobody set them on takes `default/1`, worked out from what the Mac says it has, so a person always reads real
  numbers. Its agent hears them in the answer to each report and makes its next ticket VM with them; one that is there
  keeps the size it was made with.
  """

  alias SymphonyElixir.Infrastructure.VmLimits

  @fields ~w(cpu memory_mb)a
  @enforce_keys @fields
  defstruct @fields

  @type t :: %__MODULE__{cpu: pos_integer(), memory_mb: pos_integer()}

  @typedoc "What a Mac has: its cores and its memory."
  @type mac :: %{cpu: pos_integer(), memory_mb: pos_integer()}

  @least_memory_mb 4096
  # What the Mac keeps for itself beside the VMs that run on it.
  @kept_for_mac_mb 4096
  # macOS runs two macOS VMs at once.
  @most_at_once 2

  @doc "The names of the settings."
  @spec fields() :: [atom()]
  def fields, do: @fields

  @doc "How many ticket VMs a Mac can run at once."
  @spec most_at_once() :: pos_integer()
  def most_at_once, do: @most_at_once

  @doc "What the Mac `host` last said it has; nil before it said."
  @spec mac(map()) :: mac() | nil
  def mac(host) do
    case Map.get(host, :last_report) do
      %{"vcpu" => cores, "ram_gb" => memory_gb}
      when is_number(cores) and is_number(memory_gb) and cores >= 1 and memory_gb > 0 ->
        %{cpu: trunc(cores), memory_mb: trunc(memory_gb * 1024)}

      _not_said ->
        nil
    end
  end

  @doc """
  What a ticket VM is made with on `mac` when nobody set it: half its cores, 2 to 6 of them, and half of the memory it has
  beside 8 GB, 4 to 8 GB of it. An agent that hears no settings (from a Symphony before them) takes the same.
  """
  @spec default(mac()) :: t()
  def default(%{cpu: cores, memory_mb: memory_mb}) do
    memory_mb = (memory_mb - 8192) |> div(2) |> min(8192) |> max(@least_memory_mb)
    %__MODULE__{cpu: cores |> div(2) |> min(6) |> max(2), memory_mb: memory_mb}
  end

  @doc "The settings of the Mac `host`: the ones set on it, else `default/1`; nil for one that has not said what it has."
  @spec of(map()) :: t() | nil
  def of(host) do
    case Map.get(host, :ticket_vm) do
      %{} = stored -> struct!(__MODULE__, Map.new(@fields, &{&1, stored[Atom.to_string(&1)]}))
      nil -> with %{} = mac <- mac(host), do: default(mac)
    end
  end

  @doc "The settings as they are stored and sent: string keys."
  @spec to_map(t()) :: %{String.t() => pos_integer()}
  def to_map(%__MODULE__{} = settings), do: Map.new(@fields, &{Atom.to_string(&1), Map.fetch!(settings, &1)})

  @doc """
  `settings` with the ones `params` names (string keys, whole numbers) in their place, or what is wrong with them on `mac`,
  which runs `tickets` at once.
  """
  @spec change(t(), map(), mac(), non_neg_integer()) :: {:ok, t()} | {:error, [String.t()]}
  def change(%__MODULE__{} = settings, params, mac, tickets) when is_map(params) do
    changes = for field <- @fields, {:ok, value} <- [Map.fetch(params, Atom.to_string(field))], into: %{}, do: {field, value}

    case for {field, value} <- changes, not (is_integer(value) and value > 0), do: "#{label(field)} must be a whole number above zero." do
      [] -> settings |> struct!(changes) |> check(mac, tickets)
      errors -> {:error, errors}
    end
  end

  defp check(settings, mac, tickets) do
    errors =
      for {true, error} <- [
            {settings.cpu > mac.cpu, "A ticket VM can't have more cores than this Mac: it has #{mac.cpu}."},
            {settings.memory_mb < @least_memory_mb, "A ticket VM needs #{VmLimits.gigabytes(@least_memory_mb)} GB of memory at least."},
            {settings.memory_mb > for_vms_mb(mac),
             "A ticket VM can have #{VmLimits.gigabytes(for_vms_mb(mac))} GB of memory at most: the Mac keeps #{VmLimits.gigabytes(@kept_for_mac_mb)} GB of its #{VmLimits.gigabytes(mac.memory_mb)} GB."}
          ],
          do: error

    with [] <- errors, :ok <- check_at_once(settings, mac, tickets) do
      {:ok, settings}
    else
      {:error, errors} -> {:error, errors}
      errors -> {:error, errors}
    end
  end

  @doc "`:ok` when `tickets` ticket VMs of `settings` at once leave `mac` its own memory, else why not."
  @spec check_at_once(t(), mac(), non_neg_integer()) :: :ok | {:error, [String.t()]}
  def check_at_once(%__MODULE__{memory_mb: memory_mb}, mac, tickets) do
    if tickets >= @most_at_once and memory_mb * @most_at_once > for_vms_mb(mac) do
      together = "Two ticket VMs at once would take #{VmLimits.gigabytes(memory_mb * @most_at_once)} GB of memory"
      {:error, ["#{together}, and the Mac can give #{VmLimits.gigabytes(for_vms_mb(mac))} GB: lower their memory, or run one at a time."]}
    else
      :ok
    end
  end

  defp for_vms_mb(mac), do: max(mac.memory_mb - @kept_for_mac_mb, 0)

  defp label(:cpu), do: "Cores"
  defp label(:memory_mb), do: "Memory"
end
