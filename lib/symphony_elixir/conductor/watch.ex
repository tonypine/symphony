defmodule SymphonyElixir.Conductor.Watch do
  @moduledoc """
  The Conductor's watch over running runs (`conductor.watch`, off by default): it looks at a running
  run when something says it may need steering, and runs a Conductor turn on it
  (`SymphonyElixir.Conductor.watch/3`), which may steer the run (`SymphonyElixir.Conductor.Steer`),
  or stop it with a question to the person.

  It looks for a reason of these (`reasons/4`):

    * the run asked for a check of the plan to be waived and waits for the answer (`waiver_requested`,
      `SymphonyElixir.WaiverRequests`);
    * the same step failed again after an agent's turn ended (`step_failed_twice`): with no turn
      between, nobody had tried to fix it;
    * a step ended `failed` and nothing has decided what comes next (`step_failed`). A coding run's
      failed step names the step its walk goes on at (`returns_to`): the run is already on its way to
      fix it, or to try again, so a look could change nothing;
    * a step of a stepped QA pass answered `plan_mismatch` or `blocked` (`qa_step_answer`), read from
      the `result` the pass puts on the step's own `step.completed` (`SymphonyElixir.QaAgent.StepPayload`);
    * the run passed `watch.run_minutes` (`run_minutes`) or `watch.run_tokens` (`run_tokens`),
      unless it waits on a person's answer (its step's `waiting` is `answer`): once at the limit, then
      once each time it doubled.

  A failure counts while it stands: one whose step passed since is over.

  The event is what makes it look: a reason is taken up as its step's end is recorded, or as the turn
  under way ends. `watch.min_interval_minutes` holds only another look for the same reason (`due?/4`), which the
  timer then takes. A run gets at most `watch.max_turns_per_run` turns, one at a time; a turn no
  provider could take now is none, and its reasons are taken up again at the timer. Neither limit holds
  a request to waive a check, nor counts its turn. A turn that ended without
  answering it is taken again at once, and after two such turns the request gets no answer, so the
  person is asked. A turn that asked the person leaves the request waiting until they answer, then
  looks again. Turned off, the watch leaves the requests that wait without an answer. It checks the running runs on a timer and, while it is on, as each
  step of a running run is recorded (it listens to the ticket events only while on). A failed
  watch turn changes nothing for the run. It owns the steer table;
  a run that ended drops what still waited for it (`Steer.drop/1`).
  """

  use GenServer

  require Logger

  alias SymphonyElixir.{Artifacts, CommandOutput, Conductor, Config, Orchestrator, RunKind, WaiverRequests}
  alias SymphonyElixir.Conductor.{Facts, Steer}
  alias SymphonyElixir.TicketEvents.{Event, StepWord}
  alias SymphonyElixirWeb.ObservabilityPubSub

  @tick_ms 30_000
  @output_chars 3_000
  @qa_answer_statuses ["plan_mismatch", "blocked"]
  # Where a failed step's `returns_to` says the run ends there (`SymphonyElixir.PhaseSteps`).
  @run_ends "end"

  @typedoc """
  Why the watch looks at a run, and at what: the step that failed or answered, or how many times the
  run's minutes or tokens doubled since their limit.
  """
  @type reason :: {trigger :: String.t(), about :: String.t() | non_neg_integer()}

  @typedoc """
  One run's watch: turns run, when each reason was last looked at (monotonic ms), the events already
  read, whether a turn runs (`before_turn` is then what a turn that never ran gives back), and the
  requests to waive a check a turn took, each with its failed turns then.
  """
  @type run_watch :: %{
          required(:turns) => non_neg_integer(),
          required(:looked_ms) => %{reason() => integer()},
          required(:seen) => MapSet.t(String.t()),
          required(:busy) => boolean(),
          optional(:before_turn) => map(),
          optional(:issue_id) => String.t(),
          optional(:requests) => [{String.t(), non_neg_integer()}]
        }

  @typedoc "What makes the watch look: its timer, a step's end, a request to waive a check, the end of a turn (which may have let either wait) or a person's answer."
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

  # What came while the turn ran is taken up now.
  def handle_info({:watch_done, run_id}, state) do
    case state.runs do
      %{^run_id => %{busy: true} = run_watch} ->
        {:noreply, look(put_in(state, [:runs, run_id], %{run_watch | busy: false}), run_watch.issue_id, :request)}

      _forgotten ->
        {:noreply, state}
    end
  end

  # No provider took the turn: nothing was looked at, and the timer looks again.
  def handle_info({:turn_not_run, run_id}, state) do
    case state.runs do
      %{^run_id => %{busy: true} = run_watch} ->
        {:noreply, put_in(state, [:runs, run_id], Map.merge(%{run_watch | busy: false}, run_watch.before_turn))}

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
    case Map.get(state.runs, run_id) || %{turns: 0, looked_ms: %{}, seen: MapSet.new(), busy: false, issue_id: issue_id, requests: []} do
      %{busy: true} -> state
      run_watch -> look_if_needed(state, run, run_watch, watch, occasion)
    end
  end

  defp consider(state, _run, _watch, _occasion), do: state

  defp look_if_needed(state, run, run_watch, watch, occasion) do
    now_ms = state.now_ms.()
    events = Facts.events(run.issue_id)
    run_events = Enum.filter(events, &(&1.run_id == run.run_id))
    reasons = reasons(run_events, run, watch, run_watch.seen)
    # A turn reads the whole run, so each reason that stands now is looked at by it.
    looked = %{
      run_watch
      | seen: MapSet.union(run_watch.seen, read_ids(run_events)),
        looked_ms: Enum.reduce(reasons, run_watch.looked_ms, &Map.put(&2, &1, now_ms))
    }

    case {new_requests(events, run, run_watch, occasion), Enum.find(reasons, &due?(&1, run_watch, watch, now_ms))} do
      {[_ | _] = requests, _reason} -> start_turn(state, run, "waiver_requested", run_watch, %{looked | requests: requests})
      {[], {trigger, _about}} -> start_turn(state, run, trigger, run_watch, %{looked | turns: run_watch.turns + 1})
      {[], nil} -> put_in(state, [:runs, run.run_id], run_watch)
    end
  end

  defp start_turn(state, run, trigger, before, run_watch) do
    Logger.info("Conductor watch looks at issue_id=#{run.issue_id} run_id=#{run.run_id} trigger=#{trigger}")
    state.start_turn.(run, trigger, self())
    before_turn = Map.take(before, [:turns, :looked_ms, :seen])
    put_in(state, [:runs, run.run_id], Map.merge(run_watch, %{busy: true, before_turn: before_turn}))
  end

  # The requests to waive a check that wait and that no turn took since they last changed. One a turn
  # took and left as it was (Symphony is about to restart, its answer could not be stored) is taken
  # again at the timer; one that waits on the Conductor's question to the person, once they answered.
  defp new_requests(events, run, run_watch, occasion) do
    waiting = events |> WaiverRequests.waiting(run.run_id) |> Enum.reject(&Conductor.asked_person_since?(run.issue_id, &1))
    requests = for request <- waiting, do: {request.id, request.failed_turns}
    taken = if occasion in [:tick, :answer], do: [], else: run_watch.requests

    if requests -- taken == [], do: [], else: requests
  end

  @doc """
  Whether `reason` is looked at now: the run has turns left, and the interval passed since the last
  look for the same reason. A limit at the same doubling is never looked at twice.
  """
  @spec due?(reason(), run_watch(), Config.Schema.Conductor.Watch.t(), integer()) :: boolean()
  def due?(reason, run_watch, watch, now_ms) do
    run_watch.turns < watch.max_turns_per_run and
      case {reason, run_watch.looked_ms} do
        {{_trigger, doublings}, %{^reason => _looked_ms}} when is_integer(doublings) -> false
        {_reason, %{^reason => looked_ms}} -> now_ms - looked_ms >= watch.min_interval_minutes * 60_000
        _never_looked -> true
      end
  end

  @doc """
  Why the watch would look at `run` now, the strongest reason first, from its `events` (oldest
  first) and its live state (`run_profile`, `started_at`, `total_tokens`); the events whose ids are
  in `seen` are read already. A step's newest end alone counts, so a failure its step passed since is
  none, nor is a first one whose handling the run's walk decided.
  """
  @spec reasons([Event.t()], map(), Config.Schema.Conductor.Watch.t(), MapSet.t(String.t())) :: [reason()]
  def reasons(events, run, watch, seen) do
    new = &(not MapSet.member?(seen, &1.id))
    failures = events |> Enum.filter(&(&1.type == "step.completed")) |> newest_of_each_step() |> Enum.filter(&(failure?(&1) and new.(&1)))
    {twice, once} = Enum.split_with(failures, &failed_twice?(&1, events))
    undecided = Enum.reject(once, &walk_decided?(&1, run))
    answers = Enum.filter(events, &(qa_answer?(&1) and new.(&1)))

    about_steps =
      for {trigger, ends} <- [{"step_failed_twice", twice}, {"step_failed", undecided}, {"qa_step_answer", answers}],
          step_end <- ends,
          do: {trigger, step_end.payload[:step_id]}

    Enum.uniq(about_steps) ++ limit_reasons(run, watch)
  end

  defp newest_of_each_step(ends), do: ends |> Enum.reverse() |> Enum.uniq_by(& &1.payload[:step_id]) |> Enum.reverse()

  # A coding run's walk goes on at the step its failed step names, unless it ends there. A QA pass
  # goes on too, but to its next step: nobody fixes what failed.
  defp walk_decided?(failure, run) do
    run_profile(run, :kind) in Enum.map(RunKind.coding_kinds(), &Atom.to_string/1) and
      failure.payload[:returns_to] not in [nil, @run_ends]
  end

  # The events a turn that starts now reads and that would otherwise be a reason to look.
  defp read_ids(events), do: for(event <- events, failure?(event) or qa_answer?(event), into: MapSet.new(), do: event.id)

  # A run that waits on a person's answer does nothing until it comes: its time and tokens say nothing new.
  defp limit_reasons(%{step: %{waiting: "answer"}}, _watch), do: []

  defp limit_reasons(run, watch) do
    limits = [
      {"run_minutes", minutes(run), watch.run_minutes},
      {"run_tokens", run[:total_tokens] || 0, watch.run_tokens}
    ]

    for {trigger, spent, limit} <- limits, spent >= limit, do: {trigger, doublings(spent, limit)}
  end

  # How many times `spent` doubled since it was `limit`.
  defp doublings(spent, limit) when spent < limit * 2, do: 0
  defp doublings(spent, limit), do: 1 + doublings(spent, limit * 2)

  # A QA step's answer that says the step could not be judged is on its own `step.completed` (`result`).
  defp qa_answer?(%Event{type: "step.completed", actor: %{kind: :machine}, payload: %{result: %{} = result}}),
    do: Map.get(result, :status, Map.get(result, "status")) in @qa_answer_statuses

  defp qa_answer?(_event), do: false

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
      catch
        kind, reason ->
          send(watch, {:watch_done, run.run_id})
          :erlang.raise(kind, reason, __STACKTRACE__)
      else
        ran -> send(watch, {if(ran == :not_run, do: :turn_not_run, else: :watch_done), run.run_id})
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
