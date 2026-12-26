defmodule SymphonyElixir.AgentTools.CodeStep do
  @moduledoc """
  What the tools a coding run uses during its `code` step share
  (`SymphonyElixir.AgentTools.RunTests`, `SymphonyElixir.AgentTools.RunChecks`): the workspace their
  commands run in, and the round of the step a limit on test runs counts in.

  A round of the `code` step starts at the latest `step.started` of the step `code` the run
  recorded, else at the run's `run.started`. Symphony's record is the only source: a tool counts
  the events it recorded for the run since then.

  In a remote run's runner (`SymphonyElixir.Runner.Mcp`), whose session context carries the run's
  `report_buffer`, Symphony's stores are not there. The ticket is the run's own (`issue_id` and the
  `repo_key` its spec names), the base branch is the spec's, and what a tool records is a report
  of the run (`SymphonyElixir.Runner.ReportBuffer`), which Symphony records on the ticket as the
  run's agent (`SymphonyElixir.RemoteRuns.Report`). The round is counted from the run's own reports,
  which the buffer journals in the order the run made them.
  """

  require Logger

  alias SymphonyElixir.AgentTools.TicketRepo
  alias SymphonyElixir.{CommandOutput, Config, TicketEvents, WorkspaceHead}
  alias SymphonyElixir.Runner.{ReportBuffer, SecretRedaction}

  @code_step "code"

  @doc """
  The workspace of the session `context`, when it is a directory on Symphony's host: the tools run
  their commands here, so a workspace on an SSH worker is refused with its host.
  """
  @spec local_workspace(map()) :: {:ok, Path.t()} | {:error, {:ssh_worker, String.t()} | :no_workspace}
  def local_workspace(context) do
    workspace = Map.get(context, :workspace)
    worker_host = Map.get(Map.get(context, :command_security) || %{}, :worker_host)

    cond do
      is_binary(worker_host) and worker_host != "" -> {:error, {:ssh_worker, worker_host}}
      is_binary(workspace) and File.dir?(workspace) -> {:ok, workspace}
      true -> {:error, :no_workspace}
    end
  end

  @doc "The run's ticket, as `%{issue_id, repo_key}`: the runner's from its session `context`, else through Symphony's record (`SymphonyElixir.AgentTools.TicketRepo.ticket/2`)."
  @spec ticket(map()) :: {:ok, TicketRepo.ticket()} | {:error, term()}
  def ticket(%{report_buffer: buffer} = context) when not is_nil(buffer) do
    case {TicketRepo.issue_id(context), Map.get(context, :repo_key)} do
      {{:ok, issue_id}, repo_key} when is_binary(repo_key) -> {:ok, %{issue_id: issue_id, repo_key: repo_key}}
      {{:ok, issue_id}, _none} -> {:error, {:ticket_has_no_repo, issue_id}}
      {error, _repo_key} -> error
    end
  end

  def ticket(context), do: TicketRepo.ticket(context)

  @doc "The base branch of the `ticket`'s repository: the runner's from its session `context`, else the configured one."
  @spec base_branch(map(), TicketRepo.ticket()) :: String.t()
  def base_branch(%{report_buffer: buffer, base_branch: base_branch}, _ticket) when not is_nil(buffer) and is_binary(base_branch), do: base_branch
  def base_branch(%{report_buffer: buffer}, _ticket) when not is_nil(buffer), do: "main"
  def base_branch(_context, ticket), do: Config.base_branch(ticket.repo_key)

  @doc """
  Records the event `type` with `payload` for the session `context`'s run, at the `workspace`'s
  head, as the run's agent: its id, or nil when it could not be recorded (logged). In the runner it
  is a report of the run, its id the runner's (`runner:<run_id>:<seq>`).
  """
  @spec record(map(), TicketRepo.ticket(), String.t(), map(), Path.t()) :: String.t() | nil
  def record(%{report_buffer: buffer} = context, _ticket, type, payload, workspace) when not is_nil(buffer) do
    seq = ReportBuffer.append(type, payload, nil, server: buffer, head_sha: WorkspaceHead.read(workspace, nil))
    "runner:#{Map.get(context, :run_id)}:#{seq}"
  end

  def record(context, ticket, type, payload, workspace) do
    actor = {:agent, Map.get(context, :run_id), Map.get(context, :run_kind)}

    case TicketEvents.record(ticket.repo_key, ticket.issue_id, type, payload, actor: actor, head_sha: WorkspaceHead.read(workspace, nil)) do
      {:ok, event} ->
        event.id

      {:error, reason} ->
        Logger.warning("#{type} could not be recorded issue_id=#{ticket.issue_id}: #{inspect(reason)}")
        nil
    end
  end

  @typedoc "A command that did not pass: its runner's or suite's name, why, and the lines of what it printed that are kept."
  @type command_error :: %{
          required(:runner) => String.t(),
          required(:reason) => String.t(),
          required(:lines) => [String.t()],
          optional(atom()) => term()
        }

  # What a `tests.ran` keeps of why its commands failed or gave no result (`SymphonyElixir.TicketEvents.Types`).
  @command_error_lines 20
  @command_error_line_max 500

  @doc "Why each command of `errors` failed or gave no result, and the start and the end of what it printed, as a `tests.ran` keeps them (`command_errors`)."
  @spec command_errors([command_error()]) :: [String.t()]
  def command_errors(errors) do
    kept = div(@command_error_lines, max(length(errors), 1))

    errors
    |> Enum.flat_map(&["#{&1.runner}: #{&1.reason}" | CommandOutput.keep_head_and_tail_lines(&1.lines, max(kept - 1, 0))])
    |> Enum.take(@command_error_lines)
    |> Enum.map(&SecretRedaction.first_characters(&1, @command_error_line_max))
  end

  @doc """
  The events of `type` the session `context`'s run recorded in the current round of its `code`
  step (see the moduledoc), oldest first, each with its `payload` (atom keys).
  """
  @spec round_events(map(), TicketRepo.ticket() | nil, String.t()) :: [map()]
  def round_events(%{report_buffer: buffer}, _ticket, type) when not is_nil(buffer) do
    reports = ReportBuffer.journal(buffer)
    round_start = reports |> Enum.with_index() |> Enum.filter(fn {report, _index} -> code_step_report?(report) end) |> List.last()
    reports = if round_start, do: Enum.drop(reports, elem(round_start, 1) + 1), else: reports

    for %{"type" => ^type, "payload" => payload} <- reports, do: %{type: type, payload: atom_keys(payload)}
  end

  def round_events(context, ticket, type), do: recorded_this_round(ticket.issue_id, Map.get(context, :run_id), type)

  @doc """
  Whether `file` did not pass in the `tests.ran` `event`: it is among its `failed_files` or
  `files_without_result`, or the run's coverage check of what changed failed (`coverage_gap`), which
  fails every file it ran.
  """
  @spec failed_in?(map(), String.t()) :: boolean()
  def failed_in?(%{payload: payload}, file), do: file in Map.get(payload, :failed_files, []) or file in Map.get(payload, :files_without_result, []) or Map.get(payload, :coverage_gap, []) != []

  defp code_step_report?(report), do: report["type"] == "step.started" and get_in(report, ["payload", "step_id"]) == @code_step

  # The report payloads the tools wrote, with the keys they wrote them with.
  defp atom_keys(payload), do: Map.new(payload, fn {key, value} -> {String.to_existing_atom(key), value} end)

  @doc "The events of `type` the run `run_id` recorded on the ticket `issue_id` in the current round of its `code` step (see the moduledoc), oldest first."
  @spec recorded_this_round(String.t(), String.t() | nil, String.t()) :: [map()]
  def recorded_this_round(issue_id, run_id, type) do
    events = with {:error, _reason} <- TicketEvents.query(issue_id, types: ["run.started", "step.started", type], limit: :all), do: []
    events |> since_round_start(run_id) |> Enum.filter(&(&1.type == type and &1.run_id == run_id))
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
end
