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
  gives it. The head of a QA pass's pull request (`qa_head/2`) is the one `qa_head_at/1` names, in the clone it names.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias SymphonyElixir.{RunStore, TicketEvents}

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

  @doc "Holds the next runs back for `reason` as each takes its place, after the gate let it go: a GitHub job took the last one between the two."
  def lose_place_for(reason), do: update(:place_lost, reason)

  @doc """
  As `SymphonyElixir.RemoteRuns.Dispatcher.hold/2`: every run can go, unless `hold_for/1` said
  otherwise (or `lose_place_for/1`, of a run that takes its place) or, as the Dispatcher's gate, the
  `symphony_url` it is given is an `http://` one.
  """
  def hold(_ticket, opts) do
    config = Application.fetch_env!(:symphony_elixir, @key)

    case Keyword.get(opts, :symphony_url) do
      "http://" <> _rest = url -> {:symphony_not_https, String.replace_suffix(url, "/agent", "")}
      _https_or_none -> Map.get(config, :hold) || if(opts[:reserve_for], do: Map.get(config, :place_lost))
    end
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
    # The spec first: a test told of its run may end it at once.
    if answer == :placed and host_id, do: :ok = RunStore.put_run_spec(run_id, %{host_id: host_id, ticket: ticket})
    send(recipient, {:host_dispatched, run_id, ticket, kind, opts})
    if answer == :placed, do: {:ok, run_id}, else: answer
  end

  @doc """
  As `SymphonyElixir.RemoteRuns.Dispatcher.save_work/3`: sent to the test as `{:save_asked, run_id, ticket, host_id}`,
  recorded on the ticket as `work.save_asked` with its spec kept, or answered as `answer/1` said.
  """
  def save_work(ticket, host_id, opts) do
    %{recipient: recipient, answer: answer} = Application.fetch_env!(:symphony_elixir, @key)
    run_id = Keyword.fetch!(opts, :run_id)
    send(recipient, {:save_asked, run_id, ticket, host_id})

    case answer do
      :placed ->
        :ok = RunStore.put_run_spec(run_id, %{run_id: run_id, host_id: host_id, kind: "save_work", ticket: ticket})
        {:ok, _event} = TicketEvents.record(ticket.repo_key, ticket.issue_id, "work.save_asked", %{run_id: run_id, host_id: host_id}, run_id: run_id)
        {:ok, run_id}

      answer ->
        answer
    end
  end

  defp update(key, value) do
    Application.put_env(:symphony_elixir, @key, Map.put(Application.fetch_env!(:symphony_elixir, @key), key, value))
  end
end
