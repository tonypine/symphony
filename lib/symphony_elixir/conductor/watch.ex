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
      fix it, or to try again, so a look could change nothing. One that ends the run (`returns_to` is
      `end`, a second failure on the same inputs, say) is none of these: no turn is left to steer;
    * the ticket fixes a workflow that failed on `main`, and the workflow failed there again after the ticket's
      plan was written (`main_failed_again`, `SymphonyElixir.MainWorkflows.RunNote`): the plan may cover less
      than what fails. Each failure is looked at once, on whichever run of the ticket is going, and not counted;
    * a step of a stepped QA pass answered `plan_mismatch` or `blocked` (`qa_step_answer`), read from
      the `result` the pass puts on the step's own `step.completed` (`SymphonyElixir.QaAgent.StepPayload`);
    * the run passed `watch.run_minutes` (`run_minutes`) or `watch.run_tokens` (`run_tokens`),
      unless it waits on a person's answer (its step's `waiting` is `answer`): once at the limit, then
      once each time it doubled.

  A failure counts while it stands: one whose step passed since is over.

  The event is what makes it look: a reason is taken up as its step's end is recorded, or as the turn
  under way ends. `watch.min_interval_minutes` holds only another look for the same reason (`due?/4`), which the
  timer then takes. A run gets at most `watch.max_turns_per_run` looks at failures and answers, one turn at
  a time. A look at the run's minutes or tokens is not counted: their doubling bounds them. A turn no
  provider could take, or that its provider's usage limit cut, is no look, and its reasons are taken up
  again at the timer. Neither limit holds a request to waive a check, nor counts its turn.

  What was looked at is read from the ticket's record (`looked/2`): each turn's `run.started` says the run it
  watched, what made it look and what it read, so a restart of Symphony changes nothing. A turn that ended without
  answering it is taken again at once, and after two such turns the request gets no answer, so the
  person is asked. A turn stopped from outside (its task killed) says nothing itself: the watch hears of it from
  the task's exit, records its end with the cause (`Conductor.record_stopped_watch/3`) as a turn not taken, and the
  timer looks again. A turn that asked the person leaves the request waiting until they answer, then
  looks again. Turned off, the watch leaves the requests that wait without an answer. It checks the running runs on a timer and, while it is on, as each
  step of a running run and each note on its ticket is recorded (it listens to the ticket events only while on). A failed
  watch turn changes nothing for the run. It owns the steer table;
  a run that ended drops what still waited for it (`Steer.drop/1`).
  """

  use GenServer

  require Logger

  alias SymphonyElixir.{Artifacts, CommandOutput, Conductor, Config, Orchestrator, RunKind, WaiverRequests}
  alias SymphonyElixir.Conductor.{Facts, Steer}
  alias SymphonyElixir.MainWorkflows.RunNote
  alias SymphonyElixir.TicketEvents.{Event, StepWord}
  alias SymphonyElixirWeb.ObservabilityPubSub

  @tick_ms 30_000
  @output_chars 3_000
  @qa_answer_statuses ["plan_mismatch", "blocked"]
  # Where a failed step's `returns_to` says the run ends there (`SymphonyElixir.PhaseSteps`).
  @run_ends "end"
  # The triggers whose looks `max_turns_per_run` counts.
  @counted_triggers ["step_failed_twice", "step_failed", "qa_step_answer"]
  @main_failed "main_failed_again"

  @typedoc """
  Why the watch looks at a run, and at what: the step that failed or answered, the event that says the
  workflow failed again on `main`, or how many times the run's minutes or tokens doubled since their limit.
  """
  @type reason :: {trigger :: String.t(), about :: String.t() | non_neg_integer()}

  @typedoc """
  One look at a run as its Conductor turn records it (`look/4`): the watched run, what made Symphony look,
  every reason that stood, each a `trigger` and what it is `about`, and the run's newest event the turn read.
  """
  @type look :: %{
          run_id: String.t(),
          trigger: String.t(),
          reasons: [%{trigger: String.t(), about: String.t() | non_neg_integer()}],
          read_to: String.t() | nil
        }

  @typedoc """
  What the turns on a run looked at (`looked/2`): how many looks there were, how many of them count toward
  `max_turns_per_run`, when each reason was last looked at, and the ids of the run's events they read.
  """
  @type looked :: %{
          looks: non_neg_integer(),
          counted: non_neg_integer(),
          reasons: %{reason() => DateTime.t()},
          seen: MapSet.t(String.t())
        }

  @typedoc """
  What this process holds of a running run: whether a turn on it runs, and the requests to waive a check a
  turn took, each with its failed turns then.
  """
  @type run_watch :: %{busy: boolean(), issue_id: String.t(), requests: [{String.t(), non_neg_integer()}]}

  @typedoc "What makes the watch look: its timer, a step's end or a note on the ticket, a request to waive a check, the end of a turn (which may have let either wait) or a person's answer."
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
       # The run each turn's task looks at, by the monitor of the task.
       tasks: %{},
       # What each turn told it used so far, by its run and its prompt, for one stopped from outside.
       usage: %{},
       tick_ms: tick_ms,
       subscribe: Keyword.get(opts, :subscribe, true),
       subscribed: false,
       # On until a look finds it off, so what waited over a restart is let go when it is off after it.
       on: true,
       running: Keyword.get(opts, :running, &running/0),
       start_turn: Keyword.get(opts, :start_turn) || (&start_turn/3),
       now: Keyword.get(opts, :now, &DateTime.utc_now/0)
     }}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.tick_ms)
    {:noreply, look(state, nil, :tick)}
  end

  def handle_info({:ticket_event, %{type: type, issue_id: issue_id}}, state) when type in ["step.completed", "note"],
    do: {:noreply, look(state, issue_id, :step)}

  def handle_info({:ticket_event, %{type: "check.waiver_requested", issue_id: issue_id}}, state), do: {:noreply, look(state, issue_id, :request)}
  def handle_info({:ticket_event, %{type: "question.answered", issue_id: issue_id}}, state), do: {:noreply, look(state, issue_id, :answer)}

  # What came while the turn ran is taken up now.
  def handle_info({:watch_done, run_id}, state) do
    state = forget_task(state, run_id)

    case state.runs do
      %{^run_id => %{busy: true} = run_watch} ->
        {:noreply, look(put_in(state, [:runs, run_id], %{run_watch | busy: false}), run_watch.issue_id, :request)}

      _forgotten ->
        {:noreply, state}
    end
  end

  # The turn looked at nothing (no provider took it to its end, or it could not be planned): the timer looks again.
  def handle_info({:turn_not_run, run_id}, state), do: {:noreply, state |> forget_task(run_id) |> free(run_id)}

  # A turn's task that ended without a word was stopped from outside.
  def handle_info({:DOWN, monitor, :process, _pid, reason}, state) when is_map_key(state.tasks, monitor) do
    {run, tasks} = Map.pop!(state.tasks, monitor)
    {usage, left} = Map.pop(state.usage, run.run_id, %{})
    Conductor.record_stopped_watch(run, reason, usage)
    {:noreply, free(%{state | tasks: tasks, usage: left}, run.run_id)}
  end

  def handle_info({:turn_usage, run_id, prompt, usage}, state),
    do: {:noreply, put_in(state, [:usage, Access.key(run_id, %{}), prompt], usage)}

  def handle_info(_message, state), do: {:noreply, state}

  # The task said how its turn ended, so its exit says nothing more.
  defp forget_task(state, run_id) do
    {ended, tasks} = Map.split_with(state.tasks, fn {_monitor, run} -> run.run_id == run_id end)
    Enum.each(Map.keys(ended), &Process.demonitor(&1, [:flush]))
    %{state | tasks: tasks, usage: Map.delete(state.usage, run_id)}
  end

  # No turn looks at the run any more; one that ended meanwhile is forgotten already.
  defp free(state, run_id) do
    case state.runs do
      %{^run_id => run_watch} -> put_in(state, [:runs, run_id], %{run_watch | busy: false})
      _forgotten -> state
    end
  end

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
    case Map.get(state.runs, run_id) || %{busy: false, issue_id: issue_id, requests: []} do
      %{busy: true} -> state
      run_watch -> look_if_needed(state, run, run_watch, watch, occasion)
    end
  end

  defp consider(state, _run, _watch, _occasion), do: state

  defp look_if_needed(state, run, run_watch, watch, occasion) do
    events = Facts.events(run.issue_id)
    looked = looked(events, run.run_id)
    reasons = main_failures(events, run) ++ (events |> Enum.filter(&(&1.run_id == run.run_id)) |> reasons(run, watch, looked.seen))

    case {new_requests(events, run, run_watch, occasion), Enum.find(reasons, &due?(&1, looked, watch, state.now.()))} do
      {[_ | _] = requests, _reason} -> start_turn(state, run, "waiver_requested", %{run_watch | requests: requests})
      {[], {trigger, _about}} -> start_turn(state, run, trigger, run_watch)
      {[], nil} -> put_in(state, [:runs, run.run_id], run_watch)
    end
  end

  defp start_turn(state, run, trigger, run_watch) do
    Logger.info("Conductor watch looks at issue_id=#{run.issue_id} run_id=#{run.run_id} trigger=#{trigger}")
    state = watch_task(state, run, state.start_turn.(run, trigger, self()))
    put_in(state, [:runs, run.run_id], %{run_watch | busy: true})
  end

  defp watch_task(state, run, {:ok, pid}) when is_pid(pid), do: put_in(state, [:tasks, Process.monitor(pid)], run)
  defp watch_task(state, _run, _started), do: state

  @doc """
  The look at `run` a turn that `trigger` started takes, for its record: every reason that stands in `events`
  (the ticket's, oldest first, as the turn reads them), since a turn reads the whole run.
  """
  @spec look([Event.t()], map(), String.t(), Config.Schema.Conductor.Watch.t()) :: look()
  def look(events, %{run_id: run_id} = run, trigger, watch) do
    run_events = Enum.filter(events, &(&1.run_id == run_id))
    reasons = main_failures(events, run) ++ reasons(run_events, run, watch, looked(events, run_id).seen)
    newest = List.last(run_events)
    %{run_id: run_id, trigger: trigger, reasons: for({trigger, about} <- reasons, do: %{trigger: trigger, about: about}), read_to: newest && newest.id}
  end

  @doc """
  What the Conductor's turns on the run `run_id` looked at, read from the ticket's `events` (oldest first): a
  turn's look is on its `run.started` (`signal_details.watch`). A turn is a look once it ended, however it did;
  one its provider did not take to its end or whose task was stopped (`signal_details.not_taken` on its
  `run.ended`), or that stopped with Symphony, is none.
  """
  @spec looked([Event.t()], String.t()) :: looked()
  def looked(events, run_id) do
    looks = for {_at, %{run_id: ^run_id}} = look <- looks(events), do: look
    run_event_ids = for %Event{run_id: ^run_id, id: id} <- events, do: id

    %{
      looks: length(looks),
      counted: Enum.count(looks, fn {_at, look} -> look.trigger in @counted_triggers end),
      reasons: for({at, look} <- looks, reason <- look.reasons, into: %{}, do: {{reason.trigger, reason.about}, at}),
      seen: for({_at, look} <- looks, id <- read_ids(run_event_ids, look.read_to), into: MapSet.new(), do: id)
    }
  end

  # The looks at every run of the ticket, each with when it started.
  defp looks(events) do
    ended = for %Event{type: "run.ended"} = ended <- events, is_nil(details(ended)[:not_taken]), into: MapSet.new(), do: ended.run_id

    for %Event{type: "run.started", at: at} = started <- events,
        %{watch: look} <- [details(started)],
        MapSet.member?(ended, started.run_id),
        do: {at, look}
  end

  defp details(%Event{payload: payload}), do: Map.get(payload, :signal_details) || %{}

  # The run's events up to the newest one a turn read.
  defp read_ids(run_event_ids, read_to) do
    case Enum.find_index(run_event_ids, &(&1 == read_to)) do
      nil -> []
      index -> Enum.take(run_event_ids, index + 1)
    end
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
  Whether `reason` is looked at now (`now`), after what was `looked` at. A failure or an answer is while the run
  has counted looks left and the interval passed since the last look for the same one; a limit is once at each
  doubling, however many looks the run had, and a failure on `main` at once.
  """
  @spec due?(reason(), looked(), Config.Schema.Conductor.Watch.t(), DateTime.t()) :: boolean()
  def due?({_trigger, doublings} = reason, looked, _watch, _now) when is_integer(doublings), do: not is_map_key(looked.reasons, reason)

  def due?({@main_failed, _note}, _looked, _watch, _now), do: true

  def due?(reason, looked, watch, now) do
    looked_at = looked.reasons[reason]
    looked.counted < watch.max_turns_per_run and (is_nil(looked_at) or DateTime.diff(now, looked_at, :second) >= watch.min_interval_minutes * 60)
  end

  # The failures on `main` the ticket's plan was written without (one with no plan: that came since the run started)
  # and no look at any of its runs took.
  defp main_failures(events, run) do
    taken = for {_at, look} <- looks(events), %{trigger: @main_failed, about: note} <- look.reasons, do: note
    for event <- since_plan(events, run), RunNote.failure?(event), event.id not in taken, do: {@main_failed, event.id}
  end

  defp since_plan(events, run) do
    case events |> Enum.reverse() |> Enum.split_while(&(&1.type != "plan.written")) do
      {_newest_first, []} -> Enum.filter(events, &since_start?(&1, run))
      {newest_first, _plan_and_before} -> Enum.reverse(newest_first)
    end
  end

  defp since_start?(event, %{started_at: %DateTime{} = started_at}), do: DateTime.after?(event.at, started_at)
  defp since_start?(_event, _run), do: false

  @doc """
  Why the watch would look at `run` now, the strongest reason first, from its `events` (oldest
  first) and its live state (`run_profile`, `started_at`, `total_tokens`); the events whose ids are
  in `seen` are read already. A step's newest end alone counts, so a failure its step passed since is
  none, nor is a first one whose handling the run's walk decided, nor one that ends the run.
  """
  @spec reasons([Event.t()], map(), Config.Schema.Conductor.Watch.t(), MapSet.t(String.t())) :: [reason()]
  def reasons(events, run, watch, seen) do
    new = &(not MapSet.member?(seen, &1.id))
    ends = events |> Enum.filter(&(&1.type == "step.completed")) |> newest_of_each_step()
    failures = Enum.filter(ends, &(failure?(&1) and new.(&1) and not ends_run?(&1, run)))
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

  # A coding run's walk goes on at the step its failed step names. A QA pass goes on too, but to its next
  # step: nobody fixes what failed.
  defp walk_decided?(failure, run), do: coding?(run) and is_binary(failure.payload[:returns_to])

  # A QA pass's step may say `end` too, and the pass goes on to its next step all the same.
  defp ends_run?(failure, run), do: run_profile(run, :kind) != "qa" and failure.payload[:returns_to] == @run_ends

  defp coding?(run), do: run_profile(run, :kind) in Enum.map(RunKind.coding_kinds(), &Atom.to_string/1)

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

  # The turn runs on its own: whatever it does, it tells the watch it is over. One stopped from outside can't,
  # and the watch hears its task's exit.
  defp start_turn(run, trigger, watch) do
    Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn ->
      try do
        Conductor.watch(run, trigger, usage_told: &send(watch, {:turn_usage, run.run_id, &1, &2}))
      catch
        kind, reason ->
          send(watch, {:turn_not_run, run.run_id})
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
