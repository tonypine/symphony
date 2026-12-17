defmodule SymphonyElixir.HeavyStepsAgent do
  @moduledoc """
  A host agent on a unix socket that gives heavy steps their turns, as `host_agent/internal/heavy` does: each request is
  sent to the test (`{:heavy_step, body}`), answered with the bytes `answer` gives for it, and held until the runner
  closes it, which the test hears too (`{:turn_given_back, name}`).
  """

  @switched "HTTP/1.1 101 Switching Protocols\r\nUpgrade: symphony-heavy-step\r\nConnection: Upgrade\r\n\r\n"

  @doc "The answer of a turn there at once, or after the waits `waiting_for` (each the steps that run)."
  def turn(waiting_for \\ []) do
    lines = Enum.map(waiting_for, &%{waiting_for: &1}) ++ [%{turn: true}]
    @switched <> Enum.map_join(lines, &(Jason.encode!(&1) <> "\n"))
  end

  @doc "The answer of an agent that goes while the step waits for `waiting_for`: `:close` ends the connection after it."
  def cut(waiting_for), do: {:close, @switched <> Jason.encode!(%{waiting_for: waiting_for}) <> "\n"}

  @doc "Serves `socket` for the calling test; `answer` is given each request's body."
  def start(socket, answer \\ fn _request -> turn() end) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])
    test = self()
    acceptor = spawn_link(fn -> accept(listener, test, answer) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    listener
  end

  defp accept(listener, test, answer) do
    with {:ok, connection} <- :gen_tcp.accept(listener) do
      server =
        spawn_link(fn ->
          receive do: (:owned -> serve(connection, test, answer))
        end)

      :ok = :gen_tcp.controlling_process(connection, server)
      send(server, :owned)
      accept(listener, test, answer)
    end
  end

  defp serve(connection, test, answer) do
    request = read_request(connection, "")
    send(test, {:heavy_step, request})

    case answer.(request) do
      {:close, bytes} ->
        :ok = :gen_tcp.send(connection, bytes)
        :gen_tcp.close(connection)

      answer ->
        # In pieces, each some time after the one before it, so the runner reads them apart.
        for piece <- List.wrap(answer) do
          :ok = :gen_tcp.send(connection, piece)
          Process.sleep(20)
        end

        {:error, :closed} = :gen_tcp.recv(connection, 0)
        send(test, {:turn_given_back, request["name"]})
    end
  end

  defp read_request(connection, buffer) do
    with ["POST /run/heavy-step " <> _ = head, body] <- :binary.split(buffer, "\r\n\r\n"),
         [_line, length] <- Regex.run(~r/Content-Length: (\d+)/, head),
         true <- byte_size(body) >= String.to_integer(length) do
      Jason.decode!(body)
    else
      _incomplete ->
        {:ok, data} = :gen_tcp.recv(connection, 0)
        read_request(connection, buffer <> data)
    end
  end
end
