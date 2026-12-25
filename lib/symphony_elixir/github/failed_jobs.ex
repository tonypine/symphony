defmodule SymphonyElixir.GitHub.FailedJobs do
  @moduledoc """
  What one attempt of a failed workflow run says about its failure, read from GitHub's jobs API: the
  jobs that caused it, and for each the failed step, its own lines, the tests they name as failed
  and the command that runs those tests again. The fix ticket of a workflow on `main`
  (`SymphonyElixir.MainWorkflows`) quotes it.

  The causes come first (`causes/1`): a failed job that started at or after another failed job
  completed waited for it. Timing alone does not drop such a later job: it is kept when its own
  failed step names a failed test or prints an error line of its own, and left out only when it
  adds no evidence of its own, as a gate that sums up the others' results (`needs:` them,
  `if: always()`) does. Jobs whose times GitHub does not give are all causes.

  A job that failed for its runner (`runner_failure` on it, in words:
  `SymphonyElixir.GitHubRunners.JobFailures.put_reasons/2` puts it there) is no cause and is never read, and a job that waited
  for it is judged as one that waited for a cause.

  Each failed job's log is read whole (`SymphonyElixir.GitHub.PullRequest.job_log/3`), and its
  failed step's lines are cut out of it by their times (`SymphonyElixir.GitHub.StepLog.isolate/2`).
  When they cannot be, the job's lines up to its first `##[error]` line stand in, and the evidence
  says so (`isolated: false`). The lines are read by the test runners' own readers, the first that
  finds a result: ExUnit's (`SymphonyElixir.TestRunner.ExUnit.parse/1`), `go test -json`'s
  (`SymphonyElixir.TestRunner.GoTest.parse/1`) and `xcodebuild test`'s
  (`SymphonyElixir.TestRunner.XcodeOutput`). A step that names no failed test (a compile error, a
  lint) gives its lines instead, the last 60 of them (`SymphonyElixir.GitHub.StepLog.page/2`, the cut
  `github_ci_log` makes too), and the first that reads like an error, when one does.

  The command that runs a failed test again is `mix test <file:line>` for ExUnit and
  `go test -run '^<Test>$' <package>` for Go. For an XCUITest test it is the line `run_e2e_tests`
  runs (`SymphonyElixir.AgentTools.RunEndToEndTests.only_testing_line/3`): the `e2e.run` line of
  the manifest's scenario whose XCUITest suite's `-scheme` is the test's target, with
  `-only-testing:<Target>/<Class>/<test>`, from the scenario's `dir`. When no scenario's suite has
  that target, the evidence says so instead of a command.
  """

  alias SymphonyElixir.AgentTools.RunEndToEndTests
  alias SymphonyElixir.GitHub.{CiRefusal, FailedLog, PullRequest, StepLog}
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Scenario
  alias SymphonyElixir.TestRunner.{ExUnit, GoTest, XcodeOutput}

  # What a ticket quotes of one step's log: enough to hold the lines before the exit line that name the cause.
  @excerpt_lines 60
  @excerpt_chars 12_000
  @max_jobs 4
  @failed_conclusions ["FAILURE", "TIMED_OUT"]
  @error_marker "##[error]"
  @exit_line "Process completed with exit code"
  # A package manager's word that the script it ran failed: like the runner's exit line, it names no cause.
  @script_exit_line ~r/\bCommand failed with exit code \d+/
  @go_test ~r/\A(.+)\.(Test\w*)\z/

  @typedoc "One failed test, as the test runners' readers give it, and the tool that ran it."
  @type test :: %{
          required(:test) => String.t(),
          required(:location) => String.t() | nil,
          required(:lines) => [String.t()],
          optional(:target) => String.t() | nil
        }

  @typedoc """
  What a cause job's log says: the job (`job`, its `job_id`, its page `url`), the failed `step` and the page's
  anchor on it (`step_url`), whether the step's own lines were told apart (`isolated`), the `tool`
  whose reader found the failed `tests` and the `counts`, the commands that run them again
  (`reproduce`) and why a test has none (`unreproducible`), and, when no test is named, the end of
  the lines (`excerpt`), how many there are in all (`total_lines`) when it leaves some out, and the
  first that reads like an error (`error`), never one that only says the script failed. `own_evidence` says whether the step
  gave a failed test or an error line of its own (see `read/3`). `unread` says, in GitHub's words, why
  the job's log could not be read, and then nothing is known of what it says.
  """
  @type evidence :: %{
          job: String.t() | nil,
          job_id: String.t() | nil,
          url: String.t() | nil,
          step: StepLog.step() | nil,
          step_url: String.t() | nil,
          isolated: boolean(),
          tool: :exunit | :go | :xcode | nil,
          tests: [test()],
          counts: map() | nil,
          reproduce: [String.t()],
          unreproducible: [String.t()],
          excerpt: String.t() | nil,
          total_lines: pos_integer() | nil,
          error: String.t() | nil,
          own_evidence: boolean(),
          unread: String.t() | nil
        }

  @doc """
  The failed jobs of `jobs` (`failure`, `timed_out`) that no other failed job held up, in order, as
  the moduledoc says.
  """
  @spec causes([map()]) :: [map()]
  def causes(jobs) when is_list(jobs) do
    failed = Enum.filter(jobs, &failed?/1)
    Enum.reject(failed, fn job -> runner_failure?(job) or Enum.any?(failed, &(&1 != job and held_up?(job, &1))) end)
  end

  defp failed?(job), do: Map.get(job, :conclusion) in @failed_conclusions
  defp runner_failure?(job), do: is_map_key(job, :runner_failure)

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
  The evidence of the failed jobs of `jobs` (at most #{@max_jobs}, the causes first), each log read
  from `repo`: every cause (`causes/1`), and a job that started after another failed only when its own failed step gives
  evidence of its own (`own_evidence`: a failed test, or an error line outside the runner's echo of
  its script and its `Process completed with exit code` line). A job that only sums up the others
  gives none and is left out. A job whose log cannot be read is kept, with why (`unread`): what it
  says is not known. `opts[:manifest]`, the
  repository's manifest or a function that reads it, goes to `evidence/3`; the other `opts` go to `gh`.
  """
  @spec read(String.t(), [map()], keyword()) :: [evidence()]
  def read(repo, jobs, opts) when is_binary(repo) and is_list(jobs) do
    causes = causes(jobs)
    later = Enum.filter(jobs, &(failed?(&1) and not runner_failure?(&1) and &1 not in causes))
    {evidence_opts, gh_opts} = Keyword.split(opts, [:manifest])

    # The causes first, whatever order the API lists them in, so a later job never takes a cause's place.
    for %{id: id} = job when is_binary(id) <- Enum.take(causes ++ later, @max_jobs),
        evidence = read_evidence(job, PullRequest.job_log(repo, id, gh_opts), evidence_opts),
        job in causes or evidence.own_evidence or evidence.unread != nil,
        do: evidence
  end

  @doc """
  The failed jobs of `jobs` that `evidence`, `read/3`'s answer for them, does not hold, when more failed than
  it reads (#{@max_jobs}); none otherwise: a job left out of a full read only sums up the others.
  """
  @spec left_out([map()], [evidence()]) :: [map()]
  def left_out(jobs, evidence) do
    failed = Enum.filter(jobs, &(failed?(&1) and not runner_failure?(&1)))
    shown = Enum.map(evidence, & &1.job_id)
    if length(failed) > @max_jobs, do: Enum.reject(failed, &(Map.get(&1, :id) in shown)), else: []
  end

  @doc """
  `jobs` without those that failed for their runner (`runner_failure`), nor those that only sum them up: no failed job is left
  when nothing else failed. Reads the logs `read/3` reads, with its `opts`.
  """
  @spec reject_runner_failures(String.t(), [map()], keyword()) :: [map()]
  def reject_runner_failures(repo, jobs, opts) do
    evidence = read(repo, jobs, opts)
    ids = Enum.map(evidence, & &1.job_id) ++ Enum.map(left_out(jobs, evidence), & &1.id)
    Enum.filter(jobs, &(not failed?(&1) or &1.id in ids))
  end

  defp read_evidence(job, {:ok, log}, opts) do
    if StepLog.lines(log) == [], do: unread(job, "GitHub gave an empty log."), else: evidence(job, log, opts)
  end

  defp read_evidence(job, {:error, reason}, _opts), do: unread(job, CiRefusal.sentence(reason))

  defp unread(job, why), do: %{unknown(job) | unread: why}

  defp failed_step(job), do: job |> Map.get(:steps, []) |> StepLog.failed() |> List.first()

  # What the jobs API alone says of a failed job: which one, and its failed step.
  defp unknown(job) do
    step = failed_step(job)
    url = Map.get(job, :url)

    %{
      job: Map.get(job, :name),
      job_id: Map.get(job, :id),
      url: url,
      step: step,
      step_url: step_url(url, step),
      isolated: false,
      tool: nil,
      tests: [],
      counts: nil,
      reproduce: [],
      unreproducible: [],
      excerpt: nil,
      total_lines: nil,
      error: nil,
      own_evidence: false,
      unread: nil
    }
  end

  @doc """
  The evidence of `job` (a job of `SymphonyElixir.GitHub.PullRequest.attempt_jobs/4`) in its whole
  `log`. `opts[:manifest]` (a `SymphonyElixir.RepoManifest`, or a function that reads it, called
  only for an `xcodebuild` failure) gives the command that runs a failed XCUITest test again.
  """
  @spec evidence(map(), String.t(), keyword()) :: evidence()
  def evidence(job, log, opts \\ []) when is_map(job) and is_binary(log) do
    {isolated?, step_lines} = step_lines(log, failed_step(job))
    lines = Enum.map(step_lines, &StepLog.plain/1)
    text = Enum.join(lines, "\n")
    own_lines = own_lines(lines)

    base = %{unknown(job) | isolated: isolated?, own_evidence: error_line(own_lines) != nil}

    case tests(text) do
      {tool, counts, [_ | _] = tests} ->
        {commands, unreproducible} = reproduce(tool, tests, opts)

        %{base | tool: tool, counts: counts, tests: tests, reproduce: commands, unreproducible: unreproducible}
        |> Map.put(:own_evidence, true)

      _none ->
        page = StepLog.page(step_lines, max_lines: @excerpt_lines, max_chars: @excerpt_chars)
        error = own_lines |> Enum.reject(&(&1 =~ @script_exit_line)) |> error_line()
        %{base | excerpt: page.log, total_lines: if(page.truncated, do: page.total_lines), error: error}
    end
  end

  defp error_line(lines), do: lines |> Enum.join("\n") |> FailedLog.error_line()

  # The lines the step printed itself: not the runner's echo of its script and environment
  # (`##[group]` … `##[endgroup]`), and not the runner's `Process completed with exit code` line,
  # which every failed step ends with.
  defp own_lines(lines) do
    lines
    |> Enum.reduce({[], false}, fn line, {kept, echo?} ->
      cond do
        String.starts_with?(line, "##[group]") -> {kept, true}
        String.starts_with?(line, "##[endgroup]") -> {kept, false}
        echo? or String.contains?(line, @exit_line) -> {kept, echo?}
        true -> {[line | kept], echo?}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp step_lines(log, %{} = step) do
    case StepLog.isolate(log, step) do
      {:ok, lines} -> {true, lines}
      :error -> {false, up_to_first_error(log)}
    end
  end

  defp step_lines(log, nil), do: {false, up_to_first_error(log)}

  defp up_to_first_error(log) do
    lines = StepLog.lines(log)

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
        targets = XcodeOutput.failed_targets(text)
        {:xcode, counts, for(test <- failing, do: %{test: test, target: targets[test], location: nil, lines: List.wrap(messages[test])})}
    end
  end

  # The commands that run the failed tests again, each once, and the tests none runs, saying why.
  defp reproduce(:exunit, tests, _opts) do
    {for(%{location: location} when is_binary(location) <- tests, uniq: true, do: "mix test #{location}"), []}
  end

  defp reproduce(:go, tests, _opts) do
    {for(%{test: test} <- tests, [package, name] <- [Regex.run(@go_test, test, capture: :all_but_first)], uniq: true, do: "go test -run '^#{name}$' #{package}"), []}
  end

  # The XCUITest scenario whose suite's target is the test's runs it alone, from its dir, as
  # `run_e2e_tests` runs it.
  defp reproduce(:xcode, tests, opts) do
    scenarios = xcuitest_scenarios(Keyword.get(opts, :manifest))

    tests
    |> Enum.map(fn test -> xcode_command(test, Enum.find(scenarios, &(RunEndToEndTests.test_target(&1) == test.target))) end)
    |> Enum.uniq()
    |> Enum.split_with(&match?({:command, _line}, &1))
    |> then(fn {commands, notes} -> {Enum.map(commands, &elem(&1, 1)), Enum.map(notes, &elem(&1, 1))} end)
  end

  defp xcode_command(%{test: test, target: target}, %Scenario{dir: dir} = scenario) do
    selector = test |> String.trim_trailing("()") |> String.replace(".", "/")
    line = RunEndToEndTests.only_testing_line(scenario, target, [selector])
    {:command, if(dir in [".", ""], do: line, else: "cd #{dir} && #{line}")}
  end

  defp xcode_command(%{test: test, target: nil}, nil), do: {:note, "#{test}: its output names no test target, so no scenario's suite is known to run it."}

  defp xcode_command(%{test: test, target: target}, nil),
    do: {:note, "#{test}: no scenario of the repository's manifest has an XCUITest suite whose `-scheme` is `#{target}`, so there is no command to run it alone."}

  defp xcuitest_scenarios(read) when is_function(read, 0), do: xcuitest_scenarios(read.())

  defp xcuitest_scenarios(%RepoManifest{scenarios: scenarios}),
    do: Enum.filter(scenarios, &match?(%Scenario{tool: "xcuitest", run: run} when is_binary(run), &1))

  defp xcuitest_scenarios(_none), do: []

  @doc """
  The name a failed test goes by in a title: ExUnit's without its leading `test ` (`TP-1560: … (Module)`),
  another tool's as its reader gives it.
  """
  @spec test_name(String.t()) :: String.t()
  def test_name("test " <> name), do: name
  def test_name(name) when is_binary(name), do: name
end
