defmodule SymphonyElixir.PhaseSteps.EndToEndTests do
  @moduledoc """
  The End-to-end tests step of a coding run: Symphony's own machine step command
  (`SymphonyElixir.Config.Schema.Phases.e2e_tests_command/0`) that runs the end-to-end scenarios a
  change reaches.

  Which suites exist is declared in one place, the repository's manifest: each scenario with a `run`
  line (`scenarios[]`, `SymphonyElixir.RepoManifest.Scenario`), its tool, the line that runs it from
  its `dir`, what it needs (`needs`) and what it covers. The step runs (`selected/1`) the whole suite
  of every scenario the change reaches (`SymphonyElixir.StepList.e2e_scenarios/2`; a change to the
  manifest reaches none); which of a suite's tests run is the tool's own business, never the
  step's. It is skipped with the reason when the change reaches no scenario, or only suites this
  run's host cannot run (`skip_reason/1`).

  A suite that needs the desktop (`needs: [desktop]`, an XCUITest suite) runs only through the macOS
  host's desktop jobs, as `symphony-desktop`, the desktop user: a remote run on a macOS host runs it
  as a desktop job of the host's agent (`SymphonyElixir.Runner.DesktopJobs`, which the walk hands
  the step as `:desktop_jobs` in `e2e_tests_opts`), from the scenario's `dir` in the workspace. A run
  anywhere else has no desktop to run it on, so it leaves that suite to CI, which runs the
  scenarios a pull request reaches, and says so in its output. Any other suite runs in the
  workspace through the step's shell runner, from the scenario's `dir`.

  The manifest's `prepare` commands run in the workspace before its desktop suites, so a test file
  the code step added is built; one that fails fails the step back to the code with its output.

  Every suite's output is the step's output. All passing passes the step; an XCUITest suite that
  exits 0 but says it ran no test, or only skipped ones, has not passed. Any failing suite fails the step back
  to its `on_fail` (`code`) with the output, which ends with each failing suite's failing tests and
  their messages (its first and last lines when it names none), which the code step's prompt carries; the
  step's `step.completed` names each failing suite in its `reason` and keeps them in `failures`
  (`details/1`).

  A failing suite is the ticket's: it goes back to the code. The step never runs a suite again on
  the commit the ticket branched from to tell whose failure it is. That commit is on the base branch,
  whose CI already ran these suites: a red base branch is Symphony's own watch
  (`SymphonyElixir.MainWorkflows` files its fix ticket at the top of the queue), not this step's.

  The step never passes by default. When it could not run (the host refused or could not run a
  suite, or one could not start), it answers `{:ask, output, question}`: the step ends `paused` on a
  Question the Director's Inbox shows, naming the cause (`question/2`), and the run stops before
  Hand off, so nothing is pushed. The answer runs it again, or sends the person's words back to the
  code step. The Question of a step that ran out of time (`timeout_question/3`) offers the same two.
  """

  alias SymphonyElixir.CommandOutput
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.HumanActions.PlainWords
  alias SymphonyElixir.PhaseSteps.StepAnswer
  alias SymphonyElixir.{ProjectFiles, RepoManifest, StepList}
  alias SymphonyElixir.RepoManifest.Scenario
  alias SymphonyElixir.Runner.{MemoryKills, SecretRedaction}
  alias SymphonyElixir.TestRunner
  alias SymphonyElixir.TestRunner.XcodeOutput
  alias SymphonyElixir.ToolNames

  @printed_chars 1_200
  @failures_max 10
  @run_again "Run it again"
  @why_chars 600
  @tests_max 20
  @test_chars 400
  @ran_no_test "it ran no test, so it proves nothing"

  @typedoc "What `run/3` answers, before the failing suites are judged: a command's result or a Question to pause on."
  @type result :: {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:ask, String.t(), map()}

  @typedoc """
  How suites ran (the host's desktop jobs, `SymphonyElixir.Runner.DesktopJobs.run/5`, or the
  step's shell): each scenario with its suite's exit status and what it printed, and the output of
  them all; or none, when they ran past the step's time or could not run.
  """
  @type ran ::
          {:ok, [{Scenario.t(), non_neg_integer(), String.t()}], String.t()}
          | {:timeout, String.t()}
          | {:could_not_run, String.t(), String.t()}

  @typedoc "How the manifest's `prepare` commands ended (`run_prepare/4`): all passed, or how the first that did not ended."
  @type prepared ::
          {:ok, String.t()}
          | {:prepare_failed, String.t(), String.t()}
          | {:timeout, String.t()}
          | {:could_not_run, String.t(), String.t()}

  @typedoc "Runs a shell line in the workspace within a time, as the step runner's runner does."
  @type shell ::
          (String.t(), pos_integer() -> {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:error, term()})

  @typedoc """
  One suite that failed, as the step's `step.completed` keeps it (`failures`): its scenario, its
  tool, its exit status and its failing tests with their messages, else the last lines it printed.
  `first`, the first failing test, is for the step's `reason` alone.
  """
  @type failure :: %{
          required(:scenario) => String.t(),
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

  @doc "The scenarios whose suites the change of `context` (its `manifest` and `changes`) runs; none without a manifest."
  @spec selected(map()) :: [Scenario.t()]
  def selected(%{manifest: %RepoManifest{} = manifest, changes: %{changed: changed}}), do: StepList.e2e_scenarios(manifest, changed)
  def selected(_context), do: []

  @doc """
  Why the step is skipped for `context`, else nil: the run has no manifest, the change reaches no
  scenario with a suite, or every suite it reaches needs a desktop this run's host has not (CI runs
  those).
  """
  @spec skip_reason(map()) :: String.t() | nil
  def skip_reason(%{manifest: %RepoManifest{}} = context) do
    case selected(context) do
      [] -> "the change reaches no end-to-end scenario with a run line"
      scenarios -> if runnable(context, scenarios) == [], do: left_to_ci(scenarios)
    end
  end

  def skip_reason(_context), do: "the run has no repository manifest (.symphony/manifest.yml) to take the end-to-end suites from"

  @doc """
  Runs the suites `context` selects within `timeout_ms` (see the moduledoc), shell lines through
  `shell`. `context.e2e_tests_opts`: `:desktop_jobs` (`fn context, scenarios, deadline -> t:ran/0 end`),
  the host's desktop jobs; without it a suite that needs the desktop could not run.
  """
  @spec run(map(), pos_integer(), shell()) :: run_result()
  def run(context, timeout_ms, shell) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    selected = selected(context)
    runnable = runnable(context, selected)
    {desktop, others} = Enum.split_with(runnable, &desktop?/1)

    ran =
      with {:ok, results, output} <- run_shells(others, shell, deadline, left_out(selected -- runnable)),
           {:ok, output} <- prepare(context, desktop, shell, deadline, output),
           do: run_desktop(context, desktop, deadline, results, output)

    case ran do
      {:ok, results, output} -> judge(results, output, context)
      {:prepare_failed, reason, output} -> {:ok, {output, 1}, %{reason: StepAnswer.reason("Failed: " <> reason)}}
      {:timeout, output} -> {:timeout, output}
      {:could_not_run, why, output} -> {:ask, could_not_run_output(output, why), question(context, why)}
    end
  end

  # The suites this run's host can run: one that needs the desktop only through its desktop jobs.
  defp runnable(context, scenarios) do
    if option(context, :desktop_jobs), do: scenarios, else: Enum.reject(scenarios, &desktop?/1)
  end

  defp desktop?(%Scenario{needs: needs}), do: :desktop in needs

  defp left_to_ci(scenarios) do
    ids = Enum.map_join(scenarios, ", ", & &1.id)

    "the #{ids} end-to-end suite#{if length(scenarios) > 1, do: "s"} need#{if length(scenarios) == 1, do: "s"} a macOS desktop, which this run's host has not; CI runs #{if length(scenarios) > 1, do: "them", else: "it"} on the pull request"
  end

  defp left_out([]), do: ""
  defp left_out(scenarios), do: "(not run here: #{left_to_ci(scenarios)})\n"

  # The suites that run in the workspace, one after the other from their scenario's dir.
  defp run_shells(scenarios, shell, deadline, output), do: run_shells(scenarios, shell, deadline, output, [])

  defp run_shells([], _shell, _deadline, output, results), do: {:ok, Enum.reverse(results), output}

  defp run_shells([scenario | rest], shell, deadline, output, results) do
    command = in_dir(scenario)
    output = output <> "\n== #{scenario.id} (#{scenario.tool}): $ #{command}\n"

    case shell.(command, max(deadline - System.monotonic_time(:millisecond), 1)) do
      {:ok, {printed, status}} ->
        run_shells(rest, shell, deadline, output <> line_ended(printed), [{scenario, status, printed} | results])

      {:timeout, printed} ->
        {:timeout, output <> line_ended(printed) <> "(#{scenario.id}'s suite gave no result before the step's timeout)\n"}

      {:error, reason} ->
        {:could_not_run, "the #{scenario.id} end-to-end suite could not start: #{FailureCause.describe(reason)}", output}
    end
  end

  defp in_dir(%Scenario{dir: ".", run: run}), do: run
  defp in_dir(%Scenario{dir: dir, run: run}), do: "cd #{ProjectFiles.command_line([dir])} && #{run}"

  # The manifest's `prepare` commands, in the workspace, before its desktop suites.
  defp prepare(context, [_ | _], shell, deadline, output) do
    if option(context, :desktop_jobs), do: run_prepare(context.manifest, shell, deadline, output), else: {:ok, output}
  end

  defp prepare(_context, [], _shell, _deadline, output), do: {:ok, output}

  @doc """
  Runs the `manifest`'s `prepare` commands one after the other through `shell` until `deadline`
  (monotonic milliseconds), each line and what it printed added to `output`, as the step does
  before its desktop suites (the `run_e2e_tests` tool too, `SymphonyElixir.AgentTools.RunEndToEndTests`):
  `{:ok, output}` when all passed, else how the first that did not pass ended.
  """
  @spec run_prepare(RepoManifest.t(), shell(), integer(), String.t()) :: prepared()
  def run_prepare(manifest, shell, deadline, output) do
    Enum.reduce_while(RepoManifest.prepare_commands(manifest), {:ok, output}, &prepare_with(&1, &2, shell, deadline))
  end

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
        {:halt, {:could_not_run, "`#{command}` could not start: #{FailureCause.describe(reason)}", output}}
    end
  end

  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)

  defp option(context, key), do: context |> Map.get(:e2e_tests_opts, []) |> Keyword.get(key)

  # Only the host's desktop jobs run a suite that needs the desktop, as symphony-desktop.
  defp run_desktop(_context, [], _deadline, results, output), do: {:ok, results, output}

  defp run_desktop(context, scenarios, deadline, results, output) do
    case option(context, :desktop_jobs).(context, scenarios, deadline) do
      {:ok, ran, printed} -> {:ok, results ++ ran, output <> printed}
      {:timeout, printed} -> {:timeout, output <> printed}
      {:could_not_run, why, printed} -> {:could_not_run, why, output <> printed}
    end
  end

  # Every suite passed: the step passes. Any failing suite fails the step back to the code, with
  # what each printed at the end of the output.
  defp judge(results, output, context) do
    failing =
      for {scenario, status, printed} <- results, not passed?(scenario, status, printed) do
        %{scenario: scenario, status: status, printed: printed}
      end

    case failing do
      [] -> {:ok, {output, 0}}
      failing -> {:ok, {output <> summary(failing) <> run_one_hint(failing, context), 1}, details(failures(failing))}
    end
  end

  defp passed?(%Scenario{tool: "xcuitest"}, 0, printed), do: not XcodeOutput.ran_none?(printed)
  defp passed?(_scenario, status, _printed), do: status == 0

  # What each failing suite says of its failure, its failing tests last, for the code step and the person.
  defp summary(failing) do
    suites =
      Enum.map_join(Enum.take(failing, @failures_max), "", fn failure ->
        "- the #{failure.scenario.id} suite (#{failure.scenario.tool}), exit status #{failure.status}:\n" <>
          (failure |> said() |> elem(1) |> indent())
      end)

    "\nWhat each failing suite printed:\n" <> suites
  end

  # A failing desktop XCUITest suite's tests run alone with the `run_e2e_tests` tool, in a turn: named
  # as the agent of the run calls it (the step context's `harness_id`).
  defp run_one_hint(failing, context) do
    case Enum.filter(failing, &(&1.scenario.tool == "xcuitest" and :desktop in &1.scenario.needs)) do
      [] ->
        ""

      [failure | _rest] ->
        example = failure.printed |> XcodeOutput.failing_tests() |> List.wrap() |> List.first("<Class>/<test>")

        "\nRun a failing end-to-end test alone with the `#{ToolNames.call_name(Map.fetch!(context, :harness_id), "run_e2e_tests")}` tool (`scenario` #{inspect(failure.scenario.id)}, " <>
          "`tests` [#{inspect(example)}]) to check your fix before you end the turn.\n"
    end
  end

  # The line that says why a suite failed, nil when it printed nothing, and its failing tests with
  # their messages: the tests its tool named, else the first and the last lines it printed.
  defp said(failure) do
    case tests(failure) do
      [] ->
        {last_line(failure.printed), start_and_end(failure.printed)}

      tests ->
        lines = Enum.map(tests, &String.slice(&1, 0, @test_chars))
        more = if length(lines) > @tests_max, do: ["and #{length(lines) - @tests_max} more"], else: []
        {hd(lines), Enum.join(Enum.take(lines, @tests_max) ++ more, "\n")}
    end
  end

  defp tests(%{status: 0}), do: [@ran_no_test]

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
    if line = List.last(printed_lines(printed)), do: SecretRedaction.last_characters(line, @printed_chars)
  end

  # The first and the last lines a suite printed, bounded.
  defp start_and_end(printed) do
    printed |> printed_lines() |> Enum.join("\n") |> CommandOutput.keep_head_and_tail(@printed_chars)
  end

  defp printed_lines(printed), do: printed |> String.replace_invalid() |> String.split(["\r\n", "\n"]) |> Enum.reject(&(String.trim(&1) == ""))

  defp failures(failing) do
    for failure <- Enum.take(failing, @failures_max) do
      %{scenario: String.slice(failure.scenario.id, 0, 200), tool: failure.scenario.tool, exit_status: failure.status}
      |> put_said(failure |> said() |> put_memory(failure.printed))
    end
  end

  # A process killed for memory is why the suite failed, before any test it names.
  defp put_memory({_first, lines} = said, printed) do
    case MemoryKills.split(printed) do
      {_output, nil} -> said
      {_output, memory} -> {"stopped for memory: " <> memory, lines}
    end
  end

  # A suite that printed nothing has no `printed`: the ledger keeps no blank text.
  defp put_said(failure, {nil, _lines}), do: failure
  defp put_said(failure, {first, lines}), do: Map.merge(failure, %{first: first, printed: SecretRedaction.first_characters(lines, @printed_chars)})

  @doc """
  What the step's failed `step.completed` says of the suites that failed: `reason`, one line naming
  each suite (its scenario and tool) and how it ended, and `failures` (`t:failure/0`), each with its
  failing tests, or the first and the last lines it printed.
  """
  @spec details([failure()]) :: %{reason: String.t(), failures: [failure()]}
  def details(failures) do
    named =
      Enum.map_join(failures, "; ", fn failure ->
        "the #{failure.scenario} suite (#{failure.tool}) exited #{failure.exit_status}" <> with_colon(Map.get(failure, :first))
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
    problem = why |> PlainWords.scrub() |> SecretRedaction.first_characters(@why_chars)

    %{
      title: String.slice("#{name}: the end-to-end tests could not run", 0, 120),
      question: "The end-to-end tests of #{name} could not run, so the run stopped before it pushed anything. Should Symphony run them again?",
      why:
        "The change reaches an end-to-end scenario whose suite must pass before the hand off, and it could not run: " <>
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
end
