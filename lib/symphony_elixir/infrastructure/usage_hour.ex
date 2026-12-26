defmodule SymphonyElixir.Infrastructure.UsageHour do
  @moduledoc """
  An hour of what a VM or a machine used (table `usage_hours`): the lines of its minutes (`SymphonyElixir.Infrastructure.UsageMinute`),
  under `lines`, compressed, since every row is in memory: some 6 KB an hour, and 1.2 KB more for each run or GitHub job
  at work all of it. `host_id` is the host whose agent read it, `vm`
  the name and `kind` (`ticket` or `job`) of a VM a Mac made, nil for the host itself, and `cores` and `memory_mb` what it had
  then. `figures` are what a size is chosen by, so that 30 days are looked through without their lines: the minutes with
  work, those that swapped, those the processor was full, and the highest CPU and memory.

  The id names the VM and the hour, so a VM's hours are read without looking through the table. Rows older than 30 days go
  as an hour begins.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  alias SymphonyElixir.Infrastructure.{Entity, Store, UsageMinute}

  @kept_days 30

  @impl true
  def table, do: :symphony_infrastructure_usage_hours

  @impl true
  def prefix, do: "ush"

  @impl true
  def fields, do: ~w(host_id vm kind hour cores memory_mb figures lines)a

  @impl true
  def append_only?, do: false

  @doc "How many days of lines are kept."
  @spec kept_days() :: pos_integer()
  def kept_days, do: @kept_days

  @doc """
  Keeps the `line` of `minute`, as the agent of host `host_id` reported it, and says whether it is new: a minute a report
  said again, as its answer was lost, is not. Runs inside a transaction.
  """
  @spec keep(String.t(), UsageMinute.t(), UsageMinute.line(), DateTime.t()) :: boolean()
  def keep(host_id, minute, line, now) do
    hour = hour(line["at"])
    id = id(host_id, minute["vm"], hour)

    holding = fn lines ->
      %{
        cores: minute["cores"],
        memory_mb: minute["memory_mb"],
        figures: figures(lines, minute["cores"]),
        lines: pack(lines)
      }
    end

    case Store.get(__MODULE__, id) do
      nil ->
        row =
          Map.merge(holding.([line]), %{id: id, host_id: host_id, vm: minute["vm"], kind: minute["kind"], hour: hour})

        :ok = Store.insert(__MODULE__, Entity.new(__MODULE__, row, now))
        oldest = now |> DateTime.add(-@kept_days, :day) |> DateTime.to_iso8601() |> hour()
        :ok = Store.erase(__MODULE__, &(&1.hour < oldest))
        true

      row ->
        lines = lines(row)
        new? = not Enum.any?(lines, &(&1["at"] == line["at"]))
        if new?, do: {:ok, _row} = Store.update(__MODULE__, id, holding.([line | lines]), now)
        new?
    end
  end

  defp figures(lines, cores) do
    %{
      "worked" => Enum.count(lines, &UsageMinute.working?/1),
      "swapped" => Enum.count(lines, &UsageMinute.swapping?/1),
      "full" => Enum.count(lines, &UsageMinute.full?(&1, cores)),
      "highest" => Map.new(~w(cpu_cores memory_mb), &{&1, UsageMinute.highest(lines, &1)})
    }
  end

  @doc "The lines of `row`, oldest first."
  @spec lines(Entity.record()) :: [UsageMinute.line()]
  def lines(row), do: row.lines |> :erlang.binary_to_term() |> Enum.sort_by(& &1["at"])

  @doc "The lines of `vm` on host `host_id` that began from `from` to `until`, both included, oldest first. Runs inside a transaction."
  @spec between(String.t(), String.t() | nil, DateTime.t(), DateTime.t()) :: [UsageMinute.line()]
  def between(host_id, vm, from, until) do
    {first, last} = {DateTime.to_iso8601(from), DateTime.to_iso8601(until)}

    from
    |> Stream.iterate(&DateTime.add(&1, 1, :hour))
    |> Stream.map(&(&1 |> DateTime.to_iso8601() |> hour()))
    |> Stream.take_while(&(&1 <= hour(last)))
    |> Enum.map(&Store.get(__MODULE__, id(host_id, vm, &1)))
    |> Enum.reject(&is_nil/1)
    |> Enum.flat_map(&lines/1)
    |> Enum.filter(&(&1["at"] >= first and &1["at"] <= last))
  end

  @doc "The cores and memory `vm` had in the hour of `line`, one of its lines. Runs inside a transaction."
  @spec size(String.t(), String.t() | nil, UsageMinute.line()) :: %{
          cores: pos_integer(),
          memory_mb: non_neg_integer()
        }
  def size(host_id, vm, line),
    do: __MODULE__ |> Store.get(id(host_id, vm, hour(line["at"]))) |> Map.take([:cores, :memory_mb])

  defp id(host_id, vm, hour), do: Enum.join([prefix(), host_id, vm, hour], "/")
  # Of a time in UTC: "2026-12-24T09".
  defp hour(at), do: binary_part(at, 0, 13)
  defp pack(lines), do: :erlang.term_to_binary(lines, [:compressed])
end
