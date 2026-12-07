defmodule SymphonyElixir.PhaseSteps.WindowTests do
  @moduledoc """
  The Window tests step of an implementation or rework run (TP-1554): Symphony's own machine step
  command (`SymphonyElixir.Config.Schema.Phases.window_tests_command/0`) that runs the tests that
  drive an app's window, which no run can launch inside its sandbox.

  Which tests exist, and which paths each covers, is declared in one place: the manifest
  (`manifest_path/0`), never inferred from file names. The tests are XCUITest classes in
  `macos/UITests` (one UI testing bundle, `SymphonyWindowTests`). Each entry names its `script` (the
  class's source file), what it tests in plain words (`title`, which the Inbox shows), the line that
  runs it from `macos/` (`run`, `xcodebuild test` on its class, as the Mac CI build runs it), the
  paths it covers (`covers`, globs where `**` spans folders) and, optionally, why it is `off`: an
  entry that does not pass on main is never run. The step runs (`selected/1`) every entry whose
  script or covered path the change touches, every entry when the manifest itself changed, and is
  skipped with the reason when no entry covers the change (`skip_reason/1`). An entry that is off
  and covers the change (its script or a covered path) is never skipped quietly: the step ends could
  not run, naming it (`off_covering/1`). `SymphonyElixir.PhaseSteps.changes/1` reads the manifest
  with the changed files.

  A window test runs only through `xcodebuild test`, as `symphony-desktop`, the macOS host's desktop
  user: a remote run on a macOS host runs each selected test as a desktop job of the host's agent
  (`SymphonyElixir.Runner.DesktopJobs`, which the walk hands the step as `:desktop_jobs`), from the
  workspace's `macos/`, where the manifest's prepare made the tests' Xcode project with XcodeGen.
  A run anywhere else has no desktop to run them on, so the step could not run there.

  Every test's output is the step's output. All passing passes the step. Any failing test fails the
  step back to its `on_fail` (`code`) with the output, which ends with what each failing test
  printed (its last lines), which the code step's prompt carries; the step's `step.completed` names
  each failing test in its `reason` and keeps them in `failures` (`details/1`).

  The step never passes by default. When it could not run (no host desktop, the host refused or
  could not run a test, or a test the change needs is off), it answers `{:ask, output, question}`:
  the step ends `paused` on a Question the Director's Inbox shows, naming the cause as it is
  (`question/3`: the host's desktop, or the off test), and the run stops before Hand off, so nothing
  is pushed. The answer runs it again, or sends the person's words back to the code step.
  """

  alias SymphonyElixir.HumanActions.PlainWords
  alias SymphonyElixir.PhaseSteps.StepAnswer
  alias SymphonyElixir.QaAgent.Selection

  @manifest_path "macos/Tests/window-tests.json"
  @printed_lines 12
  @printed_chars 1_200
  @failures_max 10
  @run_again "Run it again"
  @why_chars 600

  @typedoc """
  One declared window test: the script, what it tests in plain words, the line that runs it from
  `macos/`, the globs of the paths it covers and, when set, why it is off.
  """
  @type entry :: %{script: String.t(), title: String.t(), run: String.t(), covers: [String.t()], off: String.t() | nil}

  @typedoc "A workspace's manifest, read (`parse/1`): its entries, or why it can't be read."
  @type manifest :: {:ok, [entry()]} | {:error, String.t()}

  @typedoc "What `run_entries/4` answers, as a command's result or a Question to pause on."
  @type result :: {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:ask, String.t(), map()}

  @typedoc """
  How the host's desktop jobs ran the tests (`SymphonyElixir.Runner.DesktopJobs.run/5`): each
  test with its exit status and what it printed, and the output of them all; or none, when they
  ran past the step's time or could not run.
  """
  @type ran ::
          {:ok, [{entry(), non_neg_integer(), String.t()}], String.t()}
          | {:timeout, String.t()}
          | {:could_not_run, String.t(), String.t()}

  @typedoc """
  One test that failed, as the step's `step.completed` keeps it (`failures`): its script and title,
  its exit status and the last lines it printed.
  """
  @type failure :: %{
          required(:script) => String.t(),
          required(:title) => String.t(),
          required(:exit_status) => non_neg_integer(),
          optional(:printed) => String.t()
        }

  @typedoc """
  What `run/2` answers the step runner: `run_entries/4`'s result, and when tests failed, with what
  the step's `step.completed` says of them (`details/1`: `reason` and `failures`).
  """
  @type run_result :: result() | {:ok, {String.t(), integer()}, map()}

  @doc "Where a workspace declares its window tests."
  @spec manifest_path() :: String.t()
  def manifest_path, do: @manifest_path

  @doc """
  Reads the manifest's text: a JSON object whose `tests` list holds one object per test, with
  `script`, `title`, `run` and `covers` (a list), and an optional `off`.
  """
  @spec parse(String.t()) :: manifest()
  def parse(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{"tests" => tests}} when is_list(tests) -> entries(tests, [])
      {:ok, _other} -> {:error, "#{@manifest_path} has no `tests` list"}
      {:error, _reason} -> {:error, "#{@manifest_path} is not JSON"}
    end
  end

  defp entries([], acc), do: {:ok, Enum.reverse(acc)}

  defp entries([%{"script" => script, "title" => title, "run" => run, "covers" => covers} = test | rest], acc)
       when is_binary(script) and is_binary(title) and is_binary(run) and is_list(covers) do
    off = Map.get(test, "off")

    if Enum.all?(covers, &is_binary/1) and (is_nil(off) or is_binary(off)),
      do: entries(rest, [%{script: script, title: title, run: run, covers: covers, off: off} | acc]),
      else: {:error, "#{@manifest_path}: the test #{script} has a `covers` that is not a list of paths, or an `off` that is not a text"}
  end

  defp entries([_test | _rest], _acc), do: {:error, "#{@manifest_path}: every test needs a `script`, a `title`, a `run` and a `covers` list"}

  @doc """
  The tests `changes` selects: those on whose script, or a path they cover, changed,
  and every one on when the manifest itself changed. None without a readable manifest.
  """
  @spec selected(map()) :: [entry()]
  def selected(%{window_tests: {:ok, entries}, changed: changed}) do
    Enum.filter(entries, &(is_nil(&1.off) and (@manifest_path in changed or covers?(&1, changed))))
  end

  def selected(_changes), do: []

  defp covers?(entry, changed), do: Enum.any?(changed, fn path -> path == entry.script or Enum.any?(entry.covers, &Selection.glob_match?(path, &1)) end)

  @doc """
  The tests that are off and cover `changes` (their script or a path they cover). The
  step never skips them: it can't run them, so it stops and says so. A change to the manifest alone
  is not one of them, so a change that turns one test on runs it without stopping for those still off.
  """
  @spec off_covering(map()) :: [entry()]
  def off_covering(%{window_tests: {:ok, entries}, changed: changed}) do
    Enum.filter(entries, &(is_binary(&1.off) and covers?(&1, changed)))
  end

  def off_covering(_changes), do: []

  @doc """
  Why the step is skipped for `changes`, else nil: the workspace declares no window tests, or
  nothing a test covers changed. A change a test that is off covers is not a skip: the
  step can't run that test, so it ends could not run (`run/2`), and the run never hands off with a
  window test unrun. A manifest that can't be read is not a skip either: the step runs and fails,
  naming why.
  """
  @spec skip_reason(map()) :: String.t() | nil
  def skip_reason(%{window_tests: {:error, _why}}), do: nil

  def skip_reason(%{window_tests: {:ok, _entries}} = changes) do
    if selected(changes) == [] and off_covering(changes) == [], do: "nothing a window test covers changed"
  end

  def skip_reason(_changes), do: "the workspace declares no window tests (#{@manifest_path})"

  @doc """
  Runs the selected tests of `context` (a step runner context with `changes`) within `timeout_ms`
  (see the moduledoc). `context.window_tests_opts`: `:desktop_jobs` (`fn context, tests, deadline
  -> t:ran/0 end`), the host's desktop jobs; without it the tests could not run.
  """
  @spec run(map(), pos_integer()) :: run_result()
  def run(%{changes: %{window_tests: {:error, why}}}, _timeout_ms), do: {:ok, {"The window tests could not be read: #{why}.\n", 1}}

  def run(context, timeout_ms) do
    case run_judged(context, selected(context.changes), off_covering(context.changes), timeout_ms) do
      {result, []} -> result
      {{:ok, done}, failures} -> {:ok, done, details(failures)}
    end
  end

  @doc """
  Runs `tests` as `run/2` does, and ends could not run, naming them, when `off` (tests that are off)
  is not empty. `run/2` runs the tests the change selects; a CI Fix run's failed-check step
  (`SymphonyElixir.PhaseSteps.FailedCheck`) runs the ones that failed on GitHub.
  """
  @spec run_entries(map(), [entry()], [entry()], pos_integer()) :: result()
  def run_entries(context, tests, off, timeout_ms), do: context |> run_judged(tests, off, timeout_ms) |> elem(0)

  # The result, with the tests that failed (`t:failure/0`), none when none did.
  defp run_judged(context, tests, off, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    {result, failures} =
      case if(tests == [], do: {:ok, [], ""}, else: run_tests(context, tests, deadline)) do
        {:ok, results, output} -> judge(results, output)
        result -> {result, []}
      end

    {answer(context, result, off), failures}
  end

  defp answer(context, result, off) do
    case {result, off} do
      {{:done, output, 0}, [_ | _]} -> ask(context, output, :off, off_why(off))
      {{:done, output, status}, _off} -> {:ok, {output, status}}
      {{:timeout, output}, _off} -> {:timeout, output}
      {{:could_not_run, why, output}, off} -> ask(context, output, :desktop, with_off(why, off))
    end
  end

  defp ask(context, output, cause, why), do: {:ask, could_not_run_output(output, why), question(context, cause, why)}

  # A stop for another cause still names the off tests the change needs, so the answer covers both.
  defp with_off(why, []), do: why
  defp with_off(why, off), do: why <> "; and " <> off_why(off)

  # The tests the change needs that are off: the run stops rather than hand off with them unrun.
  defp off_why(off) do
    names = Enum.map_join(off, "; ", &"the #{&1.title} (#{&1.off})")
    "the change touches what a window test covers that is off until it passes on main: #{names}"
  end

  # Only the host's desktop jobs run window tests, as symphony-desktop.
  defp run_tests(context, tests, deadline) do
    case Keyword.get(Map.get(context, :window_tests_opts, []), :desktop_jobs) do
      nil -> {:could_not_run, "window tests run only as desktop jobs of a macOS host, as symphony-desktop, and this run is on none", ""}
      run -> run.(context, tests, deadline)
    end
  end

  # Every test passed: the step passes. Any failing test fails the step back to the code, with what
  # each printed at the end of the output.
  defp judge(results, output) do
    case for({test, status, printed} <- results, status != 0, do: %{test: test, status: status, printed: printed}) do
      [] -> {{:done, output, 0}, []}
      failing -> {{:done, output <> summary(failing), 1}, failures(failing)}
    end
  end

  # What each failing test printed, its last lines, for the code step and the person.
  defp summary(failing) do
    tests =
      Enum.map_join(Enum.take(failing, @failures_max), "", fn failure ->
        "- the #{failure.test.title} (#{failure.test.script}), exit status #{failure.status}:\n" <> indent(last_lines(failure.printed))
      end)

    "\nWhat each failing test printed:\n" <> tests
  end

  defp indent(""), do: "    (it printed nothing)\n"
  defp indent(text), do: text |> String.split("\n") |> Enum.map_join("", &"    #{&1}\n")

  # The last lines a test printed, bounded.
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
      %{script: String.slice(failure.test.script, 0, 500), title: String.slice(failure.test.title, 0, 500), exit_status: failure.status}
      |> put_printed(failure.printed)
    end
  end

  # A test that printed nothing has no `printed`: the ledger keeps no blank text.
  defp put_printed(failure, printed) do
    case last_lines(printed) do
      "" -> failure
      lines -> Map.put(failure, :printed, lines)
    end
  end

  @doc """
  What the step's failed `step.completed` says of the tests that failed: `reason`, one line naming each test (its title and script) and
  how it ended, and `failures` (`t:failure/0`), each with the last lines it printed.
  """
  @spec details([failure()]) :: %{reason: String.t(), failures: [failure()]}
  def details(failures) do
    named =
      Enum.map_join(failures, "; ", fn failure ->
        ended = "the #{failure.title} (#{failure.script}) exited #{failure.exit_status}"

        case Map.get(failure, :printed) do
          nil -> ended
          printed -> ended <> ": " <> (printed |> String.split("\n") |> List.last())
        end
      end)

    %{reason: StepAnswer.reason("Failed: " <> named), failures: failures}
  end

  defp could_not_run_output(output, why), do: output <> "\n(could not run: #{why})\n"

  @doc """
  The Question the step pauses on when it could not run, for its `cause`, with `why` in plain
  words. Neither answer passes the step: it runs again, or the person's words go to the code step.

  - `:desktop`: the host's desktop could not run the tests (the run is on no macOS host, or the
    host refused or could not run a test). Running them again, once it works, is recommended.
  - `:off`: the change touches what a test covers that is off until it passes on main. The host is
    not at fault and running again stops again while the test stays off in the change's manifest,
    so sending it to the code step is recommended.
  """
  @spec question(map(), :desktop | :off, String.t()) :: map()
  def question(context, cause, why) do
    name = Map.get(context, :identifier) || "this ticket"
    problem = why |> PlainWords.scrub() |> String.slice(0, @why_chars)
    words = wording(cause, name)

    %{
      title: String.slice("#{name}: #{words.title}", 0, 120),
      question: words.question,
      why: words.why <> problem <> ". Symphony never counts a window test as passed without running it, so nothing was pushed.",
      if_unanswered: "#{name} stays paused before its hand off, and nothing is pushed.",
      recommendation_reason: words.reason,
      options: [
        %{
          label: @run_again,
          effect: "Symphony runs the window tests of #{name} again on the host's desktop.",
          recommended: cause != :off,
          tradeoffs: [%{kind: "risk", text: words.again_risk}]
        },
        %{
          label: SymphonyElixir.PhaseSteps.back_to_code(),
          effect: "Symphony sends your answer to the run's code step, which works on #{name} again before the tests run.",
          recommended: cause == :off,
          tradeoffs: [%{kind: "cost", text: "The run goes back to writing the code, and the window tests run again after it."}]
        }
      ]
    }
  end

  defp wording(:desktop, name) do
    %{
      title: "the window tests could not run on the host's desktop",
      question: "The window tests of #{name} could not run on the host's desktop, so the run stopped before it pushed anything. Should Symphony run them again?",
      why: "The change touches tests that drive an app window, and those run only on a macOS host's desktop. They could not run there: ",
      reason: "Once the host's desktop works again, running the tests again lets the run hand off with them passed.",
      again_risk: "It stops here again while the host's desktop still has the problem."
    }
  end

  defp wording(:off, name) do
    %{
      title: "a window test this change needs is turned off",
      question:
        "The change of #{name} touches what a window test checks, and that test is turned off until it is seen passing on the main branch. The run stopped before it pushed anything. What should the run do?",
      why: "The host's desktop works; the test is off, so Symphony cannot run it for this change: ",
      reason: "Running again stops again while the test is off; the code step can leave out what the test covers, or bring in the main branch once a later change turned the test on.",
      again_risk: "It stops here again while the test is still off in this change's list of window tests."
    }
  end
end
