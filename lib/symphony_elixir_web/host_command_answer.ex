defmodule SymphonyElixirWeb.HostCommandAnswer do
  @moduledoc """
  What the two sides of a host command's API share (`SymphonyElixirWeb.HostCommandController`, the
  person's CLI; `SymphonyElixirWeb.AgentHostCommandController`, the host's agent): a request waits a few
  seconds for what it asks for (`wait/2`), short enough for any proxy on the way, and a refusal is
  `{"error": {"code", "message"}}`.
  """

  import Phoenix.Controller, only: [json: 2]
  import Plug.Conn, only: [put_status: 2]

  @wait_ms 10_000
  @look_every_ms 25

  @refusals %{
    not_found: {404, "Symphony carries no such command: it ended, or Symphony restarted since."},
    claimed: {409, "The command was already taken to run."},
    ended: {409, "The command has ended."},
    gap: {422, "The request leaves out bytes that came before it."},
    busy: {503, "Symphony is busy: send it again."},
    full: {503, "The other side has not read what came before: send it again."},
    invalid: {422, "The request isn't valid."}
  }

  @doc "What `look` answers, asked again for up to 10 seconds while `nothing_yet?` holds for it."
  @spec wait((-> answer), (answer -> boolean())) :: answer when answer: term()
  def wait(look, nothing_yet?), do: wait(look, nothing_yet?, System.monotonic_time(:millisecond) + wait_ms())

  defp wait(look, nothing_yet?, deadline) do
    answer = look.()

    if nothing_yet?.(answer) and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(@look_every_ms)
      wait(look, nothing_yet?, deadline)
    else
      answer
    end
  end

  @doc "Answers `body`, or the refusal named by its code."
  @spec answer(Plug.Conn.t(), {:ok, map()} | :ok | atom()) :: Plug.Conn.t()
  def answer(conn, :ok), do: json(conn, %{ok: true})
  def answer(conn, {:ok, body}), do: json(conn, body)

  def answer(conn, code) do
    {status, message} = Map.fetch!(@refusals, code)
    conn |> put_status(status) |> json(%{error: %{code: code, message: message}})
  end

  @doc "The whole number, zero or more, of a query's or a body's `field`; `:invalid` for anything else."
  @spec count(map(), String.t()) :: {:ok, non_neg_integer()} | :invalid
  def count(params, field) do
    case params[field] do
      count when is_integer(count) and count >= 0 -> {:ok, count}
      text when is_binary(text) -> parse_count(Integer.parse(text))
      _other -> :invalid
    end
  end

  defp parse_count({count, ""}) when count >= 0, do: {:ok, count}
  defp parse_count(_not_a_count), do: :invalid

  @doc "The bytes of a body's `data`, base64."
  @spec bytes(map()) :: {:ok, binary()} | :invalid
  def bytes(%{"data" => nil}), do: {:ok, ""}
  def bytes(%{"data" => data}) when is_binary(data), do: with(:error <- Base.decode64(data), do: :invalid)
  def bytes(_params), do: :invalid

  defp wait_ms, do: Application.get_env(:symphony_elixir, :host_command_wait_ms, @wait_ms)
end
