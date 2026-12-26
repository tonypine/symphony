defmodule SymphonyElixir.Infrastructure.UsageWorkItem do
  @moduledoc """
  What each work item at work on a VM used, beside the one sum of `work` a minute has
  (`SymphonyElixir.Infrastructure.UsageMinute`): a run, its own services with it (`kind` `run`), or a GitHub job (`github_job`),
  by the id `work_ids` has.

  Each reading of a VM's processes names its items (`work_items`, `read/1`), read from the same counters at the same moment as
  `work`, so they add up to it but for what is neither: a site, or a sandbox kept with no run going in it. A reading with no
  `work_items` tells none apart (an agent from before them, or several GitHub jobs in one VM of a Mac): it counts for nothing here,
  and is not one with nothing at work.

  A line has each item's average and highest in the readings it was in (`readings`, some 12 a minute), so one that began or
  ended within the minute has its own use, not a share of the minute's; and the most that went at once in one reading
  (`most_at_once`). A run's item says its ticket and kind too (`put_runs/2`). `summarize/1` is what a VM's size, a run's
  memory and how many go at once are chosen by.
  """

  alias SymphonyElixir.Infrastructure.UsageMinute
  alias SymphonyElixir.RunStore

  @kinds ~w(run github_job)
  @max_items 50
  # As UsageMinute bounds what a report says.
  @max_figure 1_000_000_000
  @run_fields ~w(repo_key issue_identifier run_kind)

  @typedoc "What an item used, with string keys: `id`, `kind`, `cpu_cores` and `memory_mb`; in a line, each an average and a highest, with `readings` and what `put_runs/2` adds."
  @type t :: %{String.t() => term()}

  @typedoc "A run's ticket and kind, with the string keys `repo_key`, `issue_identifier` and `run_kind`; what is not known is left out."
  @type run :: %{String.t() => String.t()}

  @typedoc "Of a figure of several items: the typical, the one 95 of 100 are under or at, and the highest. Each is one item's own."
  @type spread :: %{median: number(), percentile_95: number(), highest: number()}

  @typedoc "What the items of one kind used: how many there were, the most memory each held, and the processor each used on average."
  @type kind_summary :: %{
          count: non_neg_integer(),
          peak_memory_mb: spread() | nil,
          average_cpu_cores: spread() | nil
        }

  @typedoc "What the whole VM used in the `minutes` that many `runs` and `github_jobs` were the most at once in."
  @type at_once :: %{
          runs: non_neg_integer(),
          github_jobs: non_neg_integer(),
          minutes: pos_integer(),
          cpu_cores: %{String.t() => number()} | nil,
          memory_mb: %{String.t() => number()} | nil
        }

  @typedoc "`summarize/1`: `minutes` are those whose items were told apart."
  @type summary :: %{
          minutes: non_neg_integer(),
          runs: kind_summary(),
          github_jobs: kind_summary(),
          at_once: [at_once()]
        }

  @doc "The items a report's reading of the processes names: none left when it is empty, and nil when it tells none apart."
  @spec read(term()) :: [t()] | nil
  def read(listed) when is_list(listed) do
    for %{"id" => id, "kind" => kind, "cpu_cores" => cpu_cores, "memory_mb" => memory_mb} <- Enum.take(listed, @max_items),
        UsageMinute.work_id?(id) and kind in @kinds and figure?(cpu_cores) and figure?(memory_mb),
        do: %{"id" => id, "kind" => kind, "cpu_cores" => cpu_cores, "memory_mb" => memory_mb}
  end

  def read(_none), do: nil

  defp figure?(value), do: is_number(value) and value >= 0 and value <= @max_figure

  @doc "What a line says of the items in a minute's readings of the `processes`; nothing when none tells them apart."
  @spec line([map()]) :: map()
  def line(processes) do
    case for(%{"work_items" => items} <- processes, do: items) do
      [] -> %{}
      readings -> %{"work_items" => readings |> Enum.concat() |> by_id(&item_line/1), "most_at_once" => readings |> Enum.map(&count/1) |> most()}
    end
  end

  defp item_line([%{"id" => id, "kind" => kind} | _more] = read) do
    span = fn key ->
      values = Enum.map(read, & &1[key])
      %{"average" => rounded(Enum.sum(values) / length(values)), "highest" => Enum.max(values)}
    end

    %{"id" => id, "kind" => kind, "readings" => length(read), "cpu_cores" => span.("cpu_cores"), "memory_mb" => span.("memory_mb")}
  end

  @doc "What one line of `lines` says of their items: the averages by the readings, the highest of the highest."
  @spec merge([UsageMinute.line()]) :: map()
  def merge(lines) do
    case told_apart(lines) do
      [] -> %{}
      told -> %{"work_items" => merge_items(told), "most_at_once" => told |> Enum.map(& &1["most_at_once"]) |> most()}
    end
  end

  defp merge_items(lines), do: lines |> Enum.flat_map(& &1["work_items"]) |> by_id(&merge_item/1)

  defp merge_item([item]), do: item

  defp merge_item(items) do
    readings = items |> Enum.map(& &1["readings"]) |> Enum.sum()

    span = fn key ->
      total = items |> Enum.map(&(&1["readings"] * &1[key]["average"])) |> Enum.sum()
      %{"average" => rounded(total / readings), "highest" => items |> Enum.map(& &1[key]["highest"]) |> Enum.max()}
    end

    # A run whose ticket one line says and another does not has it.
    items
    |> Enum.reduce(&Map.merge/2)
    |> Map.merge(%{"readings" => readings, "cpu_cores" => span.("cpu_cores"), "memory_mb" => span.("memory_mb")})
  end

  defp told_apart(lines), do: Enum.filter(lines, &is_map_key(&1, "work_items"))
  defp by_id(items, fun), do: items |> Enum.group_by(& &1["id"]) |> Enum.sort() |> Enum.map(fn {_id, same} -> fun.(same) end)

  defp count(items) do
    runs = Enum.count(items, &(&1["kind"] == "run"))
    %{"runs" => runs, "github_jobs" => length(items) - runs}
  end

  defp most(counts), do: Enum.max_by(counts, &(&1["runs"] + &1["github_jobs"]))

  @doc """
  The ticket and kind of each run in `minutes`, by its id, from the spec Symphony keeps of a run until it finished: a run whose
  only minutes come after that has none.
  """
  @spec runs_of([UsageMinute.t()]) :: %{String.t() => run()}
  def runs_of(minutes) do
    ids = for %{"processes" => processes} <- minutes, %{"work_items" => items} <- processes, %{"kind" => "run", "id" => id} <- items, do: id
    for id <- Enum.uniq(ids), %{ticket: ticket} = spec <- [RunStore.get_run_spec(id)], into: %{}, do: {id, run(ticket, spec)}
  end

  defp run(ticket, spec) do
    said = %{"repo_key" => ticket[:repo_key], "issue_identifier" => ticket[:identifier], "run_kind" => spec[:kind] && to_string(spec[:kind])}
    Map.reject(said, fn {_field, value} -> is_nil(value) end)
  end

  @doc "`line` with what `runs` (`runs_of/1`) says on each run's item."
  @spec put_runs(UsageMinute.line(), %{String.t() => run()}) :: UsageMinute.line()
  def put_runs(%{"work_items" => items} = line, runs), do: %{line | "work_items" => Enum.map(items, &Map.merge(&1, Map.get(runs, &1["id"], %{})))}
  def put_runs(line, _runs), do: line

  @doc "`lines` with a run's ticket and kind on each of its items, once one of them says it."
  @spec share_runs([UsageMinute.line()]) :: [UsageMinute.line()]
  def share_runs(lines) do
    runs = for line <- told_apart(lines), %{"run_kind" => _kind, "id" => id} = item <- line["work_items"], into: %{}, do: {id, Map.take(item, @run_fields)}
    Enum.map(lines, &put_runs(&1, runs))
  end

  @doc """
  What the runs and the GitHub jobs of `lines`, a minute each, used: for each kind the spread of the most memory an item held
  and of the processor it used on average, and what the whole VM used by how many went at once, none among them.
  """
  @spec summarize([UsageMinute.line()]) :: summary()
  def summarize(lines) do
    told = told_apart(lines)
    kinds = told |> merge_items() |> Enum.group_by(& &1["kind"])

    %{
      minutes: length(told),
      runs: summarize_kind(kinds["run"] || []),
      github_jobs: summarize_kind(kinds["github_job"] || []),
      at_once: told |> Enum.group_by(& &1["most_at_once"]) |> Enum.map(&summarize_at_once/1) |> Enum.sort_by(&{&1.runs + &1.github_jobs, &1.runs})
    }
  end

  defp summarize_kind(items) do
    %{
      count: length(items),
      peak_memory_mb: items |> Enum.map(& &1["memory_mb"]["highest"]) |> spread(),
      average_cpu_cores: items |> Enum.map(& &1["cpu_cores"]["average"]) |> spread()
    }
  end

  defp summarize_at_once({%{"runs" => runs, "github_jobs" => github_jobs}, lines}) do
    whole = UsageMinute.merge(lines)
    %{runs: runs, github_jobs: github_jobs, minutes: length(lines), cpu_cores: whole["cpu_cores"], memory_mb: whole["memory_mb"]}
  end

  defp spread([]), do: nil

  # By the nearest rank: of a few items the 95th percentile is the highest.
  defp spread(values) do
    sorted = Enum.sort(values)
    at = fn percent -> Enum.at(sorted, ceil(length(sorted) * percent / 100) - 1) end
    %{median: at.(50), percentile_95: at.(95), highest: List.last(sorted)}
  end

  defp rounded(value), do: Float.round(value * 1.0, 2)
end
