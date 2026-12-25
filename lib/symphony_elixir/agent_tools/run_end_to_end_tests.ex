defmodule SymphonyElixir.AgentTools.RunEndToEndTests do
  @reruns_after_failure 3

  @moduledoc """
  The `run_e2e_tests` agent tool: runs one or a few tests of a scenario's end-to-end (E2E) suite
  during the turn, as the End-to-end tests step runs the whole suite
  (`SymphonyElixir.PhaseSteps.EndToEndTests`), and returns what failed, with the file that holds all the
  suite printed (`whole_output`).

  Only an XCUITest suite that needs the desktop (`scenarios[]` with a `run` line, `tool: xcuitest`
  and `needs: [desktop]` in the repository's manifest) runs this way: the manifest gives no generic way
  to pick some tests of any other tool's suite, so the tool refuses them (`not_xcuitest`). Each test
  is `<Class>` or `<Class>/<test>` (the step's failing-test form `<Class>.<test>()` is taken too) and
  becomes `-only-testing:<target>/<Class>/<test>` after the scenario's `run` line, the target
  being the line's `-scheme`. The manifest's `prepare` commands run in the workspace first
  (`SymphonyElixir.PhaseSteps.EndToEndTests.run_prepare/4`), then the line runs as a desktop job of
  the macOS host (`SymphonyElixir.Runner.DesktopJobs`, the session's `:desktop_jobs` option), which
  builds incrementally in the sandbox's own folders (`.symphony-desktop/DerivedData`), so a test run
  again after a small change is quick. A run with no host desktop (a run on the Mac, or on a Linux
  host) is refused (`no_host_desktop`), saying why.

  Its limits are by test and, unlike `run_tests`', a count, since each run holds the host's one desktop: a test whose last run
  passed runs once per round of the run's `code` step (`SymphonyElixir.AgentTools.CodeStep`); one
  whose last run in the round failed may run #{@reruns_after_failure} more times. A test's runs are
  every run of it in any form: itself, its class, or for a class any test of it, so naming it another
  way never gets around the limit; a class passed only when it ran whole and passed. Every call that
  started is recorded on the ticket as `tests.ran`, with its `scenario`, the `tests` it was given and the
  `failed_tests` among them. The ones that reached no result are its `tests_without_result`: all of them
  after a build error, a prepare that failed, a run that skipped them all, a timeout or a host that could not run the job, and the ones
  the suite's output does not show a pass of when others ran (a crash, a skipped test, a name no test has). They did not pass, count
  for no limit and may run again; `command_errors` says why, with the exit status and the start and the end of the output,
  and so does the answer. A command that ended and reached no test counts as one failed, as in `run_tests`.
  """

  alias SymphonyElixir.AgentTools.CodeStep
  alias SymphonyElixir.AgentTools.FailureAnswer
  alias SymphonyElixir.CommandOutput
  alias SymphonyElixir.PhaseSteps.EndToEndTests
  alias SymphonyElixir.{RepoManifest, Workspace}
  alias SymphonyElixir.RepoManifest.Scenario
  alias SymphonyElixir.TestRunner.XcodeOutput

  @max_tests 10
  @failure_limit 20
  @printed_lines 40
  @timeout_ms 30 * 60_000
  @test_name ~r/^([A-Za-z_][A-Za-z0-9_]*)(?:[\/.]([A-Za-z_][A-Za-z0-9_]*)(?:\(\))?)?$/

  @type error :: {:run_e2e_tests, %{String.t() => String.t()}}

  @doc "How long one call may run its prepare commands and its tests, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: @timeout_ms

  @doc "The tool's input schema, as `SymphonyElixir.Codex.DynamicTool` lists it."
  @spec tool_spec() :: map()
  def tool_spec do
    %{
      "name" => "run_e2e_tests",
      "description" =>
        "Run one or a few tests of a scenario's end-to-end (E2E) suite now, in this turn, as the End-to-end tests step runs the whole suite: " <>
          "the manifest's prepare commands, then the scenario's XCUITest line with `-only-testing` for each test, as a desktop job of the macOS host, building incrementally. " <>
          "Only XCUITest suites that need the desktop, and only in a run on a macOS host. " <>
          "A test runs once per round of the code step, unless its last run in the round failed: then you may run it again, up to #{@reruns_after_failure} more times, to check your fix. " <>
          "Returns the counts and the failing tests with their messages, names the file that holds all it printed (`whole_output`) and the tests that reached no result (`no_result`) with the exit status and the first and last lines, and records the result on the ticket as `tests.ran`.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["scenario", "tests"],
        "properties" => %{
          "scenario" => %{"type" => "string", "description" => "The scenario whose end-to-end suite runs, by its id in the manifest (`scenarios[].id`)."},
          "tests" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => @max_tests,
            "items" => %{"type" => "string"},
            "description" => "XCUITest tests: `<Class>/<test>` or a whole `<Class>` (the step's `<Class>.<test>()` is taken too)."
          }
        }
      }
    }
  end

  @doc """
  Runs `args`' `tests` of the `scenario`'s end-to-end suite for the session `context` (see the
  moduledoc). `opts`: `:desktop_jobs` (`fn context, scenarios, deadline -> t:SymphonyElixir.PhaseSteps.EndToEndTests.ran/0 end`,
  the host's desktop jobs; none refuses) and `:test_command_runner`, which runs the prepare
  commands (`t:SymphonyElixir.TestRunner.command_runner/0`).
  """
  @spec run(map(), map(), keyword()) :: {:ok, map()} | {:error, error()}
  def run(context, args, opts) do
    with {:ok, tests} <- tests_argument(Map.get(args, "tests")),
         {:ok, scenario} <- scenario(Map.get(context, :manifest), Map.get(args, "scenario")),
         {:ok, target} <- target(scenario),
         {:ok, jobs} <- desktop_jobs(opts),
         {:ok, workspace} <- local_workspace(context),
         {:ok, ticket} <- ticket(context),
         {:ok, round} <- round_plan(context, ticket, scenario, tests) do
      call = %{scenario: scenario, target: target, jobs: jobs, workspace: workspace, ticket: ticket}
      run_round(round, call, context, opts)
    end
  end

  defp run_round(%{run: [], passed: passed} = round, _call, _context, _opts) do
    {:ok, %{"ran" => false, "message" => "Nothing ran again: #{Enum.join(passed, ", ")} already passed in this round of the code step."} |> with_round(round)}
  end

  defp run_round(round, call, context, opts) do
    deadline = System.monotonic_time(:millisecond) + @timeout_ms
    started = System.monotonic_time(:millisecond)

    ran = Map.merge(call, %{tests: round.run, context: context, started: started})

    answer =
      with {:ok, _prepared} <- EndToEndTests.run_prepare(context.manifest, shell(opts, call.workspace), deadline, ""),
           {:ok, [{_scenario, status, printed}], _output} <- call.jobs.(%{workspace: call.workspace}, [only(call.scenario, call.target, round.run)], deadline) do
        {:ok, judge(status, printed, ran)}
      else
        {:prepare_failed, reason, output} ->
          {:ok, no_result(ran, 1, "The manifest's prepare failed before the tests ran: #{reason}.", "Fix it and call {{tool:run_e2e_tests}} again.", output)}

        {:timeout, output} ->
          {:ok, no_result(ran, 0, "The tests gave no result within #{div(@timeout_ms, 60_000)} minutes.", "Call {{tool:run_e2e_tests}} again with fewer tests, or fix what hangs.", output)}

        {:could_not_run, why, output} ->
          reason = "The end-to-end tests could not run: #{why}."
          _recorded = no_result(ran, 0, reason, "", output)
          refusal("could_not_run", reason)
      end

    with {:ok, answer} <- answer, do: {:ok, with_round(answer, round)}
  end

  # The suite's line with one `-only-testing` for each test, run from the scenario's dir.
  defp only(%Scenario{} = scenario, target, tests), do: %{scenario | run: only_testing_line(scenario, target, tests)}

  @doc """
  The XCUITest `scenario`'s `run` line with one `-only-testing:<target>/<test>` for each of
  `tests` (`<Class>` or `<Class>/<test>`): the line this tool runs, from the scenario's `dir`. The
  fix ticket of a workflow on `main` quotes it to run a failed test again
  (`SymphonyElixir.GitHub.FailedJobs`).
  """
  @spec only_testing_line(Scenario.t(), String.t(), [String.t()]) :: String.t()
  def only_testing_line(%Scenario{run: run}, target, tests) do
    run <> " " <> Enum.map_join(tests, " ", &"-only-testing:#{target}/#{&1}")
  end

  @doc "The test target of an XCUITest `scenario`'s suite: its line's `-scheme`, or nil when it names none."
  @spec test_target(Scenario.t()) :: String.t() | nil
  def test_target(%Scenario{run: run}), do: scheme(OptionParser.split(run))

  defp shell(opts, workspace) do
    case Keyword.get(opts, :test_command_runner) do
      nil -> &Workspace.run_step_command(&1, workspace, nil, %{}, &2)
      runner -> &runner.(&1, workspace, %{}, &2)
    end
  end

  defp judge(status, printed, ran) do
    case XcodeOutput.results(printed) do
      %{passed: [], failed: [], skipped: [_ | _]} when status == 0 ->
        no_result(ran, 0, "Every test was skipped (exit status 0), which proves nothing.", "Give them what they need to run.", printed, status)

      %{passed: [], failed: []} when status == 0 ->
        named = "no test of the #{ran.scenario.id} suite has the names given"
        no_result(ran, 1, "It ran no test (exit status 0): #{named}.", "Name them `<Class>/<test>` as the test files declare them.", printed, status)

      %{passed: [], failed: []} ->
        no_result(ran, 1, "No test reached a result (exit status #{status}).", "Fix what the lines say and call {{tool:run_e2e_tests}} again.", printed, status)

      results ->
        ended(results, status, printed, ran)
    end
  end

  defp ended(results, status, printed, ran) do
    failed_tests = failed_tests(ran.tests, results.failed, status)
    not_passed = Enum.reject(ran.tests -- failed_tests, &passed?(&1, results, status))

    # A suite that failed with no failing test (a crash) is one failed test, as in `run_tests`.
    suite_failed? = results.failed == [] and status != 0
    failed = if suite_failed?, do: 1, else: length(results.failed)
    reason = if suite_failed? or not_passed != [], do: not_passed_reason(suite_failed?, not_passed, status)

    counts = %{passed: length(results.passed), failed: failed, skipped: length(results.skipped), failed_tests: failed_tests}
    recorded = record(ran, counts, not_passed, reason, printed)

    results
    |> response(XcodeOutput.messages(printed), %{ran | tests: ran.tests -- not_passed}, failed_tests, recorded)
    |> Map.put("failed", failed)
    |> put_when(not_passed != [], "no_result", not_passed)
    |> put_when(reason != nil, "message", "#{reason}: none of them counts as passed.")
    |> put_when(reason != nil, "exit_status", status)
    |> put_when(reason != nil, "lines", start_and_end(printed))
    |> put_whole_output(status != 0 or reason != nil, printed, ran.context)
  end

  defp put_whole_output(answer, true, printed, context) when printed != "",
    do: CommandOutput.put_whole_output(answer, context, String.replace_invalid(printed))

  defp put_whole_output(answer, _failed?, _printed, _context), do: answer

  defp not_passed_reason(true, _not_passed, status), do: "The suite failed as a whole, with no failing test (exit status #{status})"

  defp not_passed_reason(false, not_passed, status),
    do: "The suite ended with exit status #{status}, and its output does not show a pass of #{Enum.join(not_passed, ", ")}"

  # A test the output says passed, or a class some test of which did when the suite ended by itself: 65 is
  # how `xcodebuild test` ends when a test failed.
  defp passed?(test, results, status) do
    one_test? = String.contains?(test, "/")
    Enum.any?(results.passed, &named?(&1, test)) and (one_test? or status in [0, 65])
  end

  # A call whose tests reached no result, on the ticket and as the answer says it. `failed` is 1 for a
  # command that ended.
  defp no_result(ran, failed, reason, next, printed, status \\ nil) do
    recorded = record(ran, %{passed: 0, failed: failed, skipped: 0, failed_tests: []}, ran.tests, reason, printed)

    %{"ran" => false, "message" => String.trim("#{reason} #{next}"), "no_result" => ran.tests, "lines" => start_and_end(printed), "recorded" => recorded}
    |> put_when(status != nil, "exit_status", status)
    |> put_whole_output(true, printed, ran.context)
  end

  defp record(ran, counts, without_result, reason, printed) do
    errors = if reason, do: [%{runner: ran.scenario.id, reason: reason, lines: start_and_end(printed)}], else: []

    payload =
      counts
      |> Map.merge(%{duration_ms: duration_ms(ran), scenario: ran.scenario.id, tests: ran.tests})
      |> put_when(without_result != [], :tests_without_result, without_result)
      |> put_when(errors != [], :command_errors, CodeStep.command_errors(errors))

    CodeStep.record(ran.context, ran.ticket, "tests.ran", payload, ran.workspace)
  end

  defp duration_ms(ran), do: System.monotonic_time(:millisecond) - ran.started

  # The tests given whose run failed: a class with any failing test in it. A suite that failed with
  # no failing test named fails every test given.
  defp failed_tests(tests, failed, status) do
    case Enum.filter(tests, fn test -> Enum.any?(failed, &named?(&1, test)) end) do
      [] when status != 0 -> tests
      failed_tests -> failed_tests
    end
  end

  defp named?(name, test) do
    case String.split(test, "/") do
      [class] -> String.starts_with?(name, class <> ".")
      [class, method] -> name == "#{class}.#{method}()"
    end
  end

  defp response(results, messages, ran, failed_tests, recorded) do
    {shown, hidden} = Enum.split(results.failed, @failure_limit)

    %{
      "ran" => ran.tests,
      "passed" => length(results.passed),
      "failed" => length(results.failed),
      "skipped" => length(results.skipped),
      "duration_ms" => duration_ms(ran),
      "failures" => Enum.map(shown, &%{"test" => &1, "message" => Map.get(messages, &1)}),
      "failed_tests" => failed_tests,
      "recorded" => recorded
    }
    |> put_when(hidden != [], "more_failures", "and #{length(hidden)} more")
  end

  defp start_and_end(printed) do
    printed |> String.split(["\r\n", "\n"]) |> Enum.reject(&(String.trim(&1) == "")) |> CommandOutput.keep_head_and_tail_lines(@printed_lines)
  end

  # The tests the call did not run, and why: they passed already, or spent their reruns.
  defp with_round(answer, round) do
    answer
    |> put_when(round.passed != [], "passed_before", round.passed)
    |> put_when(round.spent != [], "not_run", %{"tests" => round.spent, "message" => spent_message(round.spent)})
  end

  defp spent_message(tests),
    do:
      "#{Enum.join(tests, ", ")} ran #{@reruns_after_failure + 1} times in this round of the code step (as itself, its class or a test of it), the first run and #{@reruns_after_failure} reruns, and did not pass. " <>
        "Commit your work and end the turn: the step list runs the end-to-end tests again."

  defp tests_argument(tests) when is_list(tests) and tests != [] and length(tests) <= @max_tests do
    Enum.reduce_while(tests, {:ok, []}, fn test, {:ok, names} ->
      case is_binary(test) && Regex.run(@test_name, String.trim(test)) do
        [_whole, class] -> {:cont, {:ok, names ++ [class]}}
        [_whole, class, method] -> {:cont, {:ok, names ++ ["#{class}/#{method}"]}}
        _not_a_name -> {:halt, refusal("invalid_tests", "#{inspect(test)} is not an XCUITest test: name it `<Class>/<test>` or `<Class>`.")}
      end
    end)
    |> then(fn result -> with {:ok, names} <- result, do: {:ok, Enum.uniq(names)} end)
  end

  defp tests_argument(_tests), do: refusal("invalid_tests", "`tests` must list 1 to #{@max_tests} XCUITest tests, each `<Class>/<test>` or `<Class>`.")

  defp scenario(%RepoManifest{scenarios: scenarios}, id) when is_binary(id) do
    with_suites = Enum.filter(scenarios, & &1.run)

    case Enum.find(with_suites, &(&1.id == id)) do
      nil ->
        refusal("unknown_scenario", "No scenario of the repository's manifest with a run line has the id #{inspect(id)}. The ones that do: #{ids(with_suites)}.")

      %Scenario{tool: "xcuitest", needs: needs} = scenario ->
        if :desktop in needs, do: {:ok, scenario}, else: not_xcuitest(scenario)

      scenario ->
        not_xcuitest(scenario)
    end
  end

  defp scenario(%RepoManifest{}, _id), do: refusal("unknown_scenario", "`scenario` must name a scenario of the repository's manifest that has a run line.")

  defp scenario(_manifest, _id),
    do: refusal("no_manifest", "This run started with no repository manifest (.symphony/manifest.yml), which declares the end-to-end suites. Call {{tool:manifest_check}} to check it.")

  defp ids([]), do: "none"
  defp ids(scenarios), do: Enum.map_join(scenarios, ", ", & &1.id)

  defp not_xcuitest(scenario),
    do:
      refusal(
        "not_xcuitest",
        "{{tool:run_e2e_tests}} runs only XCUITest suites that need the desktop: the manifest gives no way to pick some tests of any other suite, and the #{scenario.id} suite is #{scenario.tool}. " <>
          "The End-to-end tests step runs it whole after the turn."
      )

  # The test target the tests are in: the suite's scheme.
  defp target(%Scenario{} = scenario) do
    case test_target(scenario) do
      nil -> refusal("no_test_target", "The #{scenario.id} suite's line (#{scenario.run}) names no `-scheme`, the test target {{tool:run_e2e_tests}} puts before each test.")
      scheme -> {:ok, scheme}
    end
  end

  defp scheme(["-scheme", scheme | _rest]), do: scheme
  defp scheme(["-scheme=" <> scheme | _rest]), do: scheme
  defp scheme([_word | rest]), do: scheme(rest)
  defp scheme([]), do: nil

  defp desktop_jobs(opts) do
    case Keyword.get(opts, :desktop_jobs) do
      nil ->
        refusal(
          "no_host_desktop",
          "This run has no host desktop: an XCUITest suite runs only as a desktop job of a macOS host, and this run is on none. The End-to-end tests step says so after the turn."
        )

      jobs ->
        {:ok, jobs}
    end
  end

  defp local_workspace(context) do
    case CodeStep.local_workspace(context) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, _reason} -> refusal("no_workspace", "This session has no workspace on the host that runs its end-to-end tests.")
    end
  end

  defp ticket(context) do
    case CodeStep.ticket(context) do
      {:ok, ticket} -> {:ok, ticket}
      {:error, reason} -> refusal("no_repo", FailureAnswer.words({:ticket_repo, reason}))
    end
  end

  # The tests this call runs, and those it does not: passed already this round, or out of reruns.
  # Refused only when every test is out of reruns.
  defp round_plan(context, ticket, scenario, tests) do
    runs = context |> CodeStep.round_events(ticket, "tests.ran") |> Enum.filter(&(Map.get(&1.payload, :scenario) == scenario.id))
    verdicts = Enum.group_by(tests, &rerun_verdict(&1, runs))
    round = %{run: Map.get(verdicts, :ok, []), passed: Map.get(verdicts, :passed, []), spent: Map.get(verdicts, :spent, [])}

    if round.run == [] and round.passed == [], do: refusal("reruns_spent", spent_message(round.spent)), else: {:ok, round}
  end

  # A test's runs this round are the runs that ran it in any form: itself, its class, or (for a class)
  # any test of the class, so naming a test another way never gets around the limit. Its last such
  # run proves it passed only when it ran the whole of it (itself or its class) and nothing of it failed
  # or gave no result. A run in which it reached no result is none of those the limit counts.
  defp rerun_verdict(test, runs) do
    last = runs |> Enum.filter(&overlaps_any?(test, given(&1))) |> List.last()
    reached = Enum.count(runs, &overlaps_any?(test, given(&1) -- without_result(&1)))

    cond do
      last != nil and Enum.any?(given(last), &covers?(&1, test)) and not overlaps_any?(test, Map.get(last.payload, :failed_tests, []) ++ without_result(last)) -> :passed
      reached > @reruns_after_failure -> :spent
      true -> :ok
    end
  end

  defp given(run), do: Map.get(run.payload, :tests, [])
  defp without_result(run), do: Map.get(run.payload, :tests_without_result, [])

  defp overlaps_any?(test, tests), do: Enum.any?(tests, &(covers?(&1, test) or covers?(test, &1)))

  # Whether running `ran` runs all of `test`: the same test, or the class it is in.
  defp covers?(ran, test), do: ran == test or String.starts_with?(test, ran <> "/")

  defp put_when(map, true, key, value), do: Map.put(map, key, value)
  defp put_when(map, false, _key, _value), do: map

  defp refusal(reason, message), do: {:error, {:run_e2e_tests, %{"reason" => reason, "message" => message}}}
end
