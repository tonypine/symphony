defmodule SymphonyElixir.Conductor.Watch do
  @moduledoc """
  The Conductor's watch over running runs (`conductor.watch`, off by default): it looks at a running
  run when something says it may need steering, and runs a Conductor turn on it
  (`SymphonyElixir.Conductor.watch/3`), which may steer the run (`SymphonyElixir.Conductor.Steer`),
  or stop it with a question to the person.

  It looks when (`trigger/4`):

    * the run asked for a check of the plan to be waived and waits for the answer (`waiver_requested`,
      `SymphonyElixir.WaiverRequests`);
    * a step of the run ended `failed` (`step_failed`), or the same step failed again after
      an agent's turn ended (`step_failed_twice`): with no turn between, nobody had tried to fix it;
    * a step of a stepped QA pass answered `plan_mismatch` or `blocked` (`qa_step_answer`), read from
      the `result` the pass puts on the step's own `step.completed` (`SymphonyElixir.QaAgent.StepPayload`);
    * the run passed `watch.run_minutes` (`run_minutes`) or `watch.run_tokens` (`run_tokens`),
      unless it waits on a person's answer (its step's `waiting` is `answer`).

  Never more often than `watch.min_interval_minutes` per run, at most `watch.max_turns_per_run`
  turns per run, one at a time. Neither limit holds a request to waive a check, nor counts its turn:
  it is looked at as it is recorded, or as the turn under way ends. A turn that ended without
  answering it is taken again at once, and after two such turns the request gets no answer, so the
  person is asked. A turn that asked the person leaves the request waiting until they answer, then
  looks again. Turned off, the watch leaves the requests that wait without an answer. It checks the running runs on a timer and, while it is on, as each
  step of a running run is recorded (it listens to the ticket events only while on). A failed
  watch turn changes nothing for the run. It owns the steer table;
  a run that ended drops what still waited for it (`Steer.drop/1`).
  """

  use GenServer

  require Logger

  alias SymphonyElixir.{Artifacts, CommandOutput, Conductor, Config, Orchestrator, WaiverRequests}
  alias SymphonyElixir.Conductor.{Facts, Steer}
  alias SymphonyElixir.TicketEvents.{Event, StepWord}
  alias SymphonyElixirWeb.ObservabilityPubSub

  @tick_ms 30_000
  @output_chars 3_000
  @qa_answer_statuses ["plan_mismatch", "blocked"]

  @typedoc """
  One run's watch: turns run, when the last started (monotonic ms), the events already read, whether a
  turn runs, and the requests to waive a check a turn took, each with its failed turns then.
  """
  @type run_watch :: %{
          required(:turns) => non_neg_integer(),
          required(:last_ms) => integer() | nil,
          required(:seen) => MapSet.t(String.t()),
          required(:busy) => boolean(),
          optional(:issue_id) => String.t(),
          optional(:requests) => [{String.t(), non_neg_integer()}]
        }

  @typedoc "What makes the watch look: its timer, a step's end, a request to waive a check (or the end of a turn, which may have let one wait) or a person's answer."
  @type occasion :: :tick | :step | :request | :answer

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @impl true
  def init(opts) do
    Steer.create_table()
    tick_ms = Keyword.get(opts, :tick_ms, @tick_ms)
    Process.send_after(self(), :tick, tick_ms)

    {:ok,
     %{
       runs: %{},
       tick_ms: tick_ms,
       subscribe: Keyword.get(opts, :subscribe, true),
       subscribed: false,
       # On until a look finds it off, so what waited over a restart is let go when it is off after it.
       on: true,
       running: Keyword.get(opts, :running, &running/0),
       start_turn: Keyword.get(opts, :start_turn) || (&start_turn/3),
       now_ms: Keyword.get(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)
     }}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.tick_ms)
    {:noreply, look(state, nil, :tick)}
  end

  def handle_info({:ticket_event, %{type: "step.completed", issue_id: issue_id}}, state), do: {:noreply, look(state, issue_id, :step)}
  def handle_info({:ticket_event, %{type: "check.waiver_requested", issue_id: issue_id}}, state), do: {:noreply, look(state, issue_id, :request)}
  def handle_info({:ticket_event, %{type: "question.answered", issue_id: issue_id}}, state), do: {:noreply, look(state, issue_id, :answer)}

  # A request to waive a check that came while the turn ran is taken up now.
  def handle_info({:watch_done, run_id}, state) do
    case state.runs do
      %{^run_id => run_watch} ->
        runs = Map.put(state.runs, run_id, %{run_watch | busy: false})
        {:noreply, look(%{state | runs: runs}, run_watch.issue_id, :request)}

      _forgotten ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc "Whether the Conductor watches running runs (`conductor.enabled` and `conductor.watch.enabled`)."
  @spec on?() :: boolean()
  def on?, do: on?(Config.conductor_settings())

  defp on?(settings), do: settings.enabled and settings.watch.enabled

  # The running runs (all, or `issue_id`'s), each looked at; runs no longer running are forgotten.
  @spec look(map(), String.t() | nil, occasion()) :: map()
  defp look(state, issue_id, occasion) do
    settings = Config.conductor_settings()

    on? = on?(settings)
    state = listen(state, on?)
    if state.on and not on?, do: Enum.each(state.running.(), &leave_unanswered/1)
    state = %{state | on: on?}

    if on? do
      running = state.running.()
      state = if is_nil(issue_id), do: forget_ended(state, running), else: state
      running |> Enum.filter(&(is_nil(issue_id) or &1.issue_id == issue_id)) |> Enum.reduce(state, &consider(&2, &1, settings.watch, occasion))
    else
      state
    end
  end

  # With the watch off no turn will answer the requests that wait, so the step that waits hears it.
  defp leave_unanswered(%{run_id: run_id, issue_id: issue_id}) when is_binary(run_id) do
    requests = issue_id |> Facts.events() |> WaiverRequests.waiting(run_id)
    WaiverRequests.record_unanswered(issue_id, run_id, requests, "watch_off")
  end

  defp leave_unanswered(_run), do: :ok

  # The ticket events are heard only while the watch is on.
  defp listen(%{subscribe: true, subscribed: false} = state, true) do
    ObservabilityPubSub.subscribe_ticket_events()
    %{state | subscribed: true}
  end

  defp listen(%{subscribed: true} = state, false) do
    ObservabilityPubSub.unsubscribe_ticket_events()
    %{state | subscribed: false}
  end

  defp listen(state, _on?), do: state

  defp forget_ended(state, running) do
    live = MapSet.new(running, & &1.run_id)
    {ended, kept} = Map.split_with(state.runs, fn {run_id, _watch} -> not MapSet.member?(live, run_id) end)
    Enum.each(Map.keys(ended), &Steer.drop/1)
    %{state | runs: kept}
  end

  defp consider(state, %{run_id: run_id, issue_id: issue_id} = run, watch, occasion) when is_binary(run_id) do
    now = state.now_ms.()
    run_watch = Map.get(state.runs, run_id, %{turns: 0, last_ms: nil, seen: MapSet.new(), busy: false, issue_id: issue_id, requests: []})
    events = if run_watch.busy, do: [], else: Facts.events(issue_id)
    run_events = Enum.filter(events, &(&1.run_id == run_id))
    requests = new_requests(events, run, run_watch, occasion)

    with [] <- requests,
         true <- occasion != :request and may_look?(run_watch, watch, now),
         {trigger, seen} <- trigger(run_events, run, watch, run_watch.seen) do
      start_turn(state, run, trigger, %{run_watch | turns: run_watch.turns + 1, last_ms: now, seen: seen})
    else
      [_ | _] = requests ->
        # The turn reads the run's failed steps too, so they are no reason to look again.
        seen = with {_trigger, seen} <- trigger(run_events, run, watch, run_watch.seen) || run_watch.seen, do: seen
        start_turn(state, run, "waiver_requested", %{run_watch | seen: seen, requests: requests})

      _quiet ->
        put_in(state, [:runs, run_id], run_watch)
    end
  end

  defp consider(state, _run, _watch, _occasion), do: state

  defp start_turn(state, run, trigger, run_watch) do
    Logger.info("Conductor watch looks at issue_id=#{run.issue_id} run_id=#{run.run_id} trigger=#{trigger}")
    state.start_turn.(run, trigger, self())
    put_in(state, [:runs, run.run_id], %{run_watch | busy: true})
  end

  # The requests to waive a check that wait and that no turn took since they last changed. One a turn
  # took and left as it was (Symphony is about to restart, its answer could not be stored) is taken
  # again at the timer; one that waits on the Conductor's question to the person, once they answered.
  defp new_requests(_events, _run, %{busy: true}, _occasion), do: []

  defp new_requests(events, run, run_watch, occasion) do
    waiting = events |> WaiverRequests.waiting(run.run_id) |> Enum.reject(&Conductor.asked_person_since?(run.issue_id, &1))
    requests = for request <- waiting, do: {request.id, request.failed_turns}
    taken = if occasion in [:tick, :answer], do: [], else: run_watch.requests

    if requests -- taken == [], do: [], else: requests
  end

  @doc "Whether a run may be looked at now: no turn runs on it, it has turns left and the interval passed."
  @spec may_look?(run_watch(), Config.Schema.Conductor.Watch.t(), integer()) :: boolean()
  def may_look?(run_watch, watch, now_ms) do
    not run_watch.busy and run_watch.turns < watch.max_turns_per_run and
      (is_nil(run_watch.last_ms) or now_ms - run_watch.last_ms >= watch.min_interval_minutes * 60_000)
  end

  @doc """
  What makes the watch look at `run` now, from its `events` (oldest first) and its live state
  (`started_at`, `total_tokens`), with the event ids `seen` already: `{trigger, seen}` with the ids
  read now added, or nil. A failed step or a QA step's answer counts once; time and tokens count
  while they stay over the limit and the run does not wait on a person's answer.
  """
  @spec trigger([Event.t()], map(), Config.Schema.Conductor.Watch.t(), MapSet.t(String.t())) ::
          {String.t(), MapSet.t(String.t())} | nil
  def trigger(events, run, watch, seen) do
    new = Enum.reject(Enum.filter(events, &failure?/1) ++ Enum.filter(events, &qa_answer?/1), &MapSet.member?(seen, &1.id))
    seen = Enum.reduce(new, seen, &MapSet.put(&2, &1.id))

    case event_trigger(new, events) || limit_trigger(run, watch) do
      nil -> nil
      trigger -> {trigger, seen}
    end
  end

  defp event_trigger(new, events) do
    cond do
      Enum.any?(new, &(failure?(&1) and failed_twice?(&1, events))) -> "step_failed_twice"
      new_failure?(new) -> "step_failed"
      new != [] -> "qa_step_answer"
      true -> nil
    end
  end

  # A run that waits on a person's answer does nothing until it comes: its time and tokens say nothing new.
  defp limit_trigger(%{step: %{waiting: "answer"}}, _watch), do: nil

  defp limit_trigger(run, watch) do
    cond do
      minutes(run) >= watch.run_minutes -> "run_minutes"
      (run[:total_tokens] || 0) >= watch.run_tokens -> "run_tokens"
      true -> nil
    end
  end

  # A QA step's answer that says the step could not be judged is on its own `step.completed` (`result`).
  defp qa_answer?(%Event{type: "step.completed", actor: %{kind: :machine}, payload: %{result: %{} = result}}),
    do: Map.get(result, :status, Map.get(result, "status")) in @qa_answer_statuses

  defp qa_answer?(_event), do: false

  defp new_failure?(new), do: Enum.any?(new, &failure?/1)
  defp failure?(event), do: event.type == "step.completed" and event.payload[:outcome] == "failed"

  # Whether an agent's turn ended after the step's first failure of `events` and before this one; an agent
  # step's own failure is the end of such a turn.
  defp failed_twice?(failure, events) do
    {until_failure, _later} = Enum.split_while(events, &(&1.id != failure.id))

    case Enum.drop_while(until_failure, &(not (failure?(&1) and &1.payload[:step_id] == failure.payload[:step_id]))) do
      [_first_failure | since] -> Enum.any?(since ++ [failure], &agent_turn_ended?/1)
      [] -> false
    end
  end

  defp agent_turn_ended?(event),
    do: event.type == "step.completed" and event.payload[:mode] in ["delegated", "orchestrated"] and event.payload[:outcome] != "paused"

  defp minutes(%{started_at: %DateTime{} = started_at}), do: DateTime.diff(DateTime.utc_now(), started_at, :second) / 60
  defp minutes(_run), do: 0

  defp running, do: running_in(Orchestrator.snapshot())

  @doc "The running runs of an orchestrator `snapshot`; none while it can't answer (`:timeout`, `:unavailable`)."
  @spec running_in(map() | atom()) :: [map()]
  def running_in(%{running: running}) when is_list(running), do: running
  def running_in(_unavailable), do: []

  # The turn runs on its own: whatever it does, it tells the watch it is done.
  defp start_turn(run, trigger, watch) do
    Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn ->
      try do
        Conductor.watch(run, trigger, [])
      after
        send(watch, {:watch_done, run.run_id})
      end
    end)
  end

  @doc "The live state a watch turn reads of `run` besides the facts: kind, model, steps, the step it is on, its newest lines, elapsed time and tokens."
  @spec live(map(), [Event.t()]) :: map()
  def live(run, events) do
    completed = for %Event{type: "step.completed"} = step <- events, do: step.payload[:step_id]

    %{
      run_id: run.run_id,
      kind: run_profile(run, :kind),
      model: run_profile(run, :model),
      harness: run_profile(run, :harness),
      steps: for(%Event{type: "step.completed"} = step <- events, do: %{event_id: step.id, step_id: step.payload[:step_id], outcome: StepWord.word(step.payload)}),
      failed_step: failed_step(events),
      current_step: events |> Enum.filter(&(&1.type == "step.started" and &1.payload[:step_id] not in completed)) |> List.last() |> current_step(),
      newest_lines: run |> Map.get(:transcript_buffer, []) |> Enum.take(-20) |> Enum.map(&line/1),
      elapsed_minutes: round(minutes(run)),
      tokens: run[:total_tokens]
    }
  end

  # The newest step that ended `failed`: its id, title, reason and the start and the end of what says why: the report
  # its `step.completed` carries (`reason_detail`), else the `step_output` artifact a machine step keeps (an
  # agent step keeps none).
  defp failed_step(events) do
    case events |> Enum.filter(&failure?/1) |> List.last() do
      nil ->
        nil

      %Event{payload: payload} = event ->
        %{step_id: payload[:step_id], title: payload[:title], reason: Facts.cut(payload[:reason], 300), output: step_output(event)}
    end
  end

  defp step_output(%Event{payload: %{reason_detail: report}}) when is_binary(report), do: start_and_end(report)

  defp step_output(%Event{artifacts: artifacts}) do
    Enum.find_value(artifacts, fn id ->
      with {:ok, %{kind: "step_output"}} <- Artifacts.get(id),
           {:ok, path} <- Artifacts.path(id),
           {:ok, text} <- File.read(path) do
        text |> String.replace_invalid() |> start_and_end()
      else
        _unreadable -> nil
      end
    end)
  end

  # Either end of an output may be what says why.
  defp start_and_end(text), do: text |> String.trim() |> CommandOutput.keep_head_and_tail(@output_chars) |> Facts.cut(@output_chars)

  defp run_profile(run, key), do: run |> Map.get(:run_profile) |> Kernel.||(%{}) |> Map.get(key) |> to_string_or_nil()

  defp to_string_or_nil(nil), do: nil
  defp to_string_or_nil(value), do: to_string(value)

  defp current_step(%Event{payload: payload}), do: %{step_id: payload[:step_id], title: payload[:title], mode: payload[:mode]}
  defp current_step(nil), do: nil

  defp line(line) when is_binary(line), do: Facts.cut(line, 300)
  defp line(%{} = line), do: line |> Map.get(:message, Map.get(line, "message", inspect(line))) |> to_string() |> Facts.cut(300)
  defp line(line), do: line |> inspect() |> Facts.cut(300)
end
