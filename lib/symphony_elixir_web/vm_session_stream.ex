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
  @busy_retry_ms 100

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
  `last?` holds for was sent. `session` is the session's process and the last frame to send if it goes first
  (nil: it is gone already), so a stream never outlives its session.

  A side that is woken rather than sent each frame (`{tag, :more}`) gives `read_after`: it answers the frames kept
  after a frame's number (`{:ok, frames}`), and is asked with the last number sent, or `after_number`, the last one
  the reader already has, when nothing was sent yet: a reader that reconnects is never sent a frame twice.
  """
  @spec stream(
          Plug.Conn.t(),
          [map()],
          atom(),
          (map() -> boolean()),
          {pid() | nil, map()},
          read_after() | nil,
          non_neg_integer()
        ) :: Plug.Conn.t()
  def stream(conn, first, tag, last?, {session, gone}, read_after \\ nil, after_number \\ 0) do
    conn =
      conn
      |> put_resp_content_type("application/x-ndjson", nil)
      |> put_resp_header("cache-control", "no-cache")
      |> send_chunked(200)

    case {send_frames(conn, first, last?), session} do
      {{:cont, conn}, nil} ->
        conn |> send_frames([gone], fn _frame -> true end) |> elem(1)

      {{:cont, conn}, pid} ->
        stream = %{tag: tag, last?: last?, gone: gone, read_after: read_after, sent: last_number(first, after_number)}
        loop(conn, Map.put(stream, :ref, Process.monitor(pid)))

      {{:halt, conn}, _session} ->
        conn
    end
  end

  @typedoc "Reads the frames kept after a frame's number: `:busy` is asked again, any other answer ends the stream."
  @type read_after :: (non_neg_integer() -> {:ok, [map()]} | :busy | :not_found)

  defp loop(conn, %{tag: tag, ref: ref} = stream) do
    receive do
      {^tag, :more} ->
        read_more(conn, stream)

      {^tag, frame} ->
        continue(send_frames(conn, [frame], stream.last?), stream)

      {:DOWN, ^ref, :process, _pid, _reason} ->
        say_gone(conn, stream)
    after
      keep_alive_ms() ->
        case chunk(conn, "{}\n") do
          {:ok, conn} -> loop(conn, stream)
          {:error, _closed} -> conn
        end
    end
  end

  defp read_more(conn, stream) do
    case stream.read_after.(stream.sent) do
      {:ok, frames} ->
        continue(send_frames(conn, frames, stream.last?), %{stream | sent: last_number(frames, stream.sent)})

      :busy ->
        Process.send_after(self(), {stream.tag, :more}, @busy_retry_ms)
        loop(conn, stream)

      :not_found ->
        say_gone(conn, stream)
    end
  end

  defp continue({:cont, conn}, stream), do: loop(conn, stream)
  defp continue({:halt, conn}, _stream), do: conn

  defp say_gone(conn, stream), do: conn |> send_frames([stream.gone], fn _frame -> true end) |> elem(1)

  defp last_number(frames, sent), do: Enum.reduce(frames, sent, fn frame, last -> max(last, Map.get(frame, "number", 0)) end)
  defp send_frames(conn, [], _last?), do: {:cont, conn}

  defp send_frames(conn, [frame | rest], last?) do
    case chunk(conn, [Jason.encode_to_iodata!(frame), ?\n]) do
      {:ok, conn} -> if last?.(frame), do: {:halt, conn}, else: send_frames(conn, rest, last?)
      {:error, _closed} -> {:halt, conn}
    end
  end

  defp keep_alive_ms, do: Application.get_env(:symphony_elixir, :vm_session_keep_alive_ms, @keep_alive_ms)
end
