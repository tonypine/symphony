defmodule SymphonyElixirWeb.Plugs.RunCredential do
  @moduledoc """
  Admits a runner's request on the Run API (`/run-api/:run_id/*`): its `Authorization: Bearer
  <run token>` must be the live token of the run the path names
  (`SymphonyElixir.RemoteRuns.RunToken.verify/2`), so a token opens its own run only and a revoked
  one opens nothing. Anything else is `401`, the same answer for a missing, malformed, wrong or
  revoked token. While the store that holds the tokens cannot be read (Symphony is starting), it is
  `503` `unavailable`, which the runner waits out: a `401` would end its run.
  """

  @behaviour Plug

  import Plug.Conn

  alias Plug.Conn
  alias SymphonyElixir.RemoteRuns.{HostRun, RunToken}

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Conn{path_params: %{"run_id" => run_id}} = conn, _opts) do
    with [value] <- get_req_header(conn, "authorization"),
         [scheme, token] <- String.split(value, " ", parts: 2),
         "bearer" <- String.downcase(scheme),
         :ok <- RunToken.verify(run_id, String.trim(token)) do
      # The runner reached Symphony: its run's "Start the runner" step ends (`SetupSteps`).
      :ok = HostRun.notify_runner_heard(run_id)
      assign(conn, :run_id, run_id)
    else
      :unread -> refuse(conn, 503, "unavailable", "The run's token could not be read; ask again")
      _refused -> refuse(conn, 401, "unauthorized", "Invalid or missing run token")
    end
  end

  defp refuse(conn, status, code, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: %{code: code, message: message}}))
    |> halt()
  end
end
