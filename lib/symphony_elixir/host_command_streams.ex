defmodule SymphonyElixir.HostCommandStreams do
  @moduledoc """
  The CLI's end of a command on a Linux host (`symphony host ssh-carry <session id>`, which the launcher
  runs with the person's own streams, `SymphonyElixir.HostSsh`): its standard input to Symphony, the
  command's output and errors to its own, and its exit status, which is this command's.

  Symphony holds the command (`SymphonyElixir.Infrastructure.HostCommand`); each request here is safe to
  send again, and is, for as long as Symphony may not answer before it gives the command up
  (15 seconds). A process of its own says the CLI is still there, so output a person reads
  slowly (a pager) ends nothing. When this process dies, nothing says it any more, and the command is
  stopped on its host.

  The bytes are the streams', untouched: the input is read from `/dev/stdin` and the output written
  through ports on descriptors 1 and 2, past the BEAM's own terminal handling, which recodes text
  (`SymphonyElixir.HostSsh` starts it with `-noinput`, so the BEAM leaves the input alone).
  """

  alias SymphonyElixir.Infrastructure.HostCommand

  @lost_status 255
  @closed_status 141
  @give_up_ms 15_000
  @retry_ms 500

  @typedoc "How the streams are reached: read and write them, and ask Symphony (`SymphonyElixir.ControlClient`)."
  @type deps :: %{
          read: (-> {:ok, binary()} | :eof),
          write: (String.t(), binary() -> :ok | :closed),
          put_input: (String.t(), map() -> term()),
          read_output: (String.t(), non_neg_integer() -> term()),
          keep_alive: (String.t() -> term())
        }

  @doc "Carries session `session_id`'s streams until its command ended: its exit status, with the reason when it did not end by itself."
  @spec carry(String.t(), deps()) :: {:ended, non_neg_integer()} | {:failed, String.t(), non_neg_integer()}
  def carry(session_id, deps) do
    beside = [spawn_link(fn -> keep_alive(session_id, deps) end), spawn_link(fn -> send_input(session_id, deps, 0) end)]
    ended = carry_output(session_id, deps, 0)

    Enum.each(beside, fn pid ->
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end)

    ended
  end

  defp keep_alive(session_id, deps) do
    _answer = deps.keep_alive.(session_id)
    Process.sleep(div(give_up_ms(), 5))
    keep_alive(session_id, deps)
  end

  # Until the input's end, or until the command no longer takes any: how it ended is the output's to say.
  defp send_input(session_id, deps, offset) do
    {data, last?} =
      case deps.read.() do
        {:ok, data} -> {data, false}
        :eof -> {"", true}
      end

    case persist(fn -> deps.put_input.(session_id, %{offset: offset, data: Base.encode64(data), last: last?}) end) do
      {:ok, _taken} when not last? -> send_input(session_id, deps, offset + byte_size(data))
      _done -> :ok
    end
  end

  defp carry_output(session_id, deps, number) do
    case persist(fn -> deps.read_output.(session_id, number) end) do
      {:ok, %{pieces: pieces, ending: ending}} ->
        written = for piece <- pieces, do: deps.write.(piece.stream, Base.decode64!(piece.data))
        number = if pieces == [], do: number, else: List.last(pieces).number

        cond do
          # No one reads it any more (`| head`): as SIGPIPE ends a command, and the launcher has it stopped.
          :closed in written -> {:ended, @closed_status}
          ending -> ended(ending)
          true -> carry_output(session_id, deps, number)
        end

      {:error, {:http_status, 404, _body}} ->
        {:failed, "Symphony restarted while the command ran and no longer carries it. The host's agent ends it, so it may have done part of its work. It is not run again.", @lost_status}

      failed ->
        {:failed,
         "Symphony stopped answering while the command ran (#{reason(failed)}). The host's agent ends the command when it can't reach Symphony, so it may have done part of its work. It is not run again.",
         @lost_status}
    end
  end

  defp ended(%{exit_status: exit_status, cause: nil}), do: {:ended, exit_status}
  defp ended(%{exit_status: exit_status, cause: cause}), do: {:failed, cause, exit_status}

  # Tried again while Symphony does not answer, or has no room for it yet (503, `:unavailable`), which
  # says it is there.
  defp persist(request, silent_since \\ nil) do
    now = System.monotonic_time(:millisecond)

    case request.() do
      {:error, {:connection_failed, _reason}} = failed ->
        since = silent_since || now

        if now - since > give_up_ms() do
          failed
        else
          Process.sleep(min(@retry_ms, give_up_ms()))
          persist(request, since)
        end

      :unavailable ->
        Process.sleep(min(100, give_up_ms()))
        persist(request)

      answer ->
        answer
    end
  end

  defp reason({:error, {:connection_failed, %{reason: reason}}}), do: inspect(reason)
  defp reason(failed), do: inspect(failed)

  defp give_up_ms, do: Application.get_env(:symphony_elixir, :host_command_give_up_ms, @give_up_ms)

  @doc """
  The streams of `carry/2`: the input read from the file at `input_path` (the CLI's is `/dev/stdin`; one
  that can't be opened, as a closed standard input, has ended) and the output written to `ports` by
  stream, `stdout` and `stderr`. A full port holds the write until it is read; one whose reader went away
  is `:closed`.
  """
  @spec streams(Path.t(), %{String.t() => port()}) :: %{read: (-> {:ok, binary()} | :eof), write: (String.t(), binary() -> :ok | :closed)}
  def streams(input_path, ports) do
    # Opened by the process that reads it, which a raw file belongs to.
    read = fn -> read(Process.get(:command_input) || open_input(input_path)) end
    %{read: read, write: fn stream, data -> write(ports[stream], data) end}
  end

  defp open_input(path) do
    input = with {:error, _reason} <- :file.open(path, [:read, :raw, :binary]), do: {:ok, :closed}
    Process.put(:command_input, elem(input, 1))
    elem(input, 1)
  end

  defp read(:closed), do: :eof
  defp read(input), do: with({:error, _reason} <- :file.read(input, HostCommand.piece_bytes()), do: :eof)

  defp write(port, data) do
    true = Port.command(port, data)
    :ok
  rescue
    ArgumentError -> :closed
  end
end
