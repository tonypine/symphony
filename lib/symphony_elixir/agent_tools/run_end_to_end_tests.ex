defmodule SymphonyElixir.AgentTools.RunEndToEndTests do
  @reruns_after_failure 3

  @moduledoc """
  The `run_e2e_tests` agent tool: runs one or a few tests of a product's end-to-end (E2E) suite
  during the turn, as the End-to-end tests step runs the whole suite
  (`SymphonyElixir.PhaseSteps.EndToEndTests`), and returns what failed, never the raw output.

  Only an XCUITest suite that needs the desktop (`products[].e2e` with `tool: xcuitest` and
  `needs: [desktop]` in the repository's manifest) runs this way: the manifest gives no generic way
  to pick some tests of any other tool's suite, so the tool refuses them (`not_xcuitest`). Each test
  is `<Class>` or `<Class>/<test>` (the step's failing-test form `<Class>.<test>()` is taken too) and
  becomes `-only-testing:<target>/<Class>/<test>` after the product's `e2e.run` line, the target
  being the line's `-scheme`. The manifest's `prepare` commands run in the workspace first
  (`SymphonyElixir.PhaseSteps.EndToEndTests.run_prepare/4`), then the line runs as a desktop job of
  the macOS host (`SymphonyElixir.Runner.DesktopJobs`, the session's `:desktop_jobs` option), which
  builds incrementally in the sandbox's own folders (`.symphony-desktop/DerivedData`), so a test run
  again after a small change is quick. A run with no host desktop (a run on the Mac, or on a Linux
  host) is refused (`no_host_desktop`), saying why.

  Its limits are `run_tests`' (`SymphonyElixir.AgentTools.RunTests`), by test: a test whose last run
  passed runs once per round of the run's `code` step (`SymphonyElixir.AgentTools.CodeStep`); one
  whose last run in the round failed may run #{@reruns_after_failure} more times. A test's runs are
  every run of it in any form: itself, its class, or for a class any test of it, so naming it another
  way never gets around the limit; a class passed only when it ran whole and passed. A call that reached
  results records them on the ticket as `tests.ran`, with its `product`, the `tests` it ran and the
  `failed_tests` among them; one that reached none (a build error, a prepare that failed, no test of
  that name) answers the last lines it printed and records nothing.
  """

  alias SymphonyElixir.AgentTools.CodeStep
  alias SymphonyElixir.PhaseSteps.EndToEndTests
  alias SymphonyElixir.{RepoManifest, Workspace}
  alias SymphonyElixir.RepoManifest.Product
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
        "Run one or a few tests of a product's end-to-end (E2E) suite now, in this turn, as the End-to-end tests step runs the whole suite: " <>
          "the manifest's prepare commands, then the product's XCUITest line with `-only-testing` for each test, as a desktop job of the macOS host, building incrementally. " <>
          "Only XCUITest suites that need the desktop, and only in a run on a macOS host. " <>
          "A test runs once per round of the code step, unless its last run in the round failed: then you may run it again, up to #{@reruns_after_failure} more times, to check your fix. " <>
          "Returns the counts and the failing tests with their messages, never the full output, and records the result on the ticket as `tests.ran`.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["product", "tests"],
        "properties" => %{
          "product" => %{"type" => "string", "description" => "The product whose end-to-end suite runs, by its name in the manifest (`products[].name`)."},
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
  Runs `args`' `tests` of the `product`'s end-to-end suite for the session `context` (see the
  moduledoc). `opts`: `:desktop_jobs` (`fn context, products, deadline -> t:SymphonyElixir.PhaseSteps.EndToEndTests.ran/0 end`,
  the host's desktop jobs; none refuses) and `:test_command_runner`, which runs the prepare
  commands (`t:SymphonyElixir.TestRunner.command_runner/0`).
  """
  @spec run(map(), map(), keyword()) :: {:ok, map()} | {:error, error()}
  def run(context, args, opts) do
    with {:ok, tests} <- tests_argument(Map.get(args, "tests")),
         {:ok, product} <- product(Map.get(context, :manifest), Map.get(args, "product")),
         {:ok, target} <- target(product),
         {:ok, jobs} <- desktop_jobs(opts),
         {:ok, workspace} <- local_workspace(context),
         {:ok, ticket} <- ticket(context),
         {:ok, round} <- round_plan(context, ticket, product, tests) do
      call = %{product: product, target: target, jobs: jobs, workspace: workspace, ticket: ticket}
      run_round(round, call, context, opts)
    end
  end

  defp run_round(%{run: [], passed: passed} = round, _call, _context, _opts) do
    {:ok, %{"ran" => false, "message" => "Nothing ran again: #{Enum.join(passed, ", ")} already passed in this round of the code step."} |> with_round(round)}
  end

  defp run_round(round, call, context, opts) do
    deadline = System.monotonic_time(:millisecond) + @timeout_ms
    started = System.monotonic_time(:millisecond)

    answer =
      with {:ok, _prepared} <- EndToEndTests.run_prepare(context.manifest, shell(opts, call.workspace), deadline, ""),
           {:ok, [{_product, status, printed}], _output} <- call.jobs.(%{workspace: call.workspace}, [only(call.product, call.target, round.run)], deadline) do
        judge(status, printed, round.run, System.monotonic_time(:millisecond) - started, call, context)
      else
        {:prepare_failed, reason, output} -> {:ok, no_result("The manifest's prepare failed before the tests ran: #{reason}. Fix it and call run_e2e_tests again.", output)}
        {:timeout, output} -> {:ok, no_result("The tests gave no result within #{div(@timeout_ms, 60_000)} minutes.", output)}
        {:could_not_run, why, _output} -> refusal("could_not_run", "The end-to-end tests could not run: #{why}.")
      end

    with {:ok, answer} <- answer, do: {:ok, with_round(answer, round)}
  end

  # The suite's line with one `-only-testing` for each test, run from the product's path.
  defp only(%Product{e2e: e2e} = product, target, tests), do: %{product | e2e: %{e2e | run: only_testing_line(product, target, tests)}}

  @doc """
  The XCUITest `product`'s `e2e.run` line with one `-only-testing:<target>/<test>` for each of
  `tests` (`<Class>` or `<Class>/<test>`): the line this tool runs, from the product's path. The
  fix ticket of a workflow on `main` quotes it to run a failed test again
  (`SymphonyElixir.GitHub.FailedJobs`).
  """
  @spec only_testing_line(Product.t(), String.t(), [String.t()]) :: String.t()
  def only_testing_line(%Product{e2e: e2e}, target, tests) do
    e2e.run <> " " <> Enum.map_join(tests, " ", &"-only-testing:#{target}/#{&1}")
  end

  @doc "The test target of an XCUITest `product`'s suite: its line's `-scheme`, or nil when it names none."
  @spec test_target(Product.t()) :: String.t() | nil
  def test_target(%Product{e2e: e2e}), do: scheme(OptionParser.split(e2e.run))

  defp shell(opts, workspace) do
    case Keyword.get(opts, :test_command_runner) do
      nil -> &Workspace.run_step_command(&1, workspace, nil, %{}, &2)
      runner -> &runner.(&1, workspace, %{}, &2)
    end
  end

  defp judge(status, printed, tests, duration_ms, call, context) do
    case XcodeOutput.results(printed) do
      %{passed: [], failed: []} when status == 0 ->
        {:ok, no_result("It ran no test: no test of the #{call.product.name} suite has the names given. Name them `<Class>/<test>` as the test files declare them.", printed)}

      %{passed: [], failed: []} ->
        {:ok, no_result("No test reached a result (exit status #{status}): fix what the lines say and call run_e2e_tests again.", printed)}

      results ->
        failed_tests = failed_tests(tests, results.failed, status)

        payload = %{
          passed: length(results.passed),
          failed: length(results.failed),
          skipped: length(results.skipped),
          duration_ms: duration_ms,
          product: call.product.name,
          tests: tests,
          failed_tests: failed_tests
        }

        recorded = CodeStep.record(context, call.ticket, "tests.ran", payload, call.workspace)
        {:ok, response(results, XcodeOutput.messages(printed), tests, failed_tests, duration_ms, recorded)}
    end
  end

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

  defp response(results, messages, tests, failed_tests, duration_ms, recorded) do
    {shown, hidden} = Enum.split(results.failed, @failure_limit)

    %{
      "ran" => tests,
      "passed" => length(results.passed),
      "failed" => length(results.failed),
      "skipped" => length(results.skipped),
      "duration_ms" => duration_ms,
      "failures" => Enum.map(shown, &%{"test" => &1, "message" => Map.get(messages, &1)}),
      "failed_tests" => failed_tests,
      "recorded" => recorded
    }
    |> put_when(hidden != [], "more_failures", "and #{length(hidden)} more")
  end

  defp no_result(message, printed), do: %{"ran" => false, "message" => message <> " Nothing was recorded.", "lines" => last_lines(printed)}

  defp last_lines(printed) do
    printed |> String.split(["\r\n", "\n"]) |> Enum.reject(&(String.trim(&1) == "")) |> Enum.take(-@printed_lines)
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

  defp product(%RepoManifest{products: products}, name) when is_binary(name) do
    with_suites = Enum.filter(products, & &1.e2e)

    case Enum.find(with_suites, &(&1.name == name)) do
      nil ->
        refusal("unknown_product", "No product of the repository's manifest named #{inspect(name)} has an end-to-end suite. The ones that do: #{names(with_suites)}.")

      %Product{e2e: %{tool: "xcuitest", needs: needs}} = product ->
        if :desktop in needs, do: {:ok, product}, else: not_xcuitest(product)

      product ->
        not_xcuitest(product)
    end
  end

  defp product(%RepoManifest{}, _name), do: refusal("unknown_product", "`product` must name a product of the repository's manifest that has an end-to-end suite.")

  defp product(_manifest, _name),
    do: refusal("no_manifest", "This run started with no repository manifest (.symphony/manifest.yml), which declares the end-to-end suites. Call manifest_check to check it.")

  defp names([]), do: "none"
  defp names(products), do: Enum.map_join(products, ", ", & &1.name)

  defp not_xcuitest(product),
    do:
      refusal(
        "not_xcuitest",
        "run_e2e_tests runs only XCUITest suites that need the desktop: the manifest gives no way to pick some tests of any other suite, and the #{product.name} suite is #{product.e2e.tool}. " <>
          "The End-to-end tests step runs it whole after the turn."
      )

  # The test target the tests are in: the suite's scheme.
  defp target(%Product{e2e: e2e} = product) do
    case test_target(product) do
      nil -> refusal("no_test_target", "The #{product.name} suite's line (#{e2e.run}) names no `-scheme`, the test target run_e2e_tests puts before each test.")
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
      {:error, reason} -> refusal("no_repo", "The run's ticket names no configured repository (#{inspect(reason)}).")
    end
  end

  # The tests this call runs, and those it does not: passed already this round, or out of reruns.
  # Refused only when every test is out of reruns.
  defp round_plan(context, ticket, product, tests) do
    runs = context |> CodeStep.round_events(ticket, "tests.ran") |> Enum.filter(&(Map.get(&1.payload, :product) == product.name))
    verdicts = Enum.group_by(tests, &rerun_verdict(&1, runs))
    round = %{run: Map.get(verdicts, :ok, []), passed: Map.get(verdicts, :passed, []), spent: Map.get(verdicts, :spent, [])}

    if round.run == [] and round.passed == [], do: refusal("reruns_spent", spent_message(round.spent)), else: {:ok, round}
  end

  # A test's runs this round are the runs that ran it in any form: itself, its class, or (for a class)
  # any test of the class, so naming a test another way never gets around the limit. Its last such
  # run proves it passed only when it ran the whole of it (itself or its class) and nothing of it failed.
  defp rerun_verdict(test, runs) do
    case Enum.filter(runs, &overlaps_any?(test, Map.get(&1.payload, :tests, []))) do
      [] ->
        :ok

      earlier ->
        last = List.last(earlier)
        passed? = Enum.any?(Map.get(last.payload, :tests, []), &covers?(&1, test)) and not overlaps_any?(test, Map.get(last.payload, :failed_tests, []))

        cond do
          passed? -> :passed
          length(earlier) > @reruns_after_failure -> :spent
          true -> :ok
        end
    end
  end

  defp overlaps_any?(test, tests), do: Enum.any?(tests, &(covers?(&1, test) or covers?(test, &1)))

  # Whether running `ran` runs all of `test`: the same test, or the class it is in.
  defp covers?(ran, test), do: ran == test or String.starts_with?(test, ran <> "/")

  defp put_when(map, true, key, value), do: Map.put(map, key, value)
  defp put_when(map, false, _key, _value), do: map

  defp refusal(reason, message), do: {:error, {:run_e2e_tests, %{"reason" => reason, "message" => message}}}
end
