defmodule SymphonyElixir.GitHub.FailedJobs do
  @moduledoc """
  What one attempt of a failed workflow run says about its failure, read from GitHub's jobs API: the
  jobs that caused it, and for each the failed step, its own lines, the tests they name as failed
  and the command that runs those tests again. The fix ticket of a workflow on `main`
  (`SymphonyElixir.MainWorkflows`) quotes it.

  A job that failed only because another job of the run failed is not a cause (`causes/1`): a gate
  that sums up the others' results (`needs:` them, `if: always()`) starts once the jobs it waits
  for are done, so a failed job that started at or after another failed job completed is left out.
  Jobs whose times GitHub does not give are all causes.

  Each cause job's log is read whole (`SymphonyElixir.GitHub.PullRequest.job_log/3`), and its
  failed step's lines are cut out of it by their times (`SymphonyElixir.GitHub.StepLog.isolate/3`).
  When they cannot be, the job's lines up to its first `##[error]` line stand in, and the evidence
  says so (`isolated: false`). The lines are read by the test runners' own readers, the first that
  finds a result: ExUnit's (`SymphonyElixir.TestRunner.ExUnit.parse/1`), `go test -json`'s
  (`SymphonyElixir.TestRunner.GoTest.parse/1`) and `xcodebuild test`'s
  (`SymphonyElixir.TestRunner.XcodeOutput`). A step that names no failed test (a compile error, a
  lint) gives the end of its lines and their first error line instead.
  """

  alias SymphonyElixir.GitHub.{FailedLog, PullRequest, StepLog}
  alias SymphonyElixir.TestRunner.{ExUnit, GoTest, XcodeOutput}

  @log_lines 60
  @max_jobs 4
  @failed_conclusions ["FAILURE", "TIMED_OUT"]
  @columns ~r/^(?:[^\t\n]*\t[^\t\n]*\t)?\x{FEFF}?\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z ?/mu
  @error_marker "##[error]"
  @ansi ~r/\e\[[0-9;]*[A-Za-z]/
  @go_test ~r/\A(.+)\.(Test\w*)\z/

  @typedoc "One failed test, as the test runners' readers give it, and the tool that ran it."
  @type test :: %{test: String.t(), location: String.t() | nil, lines: [String.t()]}

  @typedoc """
  What a cause job's log says: the job (`job`, its page `url`), the failed `step` and the page's
  anchor on it (`step_url`), whether the step's own lines were told apart (`isolated`), the `tool`
  whose reader found the failed `tests` and the `counts`, the commands that run them again
  (`reproduce`), and, when no test is named, the end of the lines (`excerpt`) and their first error
  line (`error`).
  """
  @type evidence :: %{
          job: String.t() | nil,
          url: String.t() | nil,
          step: StepLog.step() | nil,
          step_url: String.t() | nil,
          isolated: boolean(),
          tool: :exunit | :go | :xcode | nil,
          tests: [test()],
          counts: map() | nil,
          reproduce: [String.t()],
          excerpt: String.t() | nil,
          error: String.t() | nil
        }

  @doc """
  The failed jobs of `jobs` (`failure`, `timed_out`) that no other failed job held up, in order, as
  the moduledoc says.
  """
  @spec causes([map()]) :: [map()]
  def causes(jobs) when is_list(jobs) do
    failed = Enum.filter(jobs, &(Map.get(&1, :conclusion) in @failed_conclusions))
    Enum.reject(failed, fn job -> Enum.any?(failed, &(&1 != job and held_up?(job, &1))) end)
  end

  # Whether `job` started at or after `other` completed: it waited for it.
  defp held_up?(job, other) do
    with %DateTime{} = started <- time(Map.get(job, :started_at)),
         %DateTime{} = completed <- time(Map.get(other, :completed_at)) do
      DateTime.compare(started, completed) != :lt
    else
      _unknown -> false
    end
  end

  defp time(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, datetime, _offset} -> datetime
      _invalid -> nil
    end
  end

  defp time(_at), do: nil

  @doc """
  The evidence of each cause job of `jobs` (`causes/1`, at most #{@max_jobs}), its log read from
  `repo`. A job whose log cannot be read is left out. `opts` go to `gh`.
  """
  @spec read(String.t(), [map()], keyword()) :: [evidence()]
  def read(repo, jobs, opts) when is_binary(repo) and is_list(jobs) do
    for %{id: id} = job when is_binary(id) <- jobs |> causes() |> Enum.take(@max_jobs),
        {:ok, log} <- [PullRequest.job_log(repo, id, opts)],
        do: evidence(job, log)
  end

  @doc "The evidence of `job` (a job of `SymphonyElixir.GitHub.PullRequest.attempt_jobs/4`) in its whole `log`."
  @spec evidence(map(), String.t()) :: evidence()
  def evidence(job, log) when is_map(job) and is_binary(log) do
    step = job |> Map.get(:steps, []) |> StepLog.failed() |> List.first()
    {isolated?, lines} = step_lines(log, step)
    text = lines |> Enum.map_join("\n", &String.replace(&1, @columns, "")) |> String.replace(@ansi, "")
    url = Map.get(job, :url)

    base = %{
      job: Map.get(job, :name),
      url: url,
      step: step,
      step_url: step_url(url, step),
      isolated: isolated?,
      tool: nil,
      tests: [],
      counts: nil,
      reproduce: [],
      excerpt: nil,
      error: nil
    }

    case tests(text) do
      {tool, counts, [_ | _] = tests} ->
        %{base | tool: tool, counts: counts, tests: tests, reproduce: reproduce(tool, tests)}

      _none ->
        excerpt = FailedLog.excerpt(text, @log_lines)
        %{base | excerpt: excerpt, error: excerpt |> FailedLog.first_error() |> blank_to_nil()}
    end
  end

  defp step_lines(log, %{} = step) do
    case StepLog.isolate(log, nil, step) do
      {:ok, lines} -> {true, lines}
      :error -> {false, up_to_first_error(log)}
    end
  end

  defp step_lines(log, nil), do: {false, up_to_first_error(log)}

  defp up_to_first_error(log) do
    lines = log |> String.replace_invalid("?") |> String.trim_trailing() |> String.split("\n")

    case Enum.find_index(lines, &String.contains?(&1, @error_marker)) do
      nil -> lines
      index -> Enum.take(lines, index + 1)
    end
  end

  # The job page's anchor on the step: GitHub opens the step's log at its first line.
  defp step_url(url, %{number: number}) when is_binary(url) and is_integer(number), do: "#{url}#step:#{number}:1"
  defp step_url(url, _step), do: url

  # The first reader that names a failed test: its tool, counts and failures.
  defp tests(text) do
    Enum.find_value([&exunit/1, &go/1, &xcode/1], fn read -> read.(text) end)
  end

  defp exunit(text) do
    case ExUnit.parse(text) do
      {_counts, [], _duration} -> nil
      {counts, failures, _duration} -> {:exunit, counts, failures}
    end
  end

  defp go(text) do
    case GoTest.parse(text) do
      {counts, [_ | _] = failures, _duration} -> {:go, counts, failures}
      _none -> nil
    end
  end

  defp xcode(text) do
    case XcodeOutput.failing_tests(text) do
      nil ->
        nil

      failing ->
        messages = XcodeOutput.messages(text)
        %{passed: passed, skipped: skipped} = XcodeOutput.results(text)
        counts = %{passed: length(passed), failed: length(failing), skipped: length(skipped), excluded: 0}
        {:xcode, counts, for(test <- failing, do: %{test: test, location: nil, lines: List.wrap(messages[test])})}
    end
  end

  # The commands that run the failed tests again, each once.
  defp reproduce(:exunit, tests) do
    for %{location: location} when is_binary(location) <- tests, uniq: true, do: "mix test #{location}"
  end

  defp reproduce(:go, tests) do
    for %{test: test} <- tests, [package, name] <- [Regex.run(@go_test, test, capture: :all_but_first)], uniq: true, do: "go test -run '^#{name}$' #{package}"
  end

  # `xcodebuild`'s `-only-testing:` needs the test target, which its output does not name.
  defp reproduce(:xcode, _tests), do: []

  @doc """
  The name a failed test goes by in a title: ExUnit's without its leading `test ` (`TP-1560: … (Module)`),
  another tool's as its reader gives it.
  """
  @spec test_name(String.t()) :: String.t()
  def test_name("test " <> name), do: name
  def test_name(name) when is_binary(name), do: name

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
