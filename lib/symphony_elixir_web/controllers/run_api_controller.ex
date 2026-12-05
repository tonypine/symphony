defmodule SymphonyElixirWeb.RunApiController do
  @moduledoc """
  The Run API: what a runner in a remote sandbox calls, authenticated by its run token
  (`SymphonyElixirWeb.Plugs.RunCredential`) and reached over the tailnet like the agent channel.

      POST /api/v1/runs/:run_id/reports  {protocol, reports: [{seq, type, payload, artifact?, artifact_meta?, head_sha?}]}
                                         -> {"applied_through"}

  The reports are applied in order by `SymphonyElixir.RemoteRuns.Report`; `applied_through` is the
  last `seq` applied in a row, which the runner resends from. A `protocol` other than this
  engine's or the one before it (`SymphonyElixir.RemoteRuns.RunSpec.accepted_protocols/0`) is `426`.
  A refusal is `{"error": {"code", "message"}}`: `401` for a token that does not open the run (the
  plug), `404` for a run Symphony has no record of, `422` for a malformed body or any invalid report
  (`error.reports` names each one's `seq` and reasons; nothing of the batch is applied) and `503`
  when storage failed (what was applied stays; `error.applied_through` is where to resend from). The router keeps
  Phoenix from logging the parameters (`log: false`): reports carry output.
  """

  use Phoenix.Controller, formats: [:json]

  alias Plug.Conn
  alias SymphonyElixir.RemoteRuns.{Report, RunSpec}

  @spec reports(Conn.t(), map()) :: Conn.t()
  def reports(conn, %{"protocol" => protocol, "reports" => reports}) when is_integer(protocol) and is_list(reports) do
    cond do
      protocol not in RunSpec.accepted_protocols() -> refuse(conn, 426, "upgrade_required", "Run API protocol #{RunSpec.protocol()} is required")
      not Enum.all?(reports, &report?/1) -> refuse(conn, 422, "invalid_reports", "Every report needs an integer seq of 1 or more, a type and a payload object")
      true -> apply_reports(conn, reports)
    end
  end

  def reports(conn, _params), do: refuse(conn, 422, "invalid_reports", "A body of protocol and reports is required")

  defp apply_reports(conn, reports) do
    case Report.apply(conn.assigns.run_id, reports) do
      {:ok, applied_through} -> json(conn, %{applied_through: applied_through})
      {:error, :unknown_run} -> refuse(conn, 404, "not_found", "No such run")
      {:error, {:invalid, problems}} -> refuse(conn, 422, "invalid_reports", "Nothing was applied", reports: problems)
      {:error, {:unavailable, applied_through}} -> refuse(conn, 503, "unavailable", "Resend from applied_through", applied_through: applied_through)
    end
  end

  defp report?(%{"seq" => seq, "type" => type, "payload" => payload}), do: is_integer(seq) and seq >= 1 and is_binary(type) and is_map(payload)
  defp report?(_report), do: false

  defp refuse(conn, status, code, message, details \\ []) do
    conn
    |> put_status(status)
    |> json(%{error: Map.merge(%{code: code, message: message}, Map.new(details))})
  end
end
