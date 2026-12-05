defmodule SymphonyElixirWeb.Plugs.AgentCredential do
  @moduledoc """
  Admits a host agent's request on the agent channel (`/agent/*`): its `Authorization: Bearer
  <agent credential>` must name an enrolled host (`SymphonyElixir.Infrastructure.authenticate_agent/1`),
  which the plug assigns as `:host`. Anything else is `401`, the same answer for a missing, malformed
  or unknown credential.
  """

  @behaviour Plug

  import Plug.Conn

  alias Plug.Conn
  alias SymphonyElixir.Infrastructure

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Conn{} = conn, _opts) do
    with [value] <- get_req_header(conn, "authorization"),
         [scheme, credential] <- String.split(value, " ", parts: 2),
         "bearer" <- String.downcase(scheme),
         {:ok, host} <- Infrastructure.authenticate_agent(String.trim(credential)) do
      assign(conn, :host, host)
    else
      _refused ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(401, Jason.encode!(%{error: %{code: "unauthorized", message: "Invalid or missing agent credential"}}))
        |> halt()
    end
  end
end
