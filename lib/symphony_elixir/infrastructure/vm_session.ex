defmodule SymphonyElixir.Infrastructure.VmSession do
  @moduledoc """
  A person's live session on a VM, between the person's window (the app's Shell or Watch window, or
  `symphony vm shell`) and the VM's agent: a login shell in a terminal (`shell`), or the desktop as its user
  sees it, with the person's hands on it while they hold control (`watch`, a Mac's VM only).

  **Its own connection.** The command stream carries one command, `session.open`; the session's bytes never go
  down it (trial 3 of the plan: its round trip is over a second). The agent opens the session's input
  itself, as one long request whose answer is a stream (`attach/2`, `GET /agent/sessions/:id/input`), and
  sends what the session puts out in short requests as soon as it has some, one after the other
  (`put_output/3`). The person's side is the same shape: one long read of the output
  (`follow/2`, `GET …/sessions/:id/output`), and a short request for each thing typed or done (`put_input/2`).
  The window's size goes with `open/1` and again on each resize.

  **Frames.** Each way, JSON objects. To the agent: `{"input": base64}` (what is typed), `{"size": {"cols",
  "rows"}}`, `{"view": "desktop" | "app"}` (the whole desktop, or the front app's window), `{"control": "take" |
  "release"}`, `{"event": {...}}` (a pointer or key event while control is held) and `{"end": true}`. From the agent:
  `{"output": base64}`, `{"picture": base64}` (JPEG), `{"desktop": {"run_waiting": bool, "controlled": bool,
  "refusal"?: why the person does not hold control (it was not given, or it stopped: control is let go here), "notice"?:
  a note for the window that changes nothing}}` and `{"exit": status, "cause"?}`. The desktop frames' shape is the
  contract in `test/fixtures/vm_session/desktop_frames.json`, which the agent's tests read too. The person reads
  each numbered (`number`), and `{"ended": {exit_status, cause}}` last. Up to 1 MB of output waits here for
  a reader that is slow or comes back; of pictures, only the last. A reader is woken when more comes, never sent each
  frame, so one that is slow costs no more memory than that.

  **Control.** Take control is asked with the person's confirmation (`confirmed: true`); it is recorded on the
  run's ticket when the window was opened from a run (`desktop.control_taken`), and so is its release. While
  a person holds it a run that needs the desktop waits, and the window is told (`run_waiting`). It is let go
  when the window closes, when its connection is lost, or when the person gives it back.

  **Ends.** When the person ends it (closing the window), when nobody has read its output for 15 seconds (the
  connection to the person was lost), with the shell, when the VM's agent updates itself (it ends its open sessions,
  saying so, rather than hold the update off), or when the agent has not opened it within a minute or has not been
  heard for a minute since. The end is recorded once, with the start, on the infrastructure
  ledger (`SymphonyElixir.Infrastructure.OperatorSession`). The process is in memory only: a restart of
  Symphony ends the session, and its agent is answered that Symphony knows none.

  What is typed and what the session puts out are never logged nor recorded: `format_status/1` keeps them out of
  a crash's report.
  """

  use GenServer, restart: :temporary

  require Logger

  alias SymphonyElixir.Infrastructure.{CommandStream, OperatorSession}
  alias SymphonyElixir.Infrastructure.HostCommand.Carriers
  alias SymphonyElixir.{RunStore, TicketEvents}

  @command_type "session.open"
  @kinds ~w(shell watch)
  @kept_output_bytes 1024 * 1024
  @lost_status 255
  @size_range 1..1000
  @timings %{
    check_ms: 1_000,
    answer_ms: 5_000,
    attach_ms: 60_000,
    person_silent_ms: 15_000,
    agent_silent_ms: 60_000,
    keep_ended_ms: 60_000
  }

  @typedoc "What a session is opened with."
  @type request :: %{
          required(:vm) => String.t(),
          required(:kind) => String.t(),
          required(:person) => String.t(),
          required(:cols) => pos_integer(),
          required(:rows) => pos_integer(),
          optional(:run_id) => String.t() | nil
        }

  @typedoc "How a session ended: the shell's exit status, and why when it did not end by itself."
  @type ending :: %{exit_status: non_neg_integer(), cause: String.t() | nil}

  @doc "The kinds of session: a login shell, and a Mac's desktop."
  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @doc """
  Records that `request.person` opens a session of `request.kind` on the VM `request.vm` (its id or name, or a ticket's
  whose run goes on: the VM that run is in), sends it to the VM's agent, and answers its id and the VM's name. A refusal is
  `{:error, {:operator_session_refused, sentence}}`.
  """
  @spec open(request()) :: {:ok, %{session_id: String.t(), host_id: String.t(), name: String.t()}} | {:error, term()}
  def open(%{kind: kind, cols: cols, rows: rows} = request) do
    with :ok <- known_kind(kind),
         :ok <- size(cols, rows),
         from = opened_from(Map.get(request, :run_id), request.vm),
         vm = if(is_nil(Map.get(request, :run_id)) and from != nil, do: from.host_id, else: request.vm),
         {:ok, opened} <- OperatorSession.start_vm_session(vm, kind, request.person, from && from.host_id, DateTime.utc_now()) do
      # Its ticket is where control is recorded.
      run = if from && from.host_id == opened.host_id, do: from
      state = %{session_id: opened.session_id, host_id: opened.host_id, kind: kind, person: request.person, cols: cols, rows: rows, run: run}

      case start_process(state) do
        {:ok, _pid} ->
          {:ok, opened}

        {:error, reason} ->
          Logger.warning("The VM session did not start session_id=#{opened.session_id} host_id=#{opened.host_id} reason=#{inspect(reason)}")
          cause = "Symphony could not send the session to the VM's agent: try again."
          _recorded = OperatorSession.finish(opened.session_id, @lost_status, DateTime.utc_now(), cause)
          {:error, {:operator_session_refused, cause}}
      end
    end
  end

  # The run a session is opened from, while it goes on: the one named, else that of the ticket named in place of a VM.
  defp opened_from(run_id, _vm) when is_binary(run_id), do: run_of(RunStore.get_run_spec(run_id), run_id)

  defp opened_from(_none, vm) do
    RunStore.list_run_specs()
    |> List.wrap()
    |> Enum.find_value(fn
      %{run_id: run_id, ticket: %{identifier: ^vm}} = spec -> run_of(spec, run_id)
      _other -> nil
    end)
  end

  defp run_of(%{host_id: host_id, ticket: %{repo_key: repo_key, issue_id: issue_id}}, run_id),
    do: %{repo_key: repo_key, issue_id: issue_id, run_id: run_id, host_id: host_id}

  defp run_of(_none, _run_id), do: nil

  defp known_kind(kind) when kind in @kinds, do: :ok
  defp known_kind(_kind), do: {:error, {:operator_session_refused, "A session is a shell or a watch."}}

  defp size(cols, rows) when is_integer(cols) and is_integer(rows) and cols in @size_range and rows in @size_range, do: :ok
  defp size(_cols, _rows), do: {:error, {:operator_session_refused, "The window's size is from 1 to 1000 columns and rows."}}

  defp start_process(state) do
    Carriers.start_child({__MODULE__, state})
  catch
    :exit, _carriers_down -> {:error, :down}
  end

  @doc false
  @spec start_link(map()) :: GenServer.on_start()
  def start_link(state), do: GenServer.start_link(__MODULE__, state, name: Carriers.name(state.session_id))

  # The person's side.

  @doc """
  Has the caller follow the session's output after frame `number`: it is answered what is kept after it,
  `%{"ended" => ending}` last once the session ended. When more comes it is sent `{:vm_session, :more}`, once until it
  follows again: a reader that is slow is never sent more than one message, and reads what is still kept.
  """
  @spec follow(String.t(), non_neg_integer()) :: {:ok, [map()]} | :busy | :not_found
  def follow(session_id, number), do: ask(session_id, {:follow, self(), number})

  @doc """
  Takes one frame from the person: `%{"input" => base64}`, `%{"size" => %{"cols", "rows"}}`, `%{"control" =>
  "take", "confirmed" => true}`, `%{"control" => "release"}` or `%{"event" => event}`. `:invalid` for any other.
  """
  @spec put_input(String.t(), map()) :: :ok | :invalid | :ended | :busy | :not_found
  def put_input(session_id, frame), do: ask(session_id, {:put_input, frame})

  @doc "The person ended the session: its window closed."
  @spec finish(String.t()) :: :ok | :busy | :not_found
  def finish(session_id), do: ask(session_id, :finish)

  # The agent's side: `host_id` is the host its credential is of.

  @doc """
  The caller is the agent's input stream of the session: it is answered the frames waiting, and is then sent
  `{:vm_session_input, frame}` for each one. Another stream of the same agent takes its place.
  """
  @spec attach(String.t(), String.t()) :: {:ok, [map()]} | :busy | :not_found
  def attach(session_id, host_id), do: ask(session_id, {:agent, host_id, {:attach, self()}})

  @doc "The exit status of a session Symphony lost: the VM's agent, or the session's own process, went."
  @spec lost_status() :: 255
  def lost_status, do: @lost_status

  @doc "The session's process, nil once it is gone: a stream ends with it."
  @spec find_process(String.t()) :: pid() | nil
  def find_process(session_id), do: GenServer.whereis(Carriers.name(session_id))

  @doc "Takes the frames the agent's session put out."
  @spec put_output(String.t(), String.t(), [map()]) :: :ok | :invalid | :busy | :not_found
  def put_output(session_id, host_id, frames), do: ask(session_id, {:agent, host_id, {:put_output, frames}})

  @doc "The VM's agent declined the session, saying `why`."
  @spec end_with_decline(String.t(), String.t(), String.t()) :: :ok
  def end_with_decline(session_id, host_id, why) do
    _ended = put_output(session_id, host_id, [%{"exit" => @lost_status, "cause" => "The VM's agent declined the session: #{why}"}])
    :ok
  end

  # An exit of the call is never let out: it would carry the person's bytes into a log.
  defp ask(session_id, request) do
    GenServer.call(Carriers.name(session_id), request, timings().answer_ms)
  catch
    :exit, {reason, _call} when reason in [:noproc, :normal] -> :not_found
    :exit, _slow_or_crashed -> :busy
  end

  @impl true
  def init(state) do
    now = now()

    state =
      Map.merge(state, %{
        timings: timings(),
        command_id: nil,
        opened_at: now,
        agent: nil,
        agent_heard_at: now,
        waiting: [],
        readers: %{},
        person_heard_at: now,
        output: %{frames: [], bytes: 0, next: 1, picture: nil},
        controlled: false,
        ending: nil,
        ended_at: nil
      })

    command = %{
      type: @command_type,
      host_id: state.host_id,
      session_id: state.session_id,
      kind: state.kind,
      cols: state.cols,
      rows: state.rows,
      # A Mac that gives each ticket a VM of its own opens it in this run's.
      run_id: state.run && state.run.run_id
    }

    case send_down(state.host_id, command) do
      {:ok, command_id} -> {:ok, schedule_check(%{state | command_id: command_id})}
      {:error, reason} -> {:stop, {:shutdown, reason}}
    end
  end

  defp send_down(host_id, command) do
    CommandStream.send(host_id, command)
  catch
    :exit, _stream_down -> {:error, :stream_down}
  end

  @impl true
  def handle_call({:agent, host_id, _request}, _from, %{host_id: other} = state) when host_id != other, do: {:reply, :not_found, state}
  def handle_call({:agent, _host_id, _request}, _from, %{ending: %{}} = state), do: {:reply, :not_found, state}

  def handle_call({:agent, _host_id, {:attach, pid}}, _from, state) do
    if state.agent, do: Process.demonitor(elem(state.agent, 1), [:flush])
    ack(state)
    # The size first: a shell is sized before anything is typed into it; then, of a watch, who holds the desktop, as a
    # frame the stream it replaces may have lost.
    given = [%{"size" => %{"cols" => state.cols, "rows" => state.rows}}] ++ control_wish(state) ++ state.waiting
    {:reply, {:ok, given}, heard_agent(%{state | agent: {pid, Process.monitor(pid)}, waiting: []})}
  end

  def handle_call({:agent, _host_id, {:put_output, frames}}, _from, state) do
    if Enum.all?(frames, &output_frame?/1),
      do: {:reply, :ok, Enum.reduce(frames, heard_agent(state), &take_output/2)},
      else: {:reply, :invalid, heard_agent(state)}
  end

  def handle_call({:follow, pid, number}, _from, %{ending: %{}} = state) do
    state = %{state | readers: Map.replace_lazy(state.readers, pid, fn {ref, _woken} -> {ref, false} end)}
    {:reply, {:ok, kept(state, number) ++ [%{"ended" => state.ending}]}, heard_person(state)}
  end

  def handle_call({:follow, pid, number}, _from, state) do
    {ref, _woken} = Map.get_lazy(state.readers, pid, fn -> {Process.monitor(pid), false} end)
    readers = Map.put(state.readers, pid, {ref, false})
    {:reply, {:ok, kept(state, number)}, heard_person(%{state | readers: readers})}
  end

  def handle_call({:put_input, _frame}, _from, %{ending: %{}} = state), do: {:reply, :ended, state}

  def handle_call({:put_input, frame}, _from, state) do
    case input_frame(frame, state) do
      {:ok, frame} -> {:reply, :ok, state |> heard_person() |> take_input(frame)}
      :invalid -> {:reply, :invalid, state}
    end
  end

  def handle_call(:finish, _from, state), do: {:reply, :ok, end_by_person(state, "The person closed the session.")}

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{agent: {_pid_of_agent, ref}} = state), do: {:noreply, %{state | agent: nil}}

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    readers = Map.delete(state.readers, pid)
    state = %{state | readers: readers}
    # The window's own connection is gone: control is let go at once, never held by a window nobody sees.
    {:noreply, if(readers == %{} and state.controlled, do: release(state, "connection"), else: state)}
  end

  def handle_info(:check, state) do
    now = now()
    %{timings: timings} = state

    cond do
      state.ending && now - state.ended_at > timings.keep_ended_ms -> {:stop, :normal, state}
      state.ending -> {:noreply, schedule_check(state)}
      true -> {:noreply, state |> check_person(now, timings) |> check_agent(now, timings) |> schedule_check()}
    end
  end

  # What is typed and put out stays out of a crash's report.
  @impl true
  def format_status(status) do
    Map.new(status, fn
      {:state, state} -> {:state, Map.take(state, [:session_id, :host_id, :kind, :ending])}
      {:message, _message} -> {:message, :left_out}
      {:log, _log} -> {:log, []}
      other -> other
    end)
  end

  # Frames from the person.

  defp input_frame(%{"input" => data} = frame, %{kind: "shell"}) when map_size(frame) == 1 and is_binary(data) do
    case Base.decode64(data) do
      {:ok, _bytes} -> {:ok, frame}
      :error -> :invalid
    end
  end

  defp input_frame(%{"size" => %{"cols" => cols, "rows" => rows}}, _state) do
    if size(cols, rows) == :ok, do: {:ok, %{"size" => %{"cols" => cols, "rows" => rows}}}, else: :invalid
  end

  defp input_frame(%{"view" => view}, %{kind: "watch"}) when view in ~w(desktop app), do: {:ok, %{"view" => view}}
  defp input_frame(%{"control" => "take", "confirmed" => true}, %{kind: "watch"}), do: {:ok, %{"control" => "take"}}
  defp input_frame(%{"control" => "release"}, %{kind: "watch"}), do: {:ok, %{"control" => "release"}}
  defp input_frame(%{"event" => %{"type" => type} = event}, %{kind: "watch", controlled: true}) when type in ~w(move down up scroll key text), do: {:ok, %{"event" => event}}
  defp input_frame(_frame, _state), do: :invalid

  # A take while Symphony holds the desktop for the person is sent again (the agent takes it once): the window asks
  # when it shows no control, so the agent may never have had the first.
  defp take_input(%{controlled: true} = state, %{"control" => "take"}), do: to_agent(state, %{"control" => "take"})

  defp take_input(state, %{"control" => "take"}) do
    state |> to_agent(%{"control" => "take"}) |> Map.put(:controlled, true) |> record_control("desktop.control_taken", nil)
  end

  defp take_input(state, %{"control" => "release"}), do: release(state, "person")
  defp take_input(state, %{"size" => size} = frame), do: state |> Map.merge(%{cols: size["cols"], rows: size["rows"]}) |> to_agent(frame)
  defp take_input(state, frame), do: to_agent(state, frame)

  defp control_wish(%{kind: "watch"} = state) do
    cond do
      Enum.any?(state.waiting, &is_map_key(&1, "control")) -> []
      state.controlled -> [%{"control" => "take"}]
      true -> [%{"control" => "release"}]
    end
  end

  defp control_wish(_shell), do: []

  defp release(%{controlled: false} = state, _why), do: state
  defp release(state, why), do: state |> to_agent(%{"control" => "release"}) |> Map.put(:controlled, false) |> record_control("desktop.control_released", why)

  # Taken and given back on the run the window was opened from, so its record says a person's hands were on the desktop.
  defp record_control(%{run: %{} = run} = state, type, why) do
    payload = %{run_id: run.run_id, host_id: state.host_id, session_id: state.session_id}
    payload = if why, do: Map.put(payload, :why, why), else: payload

    case TicketEvents.record(run.repo_key, run.issue_id, type, payload, actor: {:person, state.person}, run_id: run.run_id) do
      {:ok, _event} -> :ok
      {:error, reason} -> Logger.warning("Desktop control was not recorded session_id=#{state.session_id} reason=#{inspect(reason)}")
    end

    state
  end

  defp record_control(state, _type, _why), do: state

  defp to_agent(%{agent: {pid, _ref}} = state, frame) do
    send(pid, {:vm_session_input, frame})
    state
  end

  defp to_agent(state, frame), do: %{state | waiting: state.waiting ++ [frame]}

  # Frames from the agent.

  defp output_frame?(%{"output" => data}) when is_binary(data), do: true
  defp output_frame?(%{"picture" => data}) when is_binary(data), do: true
  defp output_frame?(%{"desktop" => %{} = desktop}), do: Enum.all?(desktop, &desktop_field?/1)
  defp output_frame?(%{"exit" => status}) when is_integer(status) and status >= 0, do: true
  defp output_frame?(_frame), do: false

  defp desktop_field?({key, value}) when key in ~w(run_waiting controlled), do: is_boolean(value)
  defp desktop_field?({key, value}) when key in ~w(refusal notice), do: is_binary(value)
  defp desktop_field?(_field), do: false

  defp take_output(%{"exit" => status} = frame, state), do: finish(state, %{exit_status: status, cause: cause(frame["cause"])})
  defp take_output(_frame, %{ending: %{}} = state), do: state

  # The VM could not give the person control (its input helper is missing), or it stopped taking their input: they no
  # longer hold it. A notice is only a note for the window: control stays as it is.
  defp take_output(%{"desktop" => %{"refusal" => refusal}} = frame, %{controlled: true} = state) when refusal != "" do
    state = %{state | controlled: false} |> record_control("desktop.control_released", "refused")
    take_output(frame, state)
  end

  defp take_output(frame, %{output: output} = state) do
    numbered = Map.put(frame, "number", output.next)

    output =
      case frame do
        %{"picture" => _picture} -> %{output | picture: numbered, next: output.next + 1}
        _other -> trim(%{output | frames: output.frames ++ [numbered], bytes: output.bytes + frame_bytes(frame), next: output.next + 1})
      end

    wake_readers(%{state | output: output})
  end

  # Each reader not woken since it last followed is told more came; it reads it with `follow/2`.
  defp wake_readers(state) do
    readers =
      Map.new(state.readers, fn
        {pid, {ref, false}} ->
          send(pid, {:vm_session, :more})
          {pid, {ref, true}}

        woken ->
          woken
      end)

    %{state | readers: readers}
  end

  defp cause(text) when is_binary(text), do: String.slice(text, 0, 500)
  defp cause(_none), do: nil

  # What the output's base64 holds; any other frame counts as a small one, so a long watch's are trimmed too.
  defp frame_bytes(%{"output" => data}), do: div(byte_size(data) * 3, 4)
  defp frame_bytes(_frame), do: 64

  defp trim(%{bytes: bytes, frames: [first | rest]} = output) when bytes > @kept_output_bytes,
    do: trim(%{output | frames: rest, bytes: bytes - frame_bytes(first)})

  defp trim(output), do: output

  defp kept(%{output: output}, number) do
    picture = if output.picture && output.picture["number"] > number, do: [output.picture], else: []
    Enum.sort_by(Enum.filter(output.frames, &(&1["number"] > number)) ++ picture, & &1["number"])
  end

  # Ends.

  defp check_person(state, now, timings) do
    if state.readers == %{} and now - state.person_heard_at > timings.person_silent_ms,
      do: end_by_person(state, "The connection to the person's window was lost."),
      else: state
  end

  defp check_agent(%{ending: %{}} = state, _now, _timings), do: state

  defp check_agent(%{agent: nil} = state, now, timings) do
    cond do
      now - state.opened_at > timings.attach_ms and state.agent_heard_at == state.opened_at ->
        finish(state, %{exit_status: @lost_status, cause: "The VM's agent did not open the session within #{seconds(timings.attach_ms)}."})

      now - state.agent_heard_at > timings.agent_silent_ms ->
        finish(state, %{exit_status: @lost_status, cause: "Symphony lost the VM's agent: its connection for the session was gone for #{seconds(timings.agent_silent_ms)}."})

      true ->
        state
    end
  end

  # An open input stream is the agent heard.
  defp check_agent(state, _now, _timings), do: heard_agent(state)

  defp seconds(ms), do: "#{div(ms, 1_000)} seconds"

  defp end_by_person(%{ending: %{}} = state, _cause), do: state

  defp end_by_person(state, cause) do
    state = release(state, "closed")

    case state.agent do
      nil -> finish(state, %{exit_status: 0, cause: cause})
      _agent -> state |> to_agent(%{"end" => true}) |> finish(%{exit_status: 0, cause: cause})
    end
  end

  defp finish(%{ending: %{}} = state, _ending), do: state

  defp finish(state, ending) do
    ack(state)
    state = if state.controlled, do: %{state | controlled: false} |> record_control("desktop.control_released", "ended"), else: state
    if state.agent, do: send(elem(state.agent, 0), {:vm_session_input, %{"end" => true}})
    write = fn -> record(state, ending) end
    {:ok, _writing} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, write)
    wake_readers(%{state | ending: ending, ended_at: now(), waiting: []})
  end

  # The command is answered: the agent took the session, or it ended. A command stream that is slow or down
  # forgets it with the agent's connection anyway.
  defp ack(state) do
    _acked = CommandStream.ack(state.host_id, state.command_id)
    :ok
  catch
    :exit, _stream_slow_or_down -> :ok
  end

  defp record(state, ending) do
    case OperatorSession.finish(state.session_id, ending.exit_status, DateTime.utc_now(), ending.cause) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("The end of VM session #{state.session_id} was not recorded host_id=#{state.host_id} reason=#{inspect(reason)}")
    end
  end

  defp heard_agent(state), do: %{state | agent_heard_at: now()}
  defp heard_person(state), do: %{state | person_heard_at: now()}

  defp schedule_check(state) do
    Process.send_after(self(), :check, state.timings.check_ms)
    state
  end

  defp timings, do: Map.merge(@timings, Map.new(Application.get_env(:symphony_elixir, :vm_session_timings, [])))
  defp now, do: System.monotonic_time(:millisecond)
end
