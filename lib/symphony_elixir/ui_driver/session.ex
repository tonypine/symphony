defmodule SymphonyElixir.UiDriver.Session do
  @moduledoc """
  The QA tools' client of one UI adapter: one process per adapter stream.

  `open/2` calls `connect` inside the session, so the session owns the stream: a port (the
  adapter process's stdio, or the host agent's relay of it) or a TCP socket. It then says
  `hello`; an adapter answering with a protocol `SymphonyElixir.UiDriver.Protocol` doesn't accept
  is closed and `open/2` returns `{:error, {:protocol_mismatch, detail}}`, the detail naming the
  protocol needed, and the capabilities it sends must
  be valid (`SymphonyElixir.UiDriver.Capabilities`).

  `call/4` checks the params, sends one request, and waits at most `timeout_ms` for its answer:
  past that the call is a `timeout` error, the adapter is told to run no more of it (a cancel
  notification), and a late answer is dropped. Every error comes back as
  `%{code, detail}` (with `grant` when the adapter names a missing OS grant) and is never retried
  here: a `stale` handle is the caller's to look up again. A result that doesn't match the
  protocol is an `adapter_fault`, so no field the protocol doesn't name reaches a tool.

  A line longer than `max_line_bytes` ends the session: its stream is closed, and calls in flight
  and every later call answer `adapter_fault` naming the limit.

  The session ends with its stream: when the adapter exits or the socket closes, calls in flight
  and every later call answer `adapter_gone` with how it ended, the same code and detail each
  time. An ended session's process stays, holding only that answer, until `close/1` or its owner
  (the process that opened it) ends, which also ends a session that has not ended.
  A relayed adapter's host agent writes how the adapter ended as the stream's last line (the
  `$/ended` notification): the `adapter_gone` detail then says its exit status and the last of its
  stderr (at most 1,200 characters, its end), as in "the adapter exited with status 1: Error:
  EACCES: ...". A stream that closes without it (an older agent) is "the adapter closed its
  stream". An adapter started here (`Adapter.connect/2`) has its launcher write the same
  notification, without its stderr, which is not read here; the session ends on it, as the
  launcher keeps the stream open: "the adapter exited with status 1 (its stderr is not read
  here)". A launcher that ends before it says so is "the adapter's launcher ended with status N".

  The host agent also says whether the adapter's input had ended before it did (an agent older than
  that says nothing of it): "its input had ended first" or "its input was still open". With
  `log_tail` (an option: a function answering `{:ok, last_lines}`, `{:error, why}` or `:none`), the
  detail ends with the last lines of the adapter's own log, or why it could not be read, as in "the
  adapter exited with status 0, and wrote nothing on its stderr; its input had ended first; the last
  lines of its log: ... request open id=3 ok 41ms | input ended".

  `connect` answers the stream, and with it, when the stream was read past its start (a relay's
  `101` answer), the bytes read after it: they are the adapter's first.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.Runner.SecretRedaction
  alias SymphonyElixir.UiDriver.{Capabilities, Protocol}

  @hello_timeout_ms 30_000
  # The longest line an adapter may send: a large window's element tree fits with room to spare.
  @max_line_bytes 16 * 1024 * 1024
  # How long `call/4` waits past the call's own bound for the session to answer.
  @call_margin_ms 5_000
  # The most of an ended adapter's stderr its `adapter_gone` detail says: its end. The detail then
  # fits whole in what a QA pass's step results keep of a step's output.
  @stderr_detail_max 1_200

  @type stream :: port()
  @typedoc "Reads the last lines of the adapter's own log, once its session ended: none when it keeps no log."
  @type log_tail :: (-> {:ok, String.t()} | {:error, String.t()} | :none)
  @type connect :: (-> {:ok, stream()} | {:ok, stream(), binary()} | {:error, term()})
  @type call_error :: %{
          required(:code) => Protocol.error_code() | :adapter_gone,
          required(:detail) => String.t(),
          optional(:grant) => String.t()
        }
  @type hello :: %{
          protocol: non_neg_integer(),
          adapter: String.t(),
          version: String.t(),
          capabilities: Capabilities.t()
        }
  @type open_error ::
          {:protocol_mismatch, String.t()}
          | {:hello_failed, call_error()}
          | {:invalid_capabilities, [String.t()]}
          | term()

  @doc """
  Connects and says `hello`. Options: `hello_timeout_ms` (30 s by default), `owner` (the
  process whose end closes the session, the caller by default), `max_line_bytes` (the
  longest line the adapter may send, 16 MiB by default: a longer one ends the session) and
  `log_tail` (`t:log_tail/0`: the adapter's log, said when its stream ends).
  """
  @spec open(connect(), keyword()) ::
          {:ok, pid()} | {:error, open_error()}
  def open(connect, opts \\ []) do
    owner = Keyword.get(opts, :owner, self())

    max_line_bytes = Keyword.get(opts, :max_line_bytes, @max_line_bytes)
    log_tail = Keyword.get(opts, :log_tail, fn -> :none end)

    with {:ok, session} <- GenServer.start(__MODULE__, {connect, owner, max_line_bytes, log_tail}) do
      case say_hello(session, Keyword.get(opts, :hello_timeout_ms, @hello_timeout_ms)) do
        :ok ->
          {:ok, session}

        {:error, _reason} = error ->
          close(session)
          error
      end
    end
  end

  defp say_hello(session, timeout_ms) do
    case call(session, Protocol.handshake(), %{"protocol" => Protocol.version()}, timeout_ms) do
      {:ok, %{"protocol" => protocol} = result} ->
        if Protocol.accepts?(protocol),
          do: accept(session, result),
          else: {:error, {:protocol_mismatch, mismatch(protocol)}}

      {:error, error} ->
        {:error, {:hello_failed, error}}
    end
  end

  defp mismatch(protocol) do
    needed = Enum.join(Protocol.oldest_version()..Protocol.version(), " or ")
    "the adapter speaks protocol #{inspect(protocol)}; Symphony needs protocol #{needed}: update the adapter"
  end

  defp accept(session, %{"adapter" => adapter} = result) do
    case Capabilities.parse(result["capabilities"]) do
      {:ok, %Capabilities{adapter: ^adapter} = capabilities} ->
        hello = %{protocol: result["protocol"], adapter: adapter, version: result["version"], capabilities: capabilities}
        GenServer.call(session, {:hello, hello})

      {:ok, %Capabilities{adapter: other}} ->
        {:error, {:invalid_capabilities, ["the capabilities are #{other}'s, the adapter says it is #{adapter}"]}}

      {:error, {:invalid, problems}} ->
        {:error, {:invalid_capabilities, problems}}
    end
  end

  @doc "What the adapter said in `hello`: its protocol, name, version and capabilities."
  @spec hello(pid()) :: hello()
  def hello(session), do: GenServer.call(session, :hello)

  @doc "Calls one method and waits at most `timeout_ms` for its answer."
  @spec call(pid(), Protocol.method(), map(), pos_integer()) :: {:ok, map()} | {:error, call_error()}
  def call(session, method, params, timeout_ms) do
    GenServer.call(session, {:call, method, params, timeout_ms}, timeout_ms + @call_margin_ms)
  catch
    :exit, _reason -> {:error, gone("the adapter's session has ended")}
  end

  @doc "Whether the session has ended: its stream ended, or its process is gone (closed, or its owner ended)."
  @spec ended?(pid()) :: boolean()
  def ended?(session) do
    GenServer.call(session, :ended?)
  catch
    :exit, _reason -> true
  end

  @doc "Closes the stream and ends the session."
  @spec close(pid()) :: :ok
  def close(session) do
    GenServer.stop(session, :normal)
  catch
    :exit, _reason -> :ok
  end

  @impl GenServer
  def init({connect, owner, max_line_bytes}), do: init({connect, owner, max_line_bytes, fn -> :none end})

  def init({connect, owner, max_line_bytes, log_tail}) do
    Process.flag(:trap_exit, true)

    case connect.() do
      {:ok, stream} -> {:ok, stream |> start_reading("", owner, max_line_bytes) |> Map.put(:log_tail, log_tail)}
      {:ok, stream, buffered} -> {:ok, stream |> start_reading(buffered, owner, max_line_bytes) |> Map.put(:log_tail, log_tail)}
      {:error, reason} -> {:stop, reason}
    end
  end

  # The bytes `connect` already read are read first: sent before the stream is made active, they
  # come before anything it brings.
  defp start_reading(stream, buffered, owner, max_line_bytes) do
    transport = transport(stream)
    if buffered != "", do: send(self(), {:tcp, stream, buffered})
    if transport == :tcp, do: :ok = :inet.setopts(stream, active: true)
    state = %{stream: stream, transport: transport, owner: Process.monitor(owner), buffer: ""}
    Map.merge(state, %{max_line_bytes: max_line_bytes, next_id: 1, pending: %{}, hello: nil, ended: nil, gone: nil})
  end

  @impl GenServer
  def handle_call({:hello, hello}, _from, state), do: {:reply, :ok, %{state | hello: hello}}
  def handle_call(:hello, _from, state), do: {:reply, state.hello, state}
  def handle_call(:ended?, _from, state), do: {:reply, state.gone != nil, state}

  # An ended session answers every call with how it ended.
  def handle_call({:call, _method, _params, _timeout_ms}, _from, %{gone: error} = state) when error != nil, do: {:reply, {:error, error}, state}

  def handle_call({:call, method, params, timeout_ms}, from, state) do
    params = Protocol.with_listed_roles(params)

    case Protocol.validate_params(method, params) do
      :ok -> send_request(method, params, timeout_ms, from, state)
      {:error, problems} -> {:reply, {:error, %{code: :invalid_params, detail: Enum.join(problems, "; ")}}, state}
    end
  end

  # A write to a stream that has ended is lost; the stream's end then answers the call.
  defp send_request(method, params, timeout_ms, from, %{next_id: id} = state) do
    write(state, Protocol.encode_request(id, method, params))
    timer = Process.send_after(self(), {:call_timeout, id}, timeout_ms)
    pending = Map.put(state.pending, id, %{from: from, method: method, timer: timer, timeout_ms: timeout_ms})
    {:noreply, %{state | next_id: id + 1, pending: pending}}
  end

  @impl GenServer
  def handle_info({:tcp, stream, data}, %{stream: stream} = state), do: read(state, data)
  def handle_info({stream, {:data, data}}, %{stream: stream} = state), do: read(state, data)
  def handle_info({:tcp_closed, stream}, %{stream: stream} = state), do: end_session(state, closed_detail(state.ended) <> log_part(state.log_tail))
  # A port is the adapter's launcher (`Adapter.connect/2`), whose own end, before it said how the
  # adapter ended, is the launcher's (killed, or its shell failed).
  def handle_info({stream, {:exit_status, status}}, %{stream: stream} = state), do: end_session(state, "the adapter's launcher ended with status #{status}")
  def handle_info({:EXIT, stream, reason}, %{stream: stream} = state), do: end_session(state, "the adapter's stream ended: #{inspect(reason)}")
  def handle_info({:DOWN, owner, :process, _pid, _reason}, %{owner: owner} = state), do: {:stop, :normal, state}

  def handle_info({:call_timeout, id}, state) do
    case Map.pop(state.pending, id) do
      {%{from: from, method: method, timeout_ms: timeout_ms}, pending} ->
        write(state, Protocol.encode_cancel(id))
        GenServer.reply(from, {:error, %{code: :timeout, detail: "the adapter did not answer #{method} within #{timeout_ms} ms"}})
        {:noreply, %{state | pending: pending}}

      {nil, _pending} ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    close_stream(state)
    :ok
  end

  defp close_stream(%{transport: :tcp, stream: socket}), do: :gen_tcp.close(socket)
  defp close_stream(%{stream: port}), do: close_port(port)

  defp close_port(port) do
    Port.close(port)
  rescue
    ArgumentError -> true
  end

  # Only the new data is split; the buffer keeps the unfinished line alone, never longer than
  # `max_line_bytes`, so an adapter writing without newlines cannot grow the session.
  defp read(state, data) do
    [first | rest] = :binary.split(data, "\n", [:global])
    {lines, unfinished} = if rest == [], do: {[], state.buffer <> first}, else: {[state.buffer <> first | Enum.drop(rest, -1)], List.last(rest)}

    if Enum.any?([unfinished | lines], &(byte_size(&1) > state.max_line_bytes)) do
      detail = "the adapter sent a line longer than #{state.max_line_bytes} bytes"
      end_session(%{state | buffer: ""}, %{code: :adapter_fault, detail: detail})
    else
      lines |> Enum.reject(&(&1 == "")) |> Enum.reduce(%{state | buffer: unfinished}, &answer/2) |> end_when_launcher_ended()
    end
  end

  # A port's adapter ended when its launcher says so: the launcher keeps the port open after it.
  defp end_when_launcher_ended(%{transport: :port, ended: %{status: status}} = state), do: end_session(state, "the adapter #{status} (its stderr is not read here)")
  defp end_when_launcher_ended(state), do: {:noreply, state}

  defp answer(line, state) do
    case Protocol.decode_frame(line) do
      {:ok, {:ended, ended}} ->
        %{state | ended: ended}

      {:ok, {_kind, id, _body} = frame} ->
        case Map.pop(state.pending, id) do
          {nil, _pending} ->
            state

          {request, pending} ->
            Process.cancel_timer(request.timer)
            GenServer.reply(request.from, reply(frame, request.method))
            %{state | pending: pending}
        end

      {:error, reason} ->
        Logger.warning("UI adapter sent a line that is not a protocol answer: #{reason}")
        state
    end
  end

  defp reply({:error, _id, error}, _method), do: {:error, error}

  defp reply({:result, _id, result}, method) do
    case Protocol.validate_result(method, result) do
      :ok -> {:ok, result}
      {:error, problems} -> {:error, %{code: :adapter_fault, detail: "the #{method} result does not match the protocol: #{Enum.join(problems, "; ")}"}}
    end
  end

  # The first end is the session's: its stream is closed, the calls in flight and every later one
  # (hello among them, for an adapter that died at its start) are answered with it, and the
  # stream's later end messages (a port's exit, then its EXIT) change nothing.
  defp end_session(state, detail) when is_binary(detail), do: end_session(state, gone(detail))
  defp end_session(%{gone: error} = state, _error) when error != nil, do: {:noreply, state}

  defp end_session(state, error) do
    Enum.each(state.pending, fn {_id, %{from: from, timer: timer}} ->
      Process.cancel_timer(timer)
      GenServer.reply(from, {:error, error})
    end)

    close_stream(state)
    {:noreply, %{state | pending: %{}, gone: error}}
  end

  defp gone(detail), do: %{code: :adapter_gone, detail: detail}

  defp closed_detail(nil), do: "the adapter closed its stream"
  defp closed_detail(%{status: status, stderr: ""} = ended), do: "the adapter #{status}, and wrote nothing on its stderr" <> input_part(ended)
  defp closed_detail(%{status: status, stderr: stderr} = ended), do: "the adapter #{status}: #{stderr_end(stderr)}" <> input_part(ended)

  # An adapter serves until its input ends: one that ended with its input still open was ended by
  # something else.
  defp input_part(%{input_ended: true}), do: "; its input had ended first"
  defp input_part(%{input_ended: false}), do: "; its input was still open"
  defp input_part(_older_agent), do: ""

  defp log_part(log_tail) do
    case log_tail.() do
      {:ok, ""} -> "; its log is empty"
      {:ok, lines} -> "; the last lines of its log: " <> lines
      {:error, why} -> "; its log could not be read: " <> why
      :none -> ""
    end
  end

  defp stderr_end(stderr) do
    if String.length(stderr) > @stderr_detail_max, do: "…" <> SecretRedaction.last_characters(stderr, @stderr_detail_max), else: stderr
  end

  defp write(%{transport: :tcp, stream: socket}, line), do: :gen_tcp.send(socket, line)

  # A port that has closed refuses the write; its end, already on its way, answers the call.
  defp write(%{transport: :port, stream: port}, line) do
    Port.command(port, line)
  rescue
    ArgumentError -> false
  end

  # A TCP socket is a port too; its driver's name tells them apart.
  defp transport(stream), do: if(Port.info(stream, :name) == {:name, ~c"tcp_inet"}, do: :tcp, else: :port)
end
