defmodule SymphonyElixir.Infrastructure.VmUsage do
  @moduledoc """
  What each VM and machine Symphony knows used of its processor, memory, swap and disk, and whose use it was: a history to
  choose a VM's size by, and to see what takes it.

  A host's agent reads its own system, and the VMs its Mac made, all the time, and its reports carry each minute once it is over
  (`SymphonyElixir.Infrastructure.UsageMinute`). `after_report/4` is where they come in: a line a minute into the store for 30
  days (`SymphonyElixir.Infrastructure.UsageHour`), the readings themselves into files for 7
  (`SymphonyElixir.Infrastructure.UsageFiles`), and a VM's warnings begun and ended
  (`SymphonyElixir.Infrastructure.UsageWarning`), each an `infrastructure.usage_warning` event in the same transaction. The
  diagnostics of a job VM that went are kept too, with an `infrastructure.vm_diagnostics_kept` event.

  `page/4` is what a person reads of one VM: its line over the last hours, what each run and GitHub job in it used
  (`SymphonyElixir.Infrastructure.UsageWorkItem`), its warnings and what its size should be.
  """

  require Logger

  alias SymphonyElixir.Infrastructure.{Entity, Host, Store}
  alias SymphonyElixir.Infrastructure.{UsageFiles, UsageHour, UsageMinute, UsageWarning, UsageWorkItem}
  alias SymphonyElixir.TicketEvents

  # With minutes no newer than this, a report is still telling an outage's: a VM is not read no more yet.
  @told_within_seconds 300
  # A size is advised once this much work was seen.
  @advises_after_minutes 300
  @max_hours UsageHour.kept_days() * 24
  # The minutes a point is of, by the hours the line is over.
  @point_minutes [{3, 1}, {24, 10}, {168, 60}, {@max_hours, 180}]

  @doc "The most hours `page/4` answers."
  @spec max_hours() :: pos_integer()
  def max_hours, do: @max_hours

  @doc "Keeps what the report of `host` that came at `now` says was used, `minutes`, and the `diagnostics` of its VMs that went. Minutes or a file that can't be written are logged: the report is taken all the same."
  @spec after_report(Entity.record(), [UsageMinute.t()], [UsageFiles.diagnostic()], DateTime.t()) :: :ok
  def after_report(host, minutes, diagnostics, now) do
    kept_offset = Map.get(host, :usage_clock_offset) || 0
    offset = UsageMinute.clock_offset(minutes, now, kept_offset)
    dated = Enum.map(minutes, &{&1, UsageMinute.began(&1, offset)})
    runs = UsageWorkItem.runs_of(minutes)

    case Store.write(fn -> keep(host, dated, runs, offset != kept_offset && offset, now) end) do
      {:ok, kept, _events} ->
        for {minute, began} <- kept,
            do: host.id |> UsageFiles.append(minute, began) |> log(host.id, minute["vm"], "readings")

      {:error, reason} ->
        Logger.warning("vm_usage.not_kept host_id=#{host.id} what=minutes count=#{length(minutes)} reason=#{inspect(reason)}")
    end

    keep_diagnostics(host.id, diagnostics, now)
  end

  # new_offset is the offset of the host's clock when it is another than the one kept, else false.
  defp keep(host, dated, runs, new_offset, now) do
    if new_offset, do: {:ok, _host} = Store.update(Host, host.id, %{usage_clock_offset: new_offset}, now)
    warns? = Map.get(host, :kind) != "machine"

    {kept, changed} =
      Enum.flat_map_reduce(dated, [], fn {minute, began}, changed ->
        line = minute |> UsageMinute.line(began) |> UsageWorkItem.put_runs(runs)

        cond do
          not UsageHour.keep(host.id, minute, line, now) ->
            {[], changed}

          warns? or minute["vm"] != nil ->
            {[{minute, began}], changed ++ UsageWarning.settle(host.id, minute, line, now)}

          true ->
            {[{minute, began}], changed}
        end
      end)

    ended = if told_all?(dated, now), do: UsageWarning.end_unread(host.id, now), else: []
    {:ok, kept, Enum.map(changed ++ ended, &event("infrastructure.usage_warning", payload(&1), now))}
  end

  @doc """
  Ends the warnings of host `host_id`, recorded silent at `now`, and answers their events. Runs inside the transaction
  that records the silence.
  """
  @spec host_silent(String.t(), DateTime.t()) :: [TicketEvents.Event.t()]
  def host_silent(host_id, now),
    do: for(row <- UsageWarning.end_all(host_id, now), do: event("infrastructure.usage_warning", payload(row), now))

  @doc "Forgets the warnings of host `host_id`, which is deleted. Runs inside the transaction that deletes it."
  @spec host_deleted(String.t()) :: :ok
  def host_deleted(host_id), do: UsageWarning.erase_of(host_id)

  defp told_all?([], _now), do: true

  defp told_all?(dated, now),
    do: Enum.any?(dated, fn {_minute, began} -> DateTime.diff(now, began) <= @told_within_seconds end)

  defp payload(row) do
    for {key, value} <- Map.take(row, [:host_id, :vm, :warning, :process, :value, :since, :until]),
        value != nil,
        into: %{sentence: UsageWarning.sentence(row)},
        do: {key, value}
  end

  defp keep_diagnostics(host_id, diagnostics, now) do
    new =
      Enum.filter(diagnostics, fn one ->
        host_id |> UsageFiles.keep_diagnostic(one) |> log(host_id, one["vm"], "diagnostics") == {:ok, true}
      end)

    for {vm, kept} <- Enum.group_by(new, & &1["vm"]) do
      event =
        event(
          "infrastructure.vm_diagnostics_kept",
          %{host_id: host_id, vm: vm, names: Enum.map(kept, & &1["name"])},
          now
        )

      {:ok, _kept, _events} = Store.write(fn -> {:ok, :kept, [event]} end)
    end

    :ok
  end

  defp log({:error, reason} = failed, host_id, vm, what) do
    Logger.warning("vm_usage.not_kept host_id=#{host_id} vm=#{vm || "itself"} what=#{what} reason=#{reason}")
    failed
  end

  defp log(kept, _host_id, _vm, _what), do: kept

  defp event(type, payload, now) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, type, payload, at: now)
    event
  end

  @doc "The warnings of host `host_id` and its VMs that stand, as a person reads them."
  @spec warnings(String.t()) :: [map()]
  def warnings(host_id), do: Enum.map(Store.read(fn -> UsageWarning.open(host_id) end), &warning_view/1)

  defp warning_view(row),
    do:
      row
      |> Map.take([:vm, :warning, :process, :value, :since, :until])
      |> Map.put(:sentence, UsageWarning.sentence(row))

  @doc """
  What `host` and the VMs its Mac has now used in the last day, each on its own: what it was given, and of its `cpu` in cores
  and its `memory` in MB the last minute's average (`now`, nil when that is some minutes old), the highest with when, and the
  highest of each quarter of an hour (`points`). One with no line of the day is left out.
  """
  @spec last_day(Entity.record(), DateTime.t()) :: [map()]
  def last_day(host, now) do
    vms = for %{"name" => name} <- (Map.get(host, :last_report) || %{})["macos_vms"] || [], do: name

    Store.read(fn -> for vm <- [nil | vms], day <- day(host.id, vm, now), do: day end)
  end

  # In a list of its own; none when there is no line.
  defp day(host_id, vm, now) do
    case UsageHour.between(host_id, vm, DateTime.add(now, -1, :day), now) do
      [] ->
        []

      lines ->
        last = List.last(lines)
        points = points(lines, 15)
        used = &used(&1, lines, points, now)
        size = UsageHour.size(host_id, vm, last)
        [Map.merge(size, %{vm: vm, cpu: used.("cpu_cores"), memory: used.("memory_mb")})]
    end
  end

  defp used(key, lines, points, now) do
    last = List.last(lines)
    recent? = last["at"] >= now |> DateTime.add(-@told_within_seconds) |> DateTime.to_iso8601()
    highest = UsageMinute.highest(lines, key)

    %{
      now: if(recent?, do: last[key]["average"]),
      highest: highest["value"],
      highest_at: highest["at"],
      points: for(%{"at" => at, ^key => %{"highest" => value}} <- points, do: %{at: at, value: value})
    }
  end

  @doc """
  What `vm` of host `host_id` (nil: the host itself) used in the `hours` before `now`: its `points`, each a line of the minutes
  `point_minutes` says, the `highest` CPU and memory of them with when, what its runs and its GitHub jobs used, each kind and by
  how many went at once (`work_summary`, `UsageWorkItem.summarize/1`), its `warnings` of the last 30 days, newest first, and
  what its size should be (`advice`). `vms` are the VMs of the host there is a line of, the last read first.
  """
  @spec page(String.t(), String.t() | nil, pos_integer(), DateTime.t()) ::
          {:ok, map()} | {:error, {:unknown_host, String.t()}}
  def page(host_id, vm, hours, now) do
    Store.read(fn ->
      case Store.get(Host, host_id) do
        nil -> {:error, {:unknown_host, host_id}}
        host -> {:ok, page_of(host, vm, hours, now)}
      end
    end)
  end

  defp page_of(host, vm, hours, now) do
    rows = Store.where(UsageHour, :host_id, host.id)
    lines = host.id |> UsageHour.between(vm, DateTime.add(now, -hours, :hour), now) |> UsageWorkItem.share_runs()
    {_hours, point_minutes} = Enum.find(@point_minutes, fn {up_to, _minutes} -> hours <= up_to end)
    last = rows |> Enum.filter(&(&1.vm == vm)) |> Enum.max_by(& &1.hour, fn -> nil end)

    warnings =
      UsageWarning |> Store.where(:host_id, host.id) |> Enum.filter(&(&1.vm == vm)) |> Enum.sort_by(& &1.since, :desc)

    %{
      host_id: host.id,
      vm: vm,
      kind: last && last.kind,
      cores: last && last.cores,
      memory_mb: last && last.memory_mb,
      hours: hours,
      point_minutes: point_minutes,
      points: points(lines, point_minutes),
      highest: %{
        cpu_cores: UsageMinute.highest(lines, "cpu_cores"),
        memory_mb: UsageMinute.highest(lines, "memory_mb")
      },
      work_summary: UsageWorkItem.summarize(lines),
      other_most: if(lines == [], do: [], else: UsageMinute.merge_others(lines)),
      warnings: Enum.map(warnings, &warning_view/1),
      advice: if(last && (last.vm || Map.get(host, :kind) != "machine"), do: advice(rows, last)),
      readings_folder: if(last, do: UsageFiles.folder(host.id, vm)),
      vms: vms(rows)
    }
  end

  defp points(lines, minutes) do
    lines
    |> Enum.chunk_by(fn %{"at" => at} ->
      {:ok, at, _offset} = DateTime.from_iso8601(at)
      at |> DateTime.to_unix() |> div(minutes * 60)
    end)
    |> Enum.map(&UsageMinute.merge/1)
  end

  defp vms(rows) do
    rows
    |> Enum.filter(& &1.vm)
    |> Enum.group_by(& &1.vm)
    |> Enum.map(fn {name, rows} ->
      rows
      |> Enum.max_by(& &1.hour)
      |> then(&%{name: name, kind: &1.kind, last_at: List.last(UsageHour.lines(&1))["at"]})
    end)
    |> Enum.sort_by(& &1.last_at, :desc)
  end

  # What a VM of `last`'s kind on the host should have, by the 30 days its kind had the size it has now: the Mac gives
  # every ticket's VM one size, and every job VM one. nil until enough work was seen.
  defp advice(rows, last) do
    figures =
      for row <- rows,
          row.kind == last.kind,
          {row.cores, row.memory_mb} == {last.cores, last.memory_mb},
          do: row.figures

    [worked, swapped, full] = for key <- ~w(worked swapped full), do: figures |> Enum.map(& &1[key]) |> Enum.sum()

    if worked >= @advises_after_minutes do
      [cpu, memory] = for key <- ~w(cpu_cores memory_mb), do: highest_figure(figures, key)

      %{
        cores: last.cores,
        memory_mb: last.memory_mb,
        highest: %{cpu_cores: cpu, memory_mb: memory},
        minutes_with_work: worked,
        minutes_swapped: swapped,
        minutes_full: full,
        suggested_cores: suggested_cores(last.cores, full * 10 >= worked, cpu),
        suggested_memory_mb: suggested_memory_mb(last.memory_mb, swapped >= 5 and swapped * 50 >= worked, memory)
      }
    end
  end

  defp highest_figure(figures, key) do
    read = for %{"highest" => %{^key => %{} = highest}} <- figures, do: highest
    Enum.max_by(read, & &1["value"], fn -> nil end)
  end

  # Two more when it was full in a tenth of the minutes with work, else one over the highest.
  defp suggested_cores(given, true, _highest), do: given + 2
  defp suggested_cores(given, false, highest), do: fewer(given, highest && ceil(highest["value"]) + 1)

  # A half more when it swapped in 5 minutes or more and a fiftieth of the minutes with work, else a quarter over the
  # highest.
  defp suggested_memory_mb(given, true, _highest), do: whole_gb(given * 1.5)
  defp suggested_memory_mb(given, false, highest), do: fewer(given, highest && whole_gb(highest["value"] * 1.25))

  # Only less than it has: a VM that never filled what it was given needs no more.
  defp fewer(given, nil), do: given
  defp fewer(given, enough), do: min(given, enough)
  defp whole_gb(memory_mb), do: ceil(memory_mb / 1024) * 1024
end
