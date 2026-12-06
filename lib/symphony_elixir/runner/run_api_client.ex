defmodule SymphonyElixir.Runner.RunApiClient do
  @moduledoc """
  Delivers the runner's reports (`SymphonyElixir.Runner.ReportBuffer`) to Symphony's Run API
  (`POST <api_url>/reports`, `SymphonyElixirWeb.RunApiController`), authenticated by the run token
  (`Authorization: Bearer`).

  `flush/1` is the trigger: the buffer calls it after each append, and the client flushes once when
  it starts, which sends what a restarted runner left unacknowledged. A flush sends the unacknowledged
  reports in batches of at most 100 reports and at most 1 MB (a larger report goes alone) until none
  is left, and acknowledges each batch with the `applied_through` Symphony answers:

    * `200`: acknowledged up to `applied_through`; the rest is sent next.
    * `503`, a `5xx`, a refused connection or a timeout: what `503` says was applied is
      acknowledged, and the flush is tried again after a backoff (doubling from `backoff_ms`'s
      first value up to its second). This is delivery retry: a flush asked for while one waits
      goes with it. A `200` that applied nothing new waits the same way.
    * `413` (a body past the Run API's limit, which fits the largest artifact Symphony keeps, so
      a defect of the runner: the batch's seqs are named), `422` (a report Symphony refuses: a
      defect of the runner), `404` (no such run), `426` (a
      protocol Symphony no longer speaks), `401`/`403` and any other `4xx`: flushing stops for good
      and `on_stop` is called once with why (`t:stop_reason/0`), so the runner ends the run with a
      visible failure.

  The run token is held as a function returning it, so the client's state never shows it, and is
  never logged.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.RemoteRuns.RunSpec
  alias SymphonyElixir.Runner.ReportBuffer

  @batch_reports 100
  @batch_bytes 1_000_000
  @envelope ~w(seq type payload artifact artifact_meta head_sha)
  @default_backoff_ms {500, 30_000}
  @receive_timeout_ms 30_000

  @typedoc "Why the client stopped sending for good."
  @type stop_reason ::
          {:invalid_reports, map()}
          | {:too_large, [pos_integer()]}
          | :unknown_run
          | :protocol_refused
          | :unauthorized
          | {:refused, pos_integer()}

  @typedoc """
  Options of `start_link/1`: the run's `api_url` (`…/api/v1/runs/<run_id>`), `run_token` (a function
  returning it), `on_stop` (called with a `t:stop_reason/0`), the `buffer` to read, the process `name`,
  `backoff_ms` (`{first, most}`) and `req_options` passed to `Req`.
  """
  @type option ::
          {:api_url, String.t()}
          | {:run_token, (-> String.t())}
          | {:on_stop, (stop_reason() -> term())}
          | {:buffer, GenServer.server()}
          | {:name, GenServer.name()}
          | {:backoff_ms, {pos_integer(), pos_integer()}}
          | {:req_options, keyword()}

  @doc "Starts the client, which flushes once at start."
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, name: Keyword.get(options, :name, __MODULE__))
  end

  @doc "Sends the unacknowledged reports (see the moduledoc); returns at once."
  @spec flush(GenServer.server()) :: :ok
  def flush(server \\ __MODULE__), do: GenServer.cast(server, :flush)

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
      stopped: nil
    }

    {:ok, state, {:continue, :flush}}
  end

  @impl true
  def handle_continue(:flush, state), do: {:noreply, deliver(state)}

  @impl true
  def handle_cast(:flush, %{retry: nil} = state), do: {:noreply, deliver(state)}
  def handle_cast(:flush, state), do: {:noreply, state}

  @impl true
  def handle_info(:retry, state), do: {:noreply, deliver(%{state | retry: nil})}

  defp deliver(%{stopped: reason} = state) when not is_nil(reason), do: state

  defp deliver(state) do
    case ReportBuffer.unacked(state.buffer) do
      [] -> reset_backoff(state)
      reports -> reports |> batch() |> send_batch(state)
    end
  end

  defp send_batch(batch, state) do
    last_seq = List.last(batch)["seq"]

    case post(batch, state) do
      {:ok, %{status: 200, body: %{"applied_through" => applied}}} when is_integer(applied) and applied >= last_seq ->
        :ok = ReportBuffer.ack(applied, state.buffer)
        deliver(reset_backoff(state))

      {:ok, %{status: 200, body: body}} ->
        acknowledge(body, state)
        retry_later(state, "Symphony applied none of the reports sent")

      {:ok, %{status: 503, body: body}} ->
        acknowledge(error_of(body), state)
        retry_later(state, "Symphony could not store the reports (503)")

      {:ok, %{status: 413}} ->
        stop(state, {:too_large, Enum.map(batch, & &1["seq"])})

      {:ok, %{status: status}} when status >= 500 ->
        retry_later(state, "the Run API answered #{status}")

      {:ok, %{status: status, body: body}} ->
        stop(state, stop_reason(status, body))

      {:error, exception} ->
        retry_later(state, "the Run API could not be reached: #{Exception.message(exception)}")
    end
  end

  defp acknowledge(%{"applied_through" => applied}, state) when is_integer(applied), do: ReportBuffer.ack(applied, state.buffer)
  defp acknowledge(_body, _state), do: :ok

  defp post(batch, state) do
    body = %{protocol: RunSpec.protocol(), reports: Enum.map(batch, &Map.take(&1, @envelope))}

    options =
      [
        url: state.api_url <> "/reports",
        json: body,
        auth: {:bearer, state.run_token.()},
        retry: false,
        receive_timeout: @receive_timeout_ms
      ] ++ state.req_options

    Req.post(options)
  end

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
    %{state | stopped: reason}
  end
end
