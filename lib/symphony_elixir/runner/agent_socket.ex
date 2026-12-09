defmodule SymphonyElixir.Runner.AgentSocket do
  @moduledoc """
  The host agent's socket beside the runner's control socket, spoken to over HTTP/1.1: the UI
  sessions it relays (`SymphonyElixir.Runner.UiSessions`) and the app services it starts as the
  sandbox's siblings (`SymphonyElixir.Runner.AppServices`). Every wait for the agent is bounded by
  #{div(120_000, 1_000)} seconds, unless the call names its own bound (`timeout_ms`).
  """

  @timeout_ms 120_000

  @typedoc "Why the agent could not be asked: no socket, or one that does not answer."
  @type unreachable :: {:agent_unreachable, String.t()}

  @typedoc "The agent's answer, its status and body, or why it could not be asked."
  @type response :: {:ok, non_neg_integer(), binary()} | {:error, term()}

  @doc "A connection to the agent's `socket`; nil is a sandbox with no agent socket."
  @spec connect(Path.t() | nil) :: {:ok, :gen_tcp.socket()} | {:error, unreachable()}
  def connect(nil), do: {:error, {:agent_unreachable, "this sandbox has no host agent socket"}}

  def connect(socket) do
    case :gen_tcp.connect({:local, socket}, 0, [:binary, active: false], @timeout_ms) do
      {:ok, connection} -> {:ok, connection}
      {:error, reason} -> {:error, {:agent_unreachable, "the host agent's socket #{socket} does not answer (#{:inet.format_error(reason)})"}}
    end
  end

  @doc """
  Sends `method` `path` with the JSON `body` (nil sends none) to the agent's `socket` and answers
  its status and body. Option `timeout_ms`: how long to wait for each part of the answer
  (#{div(120_000, 1_000)} seconds by default), for a request the agent takes long over.
  """
  @spec request(Path.t() | nil, String.t(), String.t(), map() | nil, keyword()) :: response()
  def request(socket, method, path, body, opts \\ []) do
    with {:ok, connection} <- connect(socket) do
      encoded = if body, do: Jason.encode!(body), else: ""
      head = "#{method} #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(encoded)}\r\n\r\n"
      timeout_ms = Keyword.get(opts, :timeout_ms, @timeout_ms)

      answer =
        with :ok <- :gen_tcp.send(connection, head <> encoded), do: read_answer(connection, "", timeout_ms)

      :gen_tcp.close(connection)
      answer
    end
  end

  @doc """
  The answer on `connection` after what `buffer` holds of it: the status, then for a `101` the
  bytes that came after the headers, else the body (by Content-Length, else what came). Each part
  is waited for `timeout_ms` at most.
  """
  @spec read_answer(:gen_tcp.socket(), binary(), timeout()) :: {:ok, non_neg_integer(), binary()} | {:error, {:relay_unanswered, term()}}
  def read_answer(connection, buffer, timeout_ms \\ @timeout_ms) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        status = head |> String.split(" ", parts: 3) |> Enum.at(1, "0") |> Integer.parse() |> elem(0)
        length = content_length(head)
        if status == 101, do: {:ok, 101, rest}, else: {:ok, status, read_body(connection, rest, length, timeout_ms)}

      [_incomplete] ->
        case :gen_tcp.recv(connection, 0, timeout_ms) do
          {:ok, data} -> read_answer(connection, buffer <> data, timeout_ms)
          {:error, reason} -> {:error, {:relay_unanswered, reason}}
        end
    end
  end

  defp content_length(head) do
    case Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, head) do
      [_line, length] -> String.to_integer(length)
      nil -> 0
    end
  end

  defp read_body(_connection, body, length, _timeout_ms) when byte_size(body) >= length, do: body

  defp read_body(connection, body, length, timeout_ms) do
    case :gen_tcp.recv(connection, 0, timeout_ms) do
      {:ok, data} -> read_body(connection, body <> data, length, timeout_ms)
      {:error, _reason} -> body
    end
  end
end
