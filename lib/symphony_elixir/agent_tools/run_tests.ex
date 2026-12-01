defmodule SymphonyElixir.AgentTools.RunTests do
  @moduledoc """
  The `run_tests` agent tool: runs some of the repository's test files in the run's workspace and
  returns what failed, never the raw output (`SymphonyElixir.TestRunner` and its adapters run them).

  `files` are plain paths relative to the workspace: each must be a file there, with no `..`, and a
  test file of the project it sits in. Each file runs once per round of the run's `code` step: a
  round starts at the latest `step.started` of the step `code` this run recorded, else at the run's
  `run.started`. A file a `tests.ran` of this run named since then is refused: the step list runs
  the tests again once the step ends. The record is the only source: the files a call ran are
  recorded on its `tests.ran`, with the counts, on the ticket.

  A group of files that reached no results (a build error, a timeout) is reported with its last
  lines and recorded nowhere, so its files may run again once fixed.
  """

  require Logger

  alias SymphonyElixir.AgentTools.TicketRepo
  alias SymphonyElixir.{TestRunner, TicketEvents, WorkspaceHead}

  @max_files 50
  @failure_limit 20
  @code_step "code"

  @type error :: {:run_tests, %{String.t() => String.t()}}

  @doc "The tool's input schema, as `SymphonyElixir.Codex.DynamicTool` lists it."
  @spec tool_spec() :: map()
  def tool_spec do
    %{
      "name" => "run_tests",
      "description" =>
        "Run the repo's tests in the given test files, each file once per round of the code step. " <>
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
         :ok <- in_workspace(files, workspace),
         {:ok, groups} <- group(ticket.repo_key, workspace, files),
         :ok <- not_run_this_round(ticket.issue_id, Map.get(context, :run_id), files) do
      runner_opts = [command_runner: Keyword.get(opts, :test_command_runner), report_dir: Map.get(context, :agent_tmp_dir)]
      outcome = TestRunner.run(workspace, groups, Enum.reject(runner_opts, &is_nil(elem(&1, 1))))
      {:ok, response(outcome, record(outcome, ticket, context, workspace))}
    end
  end

  defp files_argument(files) when is_list(files) and files != [] and length(files) <= @max_files do
    case Enum.reject(files, &(is_binary(&1) and &1 != "")) do
      [] -> {:ok, Enum.uniq(files)}
      [bad | _rest] -> refusal("invalid_files", "#{inspect(bad)} is not a file path.")
    end
  end

  defp files_argument(_files), do: refusal("invalid_files", "`files` must list 1 to #{@max_files} test files, relative to the workspace.")

  # The tool runs the command on Symphony's host: a workspace on an SSH worker is not there.
  defp local_workspace(context) do
    workspace = Map.get(context, :workspace)
    worker_host = Map.get(Map.get(context, :command_security) || %{}, :worker_host)

    cond do
      is_binary(worker_host) and worker_host != "" -> refusal("unsupported_for_ssh_worker", "run_tests runs only in a local workspace; this run's is on #{worker_host}.")
      is_binary(workspace) and File.dir?(workspace) -> {:ok, workspace}
      true -> refusal("no_workspace", "This session has no workspace.")
    end
  end

  defp ticket(context) do
    case TicketRepo.ticket(context) do
      {:ok, ticket} -> {:ok, ticket}
      {:error, reason} -> refusal("no_repo", "The run's ticket names no configured repository (#{inspect(reason)}).")
    end
  end

  defp in_workspace(files, workspace) do
    case Enum.find(files, &(not plain_file?(&1, workspace))) do
      nil -> :ok
      bad -> refusal("invalid_files", "#{inspect(bad)} is not a file in the workspace: name each test file by its path relative to the workspace, with no `..`, folder, glob or `file:line`.")
    end
  end

  defp plain_file?(file, workspace), do: Path.type(file) == :relative and ".." not in Path.split(file) and File.regular?(Path.join(workspace, file))

  defp group(repo_key, workspace, files) do
    case TestRunner.group_by_project(repo_key, workspace, files) do
      {:ok, groups} ->
        {:ok, groups}

      {:error, {:no_project, file}} ->
        refusal("no_test_runner", "#{inspect(file)} is in no project whose tests Symphony knows how to run.")

      {:error, {:not_a_test_file, file, framework, project_dir}} ->
        refusal("invalid_files", "#{inspect(file)} is not a test file of the #{framework} project at #{inspect(project_dir)}.")
    end
  end

  defp not_run_this_round(issue_id, run_id, files) do
    events = with {:error, _reason} <- TicketEvents.query(issue_id, types: ["run.started", "step.started", "tests.ran"], limit: :all), do: []
    ran = events |> since_round_start(run_id) |> Enum.filter(&(&1.type == "tests.ran" and &1.run_id == run_id)) |> Enum.flat_map(&Map.get(&1.payload, :files, []))

    case Enum.filter(files, &(&1 in ran)) do
      [] ->
        :ok

      again ->
        refusal(
          "already_ran",
          "#{Enum.join(again, ", ")} already ran in this round of the code step. Each test file runs once per round: fix what failed and end the step, and the step list runs the tests again."
        )
    end
  end

  # The events after the round's start: this run's latest `code` step start, else its start.
  defp since_round_start(events, run_id) do
    case Enum.find_value([&code_step_start?(&1, run_id), &run_start?(&1, run_id)], &last_index(events, &1)) do
      nil -> events
      index -> Enum.drop(events, index + 1)
    end
  end

  defp code_step_start?(event, run_id), do: event.type == "step.started" and event.run_id == run_id and event.payload.step_id == @code_step
  defp run_start?(event, run_id), do: event.type == "run.started" and event.payload.run_id == run_id

  defp last_index(events, start?) do
    events |> Enum.with_index() |> Enum.filter(fn {event, _index} -> start?.(event) end) |> List.last() |> then(&(&1 && elem(&1, 1)))
  end

  defp record(%{counts: nil}, _ticket, _context, _workspace), do: nil

  defp record(outcome, ticket, context, workspace) do
    payload = %{
      passed: outcome.counts.passed,
      failed: outcome.counts.failed,
      skipped: outcome.counts.skipped + outcome.counts.excluded,
      duration_ms: outcome.duration_ms,
      files: outcome.ran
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
  defp error_json(error), do: %{"project" => error.project_dir, "reason" => error.reason, "lines" => error.lines}

  defp put_when(map, true, key, value), do: Map.put(map, key, value)
  defp put_when(map, false, _key, _value), do: map

  defp refusal(reason, message), do: {:error, {:run_tests, %{"reason" => reason, "message" => message}}}
end
