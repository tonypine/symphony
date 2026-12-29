defmodule SymphonyElixirWeb.Plugs.RefusedUpload do
  @moduledoc """
  Receives the rest of a refused Run API request's body before its answer goes out.

  A runner sends files of up to 100 MB (`SymphonyElixir.RemoteRuns.TransferLimits`), and most refusals (no such
  route, a token that opens nothing, a file too large) are known before the file is in. An answer sent then closes
  the connection on the sender: through Cloudflare it arrives as a `502`, which the runner takes for a Symphony out
  of reach and waits out for minutes (`SymphonyElixir.Runner.RunApiClient`). What is received here is dropped, and no
  more is than one request may carry.
  """

  @behaviour Plug

  alias Plug.Conn
  alias SymphonyElixir.RemoteRuns.TransferLimits

  @read_bytes 1_048_576

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Conn{path_info: ["run-api" | _path]} = conn, _opts), do: Conn.register_before_send(conn, &receive_refused/1)
  def call(conn, _opts), do: conn

  # Over HTTP/2 an answer ends its own stream alone, and the sender reads it.
  defp receive_refused(%Conn{status: status} = conn) when status >= 400 do
    if Conn.get_http_protocol(conn) == :"HTTP/2", do: conn, else: receive_unread(conn)
  end

  defp receive_refused(conn), do: conn

  # The server answers with the request as it was before this read, and would take the connection's next request for
  # the rest of this one's body: a connection a body was dropped on ends with its answer.
  defp receive_unread(conn) do
    case Conn.read_body(conn, length: @read_bytes) do
      {:ok, "", conn} -> conn
      received -> conn |> receive_rest(received, TransferLimits.body_max_bytes()) |> Conn.put_resp_header("connection", "close")
    end
  end

  defp receive_rest(_conn, {:more, data, conn}, left) when byte_size(data) < left,
    do: receive_rest(conn, Conn.read_body(conn, length: @read_bytes), left - byte_size(data))

  defp receive_rest(_conn, {_status, _data, conn}, _left), do: conn
  defp receive_rest(conn, {:error, _sender_gone}, _left), do: conn
end
