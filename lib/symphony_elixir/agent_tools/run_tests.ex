defmodule SymphonyElixir.AgentTools.RunTests do
  @reruns_after_failure 3

  @moduledoc """
  The `run_tests` agent tool: runs some of the repository's test files in the run's workspace and
  returns what failed, never the raw output (`SymphonyElixir.TestRunner` and its adapters run them).

  `files` are plain paths relative to the workspace: each must be a file there, with no `..`, and a
  test file of a test runner the repository's manifest names (`manifest` in the session context,
  `SymphonyElixir.RepoManifest`); they run as the manifest's `changed` tier. A file whose last run passed runs once per round of the run's
  `code` step (`SymphonyElixir.AgentTools.CodeStep`): a round starts at the latest `step.started` of
  the step `code` this run recorded, else at the run's `run.started`. A file whose last run in the
  round failed may run again, #{@reruns_after_failure} more times, so the fix can be checked; the
  call is refused for any file that passed or has spent its reruns, naming it: the step list runs
  the tests again once the step ends. The record is the only source: the files a call ran are
  recorded on its `tests.ran`, with the counts and the `failed_files` (the files of its failures;
  a call with one file ran fails that file when it has any failure, and a file in a failed call
  with no failure of its own counts as passed), on the ticket.

  A runner's command that reached no results (a build error, a timeout) is reported with its last
  lines and recorded nowhere, so its files may run again once fixed.
  """

  require Logger

  alias SymphonyElixir.AgentTools.{CodeStep, TicketRepo}
  alias SymphonyElixir.{RepoManifest, TestRunner, TicketEvents, WorkspaceHead}

  @max_files 50
  @failure_limit 20

  @type error :: {:run_tests, %{String.t() => String.t()}}

  @doc "The tool's input schema, as `SymphonyElixir.Codex.DynamicTool` lists it."
  @spec tool_spec() :: map()
  def tool_spec do
    %{
      "name" => "run_tests",
      "description" =>
        "Run the repo's tests in the given test files. A file runs once per round of the code step, unless its last run in the round failed: then you may run it again, up to #{@reruns_after_failure} more times, to check your fix. " <>
          "Returns the counts and the failures only (test, file:line and the lines that say why), never the full output, " <>
          "and records the result on the ticket as `tests.ran`. The step list runs the build, the checks and the full test and coverage pass after the step ends.",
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
         {:ok, workspace} <- local_workspace(context),
         {:ok, ticket} <- ticket(context),
         {:ok, toolchain} <- toolchain(context),
         :ok <- in_workspace(files, workspace),
         :ok <- test_files(toolchain, files),
         :ok <- not_run_this_round(ticket.issue_id, Map.get(context, :run_id), files),
         {:ok, outcome} <- run_changed(toolchain, files, workspace, context, opts) do
      {:ok, response(outcome, record(outcome, ticket, context, workspace))}
    end
  end

  defp run_changed(toolchain, files, workspace, context, opts) do
    runner_opts = [workspace: workspace, command_runner: Keyword.get(opts, :test_command_runner), report_dir: Map.get(context, :agent_tmp_dir)]

    case TestRunner.run(toolchain, :changed, files, Enum.reject(runner_opts, &is_nil(elem(&1, 1)))) do
      {:ok, outcome} -> {:ok, outcome}
      {:empty, :changed} -> refusal("no_test_runner", "No test runner of the repository's manifest runs #{Enum.join(files, ", ")} on this host.")
    end
  end

  defp files_argument(files) when is_list(files) and files != [] and length(files) <= @max_files do
    case Enum.reject(files, &(is_binary(&1) and &1 != "")) do
      [] -> {:ok, Enum.uniq(files)}
      [bad | _rest] -> refusal("invalid_files", "#{inspect(bad)} is not a file path.")
    end
  end

  defp files_argument(_files), do: refusal("invalid_files", "`files` must list 1 to #{@max_files} test files, relative to the workspace.")

  defp local_workspace(context) do
    case CodeStep.local_workspace(context) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, {:ssh_worker, worker_host}} -> refusal("unsupported_for_ssh_worker", "run_tests runs only in a local workspace; this run's is on #{worker_host}.")
      {:error, :no_workspace} -> refusal("no_workspace", "This session has no workspace.")
    end
  end

  defp ticket(context) do
    case TicketRepo.ticket(context) do
      {:ok, ticket} -> {:ok, ticket}
      {:error, reason} -> refusal("no_repo", "The run's ticket names no configured repository (#{inspect(reason)}).")
    end
  end

  defp toolchain(context) do
    case Map.get(context, :manifest) do
      %RepoManifest{toolchains: [toolchain | _rest]} -> {:ok, toolchain}
      _none -> refusal("no_manifest", "This run has no repository manifest with a toolchain (.symphony/manifest.yml): run_tests runs the test runners it names.")
    end
  end

  defp in_workspace(files, workspace) do
    case Enum.find(files, &(not plain_file?(&1, workspace))) do
      nil -> :ok
      bad -> refusal("invalid_files", "#{inspect(bad)} is not a file in the workspace: name each test file by its path relative to the workspace, with no `..`, folder, glob or `file:line`.")
    end
  end

  defp plain_file?(file, workspace), do: Path.type(file) == :relative and ".." not in Path.split(file) and File.regular?(Path.join(workspace, file))

  defp test_files(toolchain, files) do
    case Enum.find(files, &(not TestRunner.test_file?(toolchain, &1, :any))) do
      nil -> :ok
      file -> refusal("invalid_files", "#{inspect(file)} is not a test file of any test runner in the repository's manifest.")
    end
  end

  defp not_run_this_round(issue_id, run_id, files) do
    runs = CodeStep.recorded_this_round(issue_id, run_id, "tests.ran")
    verdicts = Enum.map(files, &{&1, rerun_verdict(&1, runs)})
    passed = for {file, :passed} <- verdicts, do: file
    spent = for {file, :spent} <- verdicts, do: file

    case {passed, spent} do
      {[], []} ->
        :ok

      _refused ->
        message =
          Enum.join(
            Enum.reject(
              [
                passed != [] &&
                  "#{Enum.join(passed, ", ")} already ran in this round of the code step and passed. A file whose last run failed may run again, a file that passed runs once per round.",
                spent != [] &&
                  "#{Enum.join(spent, ", ")} failed #{@reruns_after_failure + 1} times in this round of the code step, the first run and #{@reruns_after_failure} reruns. Commit your work and end the turn: the step list runs the tests again."
              ],
              &(&1 == false)
            ),
            " "
          )

        refusal(if(passed == [], do: "reruns_spent", else: "already_ran"), message)
    end
  end

  # :ok when the file may run: it has not run this round, or its last run failed and its reruns are not spent.
  defp rerun_verdict(file, runs) do
    case Enum.filter(runs, &(file in Map.get(&1.payload, :files, []))) do
      [] -> :ok
      earlier when length(earlier) > @reruns_after_failure -> if failed_in?(List.last(earlier), file), do: :spent, else: :passed
      earlier -> if failed_in?(List.last(earlier), file), do: :ok, else: :passed
    end
  end

  defp failed_in?(event, file), do: file in Map.get(event.payload, :failed_files, [])

  defp record(%{counts: nil}, _ticket, _context, _workspace), do: nil

  defp record(outcome, ticket, context, workspace) do
    payload = %{
      passed: outcome.counts.passed,
      failed: outcome.counts.failed,
      skipped: outcome.counts.skipped + outcome.counts.excluded,
      duration_ms: outcome.duration_ms,
      files: outcome.ran,
      failed_files: failed_files(outcome)
    }

    actor = {:agent, Map.get(context, :run_id), Map.get(context, :run_kind)}

    case TicketEvents.record(ticket.repo_key, ticket.issue_id, "tests.ran", payload, actor: actor, head_sha: WorkspaceHead.read(workspace, nil)) do
      {:ok, event} ->
        event.id

      {:error, reason} ->
        Logger.warning("run_tests could not record tests.ran issue_id=#{ticket.issue_id}: #{inspect(reason)}")
        nil
    end
  end

  # The files that ran with a failure of their own: a failure's `file:line` names its file (relative to the
  # runner's directory, or to the workspace); the failures of a call with one file ran are that file's.
  defp failed_files(%{ran: [only], failures: [_ | _]}), do: [only]
  defp failed_files(%{ran: ran, failures: failures}), do: Enum.filter(ran, fn file -> Enum.any?(failures, &names_file?(&1.location, file)) end)

  defp names_file?(nil, _file), do: false

  defp names_file?(location, file) do
    path = location |> String.split(":") |> hd()
    path != "" and (String.ends_with?(file, "/" <> path) or String.ends_with?(path, "/" <> file) or path == file)
  end

  defp response(outcome, event_id) do
    {shown, hidden} = Enum.split(outcome.failures, @failure_limit)

    %{"failures" => Enum.map(shown, &failure_json/1), "recorded" => event_id}
    |> Map.merge(counts_json(outcome))
    |> put_when(hidden != [], "more_failures", "and #{length(hidden)} more")
    |> put_when(outcome.errors != [], "errors", Enum.map(outcome.errors, &error_json/1))
  end

  defp counts_json(%{counts: nil}), do: %{"ran" => false, "message" => "No tests reached a result, so nothing was recorded: fix what `errors` names and call run_tests again."}

  defp counts_json(%{counts: counts} = outcome),
    do: %{"passed" => counts.passed, "failed" => counts.failed, "skipped" => counts.skipped, "excluded" => counts.excluded, "duration_ms" => outcome.duration_ms, "ran" => outcome.ran}

  defp failure_json(failure), do: %{"test" => failure.test, "location" => failure.location, "lines" => failure.lines}
  defp error_json(error), do: %{"runner" => error.runner, "reason" => error.reason, "lines" => error.lines}

  defp put_when(map, true, key, value), do: Map.put(map, key, value)
  defp put_when(map, false, _key, _value), do: map

  defp refusal(reason, message), do: {:error, {:run_tests, %{"reason" => reason, "message" => message}}}
end
