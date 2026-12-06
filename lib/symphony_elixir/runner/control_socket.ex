defmodule SymphonyElixir.Runner.ControlSocket do
  @moduledoc """
  The Unix domain socket the host agent drives the runner through (`--control <path>`).

  The host agent connects and writes newline-delimited JSON, one command a line:

    * `{"type": "answer", "question_id": "…", "answer": …}`: the answer to a question the run
      asked, handed to `on_answer` (question id, answer), which
      `SymphonyElixir.Runner.Answers.deliver/3` is in the runner;
    * `{"type": "stop"}`: stop the run, keeping the sandbox (`on_stop`);
    * `{"type": "cancel"}`: cancel the run (`on_cancel`).

  A line that is not one of those (not JSON, another type, an answer without a string
  `question_id`, a line over 1 MB) is logged and ignored, and never ends the socket. Each
  connection is read by its own process, so one that fails leaves the socket serving the next.
  The socket file is replaced when stale, readable and writable only by the runner's user, and
  removed when the socket stops.
  """

  use GenServer

  require Logger

  @line_max_bytes 1_048_576

  @typedoc "Options of `start_link/1`: the socket `path`, the process `name` and the three callbacks."
  @type option ::
          {:path, Path.t()}
          | {:name, GenServer.name()}
          | {:on_answer, (String.t(), term() -> term())}
          | {:on_stop, (-> term())}
          | {:on_cancel, (-> term())}

  @doc "Listens on the socket at `path`."
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(options), do: GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)
    path = Keyword.fetch!(options, :path)
    File.rm(path)

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}])
    :ok = File.chmod(path, 0o600)

    callbacks = Map.new([:on_answer, :on_stop, :on_cancel], &{&1, Keyword.fetch!(options, &1)})
    acceptor = spawn_link(fn -> accept(listen, callbacks) end)

    {:ok, %{path: path, listen: listen, acceptor: acceptor}}
  end

  @impl true
  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    :gen_tcp.close(state.listen)
    File.rm(state.path)
  end

  defp accept(listen, callbacks) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        reader = spawn(fn -> receive(do: (:go -> read(socket, "", callbacks))) end)
        :ok = :gen_tcp.controlling_process(socket, reader)
        send(reader, :go)
        accept(listen, callbacks)

      {:error, :closed} ->
        :ok
    end
  end

  defp read(socket, pending, callbacks) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, data} ->
        {lines, rest} = split_lines(pending <> data)
        Enum.each(lines, &handle_line(&1, callbacks))
        read(socket, rest, callbacks)

      {:error, _closed} ->
        :gen_tcp.close(socket)
    end
  end

  defp split_lines(buffer) do
    {lines, [rest]} = buffer |> String.split("\n") |> Enum.split(-1)

    if byte_size(rest) > @line_max_bytes do
      ignore("a line over #{@line_max_bytes} bytes")
      {lines, ""}
    else
      {lines, rest}
    end
  end

  defp handle_line(line, callbacks) do
    case Jason.decode(line) do
      {:ok, %{"type" => "answer", "question_id" => question_id} = command} when is_binary(question_id) ->
        callbacks.on_answer.(question_id, Map.get(command, "answer"))

      {:ok, %{"type" => "stop"}} ->
        callbacks.on_stop.()

      {:ok, %{"type" => "cancel"}} ->
        callbacks.on_cancel.()

      {:ok, %{"type" => type}} ->
        ignore("a command of type #{inspect(type)} it does not know or with fields missing")

      {:ok, _other} ->
        ignore("JSON that is not a command")

      {:error, _reason} ->
        ignore("text that is not JSON")
    end
  end

  defp ignore(why), do: Logger.warning("Runner control socket ignored a line: #{why}")
end
