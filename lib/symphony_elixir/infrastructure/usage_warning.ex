defmodule SymphonyElixir.Infrastructure.UsageWarning do
  @moduledoc """
  What of a VM's use a person should know (table `usage_warnings`), told by the lines of its minutes
  (`SymphonyElixir.Infrastructure.UsageMinute`), by fixed limits:

  | `warning` | It begins once |
  | --- | --- |
  | `other_busy` | everything that is neither the work nor serves it used over a core in each of 5 minutes; `process` is the one that used most |
  | `busy_without_work` | the VM used over a core in each of 5 minutes with no run, GitHub job or site at work |
  | `cpu_full` | the VM used 95% of its processor in each of 10 minutes |
  | `swapping` | the VM wrote memory to its swap in each of 5 minutes |

  Each limit is a minute's average, so a spike is none. A warning ends (`until`) once 5 minutes went by that were not so, or
  the VM is read no more; `value` is what the minutes it began by averaged, in cores, or for `swapping` in MB. It is a fact on
  the VM's page: nothing is stopped or changed by it. Those that ended are kept as long as the lines.

  A physical machine has none: its owner works on it.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  alias SymphonyElixir.Infrastructure.{Entity, Store, UsageHour, UsageMinute}

  @busy_cores 1.0
  @ends_after 5
  @minutes %{"other_busy" => 5, "busy_without_work" => 5, "cpu_full" => 10, "swapping" => 5}
  @names ~w(other_busy busy_without_work cpu_full swapping)

  @impl true
  def table, do: :symphony_infrastructure_usage_warnings

  @impl true
  def prefix, do: "usw"

  @impl true
  def fields, do: ~w(host_id vm kind warning process value since until)a

  @impl true
  def append_only?, do: false

  @doc "The warnings there are."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc """
  Begins and ends the warnings of the VM of `minute`, on host `host_id`, whose new line is `line`, and answers the rows that
  changed. Runs inside a transaction, once the line is kept.
  """
  @spec settle(String.t(), UsageMinute.t(), UsageMinute.line(), DateTime.t()) :: [Entity.record()]
  def settle(host_id, minute, line, now) do
    {:ok, at, _offset} = DateTime.from_iso8601(line["at"])
    longest = @minutes |> Map.values() |> Enum.max()
    lines = UsageHour.between(host_id, minute["vm"], DateTime.add(at, 1 - longest, :minute), at)
    open = Map.new(open(host_id, minute["vm"]), &{&1.warning, &1})

    Enum.flat_map(@names, fn name ->
      met? = &met?(name, &1, minute["cores"])
      row = open[name]
      last = lines_within(lines, at, if(row, do: @ends_after, else: @minutes[name]))

      cond do
        row && Enum.any?(last, met?) -> []
        row -> [close(row, last_met(lines, met?) || line, now)]
        length(last) == @minutes[name] and Enum.all?(last, met?) -> [open_warning(host_id, minute, name, last, now)]
        true -> []
      end
    end)
  end

  defp lines_within(lines, at, minutes) do
    from = at |> DateTime.add(1 - minutes, :minute) |> DateTime.to_iso8601()
    Enum.filter(lines, &(&1["at"] >= from))
  end

  defp last_met(lines, met?), do: lines |> Enum.filter(met?) |> List.last()

  defp met?("other_busy", line, _cores), do: over?(line["other"]["cpu_cores"], @busy_cores)

  # Whose use it was is known only where the processes were read: a site that serves is work no id says.
  defp met?("busy_without_work", line, _cores),
    do: line["other"] != nil and over?(line["cpu_cores"], @busy_cores) and not UsageMinute.working?(line)

  defp met?("cpu_full", line, cores), do: UsageMinute.full?(line, cores)
  defp met?("swapping", line, _cores), do: UsageMinute.swapping?(line)

  defp over?(span, limit), do: (average(span) || 0) > limit
  defp average(span), do: span["average"]

  defp open_warning(host_id, minute, name, lines, now) do
    whole = UsageMinute.merge(lines)

    process =
      with true <- name in ~w(other_busy busy_without_work),
           [most | _rest] <- whole["other_most"] || [],
           do: most["name"],
           else: (_none -> nil)

    [first | _rest] = lines

    row =
      Entity.new(
        __MODULE__,
        %{
          host_id: host_id,
          vm: minute["vm"],
          kind: minute["kind"],
          warning: name,
          process: process,
          value: value(name, whole),
          since: first["at"]
        },
        now
      )

    :ok = Store.insert(__MODULE__, row)
    oldest = now |> DateTime.add(-UsageHour.kept_days(), :day) |> DateTime.to_iso8601()
    :ok = Store.erase(__MODULE__, &(is_binary(&1.until) and &1.until < oldest))
    row
  end

  defp value("other_busy", whole), do: average(whole["other"]["cpu_cores"])
  defp value("swapping", whole), do: whole["swapped_out_mb"]
  defp value(_cpu, whole), do: average(whole["cpu_cores"])

  # Until the end of the last minute that was so.
  defp close(row, line, now) do
    {:ok, at, _offset} = DateTime.from_iso8601(line["at"])

    {:ok, row} =
      Store.update(__MODULE__, row.id, %{until: at |> DateTime.add(1, :minute) |> DateTime.to_iso8601()}, now)

    row
  end

  @doc """
  Ends the warnings of host `host_id`'s VMs that are read no more, and answers them: a VM that went, or is off. `now` is when
  a report came that held the last minute, so none of the VM's is still to come. Runs inside a transaction.
  """
  @spec end_unread(String.t(), DateTime.t()) :: [Entity.record()]
  def end_unread(host_id, now) do
    from = DateTime.add(now, -@ends_after, :minute)

    for row <- open(host_id),
        UsageHour.between(host_id, row.vm, from, now) == [],
        do: close(row, last_line(row, from), now)
  end

  @doc """
  Ends every warning of host `host_id` and its VMs, and answers them: the host reports no more (it is silent, or off), so
  no minute comes that would end one. Each ends with the last minute kept. Runs inside a transaction.
  """
  @spec end_all(String.t(), DateTime.t()) :: [Entity.record()]
  def end_all(host_id, now), do: for(row <- open(host_id), do: close(row, last_line(row, now), now))

  @doc "Erases the warnings of host `host_id`, which is deleted. Runs inside a transaction."
  @spec erase_of(String.t()) :: :ok
  def erase_of(host_id), do: Store.erase(__MODULE__, &(&1.host_id == host_id))

  # A warning begins with a line, so there is one, unless it was kept too long ago.
  defp last_line(row, until) do
    {:ok, since, _offset} = DateTime.from_iso8601(row.since)
    row.host_id |> UsageHour.between(row.vm, since, until) |> List.last() || %{"at" => row.since}
  end

  @doc "The warnings of host `host_id` and its VMs that stand, oldest first. Runs inside a transaction."
  @spec open(String.t()) :: [Entity.record()]
  def open(host_id), do: __MODULE__ |> Store.where(:host_id, host_id) |> Enum.filter(&(&1.until == nil))

  defp open(host_id, vm), do: host_id |> open() |> Enum.filter(&(&1.vm == vm))

  @doc "The sentence a person reads of a warning: `1.4 cores used beside the work, most by mds_stores`."
  @spec sentence(Entity.record()) :: String.t()
  def sentence(%{warning: "other_busy"} = row), do: "#{cores(row)} used beside the work" <> most_by(row)
  def sentence(%{warning: "busy_without_work"} = row), do: "#{cores(row)} used with no work running" <> most_by(row)
  def sentence(%{warning: "cpu_full"}), do: "Processor full for 10 minutes or more"
  def sentence(%{warning: "swapping"}), do: "Out of memory: it writes to its swap"

  defp most_by(%{process: nil}), do: ""
  defp most_by(%{process: process}), do: ", most by " <> process

  defp cores(%{value: value}), do: "#{:erlang.float_to_binary(value * 1.0, decimals: 1)} cores"
end
