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

  Every suite's output is the step's output. All passing passes the step. Any failing suite fails
  the step back to its `on_fail` (`code`) with the output, which ends with what each failing suite
  printed (its last lines), which the code step's prompt carries; the step's `step.completed` names
  each failing suite in its `reason` and keeps them in `failures` (`details/1`).

  The step never passes by default. When it could not run (no host desktop, or the host refused or
  could not run a suite), it answers `{:ask, output, question}`: the step ends `paused` on a
  Question the Director's Inbox shows, naming the cause (`question/2`), and the run stops before
  Hand off, so nothing is pushed. The answer runs it again, or sends the person's words back to the
  code step.
  """

  alias SymphonyElixir.HumanActions.PlainWords
  alias SymphonyElixir.PhaseSteps.StepAnswer
  alias SymphonyElixir.{ProjectFiles, RepoManifest, StepList}
  alias SymphonyElixir.RepoManifest.Product

  @printed_lines 12
  @printed_chars 1_200
  @failures_max 10
  @run_again "Run it again"
  @why_chars 600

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
  tool, its exit status and the last lines it printed.
  """
  @type failure :: %{
          required(:product) => String.t(),
          required(:tool) => String.t(),
          required(:exit_status) => non_neg_integer(),
          optional(:printed) => String.t()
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
  the host's desktop jobs; without it a suite that needs the desktop could not run.
  """
  @spec run(map(), pos_integer(), shell()) :: run_result()
  def run(context, timeout_ms, shell) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    {desktop, others} = Enum.split_with(selected(context), &(:desktop in &1.e2e.needs))

    result =
      case run_shells(others, shell, deadline, "") do
        {:ok, results, output} -> run_desktop(context, desktop, deadline, results, output)
        other -> other
      end

    case judge(result) do
      {{:done, output, status}, []} -> {:ok, {output, status}}
      {{:done, output, status}, failures} -> {:ok, {output, status}, details(failures)}
      {{:timeout, output}, _none} -> {:timeout, output}
      {{:could_not_run, why, output}, _none} -> {:ask, could_not_run_output(output, why), question(context, why)}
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

  # Only the host's desktop jobs run a suite that needs the desktop, as symphony-desktop.
  defp run_desktop(_context, [], _deadline, results, output), do: {:ok, results, output}

  defp run_desktop(context, products, deadline, results, output) do
    case Keyword.get(Map.get(context, :e2e_tests_opts, []), :desktop_jobs) do
      nil ->
        {:could_not_run, "a suite that needs the desktop runs only as desktop jobs of a macOS host, as symphony-desktop, and this run is on none", output}

      jobs ->
        case jobs.(context, products, deadline) do
          {:ok, ran, printed} -> {:ok, results ++ ran, output <> printed}
          {:timeout, printed} -> {:timeout, output <> printed}
          {:could_not_run, why, printed} -> {:could_not_run, why, output <> printed}
        end
    end
  end

  # Every suite passed: the step passes. Any failing suite fails the step back to the code, with
  # what each printed at the end of the output.
  defp judge({:ok, results, output}) do
    failing =
      for {product, status, printed} <- results, status != 0 do
        %{product: product, status: status, printed: printed}
      end

    case failing do
      [] -> {{:done, output, 0}, []}
      failing -> {{:done, output <> summary(failing), 1}, failures(failing)}
    end
  end

  defp judge(result), do: {result, []}

  # What each failing suite printed, its last lines, for the code step and the person.
  defp summary(failing) do
    suites =
      Enum.map_join(Enum.take(failing, @failures_max), "", fn failure ->
        "- the #{failure.product.name} suite (#{failure.product.e2e.tool}), exit status #{failure.status}:\n" <> indent(last_lines(failure.printed))
      end)

    "\nWhat each failing suite printed:\n" <> suites
  end

  defp indent(""), do: "    (it printed nothing)\n"
  defp indent(text), do: text |> String.split("\n") |> Enum.map_join("", &"    #{&1}\n")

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
      |> put_printed(failure.printed)
    end
  end

  # A suite that printed nothing has no `printed`: the ledger keeps no blank text.
  defp put_printed(failure, printed) do
    case last_lines(printed) do
      "" -> failure
      lines -> Map.put(failure, :printed, lines)
    end
  end

  @doc """
  What the step's failed `step.completed` says of the suites that failed: `reason`, one line naming
  each suite (its product and tool) and how it ended, and `failures` (`t:failure/0`), each with the
  last lines it printed.
  """
  @spec details([failure()]) :: %{reason: String.t(), failures: [failure()]}
  def details(failures) do
    named =
      Enum.map_join(failures, "; ", fn failure ->
        ended = "the #{failure.product} suite (#{failure.tool}) exited #{failure.exit_status}"

        case Map.get(failure, :printed) do
          nil -> ended
          printed -> ended <> ": " <> (printed |> String.split("\n") |> List.last())
        end
      end)

    %{reason: StepAnswer.reason("Failed: " <> named), failures: failures}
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
      options: [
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
    }
  end
end
