defmodule SymphonyElixir.PhaseSteps.EndToEndTests do
  @moduledoc """
  The End-to-end tests step of a coding run: Symphony's own machine step command
  (`SymphonyElixir.Config.Schema.Phases.e2e_tests_command/0`) that runs the end-to-end suites of the
  products a change touches.

  Which suites exist is declared in one place, the repository's manifest: each product may declare
  one suite (`products[].e2e`, `SymphonyElixir.RepoManifest.Product.E2e`), its tool, the line that
  runs it from the product's path (`run`) and what it needs (`needs`). The step runs (`selected/1`)
  the whole suite of every product a changed file is under, and of every product with one when the
  manifest itself changed (`SymphonyElixir.StepList.e2e_products/2`); which of a suite's tests run is
  the tool's own business, never the step's. It is skipped with the reason when the change touches
  no product with a suite (`skip_reason/1`).

  A suite that needs the desktop (`needs: [desktop]`, an XCUITest suite) runs only through the macOS
  host's desktop jobs, as `symphony-desktop`, the desktop user: a remote run on a macOS host runs it
  as a desktop job of the host's agent (`SymphonyElixir.Runner.DesktopJobs`, which the walk hands
  the step as `:desktop_jobs` in `e2e_tests_opts`), from the product's path in the workspace. A run
  anywhere else has no desktop to run it on, so the step could not run there. Any other suite runs
  in the workspace through the step's shell runner, from the product's path.

  The manifest's `prepare` commands run in the workspace before its desktop suites, so a test file
  the code step added is built; one that fails fails the step back to the code with its output.

  Every suite's output is the step's output. All passing passes the step; an XCUITest suite that
  exits 0 but says it ran no test, or only skipped ones, has not passed. Any failing suite fails the step back
  to its `on_fail` (`code`) with the output, which ends with each failing suite's failing tests and
  their messages (its last lines when it names none), which the code step's prompt carries; the
  step's `step.completed` names each failing suite in its `reason` and keeps them in `failures`
  (`details/1`).

  A failing desktop suite runs once more on the commit the ticket branched from
  (`SymphonyElixir.Runner.BaseSuites`, which the walk hands the step as `:base_suite` in
  `e2e_tests_opts`), while the step's time left is twice what the ticket's own desktop suites took.
  The two runs are compared by xcodebuild's closing list of failing tests
  (`SymphonyElixir.TestRunner.XcodeOutput`):

    * some of the ticket's failing tests do not fail there: those alone are the ticket's, and go to
      the code;
    * all of them fail there too, that run failed every test it ran, or neither run named any (the
      host cannot run them): they are not the ticket's, and when no other suite failed the step pauses on a Question that
      recommends going on past them (`base_question/2`);
    * otherwise (one run alone has no list, or the ticket's ran fewer tests than that one), or with no such run
      to compare, the suite goes back to the code whole, the output saying why.

  The step never passes by default. When it could not run (no host desktop, or the host refused or
  could not run a suite), it answers `{:ask, output, question}`: the step ends `paused` on a
  Question the Director's Inbox shows, naming the cause (`question/2`), and the run stops before
  Hand off, so nothing is pushed. The answer runs it again, or sends the person's words back to the
  code step. The Question of a step that ran out of time (`timeout_question/3`) offers the same two.
  """

  alias SymphonyElixir.HumanActions.PlainWords
  alias SymphonyElixir.PhaseSteps.StepAnswer
  alias SymphonyElixir.{ProjectFiles, RepoManifest, StepList}
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.TestRunner
  alias SymphonyElixir.TestRunner.XcodeOutput

  @printed_lines 12
  @printed_chars 1_200
  @failures_max 10
  @run_again "Run it again"
  @why_chars 600
  @tests_max 20
  @test_chars 400
  @question_tests_max 8
  @ran_no_test "it ran no test, so it proves nothing"
  # How the output and the Questions name the commit the base run is of.
  @branched "where the ticket branched"

  @typedoc "What `run/3` answers, before the failing suites are judged: a command's result or a Question to pause on."
  @type result :: {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:ask, String.t(), map()}

  @typedoc """
  How suites ran (the host's desktop jobs, `SymphonyElixir.Runner.DesktopJobs.run/5`, or the
  step's shell): each product with its suite's exit status and what it printed, and the output of
  them all; or none, when they ran past the step's time or could not run.
  """
  @type ran ::
          {:ok, [{Product.t(), non_neg_integer(), String.t()}], String.t()}
          | {:timeout, String.t()}
          | {:could_not_run, String.t(), String.t()}

  @typedoc "Runs a shell line in the workspace within a time, as the step runner's runner does."
  @type shell ::
          (String.t(), pos_integer() -> {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:error, term()})

  @typedoc """
  One suite that failed, as the step's `step.completed` keeps it (`failures`): its product, its
  tool, its exit status and its failing tests with their messages, else the last lines it printed.
  `first`, the first failing test, is for the step's `reason` alone.
  """
  @type failure :: %{
          required(:product) => String.t(),
          required(:tool) => String.t(),
          required(:exit_status) => non_neg_integer(),
          optional(:printed) => String.t(),
          optional(:first) => String.t()
        }

  @typedoc """
  What `run/3` answers the step runner: its result, and when suites failed, with what the step's
  `step.completed` says of them (`details/1`: `reason` and `failures`).
  """
  @type run_result :: result() | {:ok, {String.t(), integer()}, map()}

  @doc "The products whose suites the change of `context` (its `manifest` and `changes`) runs; none without a manifest."
  @spec selected(map()) :: [Product.t()]
  def selected(%{manifest: %RepoManifest{} = manifest, changes: %{changed: changed}}), do: StepList.e2e_products(manifest, changed)
  def selected(_context), do: []

  @doc "Why the step is skipped for `context`, else nil: the run has no manifest, or the change touches no product with a suite."
  @spec skip_reason(map()) :: String.t() | nil
  def skip_reason(%{manifest: %RepoManifest{}} = context) do
    if selected(context) == [], do: "the change touches no product with an end-to-end suite"
  end

  def skip_reason(_context), do: "the run has no repository manifest (.symphony/manifest.yml) to take the end-to-end suites from"

  @doc """
  Runs the suites `context` selects within `timeout_ms` (see the moduledoc), shell lines through
  `shell`. `context.e2e_tests_opts`: `:desktop_jobs` (`fn context, products, deadline -> t:ran/0 end`),
  the host's desktop jobs; without it a suite that needs the desktop could not run; and `:base_suite`
  (`fn context, product, deadline -> t:SymphonyElixir.Runner.BaseSuites.result/0 end`), a failing
  desktop suite on the commit the ticket branched from; without it none is compared.
  """
  @spec run(map(), pos_integer(), shell()) :: run_result()
  def run(context, timeout_ms, shell) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    {desktop, others} = Enum.split_with(selected(context), &(:desktop in &1.e2e.needs))

    ran =
      with {:ok, results, output} <- run_shells(others, shell, deadline, ""),
           {:ok, output} <- prepare(context, desktop, shell, deadline, output),
           do: run_desktop(context, desktop, deadline, results, output)

    case ran do
      {:ok, results, output, desktop_ms} -> judge(results, output, desktop_ms, context, deadline)
      {:prepare_failed, reason, output} -> {:ok, {output, 1}, %{reason: StepAnswer.reason("Failed: " <> reason)}}
      {:timeout, output} -> {:timeout, output}
      {:could_not_run, why, output} -> {:ask, could_not_run_output(output, why), question(context, why)}
    end
  end

  # The suites that run in the workspace, one after the other from their product's path.
  defp run_shells(products, shell, deadline, output), do: run_shells(products, shell, deadline, output, [])

  defp run_shells([], _shell, _deadline, output, results), do: {:ok, Enum.reverse(results), output}

  defp run_shells([product | rest], shell, deadline, output, results) do
    command = in_path(product)
    output = output <> "\n== #{product.name} (#{product.e2e.tool}): $ #{command}\n"

    case shell.(command, max(deadline - System.monotonic_time(:millisecond), 1)) do
      {:ok, {printed, status}} ->
        run_shells(rest, shell, deadline, output <> line_ended(printed), [{product, status, printed} | results])

      {:timeout, printed} ->
        {:timeout, output <> line_ended(printed) <> "(#{product.name}'s suite gave no result before the step's timeout)\n"}

      {:error, reason} ->
        {:could_not_run, "the #{product.name} end-to-end suite could not start: #{inspect(reason)}", output}
    end
  end

  defp in_path(%Product{path: ".", e2e: e2e}), do: e2e.run
  defp in_path(%Product{path: path, e2e: e2e}), do: "cd #{ProjectFiles.command_line([path])} && #{e2e.run}"

  # The manifest's `prepare` commands, in the workspace, before its desktop suites.
  defp prepare(context, [_ | _], shell, deadline, output) do
    commands = if option(context, :desktop_jobs), do: RepoManifest.prepare_commands(context.manifest), else: []
    Enum.reduce_while(commands, {:ok, output}, &prepare_with(&1, &2, shell, deadline))
  end

  defp prepare(_context, [], _shell, _deadline, output), do: {:ok, output}

  defp prepare_with(command, {:ok, output}, shell, deadline) do
    output = output <> "\n== Prepare: $ #{command}\n"

    case shell.(command, left(deadline)) do
      {:ok, {printed, 0}} ->
        {:cont, {:ok, output <> line_ended(printed)}}

      {:ok, {printed, status}} ->
        reason = "`#{command}` exited #{status}" <> with_colon(last_line(printed))
        {:halt, {:prepare_failed, reason, output <> line_ended(printed) <> "(`#{command}`, which prepares the workspace for the suites, exited #{status})\n"}}

      {:timeout, printed} ->
        {:halt, {:timeout, output <> line_ended(printed) <> "(`#{command}` gave no result before the step's timeout)\n"}}

      {:error, reason} ->
        {:halt, {:could_not_run, "`#{command}` could not start: #{inspect(reason)}", output}}
    end
  end

  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)

  defp option(context, key), do: context |> Map.get(:e2e_tests_opts, []) |> Keyword.get(key)

  # Only the host's desktop jobs run a suite that needs the desktop, as symphony-desktop. Answers how
  # long they took too.
  defp run_desktop(_context, [], _deadline, results, output), do: {:ok, results, output, 0}

  defp run_desktop(context, products, deadline, results, output) do
    case option(context, :desktop_jobs) do
      nil ->
        {:could_not_run, "a suite that needs the desktop runs only as desktop jobs of a macOS host, as symphony-desktop, and this run is on none", output}

      jobs ->
        started_ms = System.monotonic_time(:millisecond)

        ran = jobs.(context, products, deadline)
        took_ms = System.monotonic_time(:millisecond) - started_ms

        case ran do
          {:ok, ran, printed} -> {:ok, results ++ ran, output <> printed, took_ms}
          {:timeout, printed} -> {:timeout, output <> printed}
          {:could_not_run, why, printed} -> {:could_not_run, why, output <> printed}
        end
    end
  end

  # Every suite passed: the step passes. Any failing suite fails the step back to the code, with
  # what each printed at the end of the output, unless none of the failures is the ticket's.
  defp judge(results, output, desktop_ms, context, deadline) do
    failing =
      for {product, status, printed} <- results, not passed?(product, status, printed) do
        failure = %{product: product, status: status, printed: printed}
        Map.put(failure, :on_base, on_base(failure, context, desktop_ms, deadline))
      end

    case {failing, Enum.reject(failing, &match?({:same, _tests}, &1.on_base))} do
      {[], []} -> {:ok, {output, 0}}
      {failing, []} -> {:ask, output <> summary(failing), base_question(context, same_tests(failing))}
      {failing, own} -> {:ok, {output <> summary((failing -- own) ++ own), 1}, details(failures(own))}
    end
  end

  defp same_tests(failing), do: for(%{on_base: {:same, tests}} <- failing, test <- tests, do: test)

  defp passed?(%Product{e2e: %{tool: "xcuitest"}}, 0, printed), do: not XcodeOutput.ran_none?(printed)
  defp passed?(_product, status, _printed), do: status == 0

  # What the same suite says where the ticket branched: nil for a suite that is never run there,
  # `{:not_run, why}`, `{:own, its own failing tests, the ones that fail there too}`, `{:same, tests}`
  # when none is the ticket's, or `{:unreadable, :passed | :failed | :unnamed}`, how it ended there.
  defp on_base(%{product: product} = failure, context, desktop_ms, deadline) do
    base_suite = if :desktop in product.e2e.needs, do: option(context, :base_suite)

    cond do
      is_nil(base_suite) -> nil
      left(deadline) < 2 * desktop_ms -> {:not_run, "the step's time left is too short"}
      true -> context |> base_suite.(product, deadline) |> compare(failure)
    end
  end

  defp compare({:not_run, _why} = not_run, _failure), do: not_run

  defp compare({:ran, status, printed}, failure) do
    own = XcodeOutput.failing_tests(failure.printed)
    base = if passed?(failure.product, status, printed), do: [], else: XcodeOutput.failing_tests(printed)

    case {own, base} do
      {nil, nil} -> {:same, []}
      # The ticket's run named its failing tests, so the host can run them.
      {_own, nil} -> {:unreadable, :unnamed}
      {own, []} -> passed_on_base(own, failure.printed, printed)
      {own, base} -> failed_on_base(own || [], base, failure.printed, printed)
    end
  end

  defp passed_on_base(own, own_printed, printed) do
    if own == nil or ran_fewer?(own_printed, printed), do: {:unreadable, :passed}, else: {:own, own, []}
  end

  defp failed_on_base(own, base, own_printed, printed) do
    cond do
      # Every test failing on both sides, whatever tests each holds, is a host that cannot run the suite.
      XcodeOutput.all_failed?(printed) and XcodeOutput.all_failed?(own_printed) -> {:same, own}
      own == [] or ran_fewer?(own_printed, printed) -> {:unreadable, :failed}
      own -- base == [] -> {:same, own}
      true -> {:own, own -- base, Enum.filter(own, &(&1 in base))}
    end
  end

  defp ran_fewer?(printed, base_printed), do: ran(printed) < ran(base_printed)

  defp ran(printed), do: printed |> XcodeOutput.results() |> Map.values() |> Enum.concat() |> length()

  # What each failing suite says of its failure, its failing tests last, for the code step and the person.
  defp summary(failing) do
    suites =
      Enum.map_join(Enum.take(failing, @failures_max), "", fn failure ->
        "- the #{failure.product.name} suite (#{failure.product.e2e.tool}), exit status #{failure.status}:\n" <>
          note(failure.on_base) <> (failure |> said() |> elem(1) |> indent())
      end)

    "\nWhat each failing suite printed:\n" <> suites
  end

  defp note(nil), do: ""
  defp note({:not_run, why}), do: "  It was not run #{@branched}, to tell whose failure it is: #{why}.\n"
  defp note({:unreadable, :passed}), do: "  It passes #{@branched}.\n"
  defp note({:unreadable, :failed}), do: "  It fails #{@branched} too, but the two runs' failing tests could not be compared.\n"
  defp note({:unreadable, :unnamed}), do: "  #{String.capitalize(@branched)} it failed without naming a test, so there is nothing to compare.\n"
  defp note({:own, _own, []}), do: "  These tests do not fail #{@branched}:\n"
  defp note({:own, _own, shared}), do: "  Not the ticket's, they fail #{@branched} too: #{listed(shared, @tests_max)}.\n  These tests do not fail there:\n"
  defp note({:same, _tests}), do: "  Not the ticket's, it fails the same way #{@branched}:\n"

  defp listed(tests, most) do
    more = if length(tests) > most, do: " and #{length(tests) - most} more", else: ""
    (tests |> Enum.take(most) |> Enum.join(", ")) <> more
  end

  # The line that says why a suite failed, nil when it printed nothing, and its failing tests with
  # their messages: the ticket's own when they are known, the tests its tool named, else the last
  # lines it printed.
  defp said(failure) do
    case tests(failure) do
      [] ->
        {last_line(failure.printed), last_lines(failure.printed)}

      tests ->
        lines = Enum.map(tests, &String.slice(&1, 0, @test_chars))
        more = if length(lines) > @tests_max, do: ["and #{length(lines) - @tests_max} more"], else: []
        {hd(lines), Enum.join(Enum.take(lines, @tests_max) ++ more, "\n")}
    end
  end

  defp tests(%{status: 0}), do: [@ran_no_test]
  defp tests(%{on_base: {:own, own, _shared}, printed: printed}), do: with_messages(own, printed)

  defp tests(%{printed: printed}) do
    case XcodeOutput.failing_tests(printed) do
      nil -> for failure <- TestRunner.failures_in_output(printed), do: failure.test <> with_colon(List.first(failure.lines))
      tests -> with_messages(tests, printed)
    end
  end

  defp with_messages(tests, printed) do
    messages = XcodeOutput.messages(printed)
    Enum.map(tests, &(&1 <> with_colon(Map.get(messages, &1))))
  end

  defp with_colon(nil), do: ""
  defp with_colon(text), do: ": " <> text

  defp indent(""), do: "    (it printed nothing)\n"
  defp indent(text), do: text |> String.split("\n") |> Enum.map_join("", &"    #{&1}\n")

  defp last_line(printed) do
    case last_lines(printed) do
      "" -> nil
      lines -> lines |> String.split("\n") |> List.last()
    end
  end

  # The last lines a suite printed, bounded.
  defp last_lines(printed) do
    printed
    |> String.split(["\r\n", "\n"])
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.take(-@printed_lines)
    |> Enum.join("\n")
    |> String.slice(-@printed_chars, @printed_chars)
  end

  defp failures(failing) do
    for failure <- Enum.take(failing, @failures_max) do
      %{product: String.slice(failure.product.name, 0, 200), tool: failure.product.e2e.tool, exit_status: failure.status}
      |> put_said(said(failure))
    end
  end

  # A suite that printed nothing has no `printed`: the ledger keeps no blank text.
  defp put_said(failure, {nil, _lines}), do: failure
  defp put_said(failure, {first, lines}), do: Map.merge(failure, %{first: first, printed: String.slice(lines, 0, @printed_chars)})

  @doc """
  What the step's failed `step.completed` says of the suites that failed: `reason`, one line naming
  each suite (its product and tool) and how it ended, and `failures` (`t:failure/0`), each with its
  failing tests, or the last lines it printed.
  """
  @spec details([failure()]) :: %{reason: String.t(), failures: [failure()]}
  def details(failures) do
    named =
      Enum.map_join(failures, "; ", fn failure ->
        "the #{failure.product} suite (#{failure.tool}) exited #{failure.exit_status}" <> with_colon(Map.get(failure, :first))
      end)

    %{reason: StepAnswer.reason("Failed: " <> named), failures: Enum.map(failures, &Map.delete(&1, :first))}
  end

  defp could_not_run_output(output, why), do: output <> "\n(could not run: #{why})\n"

  defp line_ended(""), do: ""
  defp line_ended(text), do: if(String.ends_with?(text, "\n"), do: text, else: text <> "\n")

  @doc """
  The Question the step pauses on when it could not run, with `why` in plain words: the host's
  desktop could not run a suite (the run is on no macOS host, or the host refused or could not run
  it), or a suite could not start. Neither answer passes the step: running it again, once it works,
  is recommended; the other sends the person's words to the code step.
  """
  @spec question(map(), String.t()) :: map()
  def question(context, why) do
    name = Map.get(context, :identifier) || "this ticket"
    problem = why |> PlainWords.scrub() |> String.slice(0, @why_chars)

    %{
      title: String.slice("#{name}: the end-to-end tests could not run", 0, 120),
      question: "The end-to-end tests of #{name} could not run, so the run stopped before it pushed anything. Should Symphony run them again?",
      why:
        "The change touches a product whose end-to-end suite must pass before the hand off, and it could not run: " <>
          problem <> ". Symphony never counts an end-to-end suite as passed without running it, so nothing was pushed.",
      if_unanswered: "#{name} stays paused before its hand off, and nothing is pushed.",
      recommendation_reason: "Once what stopped it works again, running the suites again lets the run hand off with them passed.",
      options: again_or_back(name)
    }
  end

  @doc """
  The Question the step pauses on when it ran out of time `times` times in a row, `excerpt` the last
  lines it printed. Neither answer passes the step: running it again is recommended.
  """
  @spec timeout_question(map(), pos_integer(), String.t()) :: map()
  def timeout_question(context, times, excerpt) do
    name = Map.get(context, :identifier) || "this ticket"

    %{
      title: String.slice("#{name}: the end-to-end tests gave no result #{times} times", 0, 120),
      question: "The end-to-end tests of #{name} stopped at their time limit #{times} times in a row. Should Symphony run them again?",
      why:
        "Symphony ran the end-to-end tests of #{name} #{times} times and each time they ran out of time before they finished. It never counts them as passed " <>
          "without a result, so nothing was pushed. The last lines they printed: #{excerpt}. The full output is on the ticket's timeline.",
      if_unanswered: "#{name} stays paused before its hand off, and nothing is pushed.",
      recommendation_reason: "The run hands off only once they pass, and what slowed them down may be over.",
      options: again_or_back(name)
    }
  end

  defp again_or_back(name) do
    [
      %{
        label: @run_again,
        effect: "Symphony runs the end-to-end tests of #{name} again.",
        recommended: true,
        tradeoffs: [%{kind: "risk", text: "It stops here again while the problem lasts."}]
      },
      %{
        label: SymphonyElixir.PhaseSteps.back_to_code(),
        effect: "Symphony sends your answer to the run's code step, which works on #{name} again before the suites run.",
        recommended: false,
        tradeoffs: [%{kind: "cost", text: "The run goes back to writing the code, and the end-to-end tests run again after it."}]
      }
    ]
  end

  @doc """
  The Question the step pauses on when none of its failures is the ticket's: `tests`, as xcodebuild's
  closing list names them, fail on this host where the ticket branched too, or the host could not run
  that commit's suite (none may be named). Going on past them is recommended; the person's own words
  go to the code step.
  """
  @spec base_question(map(), [String.t()]) :: map()
  def base_question(context, tests) do
    name = Map.get(context, :identifier) || "this ticket"
    named = if tests == [], do: "", else: " The tests that fail: #{tests |> Enum.map(&plain_test/1) |> listed(@question_tests_max)}."

    %{
      title: String.slice("#{name}: the end-to-end tests fail without its change too", 0, 120),
      question: "The end-to-end tests of #{name} fail on this run's Mac host, and they fail there on the code it branched from too. Should Symphony go on past them?",
      why:
        "Symphony ran the failing tests on this run's Mac host once more, on the code #{name} branched from, without its change, and they failed there too. " <>
          "So the host or the base branch is broken, not #{name}, and it needs a person to look." <> named,
      if_unanswered: "#{name} stays paused before its hand off, and nothing is pushed.",
      recommendation_reason: "The change did not break them, and its pull request's own checks still run before it merges.",
      options: [
        %{
          label: SymphonyElixir.PhaseSteps.go_on_past(),
          effect: "Symphony counts the end-to-end tests as done on #{name} and runs the next step.",
          recommended: true,
          tradeoffs: [%{kind: "risk", text: "What these tests check is not checked on this run."}]
        },
        %{
          label: @run_again,
          effect: "Symphony runs the end-to-end tests of #{name} again, once the host or the base branch is fixed.",
          recommended: false,
          tradeoffs: [%{kind: "cost", text: "It stops here again while they stay broken."}]
        }
      ]
    }
  end

  # `HomeTests.testDrag()` reads as a file name to the questions' check of plain words.
  defp plain_test(test) do
    case test |> String.trim_trailing("()") |> String.split(".") do
      [suite, method] -> PlainWords.scrub("#{method} in #{suite}")
      _other -> PlainWords.scrub(test)
    end
  end
end
