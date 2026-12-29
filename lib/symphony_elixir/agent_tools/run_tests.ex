defmodule SymphonyElixir.AgentTools.RunTests do
  @max_files 20
  @max_repeats 50

  @moduledoc """
  The `run_tests` agent tool: runs some of the repository's test files, or some tests of them, in the
  run's workspace and returns what failed (`SymphonyElixir.TestRunner` and its adapters run them). It also
  names the file that holds all its commands printed (`whole_output`), passed or failed, so what a test
  prints can be read, and a runner whose results no reader understands hides nothing.

  `files` are plain paths relative to the workspace, or to a folder a part of the manifest owns (its
  product's, when the agent works in there): one that is no file of the workspace's root but is one in
  exactly one of those folders is that file, by its workspace-relative path from then on. Each must be
  a file, with no `..`, and a test file of a test runner the repository's manifest names (`manifest` in the session context,
  `SymphonyElixir.RepoManifest`) and its runner's `hosts` allow this machine (`host` in the context,
  `SymphonyElixir.MachinePlatform`); they run as the manifest's `changed` tier. A new file git does not
  track yet runs as any other. `tests` are single tests, each a `file` and the `name` `list_tests`
  gives it (`SymphonyElixir.TestRunner.run_picked/3`): a name the file does not hold is refused with the
  ones it does, and so is a test its runner cannot run alone. A call names at most #{@max_files} files
  and tests: the full suite is CI's.

  ## When a file or a test runs again

  A file or a test runs again as soon as anything its result rests on changed since its last run, as
  often as that takes: the workspace's files, uncommitted and untracked ones included, or the services
  the run started (`SymphonyElixir.AgentTools.WorkspaceState`, kept on each `tests.ran` as
  `workspace_state`). Unchanged, its result is the one it had, so it is refused with that result, unless
  its command broke or gave no result then (`command_errors`): what stopped it may be outside that state
  (dependencies in a folder git ignores), so it runs again. A test
  of a file that passed whole in the same state passed with it. A call runs what may run and names the
  rest (`not_run`); it is refused only when nothing may. Runs are compared within a round of the run's
  `code` step (`SymphonyElixir.AgentTools.CodeStep`): a round starts at the latest `step.started` of the
  step `code` this run recorded, else at the run's `run.started`. `repeat` runs whatever it is given.

  ## The record

  The record is the only source: what a call ran is recorded on the ticket as `tests.ran`, with the
  counts; the whole files as `files` and `failed_files` (the files of its failures; a call with one file
  ran fails that file when it has any failure, a failure no file can be told for fails every file of its
  command, and a file beside them counts as passed), and, as an event of its own, the single tests as `tests` and `failed_tests`
  (`<file>: <name>`), which names no `files`, so a test that passed alone never counts as its file's
  pass. A call whose runner's coverage check of what changed failed with every test passed records the
  last lines the check printed (`coverage_gap`, `SymphonyElixir.TestRunner.coverage_gap_lines/2`), and
  its files count as failed. A command that failed with no failing test (a build error, a crash) counts
  as one failed test and fails every file and test it was given; one that gave no result (a timeout, a
  tool this host lacks) records them as `files_without_result` or `tests_without_result`: they did not
  pass, and may run again at once. So does a command that failed some tests and is not known to have reached
  these (a crash after the failure): the answer names them in `no_result`. `command_errors` keeps why, with the start and the end of what the
  command printed; the answer's `errors` carry the `exit_status` and more of the same lines. The `code` step does not end `passed` while a file or a test of the round
  failed last (`handoff_refusal/2`).

  With `repeat` the call runs its files and tests that many times, 2 to #{@max_repeats}, to prove a flaky
  test fixed: one repeat after the other, all within the time of one call
  (`SymphonyElixir.TestRunner.timeout_ms/0`), and it stops at the first repeat that fails, which the
  answer names (`failed_repeat`). A repeat whose command ran out of time ends the call too, with the
  `repeats_passed` until then and no `failed_repeat`; so does one in which every test was skipped, which
  the answer says. The call records the counts of its last repeat: one
  that gave no result passed nothing, whatever the ones before it did. The file of the whole output holds
  every repeat's. Of a call with whole files and
  single tests, each event says how its own went.

  Each failure of the answer whose test the results name for certain carries its `file` and `name`, as
  `tests` takes them. A test that failed and passed when its runner itself ran it again (Playwright's `retries`)
  counts as passed and is named, with why it failed, in the answer's `flaky`; with `repeat` it fails the repeat.

  On a host, the services a file's runner needs (its own `services`, else the ones the manifest says the
  tests need) are started before it when they do not run yet, and stay for the run
  (`SymphonyElixir.Runner.RunServices.start_for_tests/6`). The tests have their own place on each (their own
  database), so what the run's app stored is never in it. One that does not start is an error naming it,
  with its own cause: the files got no result, never a failed test.

  A file that holds no test (a helper) runs the manifest's `related` tests in place of its own.

  A file of an end-to-end suite (`scenarios[].test_files`) is no runner's: it is refused, naming
  `run_e2e_tests`, which runs its tests, and is never a source of the related tests either.

  The runners are the ones of the manifest the run started with, and the ones the change adds to the
  workspace's manifest since (an entry of `toolchain.tests` under a new name), so the run that adds a
  kind of test file runs it with this tool. An added runner reads no secret of its own.

  A call may carry how to run the files no runner takes: `runner`, an entry of `toolchain.tests` with a
  name no runner has, checked as the manifest is and refused with its problems. The files run with it as
  with any other. Once a file of its own reached a test result, passed or failed, Symphony writes the
  entry to the workspace's manifest (`SymphonyElixir.AgentTools.ManifestWriteEntry`), and later calls and
  runs have it; when none did (the command is not found, it broke or timed out), nothing is written. The answer's
  `manifest` says which. With a runner for every file asked, `runner` is refused.

  A file no runner takes, or none on this host, is refused with what the tool looked for, the
  manifest's runners with the files each takes, and `manifest_check`
  (`SymphonyElixir.AgentTools.ManifestCheck`), which reads the manifest as Symphony does.

  In a remote run's runner the
  record is the run's reports (`SymphonyElixir.AgentTools.CodeStep`) and a runner's `secrets` are
  read from the runner's environment (`SymphonyElixir.Runner.Mcp.secret_reader/1`).
  """

  alias SymphonyElixir.AgentTools.{CodeStep, ManifestWriteEntry, TicketRepo, WorkspaceState}
  alias SymphonyElixir.AgentTools.FailureAnswer
  alias SymphonyElixir.CommandOutput
  alias SymphonyElixir.QaAgent.Selection
  alias SymphonyElixir.{RepoManifest, StepList, TestRunner}
  alias SymphonyElixir.Runner.{MissingRuntimes, PlaywrightBrowser}

  @manifest_path ".symphony/manifest.yml"

  # A file or a test that failed this many times in a row no longer holds the code step.
  @failures_until_released 4
  # How many of a file's tests a refusal names.
  @names_limit 100
  @key_max 500
  @failure_limit 20
  # What a `tests.ran` keeps of a coverage check's output (`SymphonyElixir.TicketEvents.Types`).
  @coverage_gap_lines 20

  # The fields of a manifest's test runner that say how its files run (`priv/manifest.schema.json`).
  @globs %{"type" => "array", "minItems" => 1, "items" => %{"type" => "string"}}
  @runner_schema %{
    "type" => "object",
    "required" => ["name", "test_files", "run", "tool", "source"],
    "properties" => %{
      "name" => %{"type" => "string", "description" => "A name no test runner has."},
      "test_files" => Map.put(@globs, "description", "Globs of the test files it runs, relative to the workspace: every file of its kind, not this one alone."),
      "run" => %{"type" => "string", "description" => "The command, with {files} where the test files go: pnpm exec playwright test {files}."},
      "tool" => %{"type" => "string", "description" => "vitest, jest, unittest, pytest, exunit, gradle, swift, go, cargo, playwright, shell, or other."},
      "source" => %{"type" => "string", "description" => "The repository's file that shows the command, then the key or line in it: package.json scripts.e2e."},
      "dir" => %{"type" => "string", "description" => "Where the command runs, relative to the workspace. Default its root."},
      "before" => %{"type" => "array", "items" => %{"type" => "object"}, "description" => "Commands to run each time before it: [{run, source}], each from the workspace's root, or its own `dir`."},
      "services" => %{
        "type" => "array",
        "items" => %{"type" => "string"},
        "description" =>
          "The services of the manifest it needs (`services[].name`: postgres), started before it, with their variables (DATABASE_URL). Left out: every service `required_by` the stage tests. []: none."
      },
      "env" => %{"type" => "object", "additionalProperties" => %{"type" => "string"}},
      "hosts" => %{"type" => "array", "items" => %{"enum" => ["linux", "macos"]}, "description" => "Only when it does not run on both."},
      "when" => Map.put(@globs, "description", "Other files whose change runs it too."),
      "related" => %{"type" => "string", "description" => "The command that runs the tests of changed source files, with {sources}."}
    }
  }

  @type error :: {:run_tests, %{String.t() => String.t() | [map()]}}

  @doc "The tool's input schema, as `SymphonyElixir.Codex.DynamicTool` lists it."
  @spec tool_spec() :: map()
  def tool_spec do
    %{
      "name" => "run_tests",
      "description" =>
        "Run tests of the repo: whole test `files`, or single `tests` by the name `{{tool:list_tests}}` gives them. " <>
          "Run them again as often as you need while you work: they run whenever the code, a test or a fixture changed since their last run. With nothing changed the result would be the same, so the call is refused with that result. " <>
          "Returns the counts and the failures only (test, file:line and the lines that say why), and `whole_output` names the file that holds all it printed: read it when the lines do not say enough. A failure's `file` and `name` can be given back in `tests`. `flaky` names a test that failed and passed when its runner ran it again: it counts as passed. " <>
          "A new test file runs like any other, also before you commit it. A test that passes alone does not count as its file's pass: run the whole file before you end the step. " <>
          "For a new kind of test file, which no test runner of the repository's manifest takes yet, give `runner` too: Symphony runs the file with it and, once a test passed or failed, writes it to .symphony/manifest.yml for later calls and runs. " <>
          "To prove a flaky test fixed, give `repeat`: it stops at the first repeat that fails and names it. " <>
          "At most #{@max_files} files and tests a call: CI runs the full suite. Each result is recorded on the ticket as `tests.ran`.",
      "inputSchema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "files" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => @max_files,
            "items" => %{"type" => "string"},
            "description" => "Test files to run whole, relative to the workspace; a path may also be given from its product's folder. No folders, globs or `file:line`."
          },
          "tests" => %{
            "type" => "array",
            "minItems" => 1,
            "maxItems" => @max_files,
            "items" => %{
              "type" => "object",
              "additionalProperties" => false,
              "required" => ["file", "name"],
              "properties" => %{"file" => %{"type" => "string"}, "name" => %{"type" => "string"}}
            },
            "description" => "Single tests to run: each its `file` and its `name`, exactly as `{{tool:list_tests}}` or a failure of `{{tool:run_tests}}` gives them."
          },
          "repeat" => %{
            "type" => "integer",
            "minimum" => 2,
            "maximum" => @max_repeats,
            "description" => "How many times to run them, one after the other. All repeats share one call's #{div(TestRunner.timeout_ms(), 60_000)} minutes: give only the flaky test."
          },
          "runner" =>
            Map.put(
              @runner_schema,
              "description",
              "How to run the files no test runner takes: one entry of the manifest's `toolchain.tests`, with any field it has there (`{{tool:manifest_check}}` with `sections: [\"tests-fields\"]`). It reads no secret of its own in this run."
            )
        }
      }
    }
  end

  @doc """
  Runs `args`' `files` and `tests` for the session `context` (see the moduledoc). `opts`:
  `:test_command_runner` replaces the command runner (`t:SymphonyElixir.TestRunner.command_runner/0`);
  `:start_test_services` starts the services a runner needs before it runs (`t:SymphonyElixir.TestRunner.service_starter/0`);
  `:runtime_notes` (`(-> map)`) gives what the answer adds about the run's runtimes: the ones its
  manifest does not declare, which it asks the agent to declare, and the ones not installed
  (`SymphonyElixir.Runner.MissingRuntimes.notes/3`).
  """
  @spec run(map(), map(), keyword()) :: {:ok, map()} | {:error, error()}
  def run(context, args, opts \\ []) do
    with {:ok, files, named} <- asked(Map.get(args, "files"), Map.get(args, "tests")),
         {:ok, repeat} <- repeat_argument(Map.get(args, "repeat")),
         {:ok, workspace} <- local_workspace(context),
         {:ok, ticket} <- ticket(context),
         {:ok, toolchain} <- toolchain(context),
         toolchain = with_runners_added(toolchain, workspace),
         {:ok, files, named} <- in_workspace(files, named, workspace, context.manifest),
         all_files = Enum.uniq(files ++ Enum.map(named, &elem(&1, 0))),
         {:ok, given} <- given_runner(Map.get(args, "runner"), toolchain, all_files, workspace, context.manifest),
         toolchain = with_given_runner(toolchain, given),
         :ok <- test_files(toolchain, all_files, context.manifest),
         :ok <- not_left_to_ci(toolchain, all_files),
         {:ok, picked} <- picked_tests(named, toolchain, workspace),
         :ok <- run_alone(picked, toolchain, runner_opts(workspace, context, opts)),
         tree = WorkspaceState.tree(workspace),
         state = read_state(tree, context, ticket),
         {:ok, round} <- round_plan(CodeStep.round_events(context, ticket, "tests.ran"), files, picked, state, repeat) do
      call = %{context: context, ticket: ticket, toolchain: toolchain, workspace: workspace, tree: tree, opts: opts}
      run_round(round, repeat, Map.put(call, :given, given))
    end
  end

  # The whole files and the single tests run apart, and each is an event of its own.
  defp run_round(round, repeat, call) do
    deadline = System.monotonic_time(:millisecond) + TestRunner.timeout_ms()
    within = fn -> %{call | opts: Keyword.put(call.opts, :timeout_ms, max(deadline - System.monotonic_time(:millisecond), 0))} end
    run_once = fn -> with {:ok, whole} <- run_files(round.files, within.()), do: {:ok, {whole, run_tests(round.tests, within.())}} end

    with {:ok, {whole, single}, number} <- run_repeats(run_once, 1, repeat, {nil, nil}) do
      # Each part's event says how its own repeats went, the answer how the call's did.
      recorded = [
        record_files(whole, repeats_of(parts(whole, nil), number, repeat), call),
        record_tests(single, round.tests, repeats_of(parts(single, nil), number, repeat), call)
      ]

      ran_tests = if single, do: ran_of(round.tests, single), else: []
      # A file some of whose tests ran did not run whole: it is not among `ran`.
      outcome = merge(whole, single && %{single | ran: []})
      repeats = repeats_of(parts(whole, single), number, repeat)

      skipped = Enum.flat_map(recorded, &elem(&1, 1))
      recorded = for {event_id, _skipped} <- recorded, event_id, do: event_id

      {:ok,
       outcome
       |> response(Enum.join(recorded, ", "), ran_tests, call)
       |> Map.merge(repeats_json(repeats, Enum.any?(parts(whole, single), &all_skipped?/1)))
       |> put_when(round.not_run != [], "not_run", round.not_run)
       |> put_when(skipped != [], "failed_then_skipped", skipped)
       |> put_when(skipped != [], "skipped_message", skipped_message(skipped))
       |> with_runner_written(call, number > 1 or Enum.any?(parts(whole, single), &ran_with_given?(&1, call.given)))
       |> MissingRuntimes.with_notes(Keyword.get(call.opts, :runtime_notes))}
    end
  end

  # Whether the runner the call gave ran tests of its files to a result, passed or failed.
  defp ran_with_given?(_outcome, nil), do: false
  defp ran_with_given?(%{counts: nil}, _given), do: false

  defp ran_with_given?(outcome, %{files: files}) do
    ran = Enum.filter(outcome.ran, &(&1 in files))
    # A command that broke after some tests passed ran them, when all the call ran was its own.
    ran -- outcome.broken != [] or (ran != [] and ran == outcome.ran and outcome.counts.passed > 0)
  end

  # What the call's own runner came to: written to the manifest once it works, and the answer says so.
  defp with_runner_written(answer, %{given: nil}, _works?), do: answer

  defp with_runner_written(answer, %{given: %{entry: %{"name" => name}}}, false) do
    message =
      "The test runner #{name} gave no test result (see `errors`), so nothing was written to #{@manifest_path}. " <>
        "Fix what stopped it and call {{tool:run_tests}} again with `runner`."

    Map.put(answer, "manifest", %{"written" => false, "message" => message})
  end

  defp with_runner_written(answer, %{given: %{entry: entry}} = call, true) do
    case ManifestWriteEntry.write_entry(call.workspace, "toolchain.tests", entry["name"], entry) do
      {:ok, written} -> Map.put(answer, "manifest", written)
      {:error, {_tool, error}} -> Map.put(answer, "manifest", Map.put(error, "written", false))
    end
  end

  defp skipped_message(skipped),
    do:
      "Failed earlier in this round and skipped now: #{Enum.join(skipped, "; ")}. A skipped test proves nothing: the ticket says so to the reviewer. " <>
        "Fix it, or say in a note why it is skipped."

  defp ran_of(picked, outcome), do: of_files(picked, outcome.ran) -- outcome.tests_without_result
  defp of_files(picked, files), do: Enum.filter(picked, fn {file, _test} -> file in files end)

  defp run_files([], _call), do: {:ok, nil}
  defp run_files(files, call), do: run_changed(call.toolchain, files, call.workspace, call.context, call.opts)

  defp run_tests([], _call), do: nil

  defp run_tests(picked, call) do
    {:ok, outcome} = TestRunner.run_picked(call.toolchain, by_file(picked), runner_opts(call.workspace, call.context, call.opts))
    outcome
  end

  defp by_file(picked), do: picked |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Enum.sort()

  # Asked before anything runs, so a refusal loses no result.
  defp run_alone(picked, toolchain, runner_opts) do
    case TestRunner.pick_fault(toolchain, by_file(picked), runner_opts) do
      nil -> :ok
      {file, why} -> refusal("no_single_tests", "The tests you named in #{file} cannot run alone: #{why}. Give #{file} in `files` to run it whole.")
    end
  end

  defp parts(whole, single), do: Enum.reject([whole, single], &is_nil/1)

  defp merge(whole, nil), do: whole
  defp merge(nil, single), do: single

  defp merge(whole, single) do
    counts = if whole.counts && single.counts, do: Map.merge(whole.counts, single.counts, fn _key, left, right -> left + right end), else: whole.counts || single.counts

    %{
      whole
      | counts: counts,
        failures: whole.failures ++ single.failures,
        flaky: whole.flaky ++ single.flaky,
        errors: whole.errors ++ single.errors,
        broken: whole.broken ++ single.broken,
        files_without_result: whole.files_without_result ++ single.files_without_result,
        tests_without_result: single.tests_without_result,
        tests_run: single.tests_run,
        outputs: whole.outputs ++ single.outputs,
        duration_ms: whole.duration_ms + single.duration_ms
    }
  end

  # Runs the files until a repeat fails or gives no result, or `repeat` have passed. Each part's outcome is its last
  # repeat's, with the time of all of them; the number is that repeat's.
  defp run_repeats(run_once, number, repeat, before) do
    with {:ok, {whole, single}} <- run_once.() do
      [whole, single] = for ran <- [whole, single], do: name_repeat(ran, number, repeat)
      outcomes = {after_repeats(elem(before, 0), whole), after_repeats(elem(before, 1), single)}

      if repeat != nil and number < repeat and repeats_result(parts(whole, single)) == :passed,
        do: run_repeats(run_once, number + 1, repeat, outcomes),
        else: {:ok, outcomes, number}
    end
  end

  # Each command's line in the whole output says which repeat it is of.
  defp name_repeat(%{outputs: outputs} = ran, number, repeat) when repeat != nil,
    do: %{ran | outputs: for(output <- outputs, do: %{output | command: "#{output.command} # repeat #{number} of #{repeat}"})}

  defp name_repeat(ran, _number, _repeat), do: ran

  # Only the time and what was printed add up: what earlier repeats passed is in `repeats_passed`, never in the last
  # one's result.
  defp after_repeats(nil, ran), do: ran
  defp after_repeats(before, ran), do: %{ran | duration_ms: before.duration_ms + ran.duration_ms, outputs: before.outputs ++ ran.outputs}

  # How the repeats of a call that ended at its repeat `number` went for what `outcomes` are of.
  defp repeats_of(_outcomes, _number, nil), do: %{}

  defp repeats_of(outcomes, number, repeat) do
    case repeats_result(outcomes) do
      :passed -> %{repeat: repeat, repeats_passed: number}
      :failed -> %{repeat: repeat, repeats_passed: number - 1, failed_repeat: number}
      :no_result -> %{repeat: repeat, repeats_passed: number - 1}
    end
  end

  # A repeat passed when each of its parts did.
  defp repeats_result(outcomes) do
    results = Enum.map(outcomes, &repeat_result/1)
    Enum.find([:failed, :no_result], :passed, &(&1 in results))
  end

  # A failure the runner's own second try got past (`unsteady`) fails the repeat: it is what a repeat looks
  # for, and so does one it named flaky. A coverage gap alone does not: it is the same in each. One in which
  # nothing passed proves nothing.
  defp repeat_result(%{failures: [_ | _]}), do: :failed
  defp repeat_result(%{flaky: [_ | _]}), do: :failed

  defp repeat_result(%{errors: errors, counts: counts}) do
    errors = Enum.reject(errors, &Map.get(&1, :coverage_gap, false))

    cond do
      Enum.any?(errors, &(&1.ended == :failed)) -> :failed
      errors != [] or counts == nil or counts.passed == 0 -> :no_result
      true -> :passed
    end
  end

  defp all_skipped?(%{counts: %{passed: 0, failed: 0}, errors: []}), do: true
  defp all_skipped?(_outcome), do: false

  defp repeats_json(repeats, _skipped?) when repeats == %{}, do: %{}

  defp repeats_json(%{repeat: repeat, repeats_passed: passed} = repeats, skipped?) do
    answer = Map.new(repeats, fn {key, value} -> {Atom.to_string(key), value} end)

    if passed == repeat or Map.has_key?(repeats, :failed_repeat),
      do: answer,
      else:
        Map.put(
          answer,
          "repeats_message",
          if(skipped?,
            do: "Every test was skipped in repeat #{passed + 1} of #{repeat}, which proves nothing, so the call stopped: #{passed} passed. Give the tests what they need to run.",
            else:
              "Repeat #{passed + 1} of #{repeat} reached no result (see `errors`), so the call stopped: #{passed} passed. All repeats share one call's #{div(TestRunner.timeout_ms(), 60_000)} minutes."
          )
        )
  end

  @doc """
  Whether the session `context`'s run may end its `code` step `passed`, from the `tests.ran` its
  `run_tests` calls recorded in the step's round (`SymphonyElixir.AgentTools.CodeStep`): `:ok`, or
  `{:refused, message}` while something of the round failed last: a file whose last whole run failed or
  left a coverage gap of what changed (`CodeStep.failed_in?/2`), or a single test whose last run failed,
  with no pass of its whole file since. The message names them and the coverage check's own lines. A test
  that passed alone clears its own failure, never its file's. Nothing holds the step that a call could
  not run again and so clear: a file that is gone from the workspace (a throwaway test), holds no test
  any more, is no runner's or is one this host may not build, and a test its file no longer declares or
  its runner cannot run alone. Nor does one that failed #{@failures_until_released} times in a row: the
  step list runs the tests again once the step ends. `context` gives the `workspace`, the `manifest` and
  the `host` that say so; without a manifest only a file that is gone is let go.
  `ticket` is the run's (`CodeStep.ticket/1`); the runner's record needs none.
  """
  @spec handoff_refusal(map(), TicketRepo.ticket() | nil) :: :ok | {:refused, String.t()}
  def handoff_refusal(context, ticket) do
    runs = context |> CodeStep.round_events(ticket, "tests.ran") |> Enum.reject(&Map.has_key?(&1.payload, :scenario))
    files = runs |> Enum.flat_map(&(files_of(&1) ++ Enum.map(tests_of(&1), fn key -> key |> String.split(": ", parts: 2) |> hd() end))) |> Enum.uniq()

    holding =
      for file <- files, {key, _last} = held <- holding(file, runs), can_run_again?(context, file, key), do: held

    if holding == [], do: :ok, else: {:refused, handoff_message(holding)}
  end

  defp can_run_again?(%{workspace: workspace, host: _host, manifest: %RepoManifest{toolchains: [started | _rest]}} = context, file, key) when is_binary(workspace) do
    opts = runner_opts(workspace, context, [])
    toolchain = with_runners_added(started, workspace)

    if key == file do
      TestRunner.counts_as_run?(toolchain, file, opts)
    else
      with {:ok, %{tests: tests}} <- TestRunner.tests_in(toolchain, file, workspace),
           [_file, name] = String.split(key, ": ", parts: 2),
           %{} = test <- Enum.find(tests, &(key({file, &1}) == key)) || TestRunner.declared_test(toolchain, file, name, tests, workspace) do
        TestRunner.pick_fault(toolchain, [{file, [test]}], opts) == nil
      else
        _not_declared -> false
      end
    end
  end

  defp can_run_again?(%{workspace: workspace}, file, _key) when is_binary(workspace), do: File.regular?(Path.join(workspace, file))
  defp can_run_again?(_no_workspace, _file, _key), do: true

  defp files_of(event), do: Map.get(event.payload, :files, [])
  defp tests_of(event), do: Map.get(event.payload, :tests, [])

  # What of `file` holds the step, each with its last run: the file itself, else its single tests that failed since.
  defp holding(file, runs) do
    whole = Enum.filter(runs, &(file in files_of(&1)))

    if whole != [] and CodeStep.failed_in?(List.last(whole), file) do
      if failed_in_a_row(whole, &CodeStep.failed_in?(&1, file)) < @failures_until_released, do: [{file, List.last(whole)}], else: []
    else
      since = runs |> Enum.reverse() |> Enum.take_while(&(file not in files_of(&1))) |> Enum.reverse()

      for key <- since |> Enum.flat_map(&tests_of/1) |> Enum.uniq(),
          String.starts_with?(key, file <> ": "),
          earlier = Enum.filter(since, &(key in tests_of(&1))),
          failed_in_a_row(earlier, &test_failed_in?(&1, key)) in 1..(@failures_until_released - 1),
          do: {key, List.last(earlier)}
    end
  end

  defp failed_in_a_row(runs, failed?), do: runs |> Enum.reverse() |> Enum.take_while(failed?) |> length()
  defp test_failed_in?(event, key), do: key in Map.get(event.payload, :failed_tests, []) or key in Map.get(event.payload, :tests_without_result, [])

  defp handoff_message(holding) do
    held = Enum.map(holding, &elem(&1, 0))
    failed = for {key, last} <- holding, key in Map.get(last.payload, :failed_files, []), do: key
    gap = holding |> Enum.map(&Map.get(elem(&1, 1).payload, :coverage_gap, [])) |> Enum.reject(&(&1 == [])) |> List.last()

    errors = holding |> Enum.flat_map(&Map.get(elem(&1, 1).payload, :command_errors, [])) |> Enum.uniq()

    "The code step cannot end passed: the last {{tool:run_tests}} of #{Enum.join(held, ", ")} in this round did not pass" <>
      if(failed != [], do: ". Tests failed in #{Enum.join(failed, ", ")}", else: "") <>
      if(gap, do: ". The runner's coverage check of what changed failed; it printed:\n" <> Enum.join(gap, "\n") <> "\n", else: "") <>
      if(errors != [], do: ". A test command failed or gave no result; it printed:\n" <> Enum.join(errors, "\n") <> "\n", else: "") <>
      ". The step list would fail the same way. Fix it (add tests that run the uncovered lines, or follow what the coverage check says), " <>
      "then run those files again with {{tool:run_tests}}, and end the step once they pass."
  end

  defp run_changed(toolchain, files, workspace, context, opts) do
    runner_opts = runner_opts(workspace, context, opts)

    with {:empty, :changed} <- TestRunner.run(toolchain, :changed, files, runner_opts),
         {:empty, :related} <- TestRunner.run(toolchain, :related, files, runner_opts),
         [] <- TestRunner.not_built_here(toolchain, :changed, files, runner_opts) do
      refusal(
        "no_test_runner",
        "No test runner of the repository's manifest runs #{Enum.join(files, ", ")} on this host. " <>
          "{{tool:run_tests}} looked for a `toolchain.tests` entry that takes the file (`test_files`), runs on a #{context.host} host (`hosts`) and has the file under its `dir`. " <>
          "The manifest's runners: #{runners(toolchain)}. Call {{tool:manifest_check}} to see them as Symphony reads them."
      )
    else
      {:ok, outcome} -> {:ok, outcome}
      not_built -> refusal("not_run_on_this_host", "There is no test to run: this host does not build #{Enum.join(not_built, ", ")}.")
    end
  end

  defp runner_opts(workspace, context, opts) do
    [
      workspace: workspace,
      host: Map.fetch!(context, :host),
      command_runner: Keyword.get(opts, :test_command_runner),
      start_services: Keyword.get(opts, :start_test_services),
      report_dir: Map.get(context, :agent_tmp_dir),
      secrets: Map.get(context, :secrets),
      e2e_test_files: StepList.e2e_test_files(context.manifest),
      timeout_ms: Keyword.get(opts, :timeout_ms)
    ]
    |> Enum.reject(&is_nil(elem(&1, 1)))
  end

  # The files to run whole, and the single tests as `{file, name}`.
  defp asked(files, tests) do
    files = files || []
    tests = tests || []

    with :ok <- some_asked(files, tests),
         nil <- Enum.find_value(files, &unless(text?(&1), do: refusal("invalid_files", "#{inspect(&1)} is not a file path."))),
         nil <- Enum.find_value(tests, &unless(test?(&1), do: not_a_test(&1))),
         do: {:ok, Enum.uniq(files), tests |> Enum.map(&{&1["file"], &1["name"]}) |> Enum.uniq()}
  end

  defp some_asked(files, tests) when not is_list(files) or not is_list(tests) or (files == [] and tests == []),
    do: refusal("invalid_files", "Give `files`, test files relative to the workspace, or `tests`, each a `file` and a `name`.")

  defp some_asked(files, tests) when length(files) + length(tests) > @max_files do
    refusal(
      "too_many_files",
      "{{tool:run_tests}} takes at most #{@max_files} files and tests a call, and this one names #{length(files) + length(tests)}. Run the tests of what you changed: CI runs the full suite."
    )
  end

  defp some_asked(_files, _tests), do: :ok

  defp test?(%{"file" => file, "name" => name}), do: text?(file) and text?(name)
  defp test?(_test), do: false

  defp not_a_test(test), do: refusal("invalid_tests", "#{inspect(test)} is not a test: give its `file` and its `name`, as {{tool:list_tests}} gives them.")
  defp text?(value), do: is_binary(value) and value != ""

  # Each named test as Symphony lists it in its file.
  defp picked_tests(named, toolchain, workspace) do
    Enum.reduce_while(named, {:ok, []}, fn {file, name}, {:ok, picked} ->
      case picked_test(TestRunner.tests_in(toolchain, file, workspace), file, name, {toolchain, workspace}) do
        {:ok, test} -> {:cont, {:ok, picked ++ [{file, test}]}}
        refused -> {:halt, refused}
      end
    end)
  end

  defp picked_test({:ok, %{tests: tests} = read}, file, name, {toolchain, workspace}) do
    case TestRunner.declared_test(toolchain, file, name, tests, workspace) do
      nil -> refusal("unknown_test", "Symphony lists no test named #{inspect(name)} in #{file}. " <> names_listed(tests) <> left_out(read))
      test -> {:ok, test}
    end
  end

  defp picked_test(:whole_file, file, _name, _where), do: refusal("no_single_tests", "#{file} has no tests by name: its runner runs the whole file. Give it in `files`.")
  defp picked_test(_unread, file, _name, _where), do: refusal("no_single_tests", "Symphony could not read the tests of #{file}. Give it in `files` to run it whole.")

  defp names_listed([]), do: "It lists none there."

  defp names_listed(tests) do
    more = if length(tests) > @names_limit, do: ", and #{length(tests) - @names_limit} more ({{tool:list_tests}} gives them all)", else: ""
    "It lists: #{tests |> Enum.take(@names_limit) |> Enum.map_join("; ", & &1.name)}#{more}."
  end

  defp left_out(%{left_out: left_out}), do: " Not listed: #{Enum.join(left_out, "; ")}. Give the file in `files` to run those."
  defp left_out(_all_listed), do: " A test another file makes (a shared suite, a macro) is not among them: give the file in `files` to run those."

  defp repeat_argument(nil), do: {:ok, nil}
  defp repeat_argument(repeat) when repeat in 2..@max_repeats, do: {:ok, repeat}
  defp repeat_argument(_repeat), do: refusal("invalid_repeat", "`repeat` must be a whole number from 2 to #{@max_repeats}.")

  defp local_workspace(context) do
    case CodeStep.local_workspace(context) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, {:ssh_worker, worker_host}} -> refusal("unsupported_for_ssh_worker", "{{tool:run_tests}} runs only in a local workspace; this run's is on #{worker_host}.")
      {:error, :no_workspace} -> refusal("no_workspace", "This session has no workspace.")
    end
  end

  defp ticket(context) do
    case CodeStep.ticket(context) do
      {:ok, ticket} -> {:ok, ticket}
      {:error, reason} -> refusal("no_repo", FailureAnswer.words({:ticket_repo, reason}))
    end
  end

  defp toolchain(context) do
    case Map.get(context, :manifest) do
      %RepoManifest{toolchains: [toolchain | _rest]} ->
        {:ok, toolchain}

      _none ->
        refusal(
          "no_manifest",
          "This run started with no repository manifest with a toolchain (.symphony/manifest.yml): {{tool:run_tests}} runs the test runners it names. " <>
            "Call {{tool:manifest_check}} to check the workspace's manifest and read its format."
        )
    end
  end

  # The run's manifest is the one it started with. A test runner the change adds to the workspace's manifest
  # (`toolchain.tests`, an entry whose name the start's has not) is read too, so a new kind of test file is run by
  # this tool in the run that adds it, not by hand. Such a runner names no secret of its own: it reads what the
  # start's manifest gives every runner of the toolchain. A manifest that does not parse adds none
  # (`SymphonyElixir.AgentTools.ManifestCheck` says why).
  @doc "The run's `toolchain` with the test runners the change adds to the manifest in `workspace` (see the moduledoc)."
  @spec with_runners_added(RepoManifest.Toolchain.t(), Path.t()) :: RepoManifest.Toolchain.t()
  def with_runners_added(%{tests: started} = toolchain, workspace) do
    names = MapSet.new(started, & &1["name"])

    added =
      for entry <- workspace_runners(workspace), is_binary(entry["name"]), entry["name"] not in names, do: Map.delete(entry, "secrets")

    %{toolchain | tests: started ++ added}
  end

  defp workspace_runners(workspace) do
    with {:ok, yaml} <- File.read(Path.join(workspace, @manifest_path)),
         {:ok, %RepoManifest{toolchains: [%{tests: tests} | _rest]}} <- RepoManifest.parse(yaml, read_file: &File.read(Path.join(workspace, &1))) do
      tests
    else
      _unreadable -> []
    end
  end

  # The runner the call gives, with the files it is for: those no runner takes. Nil with none, or for a file of an
  # end-to-end suite, which `test_files/3` refuses.
  defp given_runner(nil, _toolchain, _files, _workspace, _manifest), do: {:ok, nil}

  defp given_runner(%{"name" => name} = entry, toolchain, files, workspace, manifest) when is_binary(name) and name != "" do
    untaken = Enum.reject(files, &TestRunner.test_file?(toolchain, &1, :any))

    cond do
      untaken == [] ->
        refusal("runner_not_needed", "`runner` is only for a file no test runner takes: #{Enum.map_join(files, ", ", &"#{&1} is run by #{taker(toolchain, &1)}")}. " <> change_words())

      Enum.any?(untaken, &suite_file?(&1, manifest)) ->
        {:ok, nil}

      Enum.any?(toolchain.tests, &(&1["name"] == name)) ->
        refusal("invalid_runner", "The manifest has a test runner named #{name} already, which does not take #{Enum.join(untaken, ", ")}. Give `runner` another name. " <> change_words())

      true ->
        checked_runner(entry, toolchain, untaken, workspace)
    end
  end

  defp given_runner(_unnamed, _toolchain, _files, _workspace, _manifest),
    do: refusal("invalid_runner", "`runner` must be an entry of the manifest's `toolchain.tests`, an object with its `name`, `test_files`, `run`, `tool` and `source`.")

  defp change_words, do: "To run a file another way, change its runner's entry in #{@manifest_path}, by hand or with {{tool:manifest_write_entry}}."

  defp checked_runner(entry, toolchain, files, workspace) do
    with :ok <- ManifestWriteEntry.check_entry(workspace, "toolchain.tests", entry["name"], entry),
         nil <- Enum.find(files, &(not TestRunner.test_file?(%{toolchain | tests: [entry]}, &1, :any))) do
      {:ok, %{entry: entry, files: files}}
    else
      {:error, {_tool, error}} ->
        {:error, {:run_tests, error}}

      file ->
        refusal(
          "invalid_runner",
          "`runner`'s `test_files` (#{Enum.join(entry["test_files"], ", ")}) do not match #{inspect(file)}, which no test runner takes: give globs, relative to the workspace, that do."
        )
    end
  end

  defp taker(toolchain, file) do
    entry = TestRunner.entry_of(toolchain, file)
    "#{entry["name"] || entry["tool"]} (`#{entry["run"]}`)"
  end

  # As a runner the change added, it reads no secret of its own.
  defp with_given_runner(toolchain, nil), do: toolchain
  defp with_given_runner(toolchain, %{entry: entry}), do: %{toolchain | tests: toolchain.tests ++ [Map.delete(entry, "secrets")]}

  # The files and the single tests with each file by its workspace-relative path.
  defp in_workspace(files, named, workspace, manifest) do
    asked = Enum.uniq(files ++ Enum.map(named, &elem(&1, 0)))
    found = Map.new(asked, &{&1, files_named(&1, workspace, manifest)})

    case Enum.find(asked, &(not match?([_file], found[&1]))) do
      nil ->
        file_of = &hd(found[&1])
        {:ok, files |> Enum.map(file_of) |> Enum.uniq(), named |> Enum.map(fn {path, test} -> {file_of.(path), test} end) |> Enum.uniq()}

      path ->
        not_in_workspace_refusal(path, found[path])
    end
  end

  @doc """
  The files of `workspace` that `path` may name, each by its workspace-relative path: the workspace's
  own, else those it is in the folders the `manifest`'s parts own. One file is the file meant; none or
  several is no file to run or list (`SymphonyElixir.AgentTools.ListTests` reads paths the same way).
  """
  @spec files_named(String.t(), Path.t(), RepoManifest.t()) :: [String.t()]
  def files_named(path, workspace, manifest) do
    cond do
      plain_file?(path, workspace) -> [path]
      Path.type(path) != :relative -> []
      true -> for(part <- manifest.parts, folder <- part.paths, do: Path.join(folder, path)) |> Enum.uniq() |> Enum.filter(&plain_file?(&1, workspace))
    end
  end

  defp not_in_workspace_refusal(path, candidates) do
    message = "#{inspect(path)} is not a file in the workspace: name each test file by its path relative to the workspace, with no `..`, folder, glob or `file:line`."
    refusal("invalid_files", if(candidates == [], do: message, else: "#{message} It may be any of these: #{Enum.join(candidates, ", ")}."))
  end

  defp plain_file?(file, workspace), do: Path.type(file) == :relative and ".." not in Path.split(file) and File.regular?(Path.join(workspace, file))

  defp test_files(toolchain, files, manifest) do
    case Enum.find(files, &(not TestRunner.test_file?(toolchain, &1, :any))) do
      nil ->
        :ok

      file ->
        if suite_file?(file, manifest), do: suite_file_refusal(file), else: not_test_file_refusal(file, toolchain)
    end
  end

  defp suite_file?(file, manifest), do: manifest |> StepList.e2e_test_files() |> Enum.any?(&Selection.glob_match?(file, &1))

  # A Playwright test this run cannot run with the browser it has is CI's (`SymphonyElixir.Runner.PlaywrightBrowser`).
  defp not_left_to_ci(toolchain, files) do
    case PlaywrightBrowser.refusal(toolchain, files) do
      nil -> :ok
      why -> refusal("left_to_ci", why)
    end
  end

  # A file of an end-to-end suite is run by the suite, never by a test runner (`scenarios[].test_files`).
  defp suite_file_refusal(file) do
    refusal(
      "invalid_files",
      "#{inspect(file)} is a file of an end-to-end suite of the repository's manifest (`scenarios[].test_files`), which no test runner runs. " <>
        "Run its tests with {{tool:run_e2e_tests}}; the End-to-end tests step runs the whole suite after the step ends."
    )
  end

  defp not_test_file_refusal(file, toolchain) do
    refusal(
      "invalid_files",
      "#{inspect(file)} is not a test file of any test runner in the repository's manifest. " <>
        "{{tool:run_tests}} looked in the manifest this run started with, and in the workspace's for runners added since, " <>
        "for a `toolchain.tests` entry whose `test_files` globs match the file. " <>
        "The runners: #{runners(toolchain)}. " <>
        "Call {{tool:run_tests}} again with the same files and `runner`, how to run them: `{name, test_files: [<glob of the file>], run, tool, source}`. " <>
        "Symphony runs them with it and, once a test passed or failed, writes it to `toolchain.tests` in #{@manifest_path}. " <>
        "You may add the entry there yourself instead, by hand or with {{tool:manifest_write_entry}}, " <>
        "under a name no runner has: the next call of this tool reads it and runs the file. " <>
        "Call {{tool:manifest_check}} to check the manifest and read its format."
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

  # What this call runs, and what it does not since nothing its result rests on changed. Refused when
  # nothing is left to run.
  defp round_plan(_runs, files, picked, _state, repeat) when is_integer(repeat), do: {:ok, %{files: files, tests: picked, not_run: []}}

  defp round_plan(runs, files, picked, state, nil) do
    {known_files, files} = files |> Enum.map(&{&1, known_file_result(&1, runs, state)}) |> Enum.split_with(&elem(&1, 1))
    {known_tests, tests} = picked |> Enum.map(&{&1, known_test_result(&1, runs, state)}) |> Enum.split_with(&elem(&1, 1))

    not_run = Enum.map(known_files, fn {file, result} -> "#{file} #{result}" end) ++ Enum.map(known_tests, fn {picked, result} -> "#{key(picked)} #{result}" end)

    if files == [] and tests == [],
      do:
        refusal(
          "nothing_changed",
          "Nothing ran: no file changed since the last run, so the result would be the same. #{Enum.join(not_run, "; ")}. " <>
            "Change the code, the test or a fixture and run it again (files git ignores do not count), or give `repeat` to run it several times as it is."
        ),
      else: {:ok, %{files: Enum.map(files, &elem(&1, 0)), tests: Enum.map(tests, &elem(&1, 0)), not_run: not_run}}
  end

  defp known_file_result(file, runs, state) do
    with %{} = last <- last_in_state(Enum.filter(runs, &(file in files_of(&1))), state),
         failed? = CodeStep.failed_in?(last, file),
         false <- (failed? and command_failed?(last.payload)) && nil,
         do: result(failed?, last)
  end

  defp known_test_result({file, _test} = picked, runs, state) do
    key = key(picked)

    case last_in_state(Enum.filter(runs, &(key in tests_of(&1) or file in files_of(&1))), state) do
      nil -> nil
      last -> last_result_of(last, picked)
    end
  end

  # A command that broke or gave no result (a build error, a `before` step, a crash) may have failed for what the
  # workspace's state does not hold: a dependency to fetch, a folder git ignores. What it did not pass runs
  # again as it is.
  defp command_failed?(payload), do: Map.get(payload, :command_errors, []) != []

  # A whole file's failure does not say how the test does alone, and its pass only says it of the tests it ran.
  defp last_result_of(last, {file, test} = picked) do
    key = key(picked)

    cond do
      test_failed_in?(last, key) and command_failed?(last.payload) -> nil
      key in tests_of(last) -> result(test_failed_in?(last, key), last)
      CodeStep.failed_in?(last, file) or maybe_skipped?(last.payload, file, test) -> nil
      true -> "passed with its whole file"
    end
  end

  # Whether a run that skipped or excluded tests may have left out this one: it names none of them, or this one.
  defp maybe_skipped?(%{tests_not_run: not_run}, file, test) do
    Enum.any?(not_run, fn left_out ->
      [left_out_file, line, name] = for key <- [:file, :line, :name], do: Map.get(left_out, key, left_out[Atom.to_string(key)])
      left_out_file == file and (name == nil or line == test.line or String.contains?(name, test.name))
    end)
  end

  defp maybe_skipped?(payload, _file, _test), do: Map.get(payload, :skipped, 0) > 0

  # The last of `runs`, when it ran in `state`.
  defp last_in_state(_runs, nil), do: nil
  defp last_in_state(runs, state), do: Enum.find(Enum.take(runs, -1), &(Map.get(&1.payload, :workspace_state) == state))

  defp result(failed?, %{payload: payload}),
    do:
      "#{cond do
        failed? -> "failed"
        payload.passed == 0 -> "ran and every test was skipped"
        true -> "passed"
      end} (that call: #{payload.passed} passed, #{payload.failed} failed#{if Map.get(payload, :coverage_gap), do: ", with a coverage gap"})"

  # A test as an event names it, and a proof does.
  defp key({file, test}), do: String.slice("#{file}: #{test.name}", 0, @key_max)

  # Every call that started is recorded, one with no result too: an earlier pass is no longer the last word.
  # Each gives the event's id and the tests it names as `failed_then_skipped`.
  defp record_files(nil, _repeats, _call), do: {nil, []}
  defp record_files(%{counts: nil, files_without_result: []}, _repeats, _call), do: {nil, []}

  defp record_files(outcome, repeats, call) do
    failed = for failure <- outcome.failures, {_file, _test} = test <- [TestRunner.failed_test(call.toolchain, failure, outcome.ran, call.workspace)], uniq: true, do: key(test)
    skipped = failed_then_skipped(outcome, call, &(&1 not in failed and named_skipped?(outcome.not_run, &1)))

    payload =
      outcome
      |> counts_payload(repeats, call)
      |> Map.merge(%{files: outcome.ran ++ outcome.files_without_result, failed_files: outcome.failed_files})
      |> put_when(outcome.files_without_result != [], :files_without_result, outcome.files_without_result)
      |> put_when(failed != [], :failed_tests, Enum.take(failed, @names_limit))
      |> put_when(skipped != [], :failed_then_skipped, skipped)

    payload = if not_run = TestRunner.not_run_of_picked(outcome), do: Map.put(payload, :tests_not_run, not_run), else: payload
    {CodeStep.record(call.context, call.ticket, "tests.ran", with_coverage_gap(payload, outcome), call.workspace), skipped}
  end

  defp record_tests(nil, _picked, _repeats, _call), do: {nil, []}

  defp record_tests(outcome, picked, repeats, call) do
    ran = ran_of(picked, outcome)
    without_result = Enum.map(of_files(picked, outcome.files_without_result) ++ outcome.tests_without_result, &key/1)

    failed = outcome |> failed_tests(ran, call) |> Enum.map(&key/1)
    ran = Enum.map(ran, &key/1)
    # Run alone with nothing passed, whatever did not fail was skipped.
    skipped = failed_then_skipped(outcome, call, &(&1 in ran and &1 not in failed and outcome.counts.passed == 0))

    payload =
      outcome
      |> counts_payload(repeats, call)
      |> Map.merge(%{tests: ran ++ without_result, failed_tests: failed})
      |> put_when(without_result != [], :tests_without_result, without_result)
      |> put_when(skipped != [], :failed_then_skipped, skipped)

    {CodeStep.record(call.context, call.ticket, "tests.ran", payload, call.workspace), skipped}
  end

  # The tests that failed last earlier in the round and that this run skipped for certain (`skipped?`): a test that is
  # skipped to pass is for the reviewer to see. A runner that only counts what it skips names none.
  defp failed_then_skipped(%{counts: %{skipped: skipped, excluded: excluded}}, call, skipped?) when skipped + excluded > 0 do
    call.context
    |> CodeStep.round_events(call.ticket, "tests.ran")
    |> Enum.reject(&Map.has_key?(&1.payload, :scenario))
    |> Enum.reduce([], fn %{payload: payload} = run, failed ->
      Enum.uniq(Enum.reject(failed, &passed_in?(run, &1)) ++ Map.get(payload, :failed_tests, []))
    end)
    |> Enum.filter(skipped?)
    |> Enum.take(@names_limit)
  end

  defp failed_then_skipped(_none_skipped, _call, _skipped?), do: []

  # Whether the run says for certain that the test `key` passed: it ran, and is none of what failed or was skipped.
  defp passed_in?(%{payload: payload} = run, key) do
    cond do
      key in Map.get(payload, :failed_tests, []) or key in Map.get(payload, :tests_without_result, []) -> false
      key in tests_of(run) -> Map.get(payload, :skipped, 0) == 0
      true -> passed_with_file?(run, key |> String.split(": ", parts: 2) |> hd(), key)
    end
  end

  defp passed_with_file?(%{payload: payload} = run, file, key) do
    all_failed_named? = length(Map.get(payload, :failed_tests, [])) == payload.failed
    left_out? = Map.get(payload, :skipped, 0) > 0 and (not is_map_key(payload, :tests_not_run) or named_skipped?(payload.tests_not_run, key))

    file in files_of(run) and file not in Map.get(payload, :files_without_result, []) and
      (all_failed_named? or not CodeStep.failed_in?(run, file)) and not left_out?
  end

  # Whether the runner names the test `key` among those it skipped or excluded, or its whole file.
  defp named_skipped?(not_run, key) do
    [file, name] = String.split(key, ": ", parts: 2)

    Enum.any?(not_run || [], fn left_out ->
      [left_out_file, left_out_name] = for field <- [:file, :name], do: Map.get(left_out, field, left_out[Atom.to_string(field)])
      left_out_file == file and (left_out_name in [nil, name] or String.slice("#{file}: #{left_out_name}", 0, @key_max) == key)
    end)
  end

  # The tests of a command that failed as a whole, and the ones its failures are: each one the results do
  # not name for certain is any of the tests that ran.
  defp failed_tests(outcome, ran, call) do
    failed = Enum.map(outcome.failures, &failed_one(&1, ran, call))
    if nil in failed, do: ran, else: Enum.filter(ran, fn {file, _test} = picked -> picked in failed or file in outcome.broken end)
  end

  defp failed_one(_failure, [only], _call), do: only

  defp failed_one(failure, ran, call) do
    with {file, %{name: name}} <- TestRunner.failed_test(call.toolchain, failure, ran |> Enum.map(&elem(&1, 0)) |> Enum.uniq(), call.workspace),
         do: Enum.find(ran, fn {ran_file, test} -> ran_file == file and TestRunner.named_test(call.toolchain, file, name, [test]) != nil end)
  end

  defp counts_payload(outcome, repeats, call) do
    counts = outcome.counts || %{passed: 0, failed: 0, skipped: 0, excluded: 0}
    errors = Enum.reject(outcome.errors, &Map.get(&1, :coverage_gap, false))
    state = read_state(call.tree, call.context, call.ticket)

    %{passed: counts.passed, failed: counts.failed, skipped: counts.skipped + counts.excluded, duration_ms: outcome.duration_ms}
    |> Map.merge(repeats)
    |> put_when(errors != [], :command_errors, CodeStep.command_errors(errors))
    |> put_when(state != nil, :workspace_state, state)
  end

  # The files as they were when the call began, with the services the run has started by now: the ones a test
  # runner of the call started are what its result rests on too, and never a change since.
  defp read_state(tree, context, ticket), do: WorkspaceState.digest_tree(tree, length(CodeStep.round_events(context, ticket, "service.started")))

  defp with_coverage_gap(payload, outcome) do
    case TestRunner.coverage_gap_lines(outcome, @coverage_gap_lines) do
      [] -> payload
      lines -> Map.put(payload, :coverage_gap, lines)
    end
  end

  defp response(outcome, event_id, ran_tests, call) do
    event_id = if event_id != "", do: event_id
    files = Enum.uniq(outcome.ran ++ Enum.map(ran_tests, &elem(&1, 0)))
    {shown, hidden} = Enum.split(outcome.failures, @failure_limit)

    %{"failures" => Enum.map(shown, &failure_json(&1, files, call)), "recorded" => event_id}
    |> Map.merge(counts_json(outcome))
    |> put_when(ran_tests != [], "ran_tests", Enum.map(ran_tests, fn {file, test} -> %{"file" => file, "name" => test.name} end))
    |> put_when(outcome.tests_run != [], "tests_run", Enum.take(outcome.tests_run, @names_limit))
    |> put_when(hidden != [], "more_failures", "and #{length(hidden)} more")
    |> put_when(outcome.flaky != [], "flaky", outcome.flaky |> Enum.take(@failure_limit) |> Enum.map(&failure_json(&1, files, call)))
    |> put_when(outcome.not_built_here != [], "not_run_on_this_host", outcome.not_built_here)
    |> put_when(outcome.maybe_not_built != [], "not_counted_as_run", outcome.maybe_not_built)
    |> put_when(outcome.errors != [], "errors", Enum.map(outcome.errors, &error_json/1))
    |> put_whole_output(TestRunner.whole_output(outcome), call.context)
  end

  defp put_whole_output(answer, nil, _context), do: answer
  defp put_whole_output(answer, output, context), do: CommandOutput.put_whole_output(answer, context, output)

  defp counts_json(%{counts: nil, errors: []}), do: %{"ran" => false, "message" => "There was no test to run, so nothing was recorded."}

  defp counts_json(%{counts: nil}),
    do: %{"ran" => false, "message" => "No test reached a result (see `errors`): nothing counts as passed. Fix what stopped it and call {{tool:run_tests}} again; it runs even if no file changed."}

  defp counts_json(%{counts: counts} = outcome) do
    without_result = Enum.uniq(outcome.files_without_result) ++ Enum.map(outcome.tests_without_result, &key/1)

    %{
      "passed" => counts.passed,
      "failed" => counts.failed,
      "skipped" => counts.skipped,
      "excluded" => counts.excluded,
      "duration_ms" => outcome.duration_ms,
      "ran" => outcome.ran -- outcome.broken
    }
    |> put_when(without_result != [], "no_result", without_result)
    |> put_when(
      outcome.broken != [],
      "message",
      "A test command failed as a whole (see `errors`): it counts as one failed, and no test of #{Enum.join(Enum.uniq(outcome.broken), ", ")} counts as passed."
    )
  end

  # Named for certain, the failed test goes straight back into `tests`.
  defp failure_json(failure, files, call) do
    said = %{"test" => failure.test, "location" => failure.location, "lines" => failure.lines}

    case TestRunner.failed_test(call.toolchain, failure, files, call.workspace) do
      {file, test} -> Map.merge(said, %{"file" => file, "name" => test.name})
      nil -> said
    end
  end

  defp error_json(error) do
    %{"runner" => error.runner, "reason" => error.reason, "lines" => error.lines}
    |> put_when(Map.has_key?(error, :exit_status), "exit_status", error[:exit_status])
  end

  defp put_when(map, true, key, value), do: Map.put(map, key, value)
  defp put_when(map, false, _key, _value), do: map

  defp refusal(reason, message), do: {:error, {:run_tests, %{"reason" => reason, "message" => message}}}
end
