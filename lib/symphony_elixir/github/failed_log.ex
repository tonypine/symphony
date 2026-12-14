defmodule SymphonyElixir.GitHub.FailedLog do
  @moduledoc """
  The failed log of a red head's workflow runs, cut down for a CI Fix run's prompt: the last lines
  of each run's `gh run view --log-failed`, starting at the first line that reads like an error, and
  that first error line alone, which the red backstop's fix ticket quotes as evidence.

  `gh run view --log-failed` starts each line with the job, the step and a timestamp, tab separated.
  The first error line drops them: the timestamp changes every run, and the line is the failure
  signature the same-failure streak compares between runs.

  With `isolate_steps: true`, each run's jobs are read too (`run_steps/2`) and the excerpt is cut
  from the failed steps' own lines (`SymphonyElixir.GitHub.StepLog`): when `gh` cannot match a log
  to its steps it prints the whole job, whose end is the steps that ran after the failure. When the
  failed steps' lines cannot be told apart, the excerpt says so and names them, and there is no
  first error line rather than another step's.
  """

  alias SymphonyElixir.GitHub.{PullRequest, StepLog}

  @no_run_id "No GitHub Actions run id was available for the failed check."
  @error_line ~r/(error|failed|failure|exception|stacktrace|traceback|panic)/i
  @failed_test [~r/\A\d+\) (test .+ \([\w.]+\))\z/, ~r/\ATest Case '(.+)' failed/, ~r/\AFAILED (\S+)/]
  @gh_prefix ~r/\A\s*(?:[^\t]*\t[^\t]*\t)?\x{FEFF}?\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z ?/u

  @typedoc "The excerpt for the prompt and the first error line in it."
  @type log :: %{excerpt: String.t(), error: String.t()}

  @doc """
  The excerpt of the failed logs of `run_ids`, at most `line_limit` lines each, with the first error
  line found. One run gives its excerpt alone; several are each headed by their run id. No run id
  gives a line saying so. `opts[:github]` replaces `SymphonyElixir.GitHub.PullRequest`;
  `opts[:isolate_steps]` cuts each excerpt from the failed steps' own lines, as the moduledoc says;
  the other `opts` go to `gh`.
  """
  @spec read([String.t()], pos_integer(), keyword()) :: {:ok, log()} | {:error, term()}
  def read(run_ids, line_limit, opts \\ []) when is_list(run_ids) do
    github = Keyword.get(opts, :github, PullRequest)
    isolate? = Keyword.get(opts, :isolate_steps, false)
    gh_opts = Keyword.drop(opts, [:github, :isolate_steps])

    run_ids
    |> Enum.reduce_while({:ok, []}, fn run_id, {:ok, logs} ->
      case github.fetch_failed_log(run_id, gh_opts) do
        {:ok, log} -> {:cont, {:ok, [run_excerpt(github, run_id, log, line_limit, isolate?, gh_opts) | logs]}}
        {:error, reason} -> {:halt, {:error, {:failed_log_unavailable, run_id, reason}}}
      end
    end)
    |> case do
      {:ok, []} -> {:ok, %{excerpt: @no_run_id, error: @no_run_id}}
      {:ok, logs} -> {:ok, joined(Enum.reverse(logs))}
      {:error, reason} -> {:error, reason}
    end
  end

  # A run's excerpt, and the error line to quote in place of its first one: "" when its failed
  # steps' lines could not be told apart, so no other step's line is quoted as theirs.
  defp run_excerpt(github, run_id, log, line_limit, true, gh_opts) do
    with {:ok, jobs} <- github.run_steps(run_id, gh_opts),
         [_ | _] = failed <- for(job <- jobs, step <- StepLog.failed(job.steps), do: {job.name, step}) do
      {excerpt, error} = isolated_excerpt(Enum.map(failed, fn {job, step} -> {job, step, StepLog.isolate(log, job, step)} end), line_limit)
      {run_id, excerpt, error}
    else
      _unknown -> run_excerpt(github, run_id, log, line_limit, false, gh_opts)
    end
  end

  defp run_excerpt(_github, run_id, log, line_limit, false, _gh_opts), do: {run_id, excerpt(log, line_limit), nil}

  defp isolated_excerpt(isolated, line_limit) do
    case for({job, step, :error} <- isolated, do: "“#{step.name}” (job “#{job}”)") do
      [] -> {isolated |> Enum.flat_map(fn {_job, _step, {:ok, lines}} -> lines end) |> Enum.join("\n") |> excerpt(line_limit), nil}
      unseparated -> {unseparated_notice(unseparated), ""}
    end
  end

  defp unseparated_notice(steps) do
    "The lines of the failed step #{Enum.join(steps, ", ")} could not be separated from the job's log: GitHub's log names " <>
      "no step for them and the step's times do not place them, so no line of it is quoted here."
  end

  defp joined([{_run_id, excerpt, error}]), do: %{excerpt: excerpt, error: error || first_error(excerpt)}

  defp joined([{_run_id, first, first_override} | _rest] = logs) do
    %{
      excerpt: Enum.map_join(logs, "\n\n", fn {run_id, excerpt, _error} -> "Run #{run_id} failed log:\n#{excerpt}" end),
      error: Enum.find_value(logs, &isolated_error/1) || first_override || first_error(first)
    }
  end

  defp isolated_error({_run_id, excerpt, nil}), do: error_line(excerpt)
  defp isolated_error(_unseparated), do: nil

  @doc """
  The tests job `job` reports failed in `log`, a `gh run view --log-failed` output, once each in
  order: ExUnit's `1) test … (Module)` headers, XCTest's failed test cases and pytest's `FAILED`
  lines. None when the job names no failing test (a compile error, a lint) or isn't in the log.
  """
  @spec failed_tests(term(), String.t()) :: [String.t()]
  def failed_tests(log, job) when is_binary(log) and is_binary(job) do
    log
    |> sanitize_utf8()
    |> String.split("\n")
    |> Enum.filter(&String.starts_with?(&1, job <> "\t"))
    |> Enum.flat_map(fn line -> Enum.find_value(@failed_test, [], &Regex.run(&1, content(line), capture: :all_but_first)) end)
    |> Enum.uniq()
  end

  def failed_tests(_log, _job), do: []

  @doc "The last `line_limit` lines of `log`, from the first one that reads like an error."
  @spec excerpt(term(), pos_integer()) :: String.t()
  def excerpt(log, line_limit) when is_binary(log) and is_integer(line_limit) and line_limit > 0 do
    log
    |> sanitize_utf8()
    |> String.split("\n")
    |> Enum.take(-line_limit)
    |> prefer_error_start()
    |> Enum.join("\n")
  end

  def excerpt(_log, _line_limit), do: ""

  @doc """
  The first line of `excerpt` that reads like an error, trimmed and without `gh`'s job, step and
  timestamp columns; else its first line.
  """
  @spec first_error(String.t()) :: String.t()
  def first_error(excerpt) when is_binary(excerpt), do: error_line(excerpt) || excerpt |> lines() |> List.first("")

  @doc """
  The first line of `excerpt` that reads like an error, trimmed and without `gh`'s job, step and
  timestamp columns; nil when none does.
  """
  @spec error_line(String.t()) :: String.t() | nil
  def error_line(excerpt) when is_binary(excerpt), do: excerpt |> lines() |> Enum.find(&String.match?(&1, @error_line))

  defp lines(excerpt), do: excerpt |> String.split("\n") |> Enum.map(&content/1) |> Enum.reject(&(&1 == ""))

  defp error?(line), do: String.match?(content(line), @error_line)

  # The line without `gh`'s job, step and timestamp columns, trimmed.
  defp content(line), do: line |> String.replace(@gh_prefix, "") |> String.trim()

  defp sanitize_utf8(binary) do
    if String.valid?(binary), do: binary, else: replace_invalid_bytes(binary, <<>>)
  end

  defp replace_invalid_bytes(<<>>, acc), do: acc
  defp replace_invalid_bytes(<<char::utf8, rest::binary>>, acc), do: replace_invalid_bytes(rest, <<acc::binary, char::utf8>>)
  defp replace_invalid_bytes(<<_byte, rest::binary>>, acc), do: replace_invalid_bytes(rest, <<acc::binary, ??::utf8>>)

  defp prefer_error_start(lines) do
    case Enum.find_index(lines, &error?/1) do
      nil -> lines
      index -> Enum.drop(lines, index)
    end
  end
end
