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
       `##[group]Run` line that opens a step, and its `Process completed with exit code` line that
       ends a failed one, trim what another step printed in those seconds;
    3. else `:error`: the step's lines cannot be told apart from the rest, and the caller says so
       instead of passing other steps' output off as the step's.

  `page/2` cuts what a reader is given out of those lines: all of them when they fit, else their end,
  or the lines from a given one on. It never starts at a line that reads like an error: the line that
  names the cause (`… was not published …: 403 Forbidden`) need not.
  """

  @failed_conclusions ~w(FAILURE TIMED_OUT CANCELLED STARTUP_FAILURE ACTION_REQUIRED)
  @line ~r/\A(?:([^\t]*)\t([^\t]*)\t)?\x{FEFF}?(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?Z ?(.*)\z/su
  @step_opening "##[group]Run "
  @step_failure_end "##[error]Process completed with exit code"
  @columns ~r/\A(?:[^\t]*\t[^\t]*\t)?\x{FEFF}?\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z ?/u
  @ansi ~r/\e\[[0-9;]*[A-Za-z]/
  @line_chars 1_000

  @typedoc "A step of a job, as the jobs API or `gh run view --json jobs` lists it."
  @type step :: %{
          name: String.t() | nil,
          number: integer() | nil,
          conclusion: String.t() | nil,
          started_at: String.t() | nil,
          completed_at: String.t() | nil
        }

  @typedoc """
  Lines `first_line` to `last_line` of the `total_lines` of a log, counted from 1 (0 for a log with no
  line), without `gh`'s columns, timestamps and colours; `truncated` when there are others.
  """
  @type page :: %{
          log: String.t(),
          first_line: non_neg_integer(),
          last_line: non_neg_integer(),
          total_lines: non_neg_integer(),
          truncated: boolean()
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
    lines = log |> lines() |> Enum.map(&parse/1) |> inherit(nil) |> of_job(job)

    with :error <- by_step_column(lines, Map.get(step, :name)) do
      by_time(lines, window(step))
    end
  end

  @doc "The lines of `log`, bytes that are no text replaced; none for an empty one."
  @spec lines(String.t()) :: [String.t()]
  def lines(log) when is_binary(log) do
    case log |> String.replace_invalid("?") |> String.trim_trailing() do
      "" -> []
      text -> String.split(text, "\n")
    end
  end

  @doc "`line` as the step printed it: without `gh`'s job and step columns, the timestamp and colours."
  @spec plain(String.t()) :: String.t()
  def plain(line), do: line |> String.replace(@columns, "") |> String.replace(@ansi, "") |> String.trim_trailing()

  @doc """
  The page of `lines` that holds at most `:max_lines` lines and `:max_chars` characters (one line is
  always given): their end, or the lines from `:from_line` on. Each line is `plain/1` and `clip/1`ped.
  """
  @spec page([String.t()], keyword()) :: page()
  def page(lines, opts) do
    {max_lines, max_chars} = {Keyword.fetch!(opts, :max_lines), Keyword.fetch!(opts, :max_chars)}
    total = length(lines)

    {first, shown} =
      case Keyword.get(opts, :from_line) do
        nil ->
          shown = lines |> Enum.take(-max_lines) |> Enum.reverse() |> fitting(max_chars) |> Enum.reverse()
          {total - length(shown) + 1, shown}

        from_line ->
          {from_line, lines |> Enum.drop(from_line - 1) |> Enum.take(max_lines) |> fitting(max_chars)}
      end

    {first, last} = if shown == [], do: {0, 0}, else: {first, first + length(shown) - 1}
    %{log: Enum.join(shown, "\n"), first_line: first, last_line: last, total_lines: total, truncated: length(shown) < total}
  end

  # The first of `lines`, as a reader is given them, that hold at most `max_chars` characters, and always the first.
  defp fitting(lines, max_chars) do
    lines
    |> Stream.map(&(&1 |> plain() |> clip()))
    |> Stream.transform(0, fn line, chars ->
      chars = chars + String.length(line) + 1
      if chars > max_chars and chars > String.length(line) + 1, do: {:halt, chars}, else: {[line], chars}
    end)
    |> Enum.to_list()
  end

  @doc "How many characters a log line keeps at most."
  @spec line_chars() :: pos_integer()
  def line_chars, do: @line_chars

  @doc "A log line, cut to `line_chars/0` characters."
  @spec clip(String.t()) :: String.t()
  def clip(line), do: if(String.length(line) > @line_chars, do: String.slice(line, 0, @line_chars - 1) <> "…", else: line)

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

  # In the step's last second, a `##[group]Run` line after its first opens the next step, and nothing
  # after the runner's line that ends a failed step is the step's.
  defp trim_end([first | rest], to) do
    lines = [first | Enum.take_while(rest, &(&1.second != to or not opening?(&1)))]

    case Enum.find_index(lines, &(&1.second == to and String.starts_with?(&1.content, @step_failure_end))) do
      nil -> lines
      index -> Enum.take(lines, index + 1)
    end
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
