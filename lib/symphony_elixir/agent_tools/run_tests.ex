defmodule SymphonyElixir.AgentTools.RunTests do
  @reruns_after_failure 3

  @moduledoc """
  The `run_tests` agent tool: runs some of the repository's test files in the run's workspace and
  returns what failed, never the raw output (`SymphonyElixir.TestRunner` and its adapters run them).

  `files` are plain paths relative to the workspace: each must be a file there, with no `..`, and a
  test file of a test runner the repository's manifest names (`manifest` in the session context,
  `SymphonyElixir.RepoManifest`) and its runner's `hosts` allow this machine (`host` in the context,
  `SymphonyElixir.MachinePlatform`); they run as the manifest's `changed` tier. A file whose last run passed runs once per round of the run's
  `code` step (`SymphonyElixir.AgentTools.CodeStep`): a round starts at the latest `step.started` of
  the step `code` this run recorded, else at the run's `run.started`. A file whose last run in the
  round failed may run again, #{@reruns_after_failure} more times, so the fix can be checked. A call
  runs the files that may run and answers, with them, the files that already passed this round
  (`passed_before`) and those that spent their reruns (`not_run`), running neither; it is refused
  only when every file spent its reruns: the step list runs the tests again once the step ends. The record is the only source: the files a call ran are
  recorded on its `tests.ran`, with the counts and the `failed_files` (the files of its failures;
  a call with one file ran fails that file when it has any failure, and a file in a failed call
  with no failure of its own counts as passed), on the ticket. A call whose runner's coverage check
  of what changed failed with every test passed records the last lines the check printed
  (`coverage_gap`, `SymphonyElixir.TestRunner.coverage_gap_lines/2`), and its files count as
  failed: they may run again once the gap is closed. The `code` step does not end `passed` while
  a file's last run in the round failed or left a coverage gap
  (`SymphonyElixir.AgentTools.CodeStep.handoff_refusal/2`).

  With `repeat` the call runs its files that many times, 2 to 50, to prove a flaky test fixed: one
  repeat after the other, all within the time of one call (`SymphonyElixir.TestRunner.timeout_ms/0`),
  and it stops at the first repeat that fails, which the answer names (`failed_repeat`). A repeat whose
  command ran out of time ends the call too, with the `repeats_passed` until then and no
  `failed_repeat`. The call records one `tests.ran`, with the counts of its last repeat that reached
  results. A file that passed once may still be repeated; one that passed as many repeats in this round
  is not repeated again, and one whose repeats failed may be, up to #{@reruns_after_failure} more times.
  A failed repeat is a failed run of its files, as any other.

  A file that holds no test (a helper) runs the manifest's `related` tests in place of its own.

  A file of an end-to-end suite (`scenarios[].test_files`) is no runner's: it is refused, naming
  `run_e2e_tests`, which runs its tests, and is never a source of the related tests either.

  A file no runner takes, or none on this host, is refused with what the tool looked for, the
  manifest's runners with the files each takes, and `manifest_check`
  (`SymphonyElixir.AgentTools.ManifestCheck`), which reads the manifest as Symphony does.

  A runner's command that reached no results (a build error, a timeout) is reported with its last
  lines and recorded nowhere, so its files may run again once fixed. In a remote run's runner the
  record is the run's reports (`SymphonyElixir.AgentTools.CodeStep`) and a runner's `secrets` are
  read from the runner's environment (`SymphonyElixir.Runner.Mcp.secret_reader/1`).
  """

  alias SymphonyElixir.AgentTools.{CodeStep, TicketRepo}
  alias SymphonyElixir.QaAgent.Selection
  alias SymphonyElixir.{RepoManifest, StepList, TestRunner}

  @max_files 50
  # DRAFT: the Director approves the words on `repeat` in `tool_spec/0` before they ship.
  @max_repeats 50
  @failure_limit 20
  # What a `tests.ran` keeps of a coverage check's output (`SymphonyElixir.TicketEvents.Types`).
  @coverage_gap_lines 20
  @coverage_gap_line_max 500

  @type error :: {:run_tests, %{String.t() => String.t()}}

  @doc "The tool's input schema, as `SymphonyElixir.Codex.DynamicTool` lists it."
  @spec tool_spec() :: map()
  def tool_spec do
    %{
      "name" => "run_tests",
      "description" =>
        "Run the repo's tests in the given test files. A file runs once per round of the code step, unless its last run in the round failed: then you may run it again, up to #{@reruns_after_failure} more times, to check your fix. " <>
          "A file that already passed in the round is not run again: the answer names it in `passed_before`. " <>
          "Returns the counts and the failures only (test, file:line and the lines that say why), never the full output, " <>
          "and records the result on the ticket as `tests.ran`. " <>
          "To prove a flaky test fixed, give `repeat`: the files run that many times, also when they passed before, and the call stops at the first repeat that fails and names it. " <>
          "The step list runs the build, the checks and the full test and coverage pass after the step ends.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ["files"],
        "properties" => %{
          "files" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => @max_files,
            "items" => %{"type" => "string"},
            "description" => "Test files, relative to the workspace. No folders, globs or `file:line`."
          },
          "repeat" => %{
            "type" => "integer",
            "minimum" => 2,
            "maximum" => @max_repeats,
            "description" => "How many times to run the files, one after the other. All repeats share one call's #{div(TestRunner.timeout_ms(), 60_000)} minutes: name only the flaky test's file."
          }
        }
      }
    }
  end

  @doc """
  Runs `args`' `files` for the session `context` (see the moduledoc). `opts`: `:test_command_runner`
  replaces the command runner (`t:SymphonyElixir.TestRunner.command_runner/0`).
  """
  @spec run(map(), map(), keyword()) :: {:ok, map()} | {:error, error()}
  def run(context, args, opts \\ []) do
    with {:ok, files} <- files_argument(Map.get(args, "files")),
         {:ok, repeat} <- repeat_argument(Map.get(args, "repeat")),
         {:ok, workspace} <- local_workspace(context),
         {:ok, ticket} <- ticket(context),
         {:ok, toolchain} <- toolchain(context),
         :ok <- in_workspace(files, workspace),
         :ok <- test_files(toolchain, files, context.manifest),
         {:ok, round} <- round_plan(context, ticket, files, repeat) do
      run_round(Map.put(round, :repeat, repeat), toolchain, workspace, ticket, context, opts)
    end
  end

  defp run_round(%{run: [], passed: passed} = round, _toolchain, _workspace, _ticket, _context, _opts) do
    {:ok,
     %{"ran" => [], "message" => "Nothing ran again: #{Enum.join(passed, ", ")} already passed in this round of the code step."}
     |> with_round(round)}
  end

  defp run_round(%{repeat: repeat} = round, toolchain, workspace, ticket, context, opts) when is_integer(repeat) do
    deadline = System.monotonic_time(:millisecond) + TestRunner.timeout_ms()

    run_once = fn ->
      timeout_ms = max(deadline - System.monotonic_time(:millisecond), 0)
      run_changed(toolchain, round.run, workspace, context, Keyword.put(opts, :timeout_ms, timeout_ms))
    end

    with {:ok, outcome, repeats} <- run_repeats(run_once, 1, repeat, nil) do
      {:ok, outcome |> response(record(outcome, ticket, context, workspace, repeats)) |> Map.merge(repeats_json(repeats)) |> with_round(round)}
    end
  end

  defp run_round(round, toolchain, workspace, ticket, context, opts) do
    with {:ok, outcome} <- run_changed(toolchain, round.run, workspace, context, opts) do
      {:ok, outcome |> response(record(outcome, ticket, context, workspace)) |> with_round(round)}
    end
  end

  # Runs the files until a repeat fails, the time is up or `repeat` have passed. The outcome is the last
  # repeat's, with the counts of the last one that reached results and the time of all of them.
  defp run_repeats(run_once, number, repeat, before) do
    with {:ok, ran} <- run_once.() do
      outcome = after_repeats(before, ran)
      repeats = fn passed, failed -> Map.reject(%{repeat: repeat, repeats_passed: passed, failed_repeat: failed}, &(elem(&1, 1) == nil)) end

      case repeat_result(ran) do
        :passed when number < repeat -> run_repeats(run_once, number + 1, repeat, outcome)
        :passed -> {:ok, outcome, repeats.(number, nil)}
        :failed -> {:ok, outcome, repeats.(number - 1, number)}
        :no_result -> {:ok, outcome, repeats.(number - 1, nil)}
      end
    end
  end

  defp after_repeats(nil, ran), do: ran
  defp after_repeats(before, %{counts: nil} = ran), do: %{ran | counts: before.counts, ran: before.ran, duration_ms: before.duration_ms, not_run: before.not_run}
  defp after_repeats(before, ran), do: %{ran | duration_ms: before.duration_ms + ran.duration_ms}

  # A failure the runner's own second try got past (`unsteady`) fails the repeat: it is what a repeat looks
  # for. A coverage gap alone does not: it is the same in each.
  defp repeat_result(%{failures: [_ | _]}), do: :failed

  defp repeat_result(%{errors: errors, counts: counts}) do
    errors = Enum.reject(errors, &Map.get(&1, :coverage_gap, false))

    cond do
      Enum.any?(errors, &(&1.ended == :failed)) -> :failed
      errors != [] or counts == nil -> :no_result
      true -> :passed
    end
  end

  defp repeats_json(%{repeat: repeat, repeats_passed: passed} = repeats) do
    answer = Map.new(repeats, fn {key, value} -> {Atom.to_string(key), value} end)

    if passed == repeat or Map.has_key?(repeats, :failed_repeat),
      do: answer,
      else:
        Map.put(
          answer,
          "repeats_message",
          "Repeat #{passed + 1} of #{repeat} reached no result (see `errors`), so the call stopped: #{passed} passed. All repeats share one call's #{div(TestRunner.timeout_ms(), 60_000)} minutes."
        )
  end

  @doc """
  Whether the session `context`'s run may end its `code` step `passed`, from the `tests.ran` its
  `run_tests` calls recorded in the step's round (`SymphonyElixir.AgentTools.CodeStep`): `:ok`, or
  `{:refused, message}` while a file's last run failed or left a coverage gap of what changed
  (`CodeStep.failed_in?/2`) and the file may still run again. The message names the files, the
  failed tests' files and the coverage check's own lines. A file that spent its reruns does not hold
  the step: the step list runs the tests again once it ends. `ticket` is the run's
  (`CodeStep.ticket/1`); the runner's record needs none.
  """
  @spec handoff_refusal(map(), TicketRepo.ticket() | nil) :: :ok | {:refused, String.t()}
  def handoff_refusal(context, ticket) do
    runs = context |> CodeStep.round_events(ticket, "tests.ran") |> Enum.filter(&is_list(Map.get(&1.payload, :files)))

    holding =
      for file <- runs |> Enum.flat_map(& &1.payload.files) |> Enum.uniq(),
          earlier = Enum.filter(runs, &(file in &1.payload.files)),
          length(earlier) <= @reruns_after_failure,
          last = List.last(earlier),
          CodeStep.failed_in?(last, file),
          do: {file, last}

    if holding == [], do: :ok, else: {:refused, handoff_message(holding)}
  end

  defp handoff_message(holding) do
    files = Enum.map(holding, &elem(&1, 0))
    failed = for {file, last} <- holding, file in Map.get(last.payload, :failed_files, []), do: file
    gap = holding |> Enum.map(&Map.get(elem(&1, 1).payload, :coverage_gap, [])) |> Enum.reject(&(&1 == [])) |> List.last()

    "The code step cannot end passed: the last run_tests of #{Enum.join(files, ", ")} in this round did not pass" <>
      if(failed != [], do: ". Tests failed in #{Enum.join(failed, ", ")}", else: "") <>
      if(gap, do: ". The runner's coverage check of what changed failed; it printed:\n" <> Enum.join(gap, "\n") <> "\n", else: "") <>
      ". The step list would fail the same way. Fix it (add tests that run the uncovered lines, or follow what the coverage check says), " <>
      "then run those files again with run_tests, and end the step once they pass."
  end

  # The files the call did not run, and why: they passed already, or spent their reruns.
  defp with_round(answer, round) do
    answer
    |> put_when(round.passed != [], "passed_before", round.passed)
    |> put_when(
      round.spent != [],
      "not_run",
      %{
        "files" => round.spent,
        "message" =>
          "#{Enum.join(round.spent, ", ")} failed #{@reruns_after_failure + 1} times in this round of the code step, the first run and #{@reruns_after_failure} reruns. Commit your work and end the turn: the step list runs the tests again."
      }
    )
  end

  defp run_changed(toolchain, files, workspace, context, opts) do
    runner_opts = [
      workspace: workspace,
      host: Map.fetch!(context, :host),
      command_runner: Keyword.get(opts, :test_command_runner),
      report_dir: Map.get(context, :agent_tmp_dir),
      secrets: Map.get(context, :secrets),
      e2e_test_files: StepList.e2e_test_files(context.manifest),
      timeout_ms: Keyword.get(opts, :timeout_ms)
    ]

    runner_opts = Enum.reject(runner_opts, &is_nil(elem(&1, 1)))

    with {:empty, :changed} <- TestRunner.run(toolchain, :changed, files, runner_opts),
         {:empty, :related} <- TestRunner.run(toolchain, :related, files, runner_opts),
         [] <- TestRunner.not_built_here(toolchain, :changed, files, runner_opts) do
      refusal(
        "no_test_runner",
        "No test runner of the repository's manifest runs #{Enum.join(files, ", ")} on this host. " <>
          "run_tests looked for a `toolchain.tests` entry that takes the file (`test_files`), runs on a #{context.host} host (`hosts`) and has the file under its `dir`. " <>
          "The manifest's runners: #{runners(toolchain)}. Call manifest_check to see them as Symphony reads them."
      )
    else
      {:ok, outcome} -> {:ok, outcome}
      not_built -> refusal("not_run_on_this_host", "There is no test to run: this host does not build #{Enum.join(not_built, ", ")}.")
    end
  end

  defp files_argument(files) when is_list(files) and files != [] and length(files) <= @max_files do
    case Enum.reject(files, &(is_binary(&1) and &1 != "")) do
      [] -> {:ok, Enum.uniq(files)}
      [bad | _rest] -> refusal("invalid_files", "#{inspect(bad)} is not a file path.")
    end
  end

  defp files_argument(_files), do: refusal("invalid_files", "`files` must list 1 to #{@max_files} test files, relative to the workspace.")

  defp repeat_argument(nil), do: {:ok, nil}
  defp repeat_argument(repeat) when repeat in 2..@max_repeats, do: {:ok, repeat}
  defp repeat_argument(_repeat), do: refusal("invalid_repeat", "`repeat` must be a whole number from 2 to #{@max_repeats}.")

  defp local_workspace(context) do
    case CodeStep.local_workspace(context) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, {:ssh_worker, worker_host}} -> refusal("unsupported_for_ssh_worker", "run_tests runs only in a local workspace; this run's is on #{worker_host}.")
      {:error, :no_workspace} -> refusal("no_workspace", "This session has no workspace.")
    end
  end

  defp ticket(context) do
    case CodeStep.ticket(context) do
      {:ok, ticket} -> {:ok, ticket}
      {:error, reason} -> refusal("no_repo", "The run's ticket names no configured repository (#{inspect(reason)}).")
    end
  end

  defp toolchain(context) do
    case Map.get(context, :manifest) do
      %RepoManifest{toolchains: [toolchain | _rest]} ->
        {:ok, toolchain}

      _none ->
        refusal(
          "no_manifest",
          "This run started with no repository manifest with a toolchain (.symphony/manifest.yml): run_tests runs the test runners it names. " <>
            "Call manifest_check to check the workspace's manifest and read its format."
        )
    end
  end

  defp in_workspace(files, workspace) do
    case Enum.find(files, &(not plain_file?(&1, workspace))) do
      nil -> :ok
      bad -> refusal("invalid_files", "#{inspect(bad)} is not a file in the workspace: name each test file by its path relative to the workspace, with no `..`, folder, glob or `file:line`.")
    end
  end

  defp plain_file?(file, workspace), do: Path.type(file) == :relative and ".." not in Path.split(file) and File.regular?(Path.join(workspace, file))

  defp test_files(toolchain, files, manifest) do
    suite_files = StepList.e2e_test_files(manifest)

    case Enum.find(files, &(not TestRunner.test_file?(toolchain, &1, :any))) do
      nil ->
        :ok

      file ->
        if Enum.any?(suite_files, &Selection.glob_match?(file, &1)), do: suite_file_refusal(file), else: not_test_file_refusal(file, toolchain)
    end
  end

  # A file of an end-to-end suite is run by the suite, never by a test runner (`scenarios[].test_files`).
  defp suite_file_refusal(file) do
    refusal(
      "invalid_files",
      "#{inspect(file)} is a file of an end-to-end suite of the repository's manifest (`scenarios[].test_files`), which no test runner runs. " <>
        "Run its tests with run_e2e_tests; the End-to-end tests step runs the whole suite after the step ends."
    )
  end

  defp not_test_file_refusal(file, toolchain) do
    refusal(
      "invalid_files",
      "#{inspect(file)} is not a test file of any test runner in the repository's manifest. " <>
        "run_tests looked in the manifest this run started with for a `toolchain.tests` entry whose `test_files` globs match the file. " <>
        "The manifest's runners: #{runners(toolchain)}. " <>
        "An entry such as `{name, tool, run, test_files: [<glob of the file>]}` in `toolchain.tests` would run it. " <>
        "Call manifest_check to see the runners Symphony reads from the workspace's manifest, and its format."
    )
  end

  # Each test runner with the files it takes, as a refusal names them.
  defp runners(%{tests: []}), do: "none (`toolchain.tests` is empty)"

  defp runners(%{tests: tests}) do
    Enum.map_join(tests, "; ", fn entry ->
      hosts = if entry["hosts"], do: ", hosts #{Enum.join(entry["hosts"], ", ")}", else: ""
      dir = if entry["dir"], do: ", dir #{entry["dir"]}", else: ""
      "#{entry["name"] || entry["tool"]} takes #{Enum.join(entry["test_files"] || [], ", ")}#{dir}#{hosts}"
    end)
  end

  # The files this call runs, and those it does not: passed already this round, or out of reruns. Refused only when
  # every file is out of reruns.
  defp round_plan(context, ticket, files, repeat) do
    runs = CodeStep.round_events(context, ticket, "tests.ran")
    # Only an earlier repeat counts against one: a file that passed once is what there is to prove.
    runs = if repeat, do: Enum.filter(runs, &Map.has_key?(&1.payload, :repeat)), else: runs
    verdicts = Enum.group_by(files, &rerun_verdict(&1, runs, repeat))
    round = %{run: Map.get(verdicts, :ok, []), passed: Map.get(verdicts, :passed, []), spent: Map.get(verdicts, :spent, [])}

    if round.run == [] and round.passed == [] do
      refusal(
        "reruns_spent",
        "#{Enum.join(round.spent, ", ")} failed #{@reruns_after_failure + 1} times in this round of the code step, the first run and #{@reruns_after_failure} reruns. Commit your work and end the turn: the step list runs the tests again."
      )
    else
      {:ok, round}
    end
  end

  # :ok when the file may run: it has not run this round, or its last run failed and its reruns are not spent.
  defp rerun_verdict(file, runs, repeat) do
    earlier = Enum.filter(runs, &(file in Map.get(&1.payload, :files, [])))

    cond do
      earlier == [] -> :ok
      passed_in?(List.last(earlier), file, repeat) -> :passed
      length(earlier) > @reruns_after_failure -> :spent
      true -> :ok
    end
  end

  defp passed_in?(event, file, nil), do: not failed_in?(event, file)
  defp passed_in?(event, file, repeat), do: not failed_in?(event, file) and event.payload.repeats_passed >= repeat

  defp failed_in?(event, file), do: CodeStep.failed_in?(event, file)

  defp record(outcome, ticket, context, workspace, repeats \\ %{})
  defp record(%{counts: nil}, _ticket, _context, _workspace, _repeats), do: nil

  defp record(outcome, ticket, context, workspace, repeats) do
    payload =
      %{
        passed: outcome.counts.passed,
        failed: outcome.counts.failed,
        skipped: outcome.counts.skipped + outcome.counts.excluded,
        duration_ms: outcome.duration_ms,
        files: outcome.ran,
        failed_files: failed_files(outcome, repeats)
      }
      |> Map.merge(repeats)

    payload = if not_run = TestRunner.not_run_of_picked(outcome), do: Map.put(payload, :tests_not_run, not_run), else: payload
    CodeStep.record(context, ticket, "tests.ran", with_coverage_gap(payload, outcome), workspace)
  end

  # A repeat that broke off with no failing test (a crash) fails every file it was given.
  defp failed_files(%{failures: [], ran: ran}, %{failed_repeat: _number}), do: ran
  defp failed_files(outcome, _repeats), do: TestRunner.failed_files(outcome)

  defp with_coverage_gap(payload, outcome) do
    case TestRunner.coverage_gap_lines(outcome, @coverage_gap_lines) do
      [] -> payload
      lines -> Map.put(payload, :coverage_gap, Enum.map(lines, &String.slice(&1, 0, @coverage_gap_line_max)))
    end
  end

  defp response(outcome, event_id) do
    {shown, hidden} = Enum.split(outcome.failures, @failure_limit)

    %{"failures" => Enum.map(shown, &failure_json/1), "recorded" => event_id}
    |> Map.merge(counts_json(outcome))
    |> put_when(hidden != [], "more_failures", "and #{length(hidden)} more")
    |> put_when(outcome.not_built_here != [], "not_run_on_this_host", outcome.not_built_here)
    |> put_when(outcome.maybe_not_built != [], "not_counted_as_run", outcome.maybe_not_built)
    |> put_when(outcome.errors != [], "errors", Enum.map(outcome.errors, &error_json/1))
  end

  defp counts_json(%{counts: nil, errors: []}), do: %{"ran" => false, "message" => "There was no test to run, so nothing was recorded."}
  defp counts_json(%{counts: nil}), do: %{"ran" => false, "message" => "No tests reached a result, so nothing was recorded: fix what `errors` names and call run_tests again."}

  defp counts_json(%{counts: counts} = outcome),
    do: %{"passed" => counts.passed, "failed" => counts.failed, "skipped" => counts.skipped, "excluded" => counts.excluded, "duration_ms" => outcome.duration_ms, "ran" => outcome.ran}

  defp failure_json(failure), do: %{"test" => failure.test, "location" => failure.location, "lines" => failure.lines}
  defp error_json(error), do: %{"runner" => error.runner, "reason" => error.reason, "lines" => error.lines}

  defp put_when(map, true, key, value), do: Map.put(map, key, value)
  defp put_when(map, false, _key, _value), do: map

  defp refusal(reason, message), do: {:error, {:run_tests, %{"reason" => reason, "message" => message}}}
end
