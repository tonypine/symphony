defmodule SymphonyElixir.Infrastructure.VmLimits do
  @moduledoc """
  How much work one VM takes at once, as a person sets it on the VM (`vm_limits` on its host's row):

  - `places`: how many sandboxes and GitHub jobs it holds together. Zero for a VM that takes no work, such as one that
    only serves sites;
  - `tickets` and `github_jobs`: the most of each;
  - `kept_for_github`: the places tickets never take. A ticket that waits for an answer keeps its place, so a GitHub job
    would otherwise wait as long;
  - `heavy_steps`: how many builds, test runs and the like run at the same time;
  - `place_reserve_mb`: the memory a place is counted with. On a Linux VM it is guaranteed to each ticket's run and each
    GitHub job whatever the others use, and each may use all the VM has for them
    (`SymphonyElixir.Infrastructure.HostMemory.work_room_mb/3`) that the others leave;
  - `place_max_mb`: the most a run or a GitHub job may use where that memory is not shared: on a VM whose memory its agent
    has not said, and, for a job, under an agent from before the jobs shared it. It limits nothing else;
  - `free_memory_floor_mb`: the memory that stays free when work starts.

  They hold from the moment they are set: Symphony places by them (`SymphonyElixir.RemoteRuns.Places`), and the VM's
  agent hears them with its next report and with each run it starts. Nothing restarts. A VM nobody set them on takes what
  its agent says it takes (`of/1`).

  A macOS VM takes tickets and no GitHub job (`check/3`): a Mac runs GitHub's macOS jobs in a job VM of their repository,
  which its own agent makes and removes (`SymphonyElixir.Infrastructure.JobVmSettings`). macOS can't keep a job's network
  apart from what else runs on a VM, so a job beside a ticket could reach the ticket's app under test. A Linux VM runs each
  job in a container of its own, with its own network, and takes both.
  """

  @fields ~w(places tickets github_jobs kept_for_github heavy_steps place_reserve_mb place_max_mb free_memory_floor_mb)a
  @enforce_keys @fields
  defstruct @fields

  @type t :: %__MODULE__{
          places: non_neg_integer(),
          tickets: non_neg_integer(),
          github_jobs: non_neg_integer(),
          kept_for_github: non_neg_integer(),
          heavy_steps: non_neg_integer(),
          place_reserve_mb: pos_integer(),
          place_max_mb: pos_integer(),
          free_memory_floor_mb: non_neg_integer()
        }

  @typedoc "The VM's size, of which only its memory counts: `%{\"memory_gb\" => 11}`; nil when it is not known."
  @type size :: %{optional(String.t()) => term()} | nil

  # What a place uses of a VM nobody set limits on: the agent counts one for each 4 GB.
  @unset_place_mb 4096
  @most %{
    macos: %{tickets: 2, heavy_steps: 2},
    linux: %{places: 5, tickets: 4, github_jobs: 2, heavy_steps: 2}
  }
  @place_reserve_mb 2048
  @place_max_mb 4096
  @free_memory_floor_mb 1024

  @doc "The names of the limits."
  @spec fields() :: [atom()]
  def fields, do: @fields

  @doc """
  What a new VM of `size` starts with: the most its system's VMs take, or as much of it as its memory holds. A macOS VM
  takes tickets only.
  """
  @spec default(:macos | :linux, size()) :: t()
  def default(:macos, size) do
    most = @most.macos
    tickets = min(most.tickets, places_in(size))

    %__MODULE__{
      places: tickets,
      tickets: tickets,
      github_jobs: 0,
      kept_for_github: 0,
      heavy_steps: min(most.heavy_steps, tickets),
      place_reserve_mb: @place_reserve_mb,
      place_max_mb: @place_max_mb,
      free_memory_floor_mb: @free_memory_floor_mb
    }
  end

  def default(:linux, size) do
    most = @most.linux
    places = min(most.places, places_in(size))
    kept = if places > 1, do: 1, else: 0

    %__MODULE__{
      places: places,
      tickets: min(most.tickets, places - kept),
      github_jobs: min(most.github_jobs, places),
      kept_for_github: kept,
      heavy_steps: min(most.heavy_steps, places),
      place_reserve_mb: @place_reserve_mb,
      place_max_mb: @place_max_mb,
      free_memory_floor_mb: @free_memory_floor_mb
    }
  end

  # How many places the memory of a VM of `size` holds.
  defp places_in(size), do: max(div(memory_mb(size) - @free_memory_floor_mb, @place_reserve_mb), 0)

  @doc "The limits set on `host`; nil for none."
  @spec read(map()) :: t() | nil
  def read(host) do
    case Map.get(host, :vm_limits) do
      %{} = stored -> struct!(__MODULE__, Map.new(@fields, &{&1, stored[Atom.to_string(&1)]}))
      nil -> nil
    end
  end

  @doc """
  The limits `host` works by: the ones set on it, else what its agent said it takes (`slots_total`), all of it for
  tickets. Nil for a host that takes no run.
  """
  @spec of(map()) :: t() | nil
  def of(host), do: read(host) || reported(get_in(host, [:last_report, "capacity", "slots_total"]))

  defp reported(nil), do: nil

  defp reported(slots) do
    %__MODULE__{
      places: slots,
      tickets: slots,
      github_jobs: 0,
      kept_for_github: 0,
      heavy_steps: slots,
      place_reserve_mb: @unset_place_mb,
      place_max_mb: @unset_place_mb,
      free_memory_floor_mb: 0
    }
  end

  @doc "The limits as they are stored and sent: string keys."
  @spec to_map(t()) :: %{String.t() => non_neg_integer()}
  def to_map(%__MODULE__{} = limits), do: Map.new(@fields, &{Atom.to_string(&1), Map.fetch!(limits, &1)})

  @doc "`limits` with the ones `params` names (string keys, whole numbers) in their place, or what is wrong with them."
  @spec change(t(), map()) :: {:ok, t()} | {:error, [String.t()]}
  def change(%__MODULE__{} = limits, params) when is_map(params) do
    changes = for field <- @fields, {:ok, value} <- [Map.fetch(params, Atom.to_string(field))], into: %{}, do: {field, value}

    case for {field, value} <- changes, not (is_integer(value) and value >= 0), do: "#{label(field)} must be a whole number." do
      [] -> {:ok, struct!(limits, changes)}
      errors -> {:error, errors}
    end
  end

  @doc """
  `:ok` when `limits` agree with each other and fit a VM of `size` that runs `host_kind`, else each thing wrong, in words
  a person reads.
  """
  @spec check(t(), size(), :macos | :linux) :: :ok | {:error, [String.t()]}
  def check(%__MODULE__{} = limits, size, host_kind) when host_kind in [:macos, :linux] do
    errors =
      for {true, error} <- [
            {host_kind == :macos and limits.github_jobs > 0, no_github_jobs_on_mac_vm()},
            {limits.tickets > limits.places, "Tickets can't be more than what runs at once."},
            {limits.github_jobs > limits.places, "GitHub jobs can't be more than what runs at once."},
            {limits.kept_for_github > limits.github_jobs, "Can't keep more for GitHub jobs than it takes."},
            {limits.places > 0 and limits.heavy_steps == 0, "At least one build or test step must run at a time."},
            {limits.place_reserve_mb == 0, "Each ticket or job needs memory."},
            {limits.place_max_mb < limits.place_reserve_mb, "The most one may use while the VM's memory is not known can't be less than what is guaranteed to each."},
            {memory_mb(size) != nil and needed_mb(limits) > memory_mb(size), too_little_memory(limits, size)}
          ],
          do: error

    if errors == [], do: :ok, else: {:error, errors}
  end

  @doc "Why a macOS VM takes no GitHub job: what a person who asks for one reads."
  @spec no_github_jobs_on_mac_vm() :: String.t()
  def no_github_jobs_on_mac_vm, do: "A Mac VM takes no GitHub jobs: the Mac runs them in a job VM of their own."

  defp needed_mb(%{places: 0}), do: 0
  defp needed_mb(limits), do: limits.places * limits.place_reserve_mb + limits.free_memory_floor_mb

  defp too_little_memory(limits, size),
    do: "#{limits.places} at once and the memory left free take #{gigabytes(needed_mb(limits))} GB, and the VM has #{gigabytes(memory_mb(size) || 0)}."

  @doc "Megabytes as a person reads gigabytes: 3, 1.8."
  @spec gigabytes(number()) :: String.t()
  def gigabytes(megabytes) do
    tenths = round(megabytes * 10 / 1024)
    if rem(tenths, 10) == 0, do: "#{div(tenths, 10)}", else: "#{div(tenths, 10)}.#{rem(tenths, 10)}"
  end

  defp memory_mb(%{"memory_gb" => memory}) when is_number(memory), do: trunc(memory * 1024)
  defp memory_mb(_unknown), do: nil

  defp label(:places), do: "Tickets and GitHub jobs at once"
  defp label(:tickets), do: "Tickets"
  defp label(:github_jobs), do: "GitHub jobs"
  defp label(:kept_for_github), do: "What is kept for GitHub jobs"
  defp label(:heavy_steps), do: "Builds and test steps at once"
  defp label(:place_reserve_mb), do: "The memory guaranteed to each"
  defp label(:place_max_mb), do: "The most memory one may use while the VM's is not known"
  defp label(:free_memory_floor_mb), do: "The memory left free"
end
