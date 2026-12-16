defmodule SymphonyElixir.Infrastructure.HostCommand do
  @moduledoc """
  One command a person runs on a Linux host (`symphony host ssh <host> -- <command>`), between the
  person's CLI and the host's agent. A Linux host takes no connection from outside, so the command
  goes down the agent's command stream (`host.command`) and its streams go through this process, which
  lives as long as the command: its standard input on the way to the host, its output on the way back,
  and how it ended.

  Both sides ask in short requests, each safe to send again:

  - the CLI (`SymphonyElixirWeb.HostCommandController`, the control token) puts input at an offset,
    reads output after a piece's number and says it is still there (`keep_alive/1`);
  - the agent (`SymphonyElixirWeb.AgentHostCommandController`, its own credential, its own host's
    commands only) claims the command, reads input from an offset, puts numbered output, asks whether
    to stop and says how the command ended.

  **Run once at most.** The first claim has the command; a command sent again to an agent that
  restarted is refused it. One nobody claimed in a minute has not run and no longer can.

  **Room.** Input and output wait here up to 4 MB each; past it a put is answered `:full` and tried
  again, so a side that reads slowly slows the other down, and nothing grows.

  **Ends.** With the command, at its time limit (the agent's), or: when the CLI has not been heard for
  15 seconds or ended the session (the agent is told to stop the command); when the agent has not been
  heard for a minute (recorded as lost: the agent ends a command when it can't reach Symphony for as
  long). The end goes on the infrastructure ledger once, written beside this process, which a slow ledger
  never holds up; then the process stays for as long as the CLI is heard, however slowly the person reads
  what is left (a pager), and a minute after. It is in memory only: a restart of Symphony ends the
  command, whose agent is answered that Symphony knows none.

  **Busy is not gone.** A process that does not answer in 5 seconds, or crashes under a request, is
  `:busy`, which both sides ask again; `:not_found` is only for a command there is no process for, since it
  makes the agent end a command that runs as root.

  Input and output are never logged nor recorded: `format_status/1` keeps them out of a crash's report
  too.
  """

  use GenServer, restart: :temporary

  require Logger

  alias SymphonyElixir.Infrastructure.{CommandStream, OperatorSession}
  alias SymphonyElixir.Infrastructure.HostCommand.Carriers

  @command_type "host.command"
  @piece_bytes 512 * 1024
  @room_bytes 4 * 1024 * 1024
  @lost_status 255
  @interrupted_status 130
  @not_started "Symphony could not start the command, so it did not run: try again."
  @timings %{
    check_ms: 1_000,
    answer_ms: 5_000,
    claim_ms: 60_000,
    cli_silent_ms: 15_000,
    agent_silent_ms: 60_000,
    keep_ended_ms: 60_000
  }

  @typedoc "What a command is started with: its recorded session, its host, its text and its time limit."
  @type request :: %{
          session_id: String.t(),
          host_id: String.t(),
          command: String.t(),
          time_limit_seconds: pos_integer()
        }

  @typedoc "A piece of output: its number from 1, its stream (`stdout` or `stderr`) and its bytes."
  @type piece :: %{number: pos_integer(), stream: String.t(), data: binary()}

  @typedoc "How a command ended: its exit status, and why when it did not end by itself."
  @type ending :: %{exit_status: non_neg_integer(), cause: String.t() | nil}

  @doc """
  Starts `request`'s command: its process, then the command down its host's stream. One that can't be
  started did not run: its end is recorded, and the error says so.
  """
  @spec start(request()) :: :ok | {:error, String.t()}
  def start(%{session_id: session_id} = request) when is_binary(session_id) do
    case start_process(request) do
      {:ok, _pid} ->
        :ok

      {:error, _reason} ->
        record(request, lost(@not_started), DateTime.utc_now())
        {:error, @not_started}
    end
  end

  # An exit is never let out: it would carry the command's text into a log.
  defp start_process(request) do
    Carriers.start_child({__MODULE__, request})
  catch
    :exit, _carriers_down -> {:error, :down}
  end

  @doc false
  @spec start_link(request()) :: GenServer.on_start()
  def start_link(request), do: GenServer.start_link(__MODULE__, request, name: Carriers.name(request.session_id))

  @doc "The most bytes one request carries either way."
  @spec piece_bytes() :: pos_integer()
  def piece_bytes, do: @piece_bytes

  # The CLI's side.

  @doc """
  Puts `data` at `offset` of the command's standard input, its end after it when `last?`. What was
  already taken is skipped. `:full` with no room for it yet; `:ended` once the command ended.
  """
  @spec put_input(String.t(), non_neg_integer(), binary(), boolean()) ::
          :ok | :full | :ended | :busy | :not_found | :gap
  def put_input(session_id, offset, data, last?), do: ask(session_id, {:put_input, offset, data, last?})

  @doc "The output after piece `number` (which the CLI took, with those before it), and the command's end once there is no more."
  @spec read_output(String.t(), non_neg_integer()) ::
          {:ok, %{pieces: [piece()], ending: ending() | nil}} | :busy | :not_found
  def read_output(session_id, number), do: ask(session_id, {:read_output, number})

  @doc "Says the CLI is still there."
  @spec keep_alive(String.t()) :: :ok | :busy | :not_found
  def keep_alive(session_id), do: ask(session_id, :keep_alive)

  @doc "The CLI is gone: a command still going is stopped. `:not_found` for a session this process does not carry."
  @spec interrupt(String.t()) :: :ok | :busy | :not_found
  def interrupt(session_id), do: ask(session_id, :interrupt)

  # The agent's side: `host_id` is the host its credential is of.

  @doc "Gives the command to the agent with `claim`, once; the same claim again is taken."
  @spec claim(String.t(), String.t(), String.t()) :: :ok | :claimed | :busy | :not_found
  def claim(session_id, host_id, claim), do: ask(session_id, {:agent, host_id, {:claim, claim}})

  @doc "The input from `offset` (what is before it was taken), and whether its end comes right after."
  @spec read_input(String.t(), String.t(), non_neg_integer()) ::
          {:ok, %{data: binary(), last?: boolean()}} | :busy | :not_found | :gap
  def read_input(session_id, host_id, offset), do: ask(session_id, {:agent, host_id, {:read_input, offset}})

  @doc "Puts one piece of output, kept once by its number. `:full` with no room for it yet."
  @spec put_output(String.t(), String.t(), piece()) :: :ok | :full | :busy | :not_found | :gap
  def put_output(session_id, host_id, piece), do: ask(session_id, {:agent, host_id, {:put_output, piece}})

  @doc "Whether the agent is to stop the command."
  @spec stop_asked(String.t(), String.t()) :: {:ok, boolean()} | :busy | :not_found
  def stop_asked(session_id, host_id), do: ask(session_id, {:agent, host_id, :stop_asked})

  @doc "The command ended as `ending` says; the first end counts."
  @spec finish(String.t(), String.t(), ending()) :: :ok | :busy | :not_found
  def finish(session_id, host_id, ending), do: ask(session_id, {:agent, host_id, {:finish, ending}})

  @doc "The host's agent declined the command, saying `why`: it never ran."
  @spec declined(String.t(), String.t(), String.t()) :: :ok
  def declined(session_id, host_id, why) do
    _ended = ask(session_id, {:agent, host_id, {:finish, lost("The host's agent declined the command, which did not run: #{why}")}})
    :ok
  end

  # An exit of the call is never let out: it would carry the request, and with it the person's bytes,
  # into a log. A request that was not answered in time is still taken, so it may be sent again.
  defp ask(session_id, request) do
    GenServer.call(Carriers.name(session_id), request, timings().answer_ms)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] -> :not_found
    :exit, _slow_or_crashed -> :busy
  end

  @impl true
  def init(request) do
    now = now()

    state = %{
      request: Map.take(request, [:session_id, :host_id]),
      timings: timings(),
      command_id: nil,
      started_at: now,
      claim: nil,
      cli_heard_at: now,
      agent_heard_at: now,
      agent_heard_time: DateTime.utc_now(),
      stop?: false,
      input: %{offset: 0, data: "", last?: false},
      output: %{pieces: [], bytes: 0, next: 1},
      ending: nil,
      ended_at: nil
    }

    command = request |> Map.take([:session_id, :host_id, :command, :time_limit_seconds]) |> Map.put(:type, @command_type)

    case send_down(request.host_id, command) do
      {:ok, command_id} -> {:ok, schedule_check(%{state | command_id: command_id})}
      {:error, reason} -> {:stop, {:shutdown, reason}}
    end
  end

  # A stream that does not answer may still send it: with this process gone, no agent can claim it.
  defp send_down(host_id, command) do
    CommandStream.send(host_id, command)
  catch
    :exit, _stream_down -> {:error, :stream_down}
  end

  @impl true
  def handle_call({:agent, host_id, _request}, _from, %{request: %{host_id: other}} = state) when host_id != other, do: {:reply, :not_found, state}

  def handle_call({:agent, _host_id, {:claim, claim}}, _from, state) do
    cond do
      state.ending -> {:reply, :not_found, state}
      state.claim in [nil, claim] -> {:reply, :ok, heard_agent(%{state | claim: claim})}
      true -> {:reply, :claimed, state}
    end
  end

  def handle_call({:agent, _host_id, {:finish, ending}}, _from, state), do: {:reply, :ok, state |> heard_agent() |> finish(ending)}
  # Symphony gave the command up: its agent, back, is answered that there is none, and ends it.
  def handle_call({:agent, _host_id, _request}, _from, %{ending: %{}} = state), do: {:reply, :not_found, state}

  def handle_call({:agent, _host_id, :stop_asked}, _from, state), do: {:reply, {:ok, state.stop?}, heard_agent(state)}

  def handle_call({:agent, _host_id, {:read_input, offset}}, _from, %{input: input} = state) do
    taken = offset - input.offset

    if taken in 0..byte_size(input.data) do
      rest = binary_part(input.data, taken, byte_size(input.data) - taken)
      data = binary_part(rest, 0, min(byte_size(rest), @piece_bytes))
      answer = %{data: data, last?: input.last? and byte_size(data) == byte_size(rest)}
      {:reply, {:ok, answer}, heard_agent(%{state | input: %{input | offset: offset, data: :binary.copy(rest)}})}
    else
      {:reply, :gap, state}
    end
  end

  def handle_call({:agent, _host_id, {:put_output, piece}}, _from, %{output: output} = state) do
    state = heard_agent(state)

    cond do
      state.stop? or piece.number < output.next -> {:reply, :ok, state}
      piece.number > output.next -> {:reply, :gap, state}
      output.bytes + byte_size(piece.data) > @room_bytes -> {:reply, :full, state}
      true -> {:reply, :ok, %{state | output: keep(output, piece)}}
    end
  end

  def handle_call({:put_input, _offset, _data, _last?}, _from, %{ending: %{}} = state), do: {:reply, :ended, heard_cli(state)}

  def handle_call({:put_input, offset, data, last?}, _from, %{input: input} = state) do
    state = heard_cli(state)
    known = input.offset + byte_size(input.data) - offset

    cond do
      known < 0 -> {:reply, :gap, state}
      byte_size(input.data) + byte_size(data) - known > @room_bytes -> {:reply, :full, state}
      true -> {:reply, :ok, %{state | input: %{input | data: input.data <> after_bytes(data, known), last?: input.last? or last?}}}
    end
  end

  def handle_call({:read_output, number}, _from, %{output: output} = state) do
    {taken, pieces} = Enum.split_while(output.pieces, &(&1.number <= number))
    output = %{output | pieces: pieces, bytes: output.bytes - bytes(taken)}
    given = Enum.take(pieces, first_pieces(pieces))
    ending = if length(given) == length(pieces), do: state.ending
    {:reply, {:ok, %{pieces: given, ending: ending}}, heard_cli(%{state | output: output})}
  end

  def handle_call(:keep_alive, _from, state), do: {:reply, :ok, heard_cli(state)}
  def handle_call(:interrupt, _from, state), do: {:reply, :ok, stop(state)}

  @impl true
  def handle_info(:check, state) do
    now = now()
    %{timings: timings} = state

    cond do
      state.ending && now - max(state.ended_at, state.cli_heard_at) > timings.keep_ended_ms -> {:stop, :normal, state}
      state.ending -> {:noreply, schedule_check(state)}
      true -> {:noreply, state |> check_cli(now, timings) |> check_agent(now, timings) |> schedule_check()}
    end
  end

  # The person's bytes stay out of a crash's report and of the observer.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, %{request: request, ending: ending}} -> {:state, %{request: request, ending: ending}}
      {:message, _message} -> {:message, :left_out}
      {:log, _log} -> {:log, []}
      other -> other
    end)
  end

  defp check_cli(state, now, timings), do: if(now - state.cli_heard_at > timings.cli_silent_ms, do: stop(state), else: state)

  defp check_agent(%{ending: %{}} = state, _now, _timings), do: state

  defp check_agent(%{claim: nil} = state, now, timings) do
    if now - state.started_at > timings.claim_ms,
      do: finish(state, lost("The host's agent did not take the command within #{seconds(timings.claim_ms)}, so it did not run. It may be busy preparing a run: try again.")),
      else: state
  end

  defp check_agent(state, now, timings) do
    if now - state.agent_heard_at > timings.agent_silent_ms,
      do: finish(state, lost(agent_lost(state, timings))),
      else: state
  end

  defp agent_lost(state, timings) do
    "Symphony lost the host's agent while the command ran: last heard at #{Calendar.strftime(state.agent_heard_time, "%H:%M:%S")} UTC. " <>
      "An agent that restarts or can't reach Symphony for #{seconds(timings.agent_silent_ms)} ends its commands, so this one may have done part of its work. It is not run again."
  end

  defp seconds(ms), do: "#{div(ms, 1_000)} seconds"
  defp lost(cause), do: %{exit_status: @lost_status, cause: cause}

  # Never claimed: it ends here, and can't be claimed any more. Else its agent ends it, and says so.
  defp stop(%{ending: %{}} = state), do: state
  defp stop(%{claim: nil} = state), do: finish(state, %{exit_status: @interrupted_status, cause: "The command was interrupted before the host's agent took it: it did not run."})
  defp stop(state), do: %{state | stop?: true, output: %{state.output | pieces: [], bytes: 0}}

  defp finish(%{ending: %{}} = state, _ending), do: state

  defp finish(%{request: request} = state, ending) do
    # Not acked yet (its agent is away): it is not sent again.
    _forgotten = CommandStream.ack(request.host_id, state.command_id)

    write = fn -> record(request, ending, DateTime.utc_now()) end
    {:ok, _writing} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, write)
    %{state | ending: ending, ended_at: now(), input: %{state.input | data: ""}}
  end

  defp record(request, ending, ended_at) do
    case OperatorSession.finish(request.session_id, ending.exit_status, ended_at, ending.cause) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("The end of host command #{request.session_id} was not recorded host_id=#{request.host_id} reason=#{inspect(reason)}")
    end
  end

  defp keep(output, piece), do: %{output | pieces: output.pieces ++ [piece], bytes: output.bytes + byte_size(piece.data), next: piece.number + 1}

  # How many of the pieces fit one answer: one at least.
  defp first_pieces(pieces) do
    {count, _bytes} =
      Enum.reduce_while(pieces, {0, 0}, fn piece, {count, bytes} ->
        bytes = bytes + byte_size(piece.data)
        if count > 0 and bytes > @piece_bytes, do: {:halt, {count, bytes}}, else: {:cont, {count + 1, bytes}}
      end)

    count
  end

  defp bytes(pieces), do: pieces |> Enum.map(&byte_size(&1.data)) |> Enum.sum()

  defp after_bytes(data, count) when count >= byte_size(data), do: ""
  defp after_bytes(data, count), do: binary_part(data, count, byte_size(data) - count)

  defp heard_agent(state), do: %{state | agent_heard_at: now(), agent_heard_time: DateTime.utc_now()}
  defp heard_cli(state), do: %{state | cli_heard_at: now()}

  defp schedule_check(state) do
    Process.send_after(self(), :check, state.timings.check_ms)
    state
  end

  defp timings, do: Map.merge(@timings, Map.new(Application.get_env(:symphony_elixir, :host_command_timings, [])))
  defp now, do: System.monotonic_time(:millisecond)
end
