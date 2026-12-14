defmodule SymphonyElixir.GitHub.StepLog do
  @moduledoc """
  A failed step's own lines, cut out of a job's log as `gh run view --log` or `--log-failed` prints
  it (`job<TAB>step<TAB>timestamp line`), or as the jobs API serves one job's log (`timestamp line`,
  no columns: its lines are placed by their times alone).

  `gh` names each line's step only when it can match the log to the job's steps. When it cannot, its
  step column reads `UNKNOWN STEP` (or names something else) and `--log-failed` prints the whole
  job, so the end of its output is whatever ran last: steps that run after a failure, an installer, a
  cleanup. The CI log tool (`SymphonyElixir.GitHub.CiLog`), `SymphonyElixir.GitHub.FailedLog` and
  the fix tickets of workflows on `main` (`SymphonyElixir.GitHub.FailedJobs`) read a failed step
  through `isolate/3`, which tries in order:

    1. `gh`'s step column, when it names the step;
    2. the lines' timestamps against the step's `started_at`..`completed_at` from the jobs API.
       GitHub's step times are to the second, so both boundary seconds count, and the runner's
       `##[group]Run` line that opens a step trims what another step printed in those seconds;
    3. else `:error`: the step's lines cannot be told apart from the rest, and the caller says so
       instead of passing other steps' output off as the step's.
  """

  @failed_conclusions ~w(FAILURE TIMED_OUT CANCELLED STARTUP_FAILURE ACTION_REQUIRED)
  @line ~r/\A(?:([^\t]*)\t([^\t]*)\t)?\x{FEFF}?(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?Z ?(.*)\z/su
  @step_opening "##[group]Run "

  @typedoc "A step of a job, as the jobs API or `gh run view --json jobs` lists it."
  @type step :: %{
          name: String.t() | nil,
          number: integer() | nil,
          conclusion: String.t() | nil,
          started_at: String.t() | nil,
          completed_at: String.t() | nil
        }

  @doc """
  The steps of a job's `steps` list, from the REST jobs API (`started_at`) or `gh`'s JSON
  (`startedAt`), with their conclusions upcased. Anything that is not a step is left out.
  """
  @spec steps(term()) :: [step()]
  def steps(steps) do
    for %{} = step <- List.wrap(steps) do
      %{
        name: step["name"],
        number: step["number"],
        conclusion: upcase(step["conclusion"]),
        started_at: step["started_at"] || step["startedAt"],
        completed_at: step["completed_at"] || step["completedAt"]
      }
    end
  end

  @doc "Whether a run's, job's or step's conclusion is a failure (`failure`, `timed_out`, `cancelled`, …)."
  @spec failed?(term()) :: boolean()
  def failed?(conclusion), do: is_binary(conclusion) and String.upcase(conclusion) in @failed_conclusions

  @doc "The steps of `steps` that failed, in order."
  @spec failed([map()]) :: [map()]
  def failed(steps), do: Enum.filter(List.wrap(steps), &failed?(Map.get(&1, :conclusion)))

  @doc """
  The lines of `log` that step `step` of job `job` printed, as `log` has them (with `gh`'s columns),
  or `:error` when they cannot be told apart from the other steps' lines. `job` nil reads `log` as
  one job's; a name keeps that job's lines of a run's log.
  """
  @spec isolate(String.t(), String.t() | nil, map()) :: {:ok, [String.t()]} | :error
  def isolate(log, job, step) when is_binary(log) and is_map(step) do
    lines = log |> String.replace_invalid("?") |> String.trim_trailing() |> String.split("\n") |> Enum.map(&parse/1) |> inherit(nil) |> of_job(job)

    with :error <- by_step_column(lines, Map.get(step, :name)) do
      by_time(lines, window(step))
    end
  end

  defp by_step_column(lines, name) when is_binary(name) do
    case for(%{step: ^name, raw: raw} <- lines, do: raw) do
      [] -> :error
      raw -> {:ok, raw}
    end
  end

  defp by_step_column(_lines, _name), do: :error

  defp by_time(_lines, nil), do: :error

  defp by_time(lines, {from, to}) do
    window = Enum.filter(lines, &(&1.second != nil and &1.second >= from and &1.second <= to))

    case window |> trim_start(from) |> trim_end(to) do
      [] -> :error
      kept -> {:ok, Enum.map(kept, & &1.raw)}
    end
  end

  # In the step's first second, a `##[group]Run` line opens it: what came before was another step's.
  defp trim_start(lines, from) do
    case lines |> Enum.with_index() |> Enum.filter(fn {line, _index} -> line.second == from and opening?(line) end) |> List.last() do
      {_line, index} -> Enum.drop(lines, index)
      nil -> lines
    end
  end

  # In the step's last second, a `##[group]Run` line after its first opens the next step.
  defp trim_end([first | rest], to) do
    [first | Enum.take_while(rest, &(&1.second != to or not opening?(&1)))]
  end

  defp trim_end([], _to), do: []

  defp opening?(line), do: String.starts_with?(line.content, @step_opening)

  defp window(step) do
    with from when is_integer(from) <- seconds(Map.get(step, :started_at)),
         to when is_integer(to) and to >= from <- seconds(Map.get(step, :completed_at)) do
      {from, to}
    else
      _unknown -> nil
    end
  end

  defp seconds(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, datetime, _offset} -> DateTime.to_unix(datetime)
      _invalid -> nil
    end
  end

  defp seconds(_at), do: nil

  defp parse(raw) do
    case Regex.run(@line, raw, capture: :all_but_first) do
      [job, step, at, content] -> %{raw: raw, job: job, step: step, second: seconds(at <> "Z"), content: content}
      nil -> %{raw: raw, job: nil, step: nil, second: nil, content: raw}
    end
  end

  # A line `gh` printed without its columns belongs with the line before it.
  defp inherit([], _previous), do: []

  defp inherit([%{job: nil} = line | rest], %{} = previous),
    do: [%{line | job: previous.job, step: previous.step, second: previous.second} | inherit(rest, previous)]

  defp inherit([%{job: nil} = line | rest], nil), do: [line | inherit(rest, nil)]
  defp inherit([line | rest], _previous), do: [line | inherit(rest, line)]

  # A run's log holds every failed job; one job's log, or a log whose only job is not named as the
  # caller names it, is read whole.
  defp of_job(lines, nil), do: lines

  defp of_job(lines, job) do
    case Enum.filter(lines, &(&1.job == job)) do
      [] -> if lines |> Enum.map(& &1.job) |> Enum.uniq() |> Enum.reject(&is_nil/1) |> length() <= 1, do: lines, else: []
      kept -> kept
    end
  end

  defp upcase(value) when is_binary(value), do: value |> String.trim() |> String.upcase()
  defp upcase(_value), do: nil
end
