defmodule SymphonyElixir.AgentTools.RunChecks do
  @moduledoc """
  The `run_checks` agent tool: runs the fast entries of the `format`, `lint` and `types` boxes of
  the repository's manifest (the session's `manifest`, `SymphonyElixir.RepoManifest`) on the files
  the run changed, in the run's workspace, each with its fix when it has one, and returns the files
  it formatted and the findings, never the raw output (`SymphonyElixir.StaticChecks` runs them and
  its output adapters read them). A session with no manifest is refused. Each box's `result` is
  `ok`, `findings`, `empty` (nothing in the manifest for the files, never a pass) or `not_run`
  (its checks checked nothing: the host lacks the tool, the time ran out), with `not_run` listing
  why for each check that did not run.

  It takes no argument. The files are the ones the step list gives its own steps
  (`SymphonyElixir.PhaseSteps.changes/1`): what the workspace changed against the merge-base with
  the repository's base branch, committed or not, with the files nobody tracks yet and without the
  deleted ones.

  It runs at most #{3} times per round of the run's `code` step
  (`SymphonyElixir.AgentTools.CodeStep`). The record is the only source: each call that ran
  something records a `checks.ran` on the ticket, with how many findings it returned and how many
  files it formatted, and the next call counts the ones of its round. A call whose boxes are all
  empty for the changed files records nothing.
  """

  require Logger

  alias SymphonyElixir.AgentTools.{CodeStep, TicketRepo}
  alias SymphonyElixir.{Config, PhaseSteps, RepoManifest, StaticChecks, TicketEvents, WorkspaceHead}

  @calls_per_round 3
  @finding_limit 30
  @boxes [:format, :lint, :types]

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
         {:ok, toolchain} <- toolchain(context),
         {:ok, calls} <- calls_this_round(ticket.issue_id, Map.get(context, :run_id)) do
      runner = Keyword.get(opts, :checks_command_runner)
      files = changed_files(ticket, workspace, runner)
      outcomes = Enum.map(@boxes, &StaticChecks.run(toolchain, &1, files, workspace: workspace, cost: "fast", fix?: true, command_runner: runner))

      if Enum.all?(outcomes, & &1.empty?) do
        {:ok, %{"formatted" => [], "checks" => [], "message" => "The manifest has no fast format, lint or types check for the files this run changed: nothing ran."}}
      else
        {:ok, response(outcomes, @calls_per_round - calls - 1, record(outcomes, ticket, context, workspace))}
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

  defp toolchain(context) do
    case Map.get(context, :manifest) do
      %RepoManifest{toolchains: [toolchain | _rest]} -> {:ok, toolchain}
      _none -> refusal("no_manifest", "This run has no repository manifest with a toolchain (.symphony/manifest.yml): run_checks runs the checks it names.")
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
    context = if runner, do: Map.put(context, :command_runner, &runner.(&1, workspace, &2, &3)), else: context
    PhaseSteps.changes(context).existing
  end

  defp record(outcomes, ticket, context, workspace) do
    payload = %{findings: StaticChecks.findings_count(outcomes), formatted: outcomes |> formatted() |> length()}
    actor = {:agent, Map.get(context, :run_id), Map.get(context, :run_kind)}

    case TicketEvents.record(ticket.repo_key, ticket.issue_id, "checks.ran", payload, actor: actor, head_sha: WorkspaceHead.read(workspace, nil)) do
      {:ok, event} ->
        event.id

      {:error, reason} ->
        Logger.warning("run_checks could not record checks.ran issue_id=#{ticket.issue_id}: #{inspect(reason)}")
        nil
    end
  end

  defp formatted(outcomes), do: outcomes |> Enum.flat_map(& &1.formatted) |> Enum.uniq()

  defp response(outcomes, calls_left, event_id) do
    formatted = formatted(outcomes)
    {checks, left} = Enum.map_reduce(outcomes, @finding_limit, &box_json/2)
    hidden = StaticChecks.findings_count(outcomes) - (@finding_limit - left)

    %{"formatted" => formatted, "checks" => checks, "calls_left" => calls_left, "recorded" => event_id}
    |> put_when(formatted != [], "formatted_note", "run_checks rewrote these files: commit them.")
    |> put_when(hidden > 0, "more_findings", "and #{hidden} more")
  end

  # Each box with what ran, or that the manifest has nothing for these files, and its findings while the limit lasts.
  defp box_json(%{empty?: true, box: box}, left), do: {%{"box" => Atom.to_string(box), "result" => "empty"}, left}

  defp box_json(outcome, left) do
    shown = outcome.findings |> Enum.take(left) |> Enum.map(&finding_text/1)

    json =
      %{"box" => Atom.to_string(outcome.box), "ran" => outcome.ran, "result" => result(outcome)}
      |> put_when(outcome.findings != [], "findings", shown)
      |> put_when(outcome.unrun != [], "not_run", Enum.map(outcome.unrun, &"#{&1.check}: #{&1.reason}"))

    {json, left - length(shown)}
  end

  defp result(%{findings: [_ | _]}), do: "findings"
  defp result(%{unrun: [_ | _]}), do: "not_run"
  defp result(_outcome), do: "ok"

  defp finding_text(%{check: check, file: nil, message: message}), do: "#{check}: #{message}"
  defp finding_text(%{check: check, file: file, line: nil, message: message}), do: "#{check}: #{file}: #{message}"
  defp finding_text(%{check: check, file: file, line: line, message: message}), do: "#{check}: #{file}:#{line}: #{message}"

  defp put_when(map, true, key, value), do: Map.put(map, key, value)
  defp put_when(map, false, _key, _value), do: map

  defp refusal(reason, message), do: {:error, {:run_checks, %{"reason" => reason, "message" => message}}}
end
