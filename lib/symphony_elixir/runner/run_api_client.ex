defmodule SymphonyElixir.Runner.RunApiClient do
  @moduledoc """
  Delivers the runner's reports (`SymphonyElixir.Runner.ReportBuffer`) to Symphony's Run API
  (`POST <api_url>/reports`, `SymphonyElixirWeb.RunApiController`), authenticated by the run token
  (`Authorization: Bearer`).

  `flush/1` is the trigger: the buffer calls it after each append, and the client flushes once when
  it starts, which sends what a restarted runner left unacknowledged. A flush sends the unacknowledged
  reports in batches of at most 100 reports and at most 1 MB (a larger report goes alone, its artifact
  compressed, `SymphonyElixir.RemoteRuns.ArtifactCompression`) until none
  is left, and acknowledges each batch with the `applied_through` Symphony answers:

    * `200`: acknowledged up to `applied_through`; the rest is sent next.
    * `503`, a `5xx`, a refused connection or a timeout: what `503` says was applied is
      acknowledged, and the flush is tried again after a backoff (doubling from `backoff_ms`'s
      first value up to its second). This is delivery retry: a flush asked for while one waits
      goes with it. A `200` that applied nothing new waits the same way. A large report that got no answer
      is not simply sent again: Symphony may have it, and only its answer came too late, as each next one
      would. Symphony is asked first what it applied, with a batch of none.
    * `413` (a body past the Run API's limit, which fits the largest artifact Symphony keeps, so
      a defect of the runner: the batch's seqs are named), `422` (a report Symphony refuses: a
      defect of the runner), `404` (no such run), `426` (a
      protocol Symphony no longer speaks), `401`/`403` and any other `4xx`: flushing stops for good
      and `on_stop` is called once with why (`t:stop_reason/0`), so the runner ends the run with a
      visible failure.
    * `401`/`403` once a batch carrying `run.finished` got no answer (a timeout, a `5xx`): Symphony
      applied that end and revoked the run's token with it, so the batch is acknowledged as delivered.

  `await_delivered/2` blocks until every report appended so far is acknowledged, or the client
  stopped for good: the run pushes only once Symphony holds the checks that passed at its head,
  which its git endpoint reads to prove the push (`SymphonyElixir.RemoteRuns.GitEndpoint`).

  The run's other calls to the Run API are made in the caller's process, with the client's address
  and token: `call_tool/3` (`POST <api_url>/tools/:name`, a tool Symphony answers for the run,
  `SymphonyElixir.RemoteRuns.ForwardedTools`), `ask_question/2` (`POST <api_url>/questions`),
  `unproved_checks/1` (`GET <api_url>/unproved_checks`) and `await_waiver_answers/2`
  (`POST <api_url>/waiver_answers`). Each answers `{:ok, body}` for a `200`, and
  `{:error, {:status, status, body}}` or `{:error, {:symphony_unreachable, last_answer}}` otherwise. A tool call that outlasts
  one request (Cloudflare ends one whose answer hasn't started within 100 s) is answered `202` with
  its `call_id`; the client waits on it again (`GET <api_url>/tool_calls/:call_id`) until its result.
  Each tool call carries a key of its own (`Symphony-Tool-Call-Key`), so one sent again because its
  answer was lost never runs twice (`SymphonyElixir.RemoteRuns.ForwardedTools`).

  Symphony being out of reach (its app restarts for an update, its tunnel or its network is down) is
  never the run's failure. A call that gets no answer, or a gateway's (`502` to `599` with no answer
  of Symphony's own, or its own `503` `unavailable`), is sent again after the reports' backoff for
  up to `unreachable_wait_ms/0`, five minutes. Only past it does the call end, as
  `{:error, {:symphony_unreachable, last_answer}}`, and the client keeps that Symphony is away
  (`away?/1`) until it answers anything again, and when a call last gave up (`gave_up_since?/2`):
  the walk reads both, so what a run could not say is not counted against its agent
  (`SymphonyElixir.Runner.Walk`). `await_reachable/2` waits the same way for Symphony alone.

  Every request goes out through one function, which takes the values of the run's secrets out of its body
  (`SymphonyElixir.Runner.SecretRedaction.redact_request/1`): the reports with their artifacts, a tool's
  arguments with the files it attaches, a question. What sends something new is covered with no word of it.

  The run token is held as a function returning it, so the client's state never shows it, and is
  never logged.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.RemoteRuns.{ArtifactCompression, RunSpec, TransferLimits}
  alias SymphonyElixir.Runner.{ReportBuffer, SecretRedaction}

  @batch_reports 100
  @batch_bytes 1_000_000
  @envelope ~w(seq type payload artifact artifact_meta head_sha)
  @default_backoff_ms {500, 30_000}
  @receive_timeout_ms 30_000
  # How long a call waits for a Symphony out of reach: a restart for an update takes a minute or two,
  # and a tool call must end within the MCP server's ten minutes, its own time included.
  @unreachable_wait_ms 300_000

  @typedoc "Why the client stopped sending for good."
  @type stop_reason ::
          {:invalid_reports, map()}
          | {:too_large, [pos_integer()]}
          | :unknown_run
          | :protocol_refused
          | :unauthorized
          | {:refused, pos_integer()}

  @typedoc """
  Options of `start_link/1`: the run's `api_url` (`…/run-api/<run_id>`), `run_token` (a function
  returning it), `on_stop` (called with a `t:stop_reason/0`), the `buffer` to read, the process `name`,
  `backoff_ms` (`{first, most}`), `unreachable_wait_ms` (`unreachable_wait_ms/0` by default) and
  `req_options` passed to `Req`.
  """
  @type option ::
          {:api_url, String.t()}
          | {:run_token, (-> String.t())}
          | {:on_stop, (stop_reason() -> term())}
          | {:buffer, GenServer.server()}
          | {:name, GenServer.name()}
          | {:backoff_ms, {pos_integer(), pos_integer()}}
          | {:unreachable_wait_ms, non_neg_integer()}
          | {:req_options, keyword()}

  @doc "Starts the client, which flushes once at start."
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))
  end

  @doc "Sends the unacknowledged reports (see the moduledoc); returns at once."
  @spec flush(GenServer.server()) :: :ok
  def flush(server \\ __MODULE__), do: GenServer.cast(server, :flush)

  @doc "Waits until Symphony acknowledged every report appended so far: `:ok`, or why the client stopped sending."
  @spec await_delivered(GenServer.server(), timeout()) :: :ok | {:error, stop_reason()}
  def await_delivered(server \\ __MODULE__, timeout \\ :infinity), do: GenServer.call(server, :await_delivered, timeout)

  @doc "How long a call waits for a Symphony out of reach before it ends (see the moduledoc)."
  @spec unreachable_wait_ms() :: pos_integer()
  def unreachable_wait_ms, do: @unreachable_wait_ms

  @doc "Whether the last call that waited for Symphony gave up, and Symphony has answered nothing since."
  @spec away?(GenServer.server()) :: boolean()
  def away?(server \\ __MODULE__), do: connection(server).away

  @doc "Whether a call gave up on reaching Symphony at or after `since` (`System.monotonic_time/0`)."
  @spec gave_up_since?(integer(), GenServer.server()) :: boolean()
  def gave_up_since?(since, server) when is_integer(since) do
    gave_up_at = connection(server).gave_up_at
    is_integer(gave_up_at) and gave_up_at >= since
  end

  @doc """
  Waits until Symphony answers, for up to `wait_ms` (`unreachable_wait_ms/0` by default, `:infinity`
  for as long as it takes): `{:ok, :at_once}` when it answered the first call, `{:ok, :waited}` when
  it was out of reach before, else the error of a call that gave up. Any answer of Symphony's counts,
  a refusal too.
  """
  @spec await_reachable(GenServer.server(), timeout() | nil) :: {:ok, :at_once | :waited} | {:error, term()}
  def await_reachable(server \\ __MODULE__, wait_ms \\ nil) do
    connection = connection(server)

    if unreached?(send_request(:get, "/path_unlocks", [], connection)) do
      Process.sleep(connection.backoff.first)

      case ride_out(server, :get, "/path_unlocks", [], wait_ms) do
        {:error, {:symphony_unreachable, _last}} = error -> error
        _answered -> {:ok, :waited}
      end
    else
      heard(server, connection)
      {:ok, :at_once}
    end
  end

  @doc "Runs the forwarded tool `name` with `arguments` for the run: the MCP result (`content`, `isError`)."
  @spec call_tool(String.t(), map(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def call_tool(name, arguments, server) when is_binary(name) and is_map(arguments) do
    path = "/tools/" <> URI.encode(name, &URI.char_unreserved?/1)
    key = Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)
    headers = [{"symphony-tool-calls", "continue"}, {"symphony-tool-call-key", key}]
    call_tool_keyed(path, [json: arguments, headers: headers], server)
  end

  # A Symphony that restarted no longer knows the call it was asked to wait on: the call is sent
  # again with its key, and Symphony says what became of it.
  defp call_tool_keyed(path, options, server) do
    case server |> request(:post, path, options) |> continue_call(server) do
      {:error, {:status, 404, %{"error" => %{"code" => "unknown_call"}}}} -> call_tool_keyed(path, options, server)
      answer -> answer
    end
  end

  defp continue_call({:pending, call_id}, server), do: server |> request(:get, "/tool_calls/" <> URI.encode_www_form(call_id), []) |> continue_call(server)
  defp continue_call(answer, _server), do: answer

  @doc "Asks the question `body` (`SymphonyElixir.RemoteRuns.RunQuestions`): its `question_id`, with the `answer` once given."
  @spec ask_question(map(), GenServer.server()) :: {:ok, map()} | {:error, term()}
  def ask_question(body, server \\ __MODULE__) when is_map(body), do: request(server, :post, "/questions", json: body)

  @doc "The plan's open checks now, with what a refusal of them answers (`unproved_checks`, `refused_checks_answer`) and the waivers asked for (`waiver_requests`)."
  @spec unproved_checks(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def unproved_checks(server \\ __MODULE__), do: request(server, :get, "/unproved_checks", [])

  @doc """
  Waits for the Conductor's answers to the run's requests to waive `check_ids` (`refused`,
  `unanswered`), however long they take. A wait Symphony no longer knows of because it restarted is
  asked again after the backoff the reports wait; any other refusal is the answer, and so is a Symphony
  that could not be reached for as long as every call waits.
  """
  @spec await_waiver_answers([String.t()], GenServer.server()) :: {:ok, map()} | {:error, term()}
  def await_waiver_answers(check_ids, server) when is_list(check_ids) do
    %{backoff: %{first: first, most: most}} = connection(server)
    await_waiver_answers(check_ids, server, first, most)
  end

  defp await_waiver_answers(check_ids, server, wait_ms, most_ms) do
    answer = server |> request(:post, "/waiver_answers", json: %{check_ids: check_ids}) |> continue_call(server)

    if lost_wait?(answer) do
      Logger.warning("Runner asks again for the Conductor's answer on #{Enum.join(check_ids, ", ")} in #{wait_ms} ms: #{inspect(answer)}")
      Process.sleep(wait_ms)
      await_waiver_answers(check_ids, server, min(wait_ms * 2, most_ms), most_ms)
    else
      answer
    end
  end

  # A crash inside Symphony (`tool_failed`) would only crash again.
  defp lost_wait?({:error, {:status, 404, %{"error" => %{"code" => "unknown_call"}}}}), do: true
  defp lost_wait?({:error, {:status, _status, %{"error" => %{"code" => "tool_failed"}}}}), do: false
  defp lost_wait?({:error, {:status, status, _body}}), do: status >= 500
  defp lost_wait?({:error, _unreachable}), do: false
  defp lost_wait?({:ok, _answers}), do: false

  @doc "The ticket's grants of protected paths now (`path_unlocks`), as each turn starts."
  @spec path_unlocks(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def path_unlocks(server \\ __MODULE__), do: request(server, :get, "/path_unlocks", [])

  @doc """
  Sends a piece of the ticket's saved work (`SymphonyElixir.Runner.SavedWork`): its file, with its SHA-256.
  `wait_ms` is how long it waits for a Symphony out of reach (`unreachable_wait_ms/0` by default).
  """
  @spec put_saved_work(String.t(), Path.t(), String.t(), GenServer.server(), timeout() | nil) :: :ok | {:error, term()}
  def put_saved_work(name, path, sha256, server, wait_ms \\ nil), do: put_file("/saved_work/" <> name, path, sha256, server, wait_ms)

  defp put_file(address, path, sha256, server, wait_ms) do
    headers = [{"content-type", "application/octet-stream"}, {"content-length", Integer.to_string(File.stat!(path).size)}, {"x-sha256", sha256}]

    case request(server, :put, address, [body: File.stream!(path, 65_536), headers: headers], wait_ms) do
      {:ok, _answer} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc "Fetches a piece of the saved work the run's spec names into `path`."
  @spec get_saved_work(String.t(), Path.t(), GenServer.server()) :: :ok | {:error, term()}
  def get_saved_work(name, path, server), do: fetch("/saved_work/" <> name, path, server)

  @doc "Fetches the file of SHA-256 `sha256` attached to the run's ticket into `path` (`SymphonyElixir.Runner.TicketFiles`)."
  @spec get_ticket_file(String.t(), Path.t(), GenServer.server()) :: :ok | {:error, term()}
  def get_ticket_file(sha256, path, server), do: fetch("/ticket_files/" <> sha256, path, server)

  @doc "The set of a Gallery's pictures kept under `key`, each one's SHA-256 by its name (`SymphonyElixir.Runner.GalleryBasePictures`)."
  @spec get_gallery_set(String.t(), GenServer.server()) :: {:ok, %{String.t() => String.t()}} | {:error, term()}
  def get_gallery_set(key, server) do
    with {:ok, %{"pictures" => set}} <- request(server, :get, "/gallery_sets/" <> key, []), do: {:ok, set}
  end

  @doc "Asks Symphony to keep `set` under `key`: the SHA-256s of its pictures Symphony does not have, none once the set is kept."
  @spec keep_gallery_set(String.t(), %{String.t() => String.t()}, GenServer.server()) :: {:ok, [String.t()]} | {:error, term()}
  def keep_gallery_set(key, set, server) do
    with {:ok, %{"missing" => missing}} <- request(server, :post, "/gallery_sets/" <> key, json: %{pictures: set}), do: {:ok, missing}
  end

  @doc "The bytes of the picture of a Gallery Symphony keeps under its SHA-256."
  @spec get_gallery_picture(String.t(), GenServer.server()) :: {:ok, binary()} | {:error, term()}
  def get_gallery_picture(sha256, server), do: request(server, :get, "/gallery_pictures/" <> sha256, decode_body: false)

  @doc "Sends Symphony a picture of a Gallery, to keep under its SHA-256."
  @spec put_gallery_picture(String.t(), binary(), GenServer.server()) :: {:ok, term()} | {:error, term()}
  def put_gallery_picture(sha256, bytes, server) do
    request(server, :put, "/gallery_pictures/" <> sha256, body: bytes, headers: [{"content-type", "application/octet-stream"}])
  end

  # The client may be in the middle of sending reports to a Symphony that does not answer, which its
  # own time limit ends.
  defp connection(server), do: GenServer.call(server, :connection, :infinity)

  defp fetch(address, path, server) do
    case ride_out(server, :get, address, [decode_body: false, into: File.stream!(path)], nil) do
      {:ok, %{status: 200}} ->
        :ok

      {:ok, %{status: status}} ->
        File.rm(path)
        {:error, {:status, status}}

      {:error, _unreachable} = error ->
        File.rm(path)
        error
    end
  end

  defp request(server, method, path, options, wait_ms \\ nil) do
    case ride_out(server, method, path, options, wait_ms) do
      {:ok, %{status: 200, body: body}} -> {:ok, body}
      {:ok, %{status: 202, body: %{"call_id" => call_id}}} when is_binary(call_id) -> {:pending, call_id}
      {:ok, %{status: status, body: body}} -> {:error, {:status, status, body}}
      {:error, _unreachable} = error -> error
    end
  end

  # Sends the request until Symphony answers it, for up to `wait_ms` (see the moduledoc).
  defp ride_out(server, method, path, options, wait_ms) do
    connection = connection(server)
    wait_ms = wait_ms || connection.unreachable_wait_ms
    deadline = if is_integer(wait_ms), do: System.monotonic_time(:millisecond) + wait_ms, else: wait_ms
    send = fn -> send_request(method, path, Keyword.put_new(options, :receive_timeout, :infinity), connection) end
    send_until_answered(send, server, connection, deadline, connection.backoff.first)
  end

  defp send_until_answered(send, server, connection, deadline, pause_ms) do
    answer = send.()

    cond do
      not unreached?(answer) ->
        heard(server, connection)
        answer

      # An atom is past every number: with no deadline it goes on.
      System.monotonic_time(:millisecond) + pause_ms > deadline ->
        :ok = GenServer.call(server, :gave_up, :infinity)
        {:error, {:symphony_unreachable, last_answer(answer)}}

      true ->
        Logger.warning("Runner could not reach Symphony, and tries again in #{pause_ms} ms: #{FailureCause.describe(last_answer(answer))}")
        Process.sleep(pause_ms)
        send_until_answered(send, server, connection(server), deadline, min(pause_ms * 2, connection.backoff.most))
    end
  end

  defp last_answer({:ok, %{status: status}}), do: {:status, status}
  defp last_answer({:error, exception}), do: exception

  # Symphony's own errors carry a code; what stands in front of it answers with none.
  defp unreached?({:error, _exception}), do: true
  defp unreached?({:ok, %{status: status, body: %{"error" => %{"code" => code}}}}) when status >= 502, do: code == "unavailable"
  defp unreached?({:ok, %{status: status}}), do: status >= 502

  defp heard(server, %{away: true}), do: GenServer.call(server, :heard, :infinity)
  defp heard(_server, _connection), do: :ok

  # The one way out of the runner to Symphony.
  defp send_request(method, path, options, connection) do
    options = if options[:json], do: Keyword.update!(options, :json, &(&1 |> SecretRedaction.redact_request() |> compress_artifacts())), else: options
    target = [method: method, url: connection.api_url <> path, auth: {:bearer, connection.run_token.()}, retry: false]
    Req.request(target ++ options ++ connection.req_options)
  end

  # After the secrets are taken out, which are not found in compressed bytes.
  defp compress_artifacts(%{"reports" => reports} = body), do: %{body | "reports" => Enum.map(reports, &ArtifactCompression.compress/1)}
  defp compress_artifacts(body), do: body

  @impl true
  def init(options) do
    {first, most} = Keyword.get(options, :backoff_ms, @default_backoff_ms)

    state = %{
      api_url: Keyword.fetch!(options, :api_url),
      run_token: Keyword.fetch!(options, :run_token),
      on_stop: Keyword.fetch!(options, :on_stop),
      buffer: Keyword.get(options, :buffer, ReportBuffer),
      req_options: Keyword.get(options, :req_options, []),
      backoff: %{first: first, most: most, next: first},
      retry: nil,
      unreachable_wait_ms: Keyword.get(options, :unreachable_wait_ms, @unreachable_wait_ms),
      away: false,
      gave_up_at: nil,
      finished_unanswered: false,
      large_unanswered: false,
      stopped: nil,
      waiting: []
    }

    {:ok, state, {:continue, :flush}}
  end

  @impl true
  def handle_continue(:flush, state), do: {:noreply, deliver(state)}

  @impl true
  def handle_call(:connection, _from, state), do: {:reply, Map.take(state, [:api_url, :run_token, :req_options, :backoff, :unreachable_wait_ms, :away, :gave_up_at]), state}

  def handle_call(:gave_up, _from, state), do: {:reply, :ok, %{state | away: true, gave_up_at: System.monotonic_time()}}
  def handle_call(:heard, _from, state), do: {:reply, :ok, %{state | away: false}}

  def handle_call(:await_delivered, _from, %{stopped: reason} = state) when not is_nil(reason), do: {:reply, {:error, reason}, state}

  def handle_call(:await_delivered, from, state) do
    case ReportBuffer.unacked(state.buffer) do
      [] -> {:reply, :ok, state}
      _unacked -> {:noreply, %{state | waiting: [from | state.waiting]}}
    end
  end

  @impl true
  def handle_cast(:flush, %{retry: nil} = state), do: {:noreply, deliver(state)}
  def handle_cast(:flush, state), do: {:noreply, state}

  @impl true
  def handle_info(:retry, state), do: {:noreply, deliver(%{state | retry: nil})}

  defp deliver(%{stopped: reason} = state) when not is_nil(reason), do: state

  defp deliver(%{large_unanswered: true} = state) do
    case post([], state) do
      {:ok, %{status: 200, body: %{"applied_through" => _applied} = body}} ->
        acknowledge(body, state)
        deliver(%{state | large_unanswered: false})

      # The reports sent again are answered with why.
      {:ok, %{status: status}} when status < 500 ->
        deliver(%{state | large_unanswered: false})

      _unanswered ->
        retry_later(state, "Symphony did not say which reports it applied")
    end
  end

  defp deliver(state) do
    case ReportBuffer.unacked(state.buffer) do
      [] -> state |> reset_backoff() |> reply_waiting(:ok)
      reports -> reports |> batch() |> send_batch(state)
    end
  end

  defp send_batch(batch, state) do
    last_seq = List.last(batch)["seq"]

    case post(batch, state) do
      {:ok, %{status: 200, body: %{"applied_through" => applied}}} when is_integer(applied) and applied >= last_seq ->
        :ok = ReportBuffer.ack(applied, state.buffer)
        deliver(reset_backoff(%{state | away: false}))

      {:ok, %{status: 200, body: body}} ->
        acknowledge(body, state)
        retry_later(state, "Symphony applied none of the reports sent")

      {:ok, %{status: 503, body: body}} ->
        acknowledge(error_of(body), state)
        retry_later(state, "Symphony could not store the reports (503)")

      {:ok, %{status: 413}} ->
        stop(state, {:too_large, Enum.map(batch, & &1["seq"])})

      {:ok, %{status: status}} when status >= 500 ->
        batch |> unanswered(state) |> retry_later("the Run API answered #{status}")

      {:ok, %{status: status, body: body}} ->
        refused(status, body, last_seq, state)

      {:error, exception} ->
        batch |> unanswered(state) |> retry_later("the Run API could not be reached: #{Exception.message(exception)}")
    end
  end

  defp refused(status, _body, last_seq, %{finished_unanswered: true} = state) when status in [401, 403] do
    Logger.info("Symphony applied the run's end it was sent before: its token is revoked")
    :ok = ReportBuffer.ack(last_seq, state.buffer)
    deliver(state)
  end

  defp refused(status, body, _last_seq, state), do: stop(state, stop_reason(status, body))

  # A batch carrying the run's end that got no answer may have been applied: Symphony then revoked
  # the run's token, and refuses the batch sent again.
  defp unanswered(batch, state) do
    finished? = Enum.any?(batch, &(&1["type"] == "run.finished"))
    %{state | finished_unanswered: state.finished_unanswered or finished?, large_unanswered: large?(batch)}
  end

  defp acknowledge(%{"applied_through" => applied}, state) when is_integer(applied), do: ReportBuffer.ack(applied, state.buffer)
  defp acknowledge(_body, _state), do: :ok

  defp post(batch, state) do
    body = %{"protocol" => RunSpec.protocol(), "reports" => Enum.map(batch, &Map.take(&1, @envelope))}
    receive_timeout = if large?(batch), do: TransferLimits.answer_wait_ms(), else: @receive_timeout_ms
    send_request(:post, "/reports", [json: body, receive_timeout: receive_timeout], state)
  end

  defp large?(batch), do: Enum.any?(batch, &(byte_size(&1["artifact"] || "") > @batch_bytes))

  # At most @batch_reports reports and @batch_bytes of JSON; the first report goes whatever its size.
  defp batch([first | rest]) do
    {batch, _bytes} =
      Enum.reduce_while(rest, {[first], size(first)}, fn report, {taken, bytes} ->
        bytes = bytes + size(report)
        fits? = length(taken) < @batch_reports and bytes <= @batch_bytes
        if fits?, do: {:cont, {[report | taken], bytes}}, else: {:halt, {taken, bytes}}
      end)

    Enum.reverse(batch)
  end

  defp size(report), do: report |> Map.take(@envelope) |> Jason.encode!() |> byte_size()

  defp retry_later(%{backoff: backoff} = state, why) do
    Logger.warning("Runner will send its reports again in #{backoff.next} ms: #{why}")
    timer = Process.send_after(self(), :retry, backoff.next)
    %{state | retry: timer, backoff: %{backoff | next: min(backoff.next * 2, backoff.most)}}
  end

  defp reply_waiting(state, reply) do
    Enum.each(state.waiting, &GenServer.reply(&1, reply))
    %{state | waiting: []}
  end

  defp reset_backoff(%{backoff: backoff} = state), do: %{state | backoff: %{backoff | next: backoff.first}}

  defp error_of(%{"error" => error}) when is_map(error), do: error
  defp error_of(_body), do: nil

  defp stop_reason(422, body), do: {:invalid_reports, error_of(body) || %{}}
  defp stop_reason(404, _body), do: :unknown_run
  defp stop_reason(426, _body), do: :protocol_refused
  defp stop_reason(status, _body) when status in [401, 403], do: :unauthorized
  defp stop_reason(status, _body), do: {:refused, status}

  defp stop(state, reason) do
    Logger.error("Runner stopped sending its reports: Symphony refused them (#{inspect(reason)})")
    state.on_stop.(reason)
    reply_waiting(%{state | stopped: reason}, {:error, reason})
  end
end
