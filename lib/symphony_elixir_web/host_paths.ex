defmodule SymphonyElixirWeb.HostPaths do
  @moduledoc """
  The plug of the HTTPS listener for hosts (`SymphonyElixir.Infrastructure.HostsListener`): a request
  under a path hosts use (`SymphonyElixir.Infrastructure.AgentUrl.served_paths/0`: `/agent`,
  `/join`, `/run-api`) goes to Symphony's endpoint, as it would on the loopback server; any other
  path is answered `404` and never reaches a route.
  """

  @behaviour Plug

  alias SymphonyElixir.Infrastructure.AgentUrl
  alias SymphonyElixirWeb.Endpoint

  @impl Plug
  def init(opts), do: Keyword.get(opts, :endpoint, Endpoint)

  @impl Plug
  def call(%Plug.Conn{path_info: [first | _rest]} = conn, endpoint) do
    if ("/" <> first) in AgentUrl.served_paths(), do: endpoint.call(conn, endpoint.init([])), else: not_found(conn)
  end

  def call(conn, _endpoint), do: not_found(conn)

  defp not_found(conn) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(404, ~s({"error":{"code":"not_found","message":"only the paths hosts use are served here"}}))
  end
end
