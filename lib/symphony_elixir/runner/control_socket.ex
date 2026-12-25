defmodule SymphonyElixir.Runner.ControlSocket do
  @moduledoc """
  The Unix domain socket the host agent drives the runner through (`--control <path>`).

  The host agent connects and writes newline-delimited JSON, one command a line:

    * `{"type": "answer", "question_id": "…", "answer": …}`: the answer to a question the run
      asked, handed to `on_answer` (question id, answer), which
      `SymphonyElixir.Runner.Answers.deliver/3` is in the runner;
    * `{"type": "question_ended", "question_id": "…", "text": "…"}`: a question the run asked was
      withdrawn (`text` says why): nobody answers it now, so it is handed to `on_answer` as
      `{:ended, text}` and the step waiting on it stops waiting;
    * `{"type": "steer", "text": "…", "failed_step": "…"}`: the Conductor's guidance for the run's next
      agent turn, with the failed step it answers when it answers one (an older host agent sends none), handed
      to `on_steer` (text, step id or nil), which `SymphonyElixir.Runner.Steers.deliver/3` is in the runner;
    * `{"type": "stop"}`: stop the run, keeping the sandbox (`on_stop`);
    * `{"type": "cancel"}`: cancel the run (`on_cancel`).

  A line that is not one of those (not JSON, another type, an answer without a string
  `question_id`, a steer without a string `text`, a line over 1 MB) is logged and ignored, and never ends the socket. Each
  connection is read by its own process, so one that fails leaves the socket serving the next; a
  connection that cannot be handed to its reader is closed. If the process accepting connections
  fails, the socket stops, and its supervisor starts it again. The socket file is replaced when
  stale, readable and writable only by the runner's user from the moment it exists, and removed
  when the socket stops.
  """

  use GenServer

  require Logger

  @line_max_bytes 1_048_576

  @typedoc "Options of `start_link/1`: the socket `path`, the process `name` and the four callbacks."
  @type option ::
          {:path, Path.t()}
          | {:name, GenServer.name()}
          | {:on_answer, (String.t(), term() -> term())}
          | {:on_steer, (String.t(), String.t() | nil -> term())}
          | {:on_stop, (-> term())}
          | {:on_cancel, (-> term())}

  @doc "Listens on the socket at `path`."
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(options), do: GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)
    path = Keyword.fetch!(options, :path)
    listen = listen!(path)

    callbacks = Map.new([:on_answer, :on_steer, :on_stop, :on_cancel], &{&1, Keyword.fetch!(options, &1)})
    acceptor = spawn_link(fn -> accept(listen, callbacks) end)

    {:ok, %{path: path, listen: listen, acceptor: acceptor}}
  end

  @impl true
  def handle_info({:EXIT, acceptor, reason}, %{acceptor: acceptor} = state) do
    Logger.error("Runner control socket stopped accepting connections: #{inspect(reason)}")
    {:stop, {:acceptor_failed, reason}, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    :gen_tcp.close(state.listen)
    File.rm(state.path)
  end

  # The socket is bound inside a directory only the runner's user can enter, made readable and
  # writable only by that user, and then renamed to `path`: it is never reachable with the umask's
  # mode.
  defp listen!(path) do
    File.rm(path)
    private = Path.join(Path.dirname(path), ".#{Path.basename(path)}.#{System.unique_integer([:positive])}")
    :ok = File.mkdir(private)

    try do
      :ok = File.chmod(private, 0o700)
      bound = Path.join(private, "s")
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, bound}])
      :ok = File.chmod(bound, 0o600)
      :ok = File.rename(bound, path)
      listen
    after
      File.rm_rf(private)
    end
  end

  defp accept(listen, callbacks) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        hand_over(socket, spawn(fn -> receive(do: (:go -> read(socket, "", callbacks))) end))
        accept(listen, callbacks)

      {:error, :closed} ->
        :ok
    end
  end

  @doc false
  # Gives the connection `socket` to its `reader`; a connection that cannot be handed over is
  # closed, and the socket goes on accepting the next.
  @spec hand_over(:gen_tcp.socket(), pid()) :: :ok
  def hand_over(socket, reader) do
    case :gen_tcp.controlling_process(socket, reader) do
      :ok ->
        send(reader, :go)
        :ok

      {:error, reason} ->
        Logger.warning("Runner control socket dropped a connection it could not hand over: #{inspect(reason)}")
        Process.exit(reader, :kill)
        :gen_tcp.close(socket)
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

  defp ended_reason(%{"text" => text}) when is_binary(text) and text != "", do: text
  defp ended_reason(_command), do: "The question was withdrawn."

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

      {:ok, %{"type" => "question_ended", "question_id" => question_id} = command} when is_binary(question_id) ->
        callbacks.on_answer.(question_id, {:ended, ended_reason(command)})

      {:ok, %{"type" => "steer", "text" => text} = command} when is_binary(text) ->
        callbacks.on_steer.(text, command["failed_step"])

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
