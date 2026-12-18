defmodule SymphonyElixirWeb.VmSessionStream do
  @moduledoc """
  What the two sides of a live VM session (`SymphonyElixir.Infrastructure.VmSession`) share: the long answer
  that streams one side's frames, one JSON object a line (`application/x-ndjson`), with an empty object
  every 10 seconds while nothing else comes, so no proxy on the way takes the quiet answer for a dead one; and
  a refusal, `{"error": {"code", "message"}}`.
  """

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn

  @keep_alive_ms 10_000

  @refusals %{
    not_found: {404, "Symphony has no such session: it ended, or Symphony restarted since."},
    ended: {409, "The session has ended."},
    busy: {503, "Symphony is busy: send it again."},
    invalid: {422, "The request isn't valid."}
  }

  @doc "Answers `{\"ok\": true}`, or the refusal named by its code."
  @spec answer(Plug.Conn.t(), :ok | atom()) :: Plug.Conn.t()
  def answer(conn, :ok), do: json(conn, %{ok: true})

  def answer(conn, code) do
    {status, message} = Map.fetch!(@refusals, code)
    conn |> put_status(status) |> json(%{error: %{code: code, message: message}})
  end

  @doc """
  Streams `first`, then each frame `message` (`{tag, frame}`) brings, until the side reading goes, or a frame
  `last?` holds for was sent.
  """
  @spec stream(Plug.Conn.t(), [map()], atom(), (map() -> boolean())) :: Plug.Conn.t()
  def stream(conn, first, tag, last?) do
    conn =
      conn
      |> put_resp_content_type("application/x-ndjson", nil)
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)

    case send_frames(conn, first, last?) do
      {:cont, conn} -> loop(conn, tag, last?)
      {:halt, conn} -> conn
    end
  end

  defp loop(conn, tag, last?) do
    receive do
      {^tag, frame} ->
        case send_frames(conn, [frame], last?) do
          {:cont, conn} -> loop(conn, tag, last?)
          {:halt, conn} -> conn
        end
    after
      keep_alive_ms() ->
        case chunk(conn, "{}\n") do
          {:ok, conn} -> loop(conn, tag, last?)
          {:error, _closed} -> conn
        end
    end
  end

  defp send_frames(conn, [], _last?), do: {:cont, conn}

  defp send_frames(conn, [frame | rest], last?) do
    case chunk(conn, [Jason.encode_to_iodata!(frame), ?\n]) do
      {:ok, conn} -> if last?.(frame), do: {:halt, conn}, else: send_frames(conn, rest, last?)
      {:error, _closed} -> {:halt, conn}
    end
  end

  defp keep_alive_ms, do: Application.get_env(:symphony_elixir, :vm_session_keep_alive_ms, @keep_alive_ms)
end
