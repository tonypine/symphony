defmodule SymphonyElixir.AgentTools.ToolCrash do
  @moduledoc """
  A tool of an agent whose own code failed, on the ticket (`tool.crashed`): the tool, the `reference`
  the agent's answer names (`SymphonyElixir.AgentTools.FailureAnswer.crashed/1`), and the error with its
  stack trace. The process that ran the tool may log to a sandbox that is gone tomorrow, so the ticket is
  where the reference leads.

  In the runner it is a report of the run, its secrets taken out as every report's are when it is sent
  (`SymphonyElixir.Runner.SecretRedaction`); in Symphony it is recorded at once, the secrets Symphony
  holds taken out as in its audit log.
  """

  require Logger

  alias SymphonyElixir.{AuditLog, TicketEvents}
  alias SymphonyElixir.Runner.ReportBuffer

  # The first of the error's text: what failed, then the calls nearest to it.
  @error_max 6_000

  @doc """
  Records that `tool` failed with `error` (its text, stack trace included) under `reference`. `context`
  names the run's `report_buffer` in the runner, else the `issue_id` and `repo_key`, or the `issue`, with
  the `run_id`; a session of no ticket records nothing. A record that fails is logged: it never
  fails the answer to the agent.
  """
  @spec record(map(), String.t() | nil, String.t(), String.t()) :: :ok
  def record(context, tool, reference, error) do
    payload = %{tool: tool || "unknown", reference: reference, error: error}

    case append(context, payload) do
      {:error, reason} -> Logger.warning("tool.crashed could not be recorded reference=#{reference} reason=#{inspect(reason)}")
      _recorded -> :ok
    end
  end

  defp append(%{report_buffer: buffer} = context, payload) when not is_nil(buffer) do
    ReportBuffer.append("tool.crashed", payload |> Map.put(:run_id, Map.get(context, :run_id)) |> cut_error(), nil, server: buffer)
  catch
    :exit, reason -> {:error, reason}
  end

  defp append(context, payload) do
    issue = Map.get(context, :issue) || %{}
    issue_id = Map.get(context, :issue_id) || Map.get(issue, :id)
    repo_key = Map.get(context, :repo_key) || Map.get(issue, :repo_key)
    run_id = Map.get(context, :run_id)

    if issue_id && repo_key do
      payload = if run_id, do: Map.put(payload, :run_id, run_id), else: payload
      TicketEvents.record(repo_key, issue_id, "tool.crashed", payload |> Map.update!(:error, &AuditLog.redact_text/1) |> cut_error(), run_id: run_id)
    end
  end

  defp cut_error(payload), do: Map.update!(payload, :error, &(&1 |> String.replace_invalid() |> String.slice(0, @error_max)))
end
