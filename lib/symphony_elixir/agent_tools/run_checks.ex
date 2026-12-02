defmodule SymphonyElixir.AgentTools.RunChecks do
  @moduledoc """
  The `run_checks` agent tool: formats the files the run changed and runs the repository's fast
  static checks on them, in the run's workspace, and returns the files it formatted and the
  findings, never the raw output (`SymphonyElixir.StaticChecks` and its adapters run them).

  It takes no argument. The files are the ones the step list gives its own steps
  (`SymphonyElixir.PhaseSteps.changes/1`): what the workspace changed against the merge-base with
  the repository's base branch, committed or not, with the files nobody tracks yet and without the
  deleted ones.

  It runs at most #{3} times per round of the run's `code` step
  (`SymphonyElixir.AgentTools.CodeStep`). The record is the only source: each call that ran
  something records a `checks.ran` on the ticket, with how many findings it returned and how many
  files it formatted, and the next call counts the ones of its round. A call with nothing to run
  for the changed files records nothing.
  """

  require Logger

  alias SymphonyElixir.AgentTools.{CodeStep, TicketRepo}
  alias SymphonyElixir.{Config, PhaseSteps, StaticChecks, TicketEvents, WorkspaceHead}

  @calls_per_round 3
  @finding_limit 30

  @type error :: {:run_checks, %{String.t() => String.t()}}

  @doc "The tool's input schema, as `SymphonyElixir.Codex.DynamicTool` lists it."
  @spec tool_spec() :: map()
  def tool_spec do
    %{
      "name" => "run_checks",
      "description" =>
        "Format the files this run changed and run the repo's fast static checks on them. " <>
          "Returns the files it formatted (commit them) and the findings only, never the full output. " <>
          "At most #{@calls_per_round} times per round of the code step.",
      "inputSchema" => %{"type" => "object", "additionalProperties" => false, "properties" => %{}}
    }
  end

  @doc """
  Formats and checks the changed files for the session `context` (see the moduledoc). `opts`:
  `:checks_command_runner` replaces the command runner
  (`t:SymphonyElixir.TestRunner.command_runner/0`), for the changed-files listing too.
  """
  @spec run(map(), keyword()) :: {:ok, map()} | {:error, error()}
  def run(context, opts \\ []) do
    with {:ok, workspace} <- local_workspace(context),
         {:ok, ticket} <- ticket(context),
         {:ok, calls} <- calls_this_round(ticket.issue_id, Map.get(context, :run_id)) do
      runner = Keyword.get(opts, :checks_command_runner)

      case StaticChecks.group_by_project(ticket.repo_key, workspace, changed_files(ticket, workspace, runner)) do
        [] ->
          {:ok, %{"formatted" => [], "checks" => [], "message" => "No file this run changed has a formatter or a static check here: nothing ran."}}

        groups ->
          outcome = StaticChecks.fix_and_check(workspace, groups, command_runner: runner)
          {:ok, response(outcome, @calls_per_round - calls - 1, record(outcome, ticket, context, workspace))}
      end
    end
  end

  # The tool runs the commands on Symphony's host: a workspace on an SSH worker is not there.
  defp local_workspace(context) do
    case CodeStep.local_workspace(context) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, {:ssh_worker, worker_host}} -> refusal("unsupported_for_ssh_worker", "run_checks runs only in a local workspace; this run's is on #{worker_host}.")
      {:error, :no_workspace} -> refusal("no_workspace", "This session has no workspace.")
    end
  end

  defp ticket(context) do
    case TicketRepo.ticket(context) do
      {:ok, ticket} -> {:ok, ticket}
      {:error, reason} -> refusal("no_repo", "The run's ticket names no configured repository (#{inspect(reason)}).")
    end
  end

  defp calls_this_round(issue_id, run_id) do
    case length(CodeStep.recorded_this_round(issue_id, run_id, "checks.ran")) do
      calls when calls >= @calls_per_round ->
        refusal("limit_reached", "run_checks already ran #{@calls_per_round} times in this round of the code step. Commit your work and end the step: the step list checks again after the step ends.")

      calls ->
        {:ok, calls}
    end
  end

  # The files the step list's own steps get, deleted ones left out.
  defp changed_files(ticket, workspace, runner) do
    base_branch = Config.base_branch(ticket.repo_key)
    context = %{repo_key: ticket.repo_key, issue_id: ticket.issue_id, workspace: workspace, base_branch: base_branch}
    context = if runner, do: Map.put(context, :runner, &runner.(&1, workspace, &2, &3)), else: context
    PhaseSteps.changes(context).existing
  end

  defp record(outcome, ticket, context, workspace) do
    payload = %{findings: StaticChecks.findings_count(outcome), formatted: length(outcome.formatted)}
    actor = {:agent, Map.get(context, :run_id), Map.get(context, :run_kind)}

    case TicketEvents.record(ticket.repo_key, ticket.issue_id, "checks.ran", payload, actor: actor, head_sha: WorkspaceHead.read(workspace, nil)) do
      {:ok, event} ->
        event.id

      {:error, reason} ->
        Logger.warning("run_checks could not record checks.ran issue_id=#{ticket.issue_id}: #{inspect(reason)}")
        nil
    end
  end

  defp response(outcome, calls_left, event_id) do
    {checks, left} = Enum.map_reduce(outcome.results, @finding_limit, &check_json/2)
    hidden = StaticChecks.findings_count(outcome) - (@finding_limit - left)

    %{"formatted" => outcome.formatted, "checks" => checks, "calls_left" => calls_left, "recorded" => event_id}
    |> put_when(outcome.formatted != [], "formatted_note", "run_checks rewrote these files: commit them.")
    |> put_when(hidden > 0, "more_findings", "and #{hidden} more")
  end

  # Each check with how it ended, its findings while the limit lasts.
  defp check_json(result, left) do
    shown = Enum.take(result.findings, left)
    json = %{"check" => result.name, "project" => result.project_dir, "result" => result_word(result.status)}
    {put_when(json, result.findings != [], "findings", shown), left - length(shown)}
  end

  defp result_word(:ok), do: "ok"
  defp result_word(:unavailable), do: "unavailable"
  defp result_word(:timeout), do: "no_result"
  defp result_word(:findings), do: "findings"

  defp put_when(map, true, key, value), do: Map.put(map, key, value)
  defp put_when(map, false, _key, _value), do: map

  defp refusal(reason, message), do: {:error, {:run_checks, %{"reason" => reason, "message" => message}}}
end
