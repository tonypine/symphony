defmodule SymphonyElixir.HostDispatchDouble do
  @moduledoc """
  A stand-in for `SymphonyElixir.RemoteRuns.Dispatcher` in tests of coding runs, which go to a host's
  sandbox (`SymphonyElixir.RemoteRuns.HostRun`): no host, no manifest and no command stream are
  needed. `install/0`, in a test's setup, makes it the application's `:host_dispatcher`
  (`SymphonyElixir.RemoteRuns.HostRun.dispatcher/0`): every coding run can go (`hold/2` is nil
  until `hold_for/1`), each
  dispatch is sent to the test process as `{:host_dispatched, run_id, ticket, kind, opts}`, placed
  on `"host-1"` (its spec is kept, as the Dispatcher keeps it) and answered `{:ok, run_id}`;
  `place_on/1` and `answer/1` change that. The run's end comes from
  `SymphonyElixir.RemoteRuns.HostRun.notify_end/2`, as `SymphonyElixir.RemoteRuns.FinishedRun`
  gives it. A QA pass stays on the Mac (`qa_on_host?/2`) until `qa_on_host/1` says otherwise; the
  head of its pull request (`qa_head/2`) is the one `qa_head_at/1` names, in the clone it names.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias SymphonyElixir.RunStore

  @key :host_dispatch_double

  @doc "Sends every dispatch of the test to the calling process, placed on `\"host-1\"`."
  def install do
    Application.put_env(:symphony_elixir, @key, %{recipient: self(), host_id: "host-1", answer: :placed})
    Application.put_env(:symphony_elixir, :host_dispatcher, __MODULE__)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, @key)
      Application.delete_env(:symphony_elixir, :host_dispatcher)
    end)
  end

  @doc "Places the next dispatches on `host_id`; nil keeps no spec, as a run store that failed."
  def place_on(host_id), do: update(:host_id, host_id)

  @doc "Answers the next dispatches with `answer` (`{:held, reason}`, `{:error, reason}`) in place of placing them."
  def answer(answer), do: update(:answer, answer)

  @doc "Holds the next runs back for `reason` (`SymphonyElixir.RemoteRuns.Dispatcher.hold/2`'s); nil lets them go."
  def hold_for(reason), do: update(:hold, reason)

  @doc """
  As `SymphonyElixir.RemoteRuns.Dispatcher.hold/2`: every run can go, unless `hold_for/1` said
  otherwise or, as the Dispatcher's gate, the `symphony_url` it is given is an `http://` one.
  """
  def hold(_ticket, opts) do
    case Keyword.get(opts, :symphony_url) do
      "http://" <> _rest = url -> {:symphony_not_https, String.replace_suffix(url, "/agent", "")}
      _https_or_none -> Map.get(Application.fetch_env!(:symphony_elixir, @key), :hold)
    end
  end

  @doc "Sends the QA passes of the next tickets to a host (`true`) or keeps them on the Mac."
  def qa_on_host(on_host?), do: update(:qa_on_host, on_host?)

  @doc """
  As `SymphonyElixir.RemoteRuns.Dispatcher.qa_on_host?/2`: false unless `qa_on_host/1` said
  otherwise, the options sent to the test as `{:qa_on_host_asked, opts}`.
  """
  def qa_on_host?(_ticket, opts) do
    config = Application.fetch_env!(:symphony_elixir, @key)
    send(config.recipient, {:qa_on_host_asked, opts})
    Map.get(config, :qa_on_host, false)
  end

  @doc """
  Answers the next QA heads (`qa_head/2`) with `answer`: `{:ok, %{clone: path, head: sha}}` or
  `{:error, reason}`.
  """
  def qa_head_at(answer), do: update(:qa_head, answer)

  @doc "As `SymphonyElixir.RemoteRuns.Dispatcher.qa_head/2`: the answer `qa_head_at/1` gave, the head source (`qa_head/2`'s) sent to the test as `{:qa_head, head_source}`."
  def qa_head(_ticket, head_source) do
    config = Application.fetch_env!(:symphony_elixir, @key)
    send(config.recipient, {:qa_head, head_source})
    Map.get(config, :qa_head, {:error, {:qa_head_unreachable, head_source, "no head given"}})
  end

  @doc "As `SymphonyElixir.RemoteRuns.Dispatcher.dispatch/3`."
  def dispatch(ticket, kind, opts) do
    %{recipient: recipient, host_id: host_id, answer: answer} = Application.fetch_env!(:symphony_elixir, @key)
    run_id = Keyword.fetch!(opts, :run_id)
    send(recipient, {:host_dispatched, run_id, ticket, kind, opts})

    case answer do
      :placed ->
        if host_id, do: :ok = RunStore.put_run_spec(run_id, %{host_id: host_id, ticket: ticket})
        {:ok, run_id}

      answer ->
        answer
    end
  end

  defp update(key, value) do
    Application.put_env(:symphony_elixir, @key, Map.put(Application.fetch_env!(:symphony_elixir, @key), key, value))
  end
end
