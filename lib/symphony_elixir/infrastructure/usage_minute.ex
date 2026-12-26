defmodule SymphonyElixir.Infrastructure.UsageMinute do
  @moduledoc """
  A minute of what a VM or a machine used, as its host's agent reports it once it is over (`usage_minutes`): a reading of the
  whole each second and one of its processes each five. `read_report/1` reads them, `line/2` makes one line of a minute, its
  average and its highest, and `merge/1` one line of several.

  Whose use it was is told in three: `work` (a run, a GitHub job, a site), `serving` (what the system starts for the work, and
  Symphony's own) and `other` (everything else, its largest processes named in `other_most`). `work_ids` are the runs and
  GitHub runners at work, and `work_items` what each of them used (`SymphonyElixir.Infrastructure.UsageWorkItem`). The CPU is in
  cores, the memory in MB less the file cache.
  """

  alias SymphonyElixir.Infrastructure.UsageWorkItem

  # A minute has 60 readings of the whole and 12 of its processes, and a few that came late.
  @max_whole 75
  @max_processes 15
  @max_others 10
  @max_work_ids 50
  # The most minutes of one report: the agent sends 20.
  @max_minutes 40
  # What a guest prints is a job's to write, as an administrator in its VM: a figure past these is not a reading, and is
  # left out before any sum of them is made.
  @max_figure 1_000_000_000
  @max_cores 4096
  @max_seconds_ago 7 * 86_400
  # A minute swapped once this much was written to the swap in it.
  @swapping_mb 16
  # An agent's clock this far from Symphony's is not read: its minutes are dated by how long ago they were.
  @clock_drift_seconds 120
  @kept_offset_seconds 45
  @kinds ~w(ticket job)
  @owners ~w(work serving other)
  # A site that serves nobody uses some: under this many cores the VM has no work.
  @working_cores 0.1
  @full 0.95
  @whole ~w(cpu_cores memory_mb swap_mb swapped_out_mb disk_free_gb)
  @use ~w(cpu_cores memory_mb)

  @typedoc "A minute as a report gave it, with string keys: what does not read is left out."
  @type t :: %{String.t() => term()}

  @typedoc "A line: `at`, when its first minute began, how many `minutes` it is of, and what was used."
  @type line :: %{String.t() => term()}

  @doc "The minutes a host's report gave, oldest first."
  @spec read_report(term()) :: [t()]
  def read_report(listed) when is_list(listed),
    do: listed |> Enum.take(@max_minutes) |> Enum.flat_map(&read/1) |> Enum.sort_by(& &1["minute"], DateTime)

  def read_report(_none), do: []

  defp read(
         %{"minute" => minute, "seconds_ago" => ago, "cores" => cores, "memory_mb" => memory_mb, "whole" => whole} =
           said
       )
       when is_integer(ago) and ago in 0..@max_seconds_ago and is_integer(cores) and cores in 1..@max_cores and
              is_integer(memory_mb) and memory_mb in 0..@max_figure and is_list(whole) do
    with {:ok, minute} <- instant(minute), {:ok, named} <- vm(said) do
      [
        Map.merge(named, %{
          "minute" => minute,
          "seconds_ago" => ago,
          "cores" => cores,
          "memory_mb" => memory_mb,
          "work_ids" => said["work_ids"] |> list() |> Enum.filter(&work_id?/1) |> Enum.take(@max_work_ids),
          "whole" =>
            for(
              %{"second" => second} = reading when is_integer(second) <- Enum.take(whole, @max_whole),
              do: Map.put(numbers(reading, @whole), "second", second)
            ),
          "processes" =>
            for(
              %{"second" => second} = reading when is_integer(second) <-
                said["processes"] |> list() |> Enum.take(@max_processes),
              do: processes(reading)
            )
        })
      ]
    else
      _unread -> []
    end
  end

  defp read(_said), do: []

  defp instant(minute) when is_binary(minute) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(minute), do: {:ok, DateTime.truncate(at, :second)}
  end

  defp instant(_other), do: :error

  # The name is a folder's at Symphony (`SymphonyElixir.Infrastructure.UsageFiles`).
  defp vm(%{"vm" => name, "kind" => kind}) when kind in @kinds,
    do: if(vm_name?(name), do: {:ok, %{"vm" => name, "kind" => kind}}, else: :error)

  defp vm(%{"vm" => _name}), do: :error
  defp vm(_itself), do: {:ok, %{"vm" => nil, "kind" => nil}}

  @doc "Whether `name` can be a VM's: letters, digits, dots, hyphens and underscores, the first none of the marks."
  @spec vm_name?(term()) :: boolean()
  def vm_name?(name), do: is_binary(name) and name =~ ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,199}\z/

  defp processes(reading) do
    others =
      for %{"name" => name} = one when is_binary(name) and name != "" <-
            reading["other_most"] |> list() |> Enum.take(@max_others),
          do: one |> used() |> Map.put("name", String.slice(name, 0, 80))

    @owners
    |> Map.new(&{&1, used(reading[&1])})
    |> Map.merge(%{"second" => reading["second"], "other_most" => others})
    |> put_present("work_items", UsageWorkItem.read(reading["work_items"]))
  end

  defp used(said), do: Map.merge(%{"cpu_cores" => 0, "memory_mb" => 0}, numbers(said, @use))

  defp numbers(%{} = said, keys),
    do:
      for(
        {key, value} when is_number(value) and value >= 0 and value <= @max_figure <- Map.take(said, keys),
        into: %{},
        do: {key, value}
      )

  defp numbers(_other, _keys), do: %{}

  defp list(values) when is_list(values), do: values
  defp list(_other), do: []

  @doc "Whether `id` can be a run's or a GitHub runner's."
  @spec work_id?(term()) :: boolean()
  def work_id?(id), do: is_binary(id) and id != "" and byte_size(id) <= 200

  @doc """
  How far the agent's clock is behind Symphony's, in seconds of whole minutes, by the report of `minutes` that came at
  `now`. `kept` is what the host's reports were dated by so far, and stands while the newest minute agrees with it: the
  agent's own clock (0) within two minutes, another within 45 seconds. A clock a half minute off a minute would else be
  rounded one way in a report and the other way in the next, and two minutes would be dated as one.
  """
  @spec clock_offset([t()], DateTime.t(), integer()) :: integer()
  def clock_offset([], _now, kept), do: kept

  def clock_offset(minutes, now, kept) do
    %{"minute" => minute, "seconds_ago" => ago} = List.last(minutes)
    behind = DateTime.to_unix(now) - ago - DateTime.to_unix(minute)
    agrees_within = if kept == 0, do: @clock_drift_seconds, else: @kept_offset_seconds

    if abs(behind - kept) <= agrees_within, do: kept, else: round(behind / 60) * 60
  end

  @doc "When `minute` began, by Symphony's clock: the agent's own time, moved by the `offset` of its clock (`clock_offset/3`)."
  @spec began(t(), integer()) :: DateTime.t()
  def began(%{"minute" => minute}, offset), do: DateTime.add(minute, offset)

  @doc "The line of `minute`, which began at `began`: what was not read is left out."
  @spec line(t(), DateTime.t()) :: line()
  def line(minute, began) do
    %{"whole" => whole, "processes" => processes} = minute

    %{"at" => DateTime.to_iso8601(began), "minutes" => 1, "work_ids" => minute["work_ids"]}
    |> put_present("cpu_cores", span(whole, "cpu_cores"))
    |> put_present("memory_mb", span(whole, "memory_mb"))
    |> put_present("swap_mb", whole |> values("swap_mb") |> maximum())
    |> put_present("swapped_out_mb", whole |> values("swapped_out_mb") |> sum())
    |> put_present("disk_free_gb", whole |> values("disk_free_gb") |> minimum())
    |> Map.merge(owned(processes))
  end

  defp owned([]), do: %{}

  defp owned(processes) do
    others =
      processes
      |> Enum.flat_map(& &1["other_most"])
      |> Enum.group_by(& &1["name"])
      # A process a reading does not name used little then.
      |> Enum.map(fn {name, read} ->
        %{
          "name" => name,
          "cpu_cores" => rounded(sum(values(read, "cpu_cores")) / length(processes)),
          "memory_mb" => maximum(values(read, "memory_mb"))
        }
      end)

    @owners
    |> Map.new(fn owner ->
      {owner,
       processes
       |> Enum.map(& &1[owner])
       |> then(&%{"cpu_cores" => span(&1, "cpu_cores"), "memory_mb" => span(&1, "memory_mb")})}
    end)
    |> Map.put("other_most", most(others))
    |> Map.merge(UsageWorkItem.line(processes))
  end

  # The five that used most CPU, and the five that held most memory.
  defp most(others) do
    top = fn key -> others |> Enum.sort_by(&{-&1[key], &1["name"]}) |> Enum.take(5) end
    Enum.uniq(top.("cpu_cores") ++ top.("memory_mb"))
  end

  defp span(readings, key) do
    case values(readings, key) do
      [] -> nil
      values -> %{"average" => rounded(Enum.sum(values) / length(values)), "highest" => Enum.max(values)}
    end
  end

  @doc "Whether a run, a GitHub job or a site was at work in `line`'s minutes."
  @spec working?(line()) :: boolean()
  def working?(line), do: line["work_ids"] != [] or (line["work"]["cpu_cores"]["average"] || 0) >= @working_cores

  @doc "Whether 95% of the `cores` was used in `line`'s minutes."
  @spec full?(line(), pos_integer()) :: boolean()
  def full?(line, cores), do: (line["cpu_cores"]["average"] || 0) >= @full * cores

  @doc "Whether memory was written to the swap in `line`'s minutes: a few pages a system writes by itself are not it."
  @spec swapping?(line()) :: boolean()
  def swapping?(line), do: (line["swapped_out_mb"] || 0) >= @swapping_mb

  @doc "The highest `key` (`cpu_cores` or `memory_mb`) of `lines` and the minute it was in; nil when none says it."
  @spec highest([line()], String.t()) :: %{String.t() => term()} | nil
  def highest(lines, key) do
    read = for %{"at" => at, ^key => %{"highest" => value}} <- lines, do: %{"at" => at, "value" => value}
    Enum.max_by(read, & &1["value"], fn -> nil end)
  end

  @doc "One line of `lines`, oldest first and at least one, which begins where the first does: the averages by the minutes, the highest of the highest."
  @spec merge([line(), ...]) :: line()
  def merge([line]), do: line

  def merge([first | _rest] = lines) do
    named = Enum.filter(lines, &is_map_key(&1, "work"))

    %{
      "at" => first["at"],
      "minutes" => minutes(lines),
      "work_ids" => lines |> Enum.flat_map(& &1["work_ids"]) |> Enum.uniq()
    }
    |> put_present("cpu_cores", merge_spans(lines, ["cpu_cores"]))
    |> put_present("memory_mb", merge_spans(lines, ["memory_mb"]))
    |> put_present("swap_mb", lines |> values("swap_mb") |> maximum())
    |> put_present("swapped_out_mb", lines |> values("swapped_out_mb") |> sum())
    |> put_present("disk_free_gb", lines |> values("disk_free_gb") |> minimum())
    |> Map.merge(merge_owned(named))
  end

  defp merge_owned([]), do: %{}

  defp merge_owned(lines) do
    @owners
    |> Map.new(fn owner ->
      {owner,
       %{
         "cpu_cores" => merge_spans(lines, [owner, "cpu_cores"]),
         "memory_mb" => merge_spans(lines, [owner, "memory_mb"])
       }}
    end)
    |> Map.put("other_most", merge_others(lines))
    |> Map.merge(UsageWorkItem.merge(lines))
  end

  @doc "The processes of `other` that used most in `lines`, by their average CPU, then those that held most memory."
  @spec merge_others([line()]) :: [%{String.t() => term()}]
  def merge_others(lines) do
    minutes = minutes(lines)

    for(line <- lines, one <- line["other_most"] || [], do: Map.put(one, "minutes", line["minutes"]))
    |> Enum.group_by(& &1["name"])
    |> Enum.map(fn {name, read} ->
      %{
        "name" => name,
        "cpu_cores" => rounded(weighted(read) / minutes),
        "memory_mb" => maximum(values(read, "memory_mb"))
      }
    end)
    |> most()
  end

  defp weighted(read), do: read |> Enum.map(&(&1["cpu_cores"] * &1["minutes"])) |> Enum.sum()

  defp merge_spans(lines, path) do
    case for(line <- lines, %{} = span <- [get_in(line, path)], do: {line["minutes"], span}) do
      [] ->
        nil

      spans ->
        total = for({minutes, span} <- spans, do: minutes * span["average"]) |> Enum.sum()

        %{
          "average" => rounded(total / Enum.sum(for {minutes, _span} <- spans, do: minutes)),
          "highest" => spans |> Enum.map(fn {_minutes, span} -> span["highest"] end) |> Enum.max()
        }
    end
  end

  defp minutes(lines), do: lines |> Enum.map(& &1["minutes"]) |> Enum.sum()

  defp values(readings, key), do: for(%{^key => value} <- readings, do: value)
  defp maximum(values), do: Enum.max(values, fn -> nil end)
  defp minimum(values), do: Enum.min(values, fn -> nil end)
  defp sum([]), do: nil
  defp sum(values), do: values |> Enum.sum() |> rounded()
  defp rounded(value), do: Float.round(value * 1.0, 2)

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
