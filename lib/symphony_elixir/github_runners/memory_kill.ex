defmodule SymphonyElixir.GitHubRunners.MemoryKill do
  @moduledoc """
  What the system of a Linux VM killed of a GitHub job for memory, as the VM's agent counted it in the job's own container and
  said once the runner ended: how many `processes`, the most the job was seen to use (`used_mb`) and what was guaranteed to it
  (`guaranteed_mb`), each of the last two absent when it is not known. It stays on the runner's row
  (`SymphonyElixir.Infrastructure.Runner`).

  GitHub only says that a step ended with status 137. It is never read from that or from a job's log. A failed job the system
  killed a process of failed for its VM's memory (`SymphonyElixir.GitHubRunners.JobFailures`): Symphony has it run again, and it
  is no failure of the repository's code. An agent from before this says nothing of it, and a Mac's never does.
  """

  alias SymphonyElixir.Format

  @fields ~w(processes used_mb guaranteed_mb)

  @typedoc "A kill as its runner's row keeps it: `processes`, and `used_mb` and `guaranteed_mb` when they are known."
  @type t :: %{String.t() => pos_integer()}

  @doc "The kill an agent's report says of a runner; nil when it says none, or what it says does not read."
  @spec read(term()) :: t() | nil
  def read(%{"processes" => processes} = said) when is_integer(processes) and processes > 0,
    do: said |> Map.take(@fields) |> Map.filter(fn {_field, value} -> is_integer(value) and value > 0 end)

  def read(_none), do: nil

  @doc """
  `kill` in words: "The system killed 2 processes of the job for memory: it was seen to use 5,210 MB, and 2,048 MB are
  guaranteed to it." Nil for none.
  """
  @spec describe(t() | nil) :: String.t() | nil
  def describe(nil), do: nil

  def describe(%{"processes" => processes} = kill) do
    counted = if processes == 1, do: "a process", else: "#{processes} processes"
    used = if used_mb = kill["used_mb"], do: "it was seen to use #{Format.format_count(used_mb)} MB"
    guaranteed = if guaranteed_mb = kill["guaranteed_mb"], do: "#{Format.format_count(guaranteed_mb)} MB are guaranteed to it"

    case Enum.reject([used, guaranteed], &is_nil/1) do
      [] -> "The system killed #{counted} of the job for memory."
      numbers -> "The system killed #{counted} of the job for memory: #{Enum.join(numbers, ", and ")}."
    end
  end
end
