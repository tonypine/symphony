defmodule SymphonyElixir.AgentTools.CodeStep do
  @moduledoc """
  What the tools a coding run uses during its `code` step share
  (`SymphonyElixir.AgentTools.RunTests`, `SymphonyElixir.AgentTools.RunChecks`): the workspace their
  commands run in, and the round of the step their limits count in.

  A round of the `code` step starts at the latest `step.started` of the step `code` the run
  recorded, else at the run's `run.started`. Symphony's record is the only source: a tool counts
  the events it recorded for the run since then.
  """

  alias SymphonyElixir.TicketEvents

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
