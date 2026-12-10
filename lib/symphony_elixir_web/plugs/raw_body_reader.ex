defmodule SymphonyElixirWeb.Plugs.RawBodyReader do
  @moduledoc """
  `Plug.Parsers` body reader that keeps a copy of the raw body for the GitHub and Linear webhook
  routes, whose `X-Hub-Signature-256` and `Linear-Signature` are HMACs of the exact bytes sent.

  It also lets the Run API's reports (`POST /run-api/:run_id/reports`) be as large as a report
  carrying the largest artifact a remote run keeps (`TransferLimits.artifact_max_bytes/0`) as
  base64, with room for its envelope, and the ledger tool's call
  (`POST /run-api/:run_id/tools/ticket_record`) as large as one request may be
  (`TransferLimits.body_max_bytes/0`), since it carries the files a remote run attaches; both stay
  under Cloudflare's 100 MB. Every other route keeps `Plug.Parsers`' limit.
  """

  alias Plug.Conn
  alias SymphonyElixir.RemoteRuns.TransferLimits

  @webhook_paths ["/api/v1/github/webhook", "/api/v1/linear/webhook"]

  @spec read_body(Conn.t(), keyword()) :: {:ok | :more, binary(), Conn.t()} | {:error, term()}
  def read_body(%Conn{} = conn, opts) do
    with {status, body, conn} <- Conn.read_body(conn, read_options(conn, opts)) do
      {status, body, cache(conn, body)}
    end
  end

  @doc "The raw body cached while parsing the request, or nil when it wasn't read."
  @spec raw_body(Conn.t()) :: binary() | nil
  def raw_body(%Conn{private: %{raw_body: chunks}}), do: IO.iodata_to_binary(chunks)
  def raw_body(%Conn{}), do: nil

  @doc "The largest body the Run API takes for one batch of reports."
  @spec reports_max_bytes() :: pos_integer()
  def reports_max_bytes, do: div(TransferLimits.artifact_max_bytes() * 4, 3) + 4 + TransferLimits.envelope_bytes()

  defp read_options(%Conn{method: "POST", path_info: ["run-api", _run_id, "reports"]}, opts), do: Keyword.put(opts, :length, reports_max_bytes())
  defp read_options(%Conn{method: "POST", path_info: ["run-api", _run_id, "tools", "ticket_record"]}, opts), do: Keyword.put(opts, :length, TransferLimits.body_max_bytes())
  defp read_options(_conn, opts), do: opts

  defp cache(%Conn{request_path: path} = conn, body) when path in @webhook_paths do
    Conn.put_private(conn, :raw_body, [Map.get(conn.private, :raw_body, []), body])
  end

  defp cache(conn, _body), do: conn
end
