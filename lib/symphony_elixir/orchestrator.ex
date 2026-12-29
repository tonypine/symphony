defmodule SymphonyElixir.Orchestrator do
  @moduledoc """
  Polls Linear and dispatches repository copies to Codex-backed workers.
  """

  use GenServer
  require Logger
  import Bitwise, only: [<<<: 2]

  alias SymphonyElixir.{
    AgentProcesses,
    AgentProviders,
    AgentRunner,
    AgentTelemetry,
    Artifacts,
    AuditLog,
    BuildInfo,
    CiPoller,
    CiWait,
    Conductor,
    ConductorGate,
    Config,
    Connected,
    DispatchLoop,
    ErrorSentence,
    FailureCause,
    Handoff,
    Harnesses,
    IdlePark,
    Initiatives,
    InstructionsHold,
    MainWorkflows,
    Notifications,
    Pauses,
    Providers,
    ProviderUsage,
    PrReviewPoller,
    PrRun,
    PrWatch,
    Quality,
    QualityGate,
    Questions,
    ReleaseBuild,
    RetiredStates,
    RuleActions,
    RunKind,
    RunStore,
    Secret,
    SelfHeal,
    SetupBlock,
    ShippedToday,
    SignInHold,
    StartNow,
    StateMachine,
    StateProvisioning,
    StatusDashboard,
    SubIssueWait,
    TicketEvents,
    TicketObservation,
    TicketPullRequest,
    TicketRecord,
    TicketSignals,
    TicketState,
    TokenBudget,
    Tracker,
    TransitionGuard,
    UpdateHold,
    UpdateWindow,
    URLUtils,
    UsageLimit,
    UsageReadings,
    Verification,
    WorkflowRenderHold,
    Workspace,
    WorkspaceHead,
    WorkspaceRebuild,
    WorkspaceRemoval
  }

  alias SymphonyElixir.Artifacts.Transcript
  alias SymphonyElixir.Conductor.Facts, as: ConductorFacts
  alias SymphonyElixir.Conductor.Grooming
  alias SymphonyElixir.Conductor.Message, as: ConductorMessage
  alias SymphonyElixir.Conductor.PlanTrace
  alias SymphonyElixir.Conductor.Tree, as: ConductorTree
  alias SymphonyElixir.Config.{Cache, Schema}
  alias SymphonyElixir.Dispatch.{Candidates, DependsOn, HostHold, HostRunHold, Order, Queue, Settings, Settle, Slots}
  alias SymphonyElixir.EpicReview.MainCi
  alias SymphonyElixir.GitHubRunners
  alias SymphonyElixir.Infrastructure.HostVmReplace
  alias SymphonyElixir.Linear.{Client, Issue, RateLimit, TransientRetry, Usage}
  alias SymphonyElixir.Pauses.Dependencies
  alias SymphonyElixir.PhaseSteps.LocalSink
  alias SymphonyElixir.PrWatch.StalledRun
  alias SymphonyElixir.RemoteRuns.{CloneFailures, Control, Dispatcher, FinishedRun, HostRun, RunnerLoss, SetupSteps}
  alias SymphonyElixir.RemoteRuns.{SandboxRemoval, SessionTranscripts}
  alias SymphonyElixir.Routing.PollLog
  alias SymphonyElixir.Situation.Recorder, as: SituationRecorder
  alias SymphonyElixir.TicketEvents.{EchoCleanup, RunEnds}
  alias SymphonyElixirWeb.ObservabilityPubSub

  @continuation_retry_delay_ms 1_000
  @failure_retry_base_ms 10_000
  # The ends a run has for a reason Symphony knows and answers by itself: not failures (`failure?/1`).
  @known_ends [
    :stopped,
    :host_held,
    :host_restarted,
    :out_of_memory,
    :symphony_unreachable,
    :usage_limited,
    :model_api_unreachable,
    :linear_unavailable,
    :ci_pending,
    :instructions_behind,
    :workflow_unrenderable,
    :budget_exhausted
  ]
  # The `exit` of a run that handed its work off.
  @handoff_exit "handoff"
  # The control API authenticates one shared token, so a Pause or Resume is the Director's.
  @director_setter %{kind: :person, name: "Director"}
  # Symphony sets an update's pause itself once the moment it picks has come (`SymphonyElixir.UpdateWindow`).
  @update_setter %{kind: :symphony, name: "Symphony"}
  # A transient Linear error (timeout, refused connection, 5xx) is not the issue's
  # fault: retry soon, without failure backoff. A rate limit waits for its pause.
  @linear_wait_retry_delay_ms 5_000
  # An epic review waiting for CI on the commit it reviews: not the issue's fault either, and CI takes
  # minutes, so the review is started again after a fixed wait, without failure backoff.
  @ci_wait_retry_delay_ms 60_000
  # Slightly above the dashboard render interval so "checking now…" can render.
  @poll_transition_render_delay_ms 20
  # A repo Symphony's own moves force due is polled for them at most once per window: moves made
  # before that poll starts share it, and a move made after it started, inside the window, gets one
  # more poll at the window's end.
  @forced_poll_window_ms 2_000
  @default_transcript_buffer_size 200
  @default_snapshot_publish_ms 500
  @slow_callback_ms 1_000
  @running_metadata_persist_ms 5_000
  @stop_session_cleanup_timeout_ms 5_000
  @fresh_dispatch_state_grace_ms 120_000
  # A landing session can see its issue turn terminal (for example Linear's
  # "PR merged -> Done" automation) before it ends its last turn.
  @merging_state "merging"
  # The dispatch-skipped reason of a ticket Linear created a moment ago (`Dispatch.Settle`).
  @settle_reason "waiting for its relations: Linear created it a moment ago"
  # A ticket's slot as the dispatch order and the log name it: there is one kind of slot.
  # The error of a run Symphony stopped with no reason of its own.
  @stopped_by_symphony "Symphony stopped the run."
  @slot_label "shared"
  @slots_full_reason "work slots full"
  # The reviewer state, as the fallback when a repo's settings are unavailable.
  @code_review_state "Code Review"
  # The QA state, the fallback when a repo's settings are unavailable.
  @qa_state "QA"
  # The state a Todo ticket is claimed into before its run starts (`start_issue/3`).
  @start_in_progress_state "In Progress"
  # The ledger signal recorded when a QA ticket's head is not green.
  @qa_head_not_green_signal "qa_head_not_green"
  # The ledger signal recorded when a Code Review ticket has no reviewer to run;
  # `SymphonyElixir.CodeReview` records the same name when it refuses to review.
  @code_review_reviewer_disabled_signal "code_review_reviewer_disabled"
  # The ledger signal recorded when a dispatch pass walks past a ticket, for the reason a gate gives,
  # and gives a free slot to a ticket lower in the queue (`note_passed_over/3`).
  @passed_over_signal "passed_over"
  # Why a retry whose ticket holds no slot waits for one while a slot is free: a ticket ahead of it in
  # the queue may take it (`behind_in_queue?/2`).
  @queue_turn_reason "a free slot goes to the first ticket in queue order"
  @merging_terminal_grace_ms 300_000
  @snapshot_table :symphony_orchestrator_snapshot
  @snapshot_key :current
  @snapshot_timing_key :timing
  @repo_poll_cold_failure_warm_after 3
  @empty_codex_totals %{
    input_tokens: 0,
    uncached_input_tokens: 0,
    cached_input_tokens: 0,
    cache_creation_input_tokens: 0,
    output_tokens: 0,
    total_tokens: 0,
    seconds_running: 0
  }

  defmodule State do
    @moduledoc """
    Runtime state for the orchestrator polling loop.
    """

    # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
    defstruct [
      :repo_key,
      :poll_interval_ms,
      :max_concurrent_agents,
      :next_poll_due_at_ms,
      :poll_check_in_progress,
      :tick_timer_ref,
      :tick_token,
      :watchdog_timer_ref,
      :watchdog_token,
      :startup_workspace_lifecycle_task_ref,
      :repo_poll_task_ref,
      :linear_requests_last_poll,
      linear_requests_mark: 0,
      running: %{},
      completed: MapSet.new(),
      completed_run_metadata: %{},
      shipped: %{},
      watching: %{},
      conflicts: %{},
      repo_poll_cache: %{},
      # What the poll files a ticket it has not seen under (`TicketObservation.observe/3`'s options):
      # none, so a new Linear issue gets a Symphony-issued identity. Only the poll's test entry sets it.
      poll_filing: [],
      repo_poll_due_at_ms: %{},
      repo_poll_forced: MapSet.new(),
      repo_poll_forced_at_ms: %{},
      claimed: MapSet.new(),
      retry_attempts: %{},
      codex_totals: nil,
      rate_limits: nil,
      tracker_health: %{tracker: :unknown, reason: nil, since: nil, consecutive_failures: 0},
      budget_day_started_on: nil,
      budget_daily_used: 0,
      # The tokens each provider's runs used on `budget_day_started_on`, by provider, for the state's
      # `providers` (`SymphonyElixir.Providers`).
      provider_tokens_today: %{},
      budget_daily_paused_logged: false,
      budget_exhausted: MapSet.new(),
      parked_parents: MapSet.new(),
      merging_ci_waits: %{},
      # The tickets that hold a dispatch slot, by issue id (`SymphonyElixir.Dispatch.Slots`), with a
      # live run or without one: each one's identifier, state, repository, since when it holds it, its
      # number and the holder that lent it (`lent_by`).
      # Kept on the ticket records, so a restart keeps them; read from there at start.
      slot_holders: %{},
      # Each ticket's parent, by issue id, as the records and the candidates name it: a sub-ticket
      # runs through the slot of its nearest ancestor in progress (`SymphonyElixir.Dispatch.Slots`).
      # Read at start, and again at each cycle's release of the slots and at each dispatch pass.
      slot_parents: %{},
      # The loans in `slot_parents`: the holder that lends its slot, by the issue id of the ticket it
      # waits on. A ticket that takes a slot has its own on its record (`take_slot/5`).
      slot_loans: %{},
      blocked: [],
      update_hold_cache: %{blockers: %{}, included: %{}},
      # Each repository's base commit, by repo key, as the last poll read it from Symphony's clone
      # (`SymphonyElixir.RemoteRuns.Dispatcher.base_commit/1`), nil when it could not: the dispatch
      # gate of a run that goes to a host reads it, so no gate read runs git (`host_hold/4`). The base
      # a gate reads can be up to one poll old: a push to it since is seen at the next poll.
      base_commits: %{},
      # The address hosts reach Symphony at, as the last poll read it (`Dispatcher.read_symphony_url/1`),
      # nil before the first poll or when the read gave none: the dispatch gate holds a run on a host
      # while it is not https, and so runs no command of its own for it (`host_hold/5`).
      symphony_url: nil,
      slot_waiting: %{},
      dispatch_skipped: %{},
      dispatch_order: nil,
      # The candidates the last dispatch order read walked, so a queue move or a new slot count
      # walks them again at once (`queue_changed/1`, `slots_changed/1`) without a poll.
      dispatch_candidates: [],
      operator_pause_logged: false,
      cycle_requested: false,
      cycle_deferred: false,
      dispatch_settle: %{},
      dispatch_settings: nil,
      config_reload_handler: nil,
      workspace_lifecycle_last_check_at_ms: nil,
      workspace_lifecycle_quota: %{configured?: false, paused: false, reason: nil},
      workspace_quota_logged: false,
      quality_gate_cache: %{},
      quality_gate_comment_keys: MapSet.new(),
      quality_gate_skipped_errors: %{},
      quality_gate_tasks: %{},
      dispatch_readiness_tasks: %{},
      tracker_tasks: %{},
      # The groomed tickets owed a Conductor turn outside any dispatch (`Conductor.Message.owed/1`)
      # that could not start yet, by issue id; read from the records once, on the first poll.
      conductor_owed: MapSet.new(),
      conductor_owed_read: false,
      # The Conductor turns outside any dispatch whose task stopped and whose try is not on the ticket yet, by issue
      # id: the ticket takes no other turn before it is (`tend_owed_turn/3`).
      stopped_turns: %{},
      usage_limits: %{},
      # The providers the Director paused (`SymphonyElixir.Pauses`, subject `{:provider, provider}`):
      # no new run starts on one, read from the run store at start and changed by Pause and Resume.
      paused_providers: MapSet.new(),
      # The issue a continuation is being dispatched for, while its dispatch runs: a continuation
      # keeps its run kind's own choice under a headroom hold instead of a fallback.
      continuation_dispatch: nil,
      usage_limit_timers: %{},
      usage_windows: %{},
      # Each provider's reserve (`execution.providers.<provider>.reserve`) as last read, so a config
      # reload that changes one decides its reserve holds again (`reserves_changed/2`).
      reserves: %{},
      # The reserve holds a person lifted (`try_usage_limit_now/2` on a headroom hold), by hold key,
      # each with the window and its `resets_at`: the hold is not placed again on that window until
      # it resets, the provider's reserve changes, or the provider refuses a run.
      headroom_lifts: %{},
      # The reader of each provider's usage (`SymphonyElixir.ProviderUsage`), and where each read
      # this orchestrator waits on stands: `{:pending, ref}` while a run on the provider waits for
      # it, `:read` once a read answered or its wait ran out, until the next dispatch walk has used
      # it. How long a run waits for a read before it starts without one.
      provider_usage: ProviderUsage,
      usage_reads: %{},
      usage_read_wait_ms: 60_000,
      # The tickets (ids) of this dispatch walk waiting for their provider's usage read: each keeps the slot
      # it would take, so no ticket below it takes that slot in the same walk.
      usage_read_waits: [],
      api_outages: %{},
      self_heal_opts: [],
      # The update the menu bar app has ready, waiting for the moment Symphony picks for it
      # (`SymphonyElixir.UpdateWindow`); nil when none is.
      update_window: nil,
      clock: &DateTime.utc_now/0
    ]

    @type t :: %__MODULE__{}
  end

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(opts) do
    Usage.put_caller(:orchestrator)
    now_ms = System.monotonic_time(:millisecond)
    config = Config.settings!()
    repo_key = Config.repo_key!()
    log_quality_gate_config(config.quality_gate)
    :ok = ensure_run_store_started()
    {retry_attempts, claimed} = hydrate_retry_attempts()
    codex_totals = persisted_codex_totals()
    usage_limits = persisted_usage_limits() |> Map.new(fn {key, entry} -> {key, UsageLimit.paused(entry)} end)
    repo_key |> RunStore.delete_forced_queue() |> log_run_store_error("delete the retired forced queue")
    quality_gate_cache = hydrate_quality_gate_cache()
    quality_gate_comment_keys = hydrate_quality_gate_comment_keys()
    budget_day_started_on = Date.utc_today()
    {budget_daily_used, provider_tokens_today} = hydrate_daily_tokens(budget_day_started_on)
    budget_exhausted = hydrate_budget_exhausted()
    :ok = ensure_snapshot_table()
    _ = ObservabilityPubSub.subscribe_ticket_records()
    config_reload_handler = attach_config_reload_handler(Keyword.get(opts, :name, __MODULE__))

    recent_runs = hydrate_recent_runs()
    completed_run_metadata = hydrate_completed_run_metadata(recent_runs, retry_attempts)

    state = %State{
      repo_key: repo_key,
      poll_interval_ms: config.polling.interval_ms,
      max_concurrent_agents: config.execution.max_concurrent_agents,
      next_poll_due_at_ms: now_ms,
      poll_check_in_progress: false,
      tick_timer_ref: nil,
      tick_token: nil,
      watchdog_timer_ref: nil,
      watchdog_token: nil,
      claimed: claimed,
      retry_attempts: retry_attempts,
      completed_run_metadata: completed_run_metadata,
      shipped: ShippedToday.hydrate(recent_runs, DateTime.utc_now()),
      codex_totals: codex_totals,
      rate_limits: nil,
      tracker_health: empty_tracker_health(config.tracker.kind),
      budget_day_started_on: budget_day_started_on,
      budget_daily_used: budget_daily_used,
      provider_tokens_today: provider_tokens_today,
      budget_daily_paused_logged: false,
      budget_exhausted: budget_exhausted,
      quality_gate_cache: quality_gate_cache,
      quality_gate_comment_keys: quality_gate_comment_keys,
      usage_limits: usage_limits,
      paused_providers: persisted_paused_providers(),
      slot_holders: hydrate_slot_holders(),
      self_heal_opts: Keyword.get(opts, :self_heal_opts, []),
      provider_usage: Keyword.get(opts, :provider_usage, ProviderUsage),
      usage_read_wait_ms: Keyword.get(opts, :usage_read_wait_ms, 60_000),
      clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
      dispatch_settings: Settings.read(),
      reserves: read_reserves(),
      headroom_lifts: persisted_headroom_lifts(),
      config_reload_handler: config_reload_handler
    }

    state =
      state
      |> seed_watching_from_completed_run_metadata()
      |> arm_usage_limit_timers()
      |> read_provider_usage_at_boot()

    # Before the first tick: a pause the release before set on its old row is in force.
    RunStore.move_legacy_pause() |> log_run_store_error("move the old operator pause onto Symphony's pause")
    clear_installed_update_pause(BuildInfo.current().version)
    sync_usage_limit_reasons(state)

    # Symphony's start is a trigger: the runs on hosts whose specs it kept outlived its stop, so they
    # are not ended as the runs it worked on here are, and are among the running again before the
    # first tick (`take_back_host_runs/3`).
    kept_host_runs = HostRun.kept()
    # Before a run is taken back or the first tick: which holder runs through whose slot, loans
    # included, as the Symphony before this one knew it.
    state = state |> refresh_slot_parents([]) |> share_owner_numbers()
    mark_interrupted_runs_for_configured_repos(repo_key, Enum.map(kept_host_runs, & &1.run_id))
    # Once, before anything reads a ticket's events: the messages an older Symphony recorded from
    # Linear descriptions are deleted (`SymphonyElixir.TicketEvents.EchoCleanup`).
    _ = EchoCleanup.run()
    # Before the first tick, while it holds no run: a run the last Symphony held when it quit (to
    # install an update, say) never got its `run.ended`, and is closed in the ticket's record now.
    RunEnds.close_at_boot()
    state = take_back_host_runs(state, kept_host_runs, self())
    TicketPullRequest.Backfill.run(configured_repo_keys(repo_key))
    # Once, before the first tick: each ticket's note for the next run becomes a message, so the
    # first run dispatched is given it (`SymphonyElixir.Messages.migrate/1`).
    _ = SymphonyElixir.Messages.migrate()
    # Once, before the first tick and before anything derives a ticket's sub-tickets: a sub-ticket
    # Symphony filed before it wrote the parent on the sub-ticket's own record gets it
    # (`SymphonyElixir.TicketSignals.backfill_parents/0`), and so does one a parent's record listed
    # (`SymphonyElixir.TicketSignals.backfill_listed_parents/1`): a ticket's sub-tickets are the
    # records that name it as parent, and nothing reads the stored list after this.
    _ = TicketSignals.backfill_parents()
    _ = TicketSignals.backfill_listed_parents()
    # Once, before the first tick: the release gate's fix ticket kept under the store's older key
    # becomes the `release` workflow's entry (`SymphonyElixir.MainWorkflows.carry_over/1`), so an
    # open one keeps its update-hold exemption and the gate's next failure adds to it.
    _ = MainWorkflows.carry_over()
    # Once, before the first tick: the order Symphony recorded for open sub-tickets becomes stored
    # dependencies, so the dispatch gate holds them (`SymphonyElixir.Dispatch.DependsOn.Backfill`).
    _ = DependsOn.Backfill.run()
    # The ledger's one-time history backfill runs in a task: startup never waits for it. The pause
    # backfill runs in the same task right after it: it reads the events the ledger's backfill writes.
    TicketEvents.Backfill.start(run: &SymphonyElixir.Pauses.Backfill.run_after_ledger/1)
    # Once, in a task: the `workspace.removed` events an older Symphony repeated on every ended
    # ticket at every start are deleted (`SymphonyElixir.TicketEvents.RepeatedRemovals`).
    _ = TicketEvents.RepeatedRemovals.start()
    # Once per boot: a ticket an idle run parked before parks asked a question gets the question,
    # the releasable reason and the push a park gives today, in a task of its own.
    IdlePark.Backfill.start(configured_repo_keys(repo_key))
    # Once per boot: an epic waiting for CI on its base branch whose CI finished while Symphony was
    # stopped is lifted, and so dispatched (`SymphonyElixir.EpicReview.MainCi.recheck/1`).
    MainCi.start_recheck()
    # Once per boot: a remote run whose end waited on GitHub is decided again, as what it waited on
    # may have come while Symphony was stopped (`SymphonyElixir.RemoteRuns.FinishedRun`).
    FinishedRun.start_redecide_awaiting()
    # Once per boot: the steers sent to runs on hosts that no agent answered go down their hosts'
    # streams again, as the commands kept in memory are gone (`SymphonyElixir.RemoteRuns.Control`).
    :ok = Control.resend_pending_steers()
    # Once per boot: a run on a host whose runner its host last reported gone, or that its host
    # does not have, is ended lost, so the ticket's next run goes on (`SymphonyElixir.RemoteRuns.RunnerLoss`).
    # A run taken back above hears that end through its task, as a run lost at any other time does.
    RunnerLoss.start_reconcile()
    # Once per boot: a move the stop cut between the record's phase and the tracker's answer is settled, and the
    # sandboxes and saved work nothing goes on from are removed (`SymphonyElixir.RemoteRuns.SandboxRemoval`).
    TransitionGuard.start_settle_moves_in_flight()
    SandboxRemoval.start_reconcile()
    # Once per boot: a host VM's replace goes on from the stage it was kept at (`HostVmReplace`).
    :ok = HostVmReplace.start_advance_all()
    tick_token = make_ref()
    send(self(), {:tick, tick_token})
    schedule_snapshot_publish(config.observability.snapshot_publish_ms)
    state = %{state | tick_token: tick_token, next_poll_due_at_ms: now_ms}
    state = schedule_watchdog_tick(state, config.watchdog.tick_interval_ms)

    {:ok, state, {:continue, {:startup_workspace_lifecycle, now_ms}}}
  end

  @impl true
  def handle_continue({:startup_workspace_lifecycle, now_ms}, state) do
    case start_startup_workspace_lifecycle_task(configured_repo_keys(state.repo_key), now_ms) do
      {:ok, task} ->
        {:noreply, %{state | startup_workspace_lifecycle_task_ref: task.ref}}

      {:error, reason} ->
        Logger.warning("Skipping async startup workspace lifecycle; failed to start task: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  # One handler per orchestrator name: a restarted orchestrator replaces the one its predecessor left
  # attached (a supervisor's shutdown skips `terminate/2`) instead of attaching a second.
  defp attach_config_reload_handler(name) do
    handler = {__MODULE__, :config_reloaded, name}
    _ = :telemetry.detach(handler)
    :ok = :telemetry.attach(handler, Cache.reloaded_event(), &__MODULE__.handle_config_reloaded/4, self())
    handler
  end

  @doc false
  @spec handle_config_reloaded([atom()], map(), map(), pid()) :: :ok
  def handle_config_reloaded(_event, _measurements, metadata, server) do
    send(server, {:config_reloaded, metadata[:path]})
    :ok
  end

  @impl true
  def terminate(_reason, %State{config_reload_handler: handler}) do
    if handler, do: :telemetry.detach(handler)
    :ok
  end

  defp log_quality_gate_config(%SymphonyElixir.Config.Schema.QualityGate{} = config) do
    threshold = config.pass_threshold || config.min_score

    Logger.info(
      "QualityGate config enabled=#{config.enabled} provider=#{config.provider} model=#{config.model} threshold=#{threshold} " <>
        "clarification_floor=#{inspect(config.clarification_floor)} max_clarification_rounds=#{config.max_clarification_rounds} on_error=#{config.on_error}"
    )
  end

  @impl true
  def handle_info(message, state), do: timed_callback(:handle_info, message, fn -> handle_info_message(message, state) end)

  @impl true
  def handle_call(message, from, state), do: timed_callback(:handle_call, message, fn -> handle_call_message(message, from, state) end)

  @impl true
  def handle_cast(message, state), do: timed_callback(:handle_cast, message, fn -> handle_cast_message(message, state) end)

  # Every caller waits behind a slow callback, and the snapshot isn't published meanwhile, so the
  # dashboards go stale: name the message that took the time.
  defp timed_callback(callback, message, fun) do
    started_ms = System.monotonic_time(:millisecond)
    result = fun.()
    duration_ms = System.monotonic_time(:millisecond) - started_ms

    if duration_ms >= slow_callback_ms() do
      Logger.warning("Orchestrator slow #{callback} duration_ms=#{duration_ms} message=#{inspect(message, limit: 3, printable_limit: 80)}")
    end

    result
  end

  defp slow_callback_ms, do: Application.get_env(:symphony_elixir, :orchestrator_slow_callback_ms, @slow_callback_ms)

  defp handle_cast_message({:conductor_owed, issue_id}, state), do: {:noreply, tend_owed_turn(state, issue_id)}

  defp handle_cast_message(:claude_signed_in, state) do
    state = end_claude_sign_in_holds(state)
    notify_dashboard()
    {:noreply, state}
  end

  defp handle_cast_message({:usage_limit_seen, info, identifier}, state) do
    if UsageLimit.api_unreachable?(info) or Config.settings!().execution.usage_limit.auto_pause,
      do: {:noreply, record_usage_limit_seen(state, info, identifier)},
      else: {:noreply, state}
  end

  # A place of a host came free: the tickets that wait for one are decided again from the store, with no poll.
  defp handle_cast_message(:place_freed, state), do: {:noreply, request_cycle(state)}

  defp handle_cast_message({:request_refresh, repo_key, :now}, state) do
    now_ms = System.monotonic_time(:millisecond)

    case force_repo_due(state, repo_key, now_ms) do
      {:coalesced, state} -> {:noreply, state}
      {{:poll_at, due_at_ms}, state} -> {:noreply, request_poll_by(state, due_at_ms, now_ms)}
    end
  end

  # A change of a ticket's pause (`SymphonyElixir.Pauses`: the update hold released, a blocker
  # landed, a stop lifted, or a reason set) may free it to dispatch or hold it back, and a new
  # decision of the PR watcher may start a run (`SymphonyElixir.PrWatch.Repo`: the reviewer, QA).
  # Both live in the store, so a dispatch cycle reads them with no Linear read, on either dispatch
  # source.
  #
  # An answer clears the pause of its Question, so a run whose step waits on it gets its turn at once
  # (`grant_step_turns/1`).
  defp handle_info_message({:ticket_record, _repo_key, issue_id, :changed, [field]}, state) when field in [:pause, :pr_watch] do
    {:noreply, state |> stop_blocked_start(issue_id) |> grant_step_turns() |> request_cycle()}
  end

  # A reload of `symphony.yml` or a repository's workflow that changes what dispatch reads (a slot
  # limit raised, a priority or an active state added) may free a
  # ticket, so it runs a cycle at once. A reload that leaves them as they were runs none.
  #
  # A reload that changes a provider's reserve decides that provider's holds again in the same
  # handling (`reserves_changed/2`): the change is the trigger, no timer or poll waits on it.
  defp handle_info_message({:config_reloaded, _path}, state) do
    state = reserves_changed(state, read_reserves())

    case Settings.read() do
      settings when settings == state.dispatch_settings -> {:noreply, state}
      settings -> {:noreply, request_cycle(%{state | dispatch_settings: settings})}
    end
  end

  # A ticket's record changed outside the poll cycle (`TicketObservation` filing a new ticket, a
  # move): its repo gets a cycle at once, as a move made there does, so a ticket the change frees is
  # considered within seconds.
  #
  # A new ticket's settle (`Dispatch.Settle`) ends at its first such change, and a run still in its
  # start window whose record now names an open blocker is stopped.
  defp handle_info_message({:ticket_record, repo_key, issue_id, :changed, _fields}, state) do
    state = state |> settle_dispatch(issue_id) |> stop_blocked_start(issue_id)
    handle_cast_message({:request_refresh, repo_key, :now}, state)
  end

  # The end of a new ticket's settle: a cycle that dispatches it from its record if unblocked.
  defp handle_info_message({:dispatch_settle, issue_id}, state) do
    {:noreply, settle_dispatch(state, issue_id)}
  end

  defp handle_info_message(:publish_snapshot, state) do
    publish_snapshot(state)
    schedule_snapshot_publish(snapshot_publish_interval_ms())
    {:noreply, state}
  end

  defp handle_info_message({:tick, tick_token}, %{tick_token: tick_token} = state)
       when is_reference(tick_token) do
    state = refresh_runtime_config(state)

    state = %{
      state
      | poll_check_in_progress: true,
        next_poll_due_at_ms: nil,
        tick_timer_ref: nil,
        tick_token: nil
    }

    notify_dashboard()
    :ok = schedule_poll_cycle_start()
    {:noreply, state}
  end

  defp handle_info_message({:tick, _tick_token}, state), do: {:noreply, state}

  defp handle_info_message(:tick, state) do
    state = refresh_runtime_config(state)

    state = %{
      state
      | poll_check_in_progress: true,
        next_poll_due_at_ms: nil,
        tick_timer_ref: nil,
        tick_token: nil
    }

    notify_dashboard()
    :ok = schedule_poll_cycle_start()
    {:noreply, state}
  end

  defp handle_info_message(:run_poll_cycle, state) do
    now_ms = System.monotonic_time(:millisecond)
    state = refresh_runtime_config(state)
    # The poll reads what no event says: a host gone silent, and a run whose reports Symphony keeps
    # refusing (`SymphonyElixir.RemoteRuns.RunnerLoss.start_poll_check/0`).
    :ok = RunnerLoss.start_poll_check()

    case start_repo_poll_task(state, now_ms) do
      {:ok, task, state} ->
        {:noreply, %{state | repo_poll_task_ref: task.ref}}

      {:skip, state} ->
        state = finish_poll_cycle(state, now_ms)
        notify_dashboard()
        {:noreply, state}
    end
  end

  defp handle_info_message({:watchdog_tick, watchdog_token}, %{watchdog_token: watchdog_token} = state)
       when is_reference(watchdog_token) do
    state =
      state
      |> refresh_runtime_config()
      |> maybe_run_watchdog()
      |> schedule_watchdog_tick(watchdog_tick_interval_ms())

    {:noreply, state}
  end

  defp handle_info_message({:watchdog_tick, _watchdog_token}, state), do: {:noreply, state}

  defp handle_info_message(:watchdog_tick, state) do
    state =
      state
      |> refresh_runtime_config()
      |> maybe_run_watchdog()
      |> schedule_watchdog_tick(watchdog_tick_interval_ms())

    {:noreply, state}
  end

  defp handle_info_message({ref, {:startup_workspace_lifecycle_result, result}}, %{startup_workspace_lifecycle_task_ref: ref} = state)
       when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    state =
      state
      |> Map.put(:startup_workspace_lifecycle_task_ref, nil)
      |> apply_startup_workspace_lifecycle_result(result)

    notify_dashboard()
    {:noreply, state}
  end

  defp handle_info_message({ref, {:repo_poll_result, result}}, %{repo_poll_task_ref: ref} = state)
       when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    state =
      state
      |> Map.put(:repo_poll_task_ref, nil)
      |> apply_repo_poll_task_result(result)
      |> run_deferred_cycle()

    notify_dashboard()
    {:noreply, state}
  end

  defp handle_info_message({ref, {:quality_gate_result, result}}, %State{quality_gate_tasks: tasks} = state)
       when is_reference(ref) and is_map(tasks) do
    case Map.pop(tasks, ref) do
      {nil, _tasks} ->
        {:noreply, state}

      {context, tasks} ->
        Process.demonitor(ref, [:flush])

        state =
          state
          |> Map.put(:quality_gate_tasks, tasks)
          |> handle_quality_gate_result(context, result)
          |> run_deferred_cycle()

        {:noreply, state}
    end
  end

  defp handle_info_message({ref, {:dispatch_readiness_result, result}}, %State{dispatch_readiness_tasks: tasks} = state)
       when is_reference(ref) and is_map(tasks) do
    case Map.pop(tasks, ref) do
      {nil, _tasks} ->
        {:noreply, state}

      {context, tasks} ->
        Process.demonitor(ref, [:flush])

        state =
          state
          |> Map.put(:dispatch_readiness_tasks, tasks)
          |> handle_dispatch_readiness_result(context, result)
          |> run_deferred_cycle()

        {:noreply, state}
    end
  end

  defp handle_info_message({ref, {:tracker_task_result, result}}, %State{tracker_tasks: tasks} = state) when is_reference(ref) do
    case Map.pop(tasks, ref) do
      {nil, _tasks} ->
        {:noreply, state}

      {context, tasks} ->
        Process.demonitor(ref, [:flush])
        state = handle_tracker_task_result(%{state | tracker_tasks: tasks}, context, result)
        notify_dashboard()
        {:noreply, state}
    end
  end

  defp handle_info_message(
         {:DOWN, ref, :process, _pid, reason},
         %{running: running} = state
       ) do
    cond do
      state.startup_workspace_lifecycle_task_ref == ref ->
        Logger.warning("Async startup workspace lifecycle task exited before replying: #{inspect(reason)}")
        {:noreply, %{state | startup_workspace_lifecycle_task_ref: nil}}

      state.repo_poll_task_ref == ref ->
        Logger.warning("Async repo poll task exited before replying: #{inspect(reason)}")
        now_ms = System.monotonic_time(:millisecond)

        state =
          state
          |> Map.put(:repo_poll_task_ref, nil)
          |> finish_poll_cycle(now_ms)
          |> run_deferred_cycle()

        notify_dashboard()
        {:noreply, state}

      is_map(state.quality_gate_tasks) and Map.has_key?(state.quality_gate_tasks, ref) ->
        {context, tasks} = Map.pop(state.quality_gate_tasks, ref)
        Logger.warning("Async quality gate task exited before replying: #{inspect(reason)}")

        state =
          state
          |> Map.put(:quality_gate_tasks, tasks)
          |> handle_quality_gate_exit(context, reason)
          |> run_deferred_cycle()

        {:noreply, state}

      Map.has_key?(state.tracker_tasks, ref) ->
        {context, tasks} = Map.pop(state.tracker_tasks, ref)
        Logger.warning("Async Linear task #{context.kind} exited before replying: #{inspect(reason)}")
        state = handle_tracker_task_result(%{state | tracker_tasks: tasks}, context, {:error, {:task_exit, reason}})
        notify_dashboard()
        {:noreply, state}

      is_map(state.dispatch_readiness_tasks) and Map.has_key?(state.dispatch_readiness_tasks, ref) ->
        {context, tasks} = Map.pop(state.dispatch_readiness_tasks, ref)
        Logger.warning("Async dispatch readiness task exited before replying: #{inspect(reason)}")

        state =
          state
          |> Map.put(:dispatch_readiness_tasks, tasks)
          |> handle_dispatch_readiness_exit(context, reason)
          |> run_deferred_cycle()

        {:noreply, state}

      true ->
        handle_agent_down(ref, reason, running, state)
    end
  end

  # A coding run went to a host's sandbox (`SymphonyElixir.RemoteRuns.HostRun`): its entry names the
  # host, which the snapshot shows, and the watchdogs leave it to its runner's own timeouts.
  # The run sets up (`SymphonyElixir.RemoteRuns.SetupSteps`) until its runner prepared the workspace.
  defp handle_info_message({:host_run, issue_id, %{run_id: run_id, host_id: host_id} = host}, %{running: running} = state) when is_binary(issue_id) do
    case Map.get(running, issue_id) do
      %{run_id: ^run_id} = running_entry ->
        notify_dashboard()
        host_run = %{host_id: host_id, host_name: Map.get(host, :host_name), setup: %{phase: "setting_up"}}
        {:noreply, %{state | running: Map.put(running, issue_id, Map.put(running_entry, :host_run, host_run))}}

      _other_run ->
        {:noreply, state}
    end
  end

  # What a host run's setup is on now, as its waiting task follows it: its phase and its step.
  defp handle_info_message({:host_run_setup, issue_id, run_id, setup}, %{running: running} = state) when is_binary(issue_id) and is_map(setup) do
    case Map.get(running, issue_id) do
      %{run_id: ^run_id, host_run: %{} = host_run} = running_entry ->
        notify_dashboard()
        running_entry = running_entry |> Map.put(:host_run, Map.put(host_run, :setup, setup)) |> Map.put(:last_event_at, DateTime.utc_now())
        {:noreply, %{state | running: Map.put(running, issue_id, running_entry)}}

      _other_run ->
        {:noreply, state}
    end
  end

  defp handle_info_message({:worker_runtime_info, issue_id, runtime_info}, %{running: running} = state)
       when is_binary(issue_id) and is_map(runtime_info) do
    case Map.get(running, issue_id) do
      nil ->
        {:noreply, state}

      running_entry ->
        last_event_at = Map.get(running_entry, :last_event_at) || Map.get(running_entry, :started_at) || DateTime.utc_now()

        updated_running_entry =
          running_entry
          |> maybe_put_runtime_value(:worker_host, runtime_info[:worker_host])
          |> maybe_put_runtime_value(:workspace_path, runtime_info[:workspace_path])
          |> maybe_put_runtime_value(:agent_module, runtime_info[:agent_module])
          |> maybe_put_runtime_value(:agent_session, runtime_info[:agent_session])
          |> maybe_put_runtime_value(:linked, runtime_info[:linked])
          |> maybe_put_runtime_value(:start_head, runtime_info[:start_head])
          |> Map.put(:last_event_at, last_event_at)
          |> maybe_put_workspace_hook(runtime_info)

        persist_running_entry(updated_running_entry)
        notify_dashboard()
        {:noreply, %{state | running: Map.put(running, issue_id, updated_running_entry)}}
    end
  end

  defp handle_info_message({:merging_ci_wait, issue_id, wait}, %{running: running} = state)
       when is_binary(issue_id) and is_map(wait) do
    case Map.get(running, issue_id) do
      nil -> {:noreply, state}
      running_entry -> {:noreply, %{state | running: Map.put(running, issue_id, Map.put(running_entry, :merging_ci_wait, wait))}}
    end
  end

  # A run is waiting `delay_ms` on a Linear rate limit or outage; see after_linear_wait/2.
  defp handle_info_message({:linear_wait, issue_id, delay_ms}, %{running: running} = state)
       when is_binary(issue_id) and is_integer(delay_ms) do
    case Map.get(running, issue_id) do
      nil ->
        {:noreply, state}

      running_entry ->
        wait_until = DateTime.add(DateTime.utc_now(), delay_ms, :millisecond)
        {:noreply, %{state | running: Map.put(running, issue_id, Map.put(running_entry, :linear_wait_until, wait_until))}}
    end
  end

  # One of Symphony's own MCP tool calls in the run started or ended; see pending_tool/2 and
  # watchdog_clock_started_at/1.
  defp handle_info_message({:mcp_tool_call, issue_id, event}, %{running: running} = state) when is_binary(issue_id) do
    case Map.get(running, issue_id) do
      nil ->
        {:noreply, state}

      running_entry ->
        notify_dashboard()
        {:noreply, %{state | running: Map.put(running, issue_id, put_pending_tool_call(running_entry, event))}}
    end
  end

  # Claude Code's heartbeat while a tool runs, every few seconds: it only counts as activity for
  # the first-turn stall check and the no-progress watchdog, so it skips the transcript, the run
  # store and the dashboard.
  defp handle_info_message(
         {:codex_worker_update, issue_id, %{event: :tool_progress, timestamp: %DateTime{} = timestamp}},
         %{running: running} = state
       ) do
    case Map.get(running, issue_id) do
      nil -> {:noreply, state}
      running_entry -> {:noreply, put_running_entry(state, issue_id, Map.merge(running_entry, %{last_event_at: timestamp, agent_observed: true}))}
    end
  end

  defp handle_info_message(
         {:codex_worker_update, issue_id, %{event: _, timestamp: _} = update},
         %{running: running} = state
       ) do
    case Map.get(running, issue_id) do
      nil ->
        {:noreply, state}

      running_entry ->
        {updated_running_entry, token_delta} = integrate_codex_update(running_entry, update)
        audit_agent_update(updated_running_entry, update, token_delta)
        maybe_emit_pr_opened(running_entry, updated_running_entry)

        state_after_tokens =
          state
          |> apply_codex_token_delta(token_delta)
          |> apply_provider_token_delta(updated_running_entry, token_delta)

        state =
          state_after_tokens
          |> maybe_emit_daily_budget_exceeded(state, issue_id, updated_running_entry)
          |> apply_rate_limits(update)
          |> remember_usage_windows(update)
          |> put_running_entry(issue_id, updated_running_entry)
          |> enforce_issue_budget(issue_id)
          |> clear_usage_limit_on_allowed_canary(issue_id, update)
          |> hold_for_usage_headroom(updated_running_entry, update)
          |> persist_running_metadata(issue_id)

        notify_transcript(running_repo_key(state, updated_running_entry), issue_id, update)
        notify_dashboard()
        {:noreply, state}
    end
  end

  # A usage reading the run reported goes to the history with the run (`SymphonyElixir.UsageReadings`);
  # the latest windows come from the same event's own update (`remember_usage_windows/2`).
  defp handle_info_message({:codex_worker_update, issue_id, {:usage_reading, %{} = reading}}, %State{} = state) do
    run = state.running |> Map.get(issue_id) |> usage_reading_run()
    :ok = UsageReadings.record(reading, run)
    {:noreply, state}
  end

  defp handle_info_message({:codex_worker_update, _issue_id, _update}, state), do: {:noreply, state}

  defp handle_info_message({:provider_usage_read, provider, result}, %State{} = state) when is_binary(provider) do
    state = handle_provider_usage_read(state, provider, result)
    notify_dashboard()
    {:noreply, state}
  end

  defp handle_info_message({:usage_read_wait_over, provider, ref}, %State{} = state) do
    {:noreply, usage_read_wait_over(state, provider, ref)}
  end

  # A run walking its step list (`SymphonyElixir.PhaseSteps`) between agent turns: on a machine
  # step, or on a step paused on a Question, its session ended and it holds no slot, so a cycle runs
  # at once for the slot it freed; once the step list reaches an agent turn again (or the Question is
  # answered), the run waits for a slot (`grant_step_turns/1`).
  defp handle_info_message({:run_step, issue_id, notice}, %{running: running} = state) when is_binary(issue_id) do
    case Map.get(running, issue_id) do
      nil ->
        {:noreply, state}

      running_entry ->
        state = put_running_entry(state, issue_id, put_step(running_entry, notice))
        persist_running_entry(state.running[issue_id])
        notify_dashboard()

        case notice do
          {:machine, _step} -> {:noreply, request_cycle(state)}
          {:turn_wanted, _pid, _step} -> {:noreply, grant_step_turns(state)}
          # A step paused on a Question frees the run's slot, and its answer may already be in.
          {:answer_wanted, _pid, _step, _question_id} -> {:noreply, state |> grant_step_turns() |> request_cycle()}
        end
    end
  end

  defp handle_info_message({:retry_issue, issue_id, retry_token}, state) do
    result =
      cond do
        due_during_pause?(state, issue_id, retry_token) ->
          {:noreply, hold_retry_for_pause(state, issue_id)}

        held_for_canary_read?(state, issue_id, retry_token) ->
          {:noreply, keep_held_for_canary_read(state, issue_id)}

        true ->
          case pop_retry_attempt_state(state, issue_id, retry_token) do
            {:ok, attempt, metadata, state} -> handle_retry_issue(state, issue_id, attempt, metadata)
            :missing -> {:noreply, state}
          end
      end

    notify_dashboard()
    result
  end

  defp handle_info_message({:retry_issue, _issue_id}, state), do: {:noreply, state}

  defp handle_info_message({:api_outage_over, key, since}, %State{} = state) do
    state =
      case Map.fetch(state.api_outages, key) do
        {:ok, %{since: ^since} = outage} -> finish_api_outage(state, key, outage)
        _continued_or_gone -> state
      end

    {:noreply, state}
  end

  defp handle_info_message({:usage_limit_resume, key}, %State{} = state) do
    state =
      case Map.fetch(state.usage_limits, key) do
        {:ok, %{phase: :paused} = entry} -> maybe_resume_usage_limit(state, key, entry)
        {:ok, %{phase: :headroom} = entry} -> maybe_clear_usage_headroom(state, key, entry)
        _canary_or_gone -> state
      end

    notify_dashboard()
    {:noreply, state}
  end

  defp handle_info_message(msg, state) do
    Logger.debug("Orchestrator ignored message: #{inspect(msg)}")
    {:noreply, state}
  end

  defp handle_agent_down(ref, reason, running, state) do
    case find_issue_id_for_ref(running, ref) do
      nil ->
        {:noreply, state}

      issue_id ->
        {running_entry, state} = pop_running_entry(state, issue_id)
        state = read_provider_usage(state, running_entry)
        Verification.release(Map.get(running_entry, :verification), "agent process exit")
        reason = held_exit(reason, running_entry)
        record_dispatch_outcome(running_entry, reason)
        state = start_conductor_after_run(state, running_entry, reason)
        state = record_session_completion_totals(state, running_entry)
        session_id = running_entry_session_id(running_entry)

        Logger.info("Agent task finished for issue_id=#{issue_id} session_id=#{session_id} reason=#{inspect(reason)}")

        state =
          case reason do
            :normal ->
              handle_normal_agent_exit(state, issue_id, running_entry, session_id)

            :held ->
              handle_held_agent_exit(state, issue_id, running_entry, session_id)

            :groom_again ->
              state |> release_unstarted_run(issue_id) |> request_cycle()

            {:conductor_wait, why} ->
              wait_for_conductor(state, issue_id, running_entry, why)

            {:host_held, hold} ->
              state
              |> handle_host_held_agent_exit(issue_id, running_entry, session_id, hold)
              |> cycle_after_host_hold(hold)

            _ ->
              handle_abnormal_agent_exit(state, issue_id, running_entry, session_id, reason)
          end

        state = finish_usage_limit_canary(state, issue_id)
        # The run's end is recorded: the PR watcher reads the ticket now, so the branch upkeep
        # deferred while the run worked fires at once.
        PrWatch.poll_now()
        notify_dashboard()
        {:noreply, state |> grant_step_turns() |> cycle_after_run_end(issue_id)}
    end
  end

  # A run ended: its ticket keeps its slot unless it gave it up (`release_slot/3`), so dispatch runs
  # now rather than at the next poll when an issue is waiting for a slot.
  defp cycle_after_run_end(%State{} = state, _issue_id) do
    if map_size(state.slot_waiting) > 0 do
      schedule_immediate_tick(state)
    else
      state
    end
  end

  # Runs a dispatch cycle at once, coalesced with the one in flight or already due. One in flight may
  # have read its candidates before the change that asked, so it is followed by another
  # (`finish_poll_cycle/2`); requests made meanwhile share it.
  defp request_cycle(%State{poll_check_in_progress: true} = state), do: %{state | cycle_requested: true}

  defp request_cycle(%State{} = state) do
    if poll_tick_coalesced?(state, System.monotonic_time(:millisecond)), do: state, else: schedule_tick(state, 0)
  end

  # A cycle that found a poll, gate or readiness task in flight ended without scoring or dispatching, and
  # that task read its candidates before whatever asked for the cycle (a Question answered, a pause
  # lifted). The cycle runs when the task ends, so the change does not wait for the repo's next poll.
  # It waits for the last of those tasks: one still in flight would only defer it again, at once and over again.
  defp run_deferred_cycle(%State{cycle_deferred: true} = state) do
    if quality_gate_task_in_flight?(state) or dispatch_readiness_task_in_flight?(state),
      do: state,
      else: request_cycle(%{state | cycle_deferred: false})
  end

  defp run_deferred_cycle(%State{} = state), do: state

  # Polls now unless a poll is already running or due; true when it was.
  defp request_poll(%State{} = state) do
    if poll_tick_coalesced?(state, System.monotonic_time(:millisecond)) do
      {true, state}
    else
      {false, schedule_tick(state, 0)}
    end
  end

  # Ticks by `due_at_ms` unless a poll is running (it ends by scheduling the earliest due repo) or a
  # tick comes sooner.
  defp request_poll_by(%State{} = state, due_at_ms, now_ms) do
    if poll_tick_coalesced?(state, due_at_ms), do: state, else: schedule_tick(state, due_at_ms - now_ms)
  end

  defp poll_tick_coalesced?(%State{} = state, now_ms) do
    already_due? = is_integer(state.next_poll_due_at_ms) and state.next_poll_due_at_ms <= now_ms
    state.poll_check_in_progress == true or already_due?
  end

  defp stopper(:conductor), do: "The Conductor"
  defp stopper(:move), do: "A person's move"
  defp stopper(:person), do: "Operator"

  defp stopped_error(:conductor), do: "The Conductor stopped the run."
  defp stopped_error(:move), do: "You moved the ticket, so its run stopped."
  defp stopped_error(:person), do: "You stopped the run."

  # Symphony's copy of a stopped ticket still reads the state it had until a poll reads Linear
  # again, so the stop pauses it (`SymphonyElixir.Pauses.stop/2`): the dispatcher skips it, and a
  # poll is asked for at once to confirm where it is. The pause is written here, so the next tick
  # already reads it. A PR run has no ticket to stop.
  defp mark_operator_stop(%State{} = state, issue_id, running_entry, repo_key) do
    if pr_run_entry?(running_entry) do
      state
    else
      {_coalesced, state} = state |> pause_operator_stop(issue_id, running_entry.identifier, repo_key) |> request_poll()
      state
    end
  end

  defp pause_operator_stop(%State{} = state, issue_id, identifier, repo_key) do
    stopped_at = state.clock.()

    with {:error, reason} <- Pauses.stop({:ticket, repo_key, issue_id}, stopped_at) do
      Logger.warning("Failed to pause a ticket the operator stopped: issue_id=#{issue_id} issue_identifier=#{identifier} reason=#{inspect(reason)}")
    end

    state
  end

  # Each poll reads the stopped tickets by id, and judges each one again from its record. A stop set
  # after Linear was read is not judged by that read.
  defp apply_operator_stops_result(%State{} = state, [], _result, _read_at), do: state

  defp apply_operator_stops_result(%State{} = state, stopped_ids, {:ok, issues}, read_at) when is_list(issues) do
    by_id = for %Issue{id: issue_id} = issue <- issues, into: %{}, do: {issue_id, issue}
    wanted = MapSet.new(stopped_ids)
    active_states = active_state_set()
    terminal_states = terminal_state_set()

    Pauses.stopped()
    |> Enum.filter(&(MapSet.member?(wanted, &1.issue_id) and judged_by_read?(&1, read_at)))
    |> Enum.reduce(state, &confirm_operator_stop(&2, &1, Map.get(by_id, &1.issue_id), active_states, terminal_states))
  end

  defp apply_operator_stops_result(%State{} = state, _stopped_ids, {:error, reason}, _read_at) do
    Logger.warning("Failed to read the tickets the operator stopped; they stay skipped: #{inspect(reason)}")
    state
  end

  defp judged_by_read?(%{stopped_at: %DateTime{} = stopped_at}, %DateTime{} = read_at), do: DateTime.compare(stopped_at, read_at) != :gt
  defp judged_by_read?(_stop, _read_at), do: true

  defp confirm_operator_stop(%State{} = state, stop, issue, active_states, terminal_states) do
    candidate? = match?(%Issue{}, issue) and active_issue_state?(issue.state, active_states) and not terminal_issue_state?(issue.state, terminal_states)

    case Pauses.confirm_stop(stop, issue, candidate?) do
      :keep ->
        state

      :clear ->
        Logger.info("Clearing operator stop: issue_id=#{stop.issue_id} issue_identifier=#{stop.identifier} state=#{inspect(issue && issue.state)}")
        release_operator_stop(state, stop.issue_id, stop.repo_key)
    end
  end

  # The release projects the pause's labels to Linear, so it runs in a task.
  defp release_operator_stop(%State{} = state, issue_id, repo_key) do
    context = %{kind: :operator_stop_clear, issue_ids: [issue_id]}
    start_tracker_task(state, context, fn -> Pauses.release_stop({:ticket, repo_key, issue_id}) end)
  end

  defp handle_normal_agent_exit(%State{} = state, issue_id, running_entry, session_id) do
    persist_run_completion(running_entry, "success", nil)

    case pr_run_entry?(running_entry) do
      true ->
        Logger.info("PR agent task completed for issue_id=#{issue_id} session_id=#{session_id}; no Linear continuation scheduled")
        remember_completed_run(state, issue_id, running_entry)

      false ->
        complete_active_agent_run(state, issue_id, running_entry, session_id)
    end
  end

  # A run that ended normally while its ticket is held (`hold?/1`: a pause, a decision request, a
  # wait for a build) ended because of that hold: the runner stops a run whose ticket waits on one
  # (`SymphonyElixir.AgentRunner`). Its end is `:held`: no continuation follows it, and it counts
  # towards the dispatch-loop guard. A PR run has no ticket to hold.
  defp held_exit(:normal, %{issue: %Issue{} = issue} = running_entry) do
    if not pr_run_entry?(running_entry) and hold?(issue), do: :held, else: :normal
  end

  # A run whose Grooming turn left the ticket to its next dispatch never started
  # (`conduct_before_run/4`): its claim is released as a held run's is, and it is dispatched again
  # at once (`handle_agent_down/4`).
  defp held_exit({:shutdown, :groom_again}, _running_entry), do: :groom_again

  # A step of Grooming, or the turn after a failed run, that could not run now
  # (`SymphonyElixir.Conductor.run/3`): the run it came before never started, and nothing failed.
  defp held_exit({:shutdown, {:conductor_wait, _why} = wait}, _running_entry), do: wait

  # A run on a host held by its dispatch, or whose host refused its start for good
  # (`SymphonyElixir.RemoteRuns.HostRun`), did not fail: its ticket is held, not retried
  # (`cycle_after_host_hold/2`). A pull request's run has no ticket and no gate: its hold ends it
  # as a failed run does, so the person who dispatched it sees why (`handle_failed_agent_exit/5`).
  defp held_exit({:shutdown, {:host_held, _hold} = held}, running_entry) do
    if pr_run_entry?(running_entry), do: {:host_held_pull_request_run, held}, else: held
  end

  defp held_exit(reason, _running_entry), do: reason

  # The ticket is dispatched again as any held ticket is: by the poll that finds its hold lifted, or
  # by the lift itself. Its claim is released, so nothing else waits on it.
  defp handle_held_agent_exit(%State{} = state, issue_id, running_entry, session_id) do
    if never_started?(issue_id, running_entry),
      do: release_unstarted_run(state, issue_id),
      else: complete_held_run(state, issue_id, running_entry, session_id)
  end

  defp release_unstarted_run(%State{} = state, issue_id),
    do: release_issue_claim(%{state | retry_attempts: Map.delete(state.retry_attempts, issue_id)}, issue_id)

  # A run that records its own start, and which the Conductor's turn before it, or a host with no
  # place left, kept from starting: it left no record of a run
  # (`spawn_allocated_agent_on_worker_host/3`), so none is completed. When the
  # ticket's events cannot be read the run counts as started: completing one with no record writes
  # nothing, while one left out would read as running for good.
  defp never_started?(issue_id, %{records_own_start: true, run_id: run_id}) do
    case RunStore.list_ticket_events(issue_id, types: ["run.started"]) do
      events when is_list(events) -> not Enum.any?(events, &(&1.payload[:run_id] == run_id))
      {:error, _reason} -> false
    end
  end

  defp never_started?(_issue_id, _running_entry), do: false

  # While the Conductor's own provider can take no turn, the dispatch gate holds the ticket and says
  # why (its usage limit, a model API it could not reach); any other wait (a record that can't be
  # read) is tried again as a failed run is, later each time.
  defp wait_for_conductor(%State{} = state, issue_id, %{issue: %Issue{} = issue} = running_entry, why) do
    Logger.info("The Conductor's turn before the run waits for issue_id=#{issue_id}: #{why}")

    if groom_gate(issue, state),
      do: release_issue_claim(state, issue_id),
      else:
        schedule_issue_retry(state, issue_id, next_retry_attempt_from_running(running_entry), %{
          repo_key: running_entry_repo_key(running_entry),
          identifier: running_entry.identifier,
          title: running_entry_title(running_entry),
          error: "The Conductor's turn before the next run waits: #{why}.",
          worker_host: Map.get(running_entry, :worker_host)
        })
  end

  defp complete_held_run(%State{} = state, issue_id, running_entry, session_id) do
    persist_run_completion(running_entry, "success", nil)
    Logger.info("Agent task completed for issue_id=#{issue_id} session_id=#{session_id}; its ticket is held, so no continuation is scheduled")

    state
    |> complete_issue(issue_id, running_entry)
    |> release_issue_claim(issue_id)
  end

  # A host that refused the run's start holds the ticket at its gate, read from the host's record, so
  # a cycle runs at once and the ticket shows "Host refuses runs" (or goes to another host). A
  # dispatch that held in a race with the gate waits for the next poll, or for a run's end that
  # frees a slot, instead: a cycle now would read the same gate and dispatch the ticket into the
  # same hold. A host that filled up as the run was sent is routine, so it counts towards no dispatch
  # loop; a race where the gate and the dispatch read the clone, the manifest or the base differently
  # does (`uncounted_exit?/1`).
  defp cycle_after_host_hold(%State{} = state, {:start_refused, _host, _why}), do: request_cycle(state)
  defp cycle_after_host_hold(%State{} = state, _hold), do: state

  # A run that found no place on a host never started (`take_host_place/4`): a cycle runs at once, whose
  # gate reads what the run read and says what the ticket waits for.
  defp handle_host_held_agent_exit(%State{} = state, issue_id, running_entry, session_id, hold) do
    if never_started?(issue_id, running_entry) do
      Logger.info("No place on a host for the run of issue_id=#{issue_id}: #{HostHold.describe(hold)}; it never started")
      state |> release_unstarted_run(issue_id) |> request_cycle()
    else
      complete_host_held_run(state, issue_id, running_entry, session_id, hold)
    end
  end

  defp complete_host_held_run(%State{} = state, issue_id, running_entry, session_id, hold) do
    persist_run_completion(running_entry, "held", HostHold.describe(hold))
    Logger.info("Agent task for issue_id=#{issue_id} session_id=#{session_id} is held on its host: #{HostHold.describe(hold)}; no retry is scheduled")

    state
    |> complete_issue(issue_id, running_entry)
    |> release_issue_claim(issue_id)
  end

  # A landing run that ended on pending checks is held instead of continued (see
  # release_merging_ci_waits/2).
  defp complete_active_agent_run(%State{} = state, issue_id, %{merging_ci_wait: %{} = wait} = running_entry, session_id) do
    Logger.info("Agent task completed for issue_id=#{issue_id} session_id=#{session_id}; holding in Merging until CI settles on #{wait[:commit_sha]}")

    hold = %{
      identifier: running_entry.identifier,
      title: running_entry_title(running_entry),
      repo_key: running_entry_repo_key(running_entry),
      pull_request_url: wait[:pr_url],
      commit_sha: wait[:commit_sha],
      since: DateTime.utc_now()
    }

    state = state |> complete_issue(issue_id, running_entry) |> release_issue_claim(issue_id)
    %{state | merging_ci_waits: Map.put(state.merging_ci_waits, issue_id, hold)}
  end

  defp complete_active_agent_run(%State{} = state, issue_id, running_entry, session_id) do
    Logger.info("Agent task completed for issue_id=#{issue_id} session_id=#{session_id}; scheduling active-state continuation check")

    state
    |> complete_issue(issue_id, running_entry)
    |> schedule_issue_retry(issue_id, 1, %{
      repo_key: running_entry_repo_key(running_entry),
      identifier: running_entry.identifier,
      title: running_entry_title(running_entry),
      delay_type: :continuation,
      worker_host: Map.get(running_entry, :worker_host),
      workspace_path: Map.get(running_entry, :workspace_path)
    })
  end

  # A model API the agent couldn't reach is held as a usage limit is, `auto_pause` or not: no
  # attempt is counted, and the canary is the probe that tells when the API is back.
  defp handle_abnormal_agent_exit(%State{} = state, issue_id, running_entry, session_id, {:model_api_unreachable, %{} = info} = reason) do
    persist_run_completion(running_entry, "model_api_unreachable", run_end_sentence(running_entry, reason))
    pause_for_usage_limit(state, issue_id, running_entry, session_id, info)
  end

  defp handle_abnormal_agent_exit(%State{} = state, issue_id, running_entry, session_id, {:usage_limited, %{} = info} = reason) do
    cond do
      not Config.settings!().execution.usage_limit.auto_pause ->
        handle_failed_agent_exit(state, issue_id, running_entry, session_id, reason)

      usage_limit_holds_run?(state, running_entry, info) ->
        persist_run_completion(running_entry, "usage_limited", run_end_sentence(running_entry, reason))
        pause_for_usage_limit(state, issue_id, running_entry, session_id, info)

      true ->
        hold_other_provider_and_retry(state, issue_id, running_entry, session_id, reason, info)
    end
  end

  # The epic review found CI still running on the commit it reviews (`SymphonyElixir.EpicReview`), or
  # a QA pass or an idle CI Fix run did on the PR head. Nothing failed: the attempt stays, no
  # `run_failed` goes out, the run counts towards no dispatch loop, and the review starts again once
  # CI had a minute more to finish. The wait is bounded per commit (`SymphonyElixir.CiWait`): past
  # the limit the ticket is held instead.
  defp handle_abnormal_agent_exit(%State{} = state, issue_id, running_entry, session_id, {:ci_pending, %{} = info} = reason) do
    error = run_end_sentence(running_entry, reason)
    persist_run_completion(running_entry, "waiting_for_ci", error)
    repo_key = running_entry_repo_key(running_entry)

    case ci_wait(repo_key, issue_id, info) do
      :wait ->
        Logger.info("Agent task for issue_id=#{issue_id} session_id=#{session_id} is waiting for CI reason=#{inspect(reason)}; retrying after CI")
        retry_after_ci(state, issue_id, running_entry, repo_key, error)

      {:over, since} ->
        hold_ci_wait(state, issue_id, running_entry, repo_key, info, since, error)
    end
  end

  # The run's host restarted under it (a power cut, a restart of its machine), or could not reach Symphony for longer
  # than its runner waits, or ran out of memory for its runs and stopped this one (twice in a row is a failure:
  # `SymphonyElixir.RemoteRuns.HostRun`): the run was cut off, it did not fail.
  # The attempt stays, no `run_failed` goes out and the run counts towards no dispatch loop; the host reports
  # again, which is how Symphony knows, so the next run is dispatched at once and goes on from where this one
  # stopped (`SymphonyElixir.PhaseSteps.restart_point/2`). A pull request's run has no ticket to go on with.
  defp handle_abnormal_agent_exit(%State{} = state, issue_id, running_entry, session_id, {cut_off, _error} = reason) when cut_off in [:host_restarted, :out_of_memory, :symphony_unreachable] do
    if pr_run_entry?(running_entry) do
      handle_failed_agent_exit(state, issue_id, running_entry, session_id, reason)
    else
      persist_run_completion(running_entry, Atom.to_string(cut_off), run_end_sentence(running_entry, reason))
      Logger.info("Agent task for issue_id=#{issue_id} session_id=#{session_id} was cut off reason=#{cut_off}; the next run goes on from where it stopped")

      schedule_issue_retry(state, issue_id, retry_attempt(Map.get(running_entry, :retry_attempt)), %{
        repo_key: running_entry_repo_key(running_entry),
        identifier: running_entry.identifier,
        title: running_entry_title(running_entry),
        delay_type: :host_restart
      })
    end
  end

  # The run's instructions failed to render while the running build is behind its base branch on the
  # files the rendering must agree with (`SymphonyElixir.InstructionsHold`): a known state, not a
  # failure. The ticket is held for the build that has them, with no retry and no failed attempt;
  # the poll that finds the build current releases it and dispatches it. A hold the store can't
  # write leaves the run a plain failure.
  defp handle_abnormal_agent_exit(%State{} = state, issue_id, running_entry, session_id, {:instructions_behind, %{} = behind} = reason) do
    repo_key = running_entry_repo_key(running_entry) || sole_repo_key()

    case InstructionsHold.hold(repo_key, %{id: issue_id, identifier: running_entry.identifier}, behind) do
      :ok ->
        persist_run_completion(running_entry, "waiting_for_update", run_end_sentence(running_entry, reason))
        Logger.info("Agent task for issue_id=#{issue_id} session_id=#{session_id} could not render its instructions on a build behind main; holding for the update")
        release_issue_claim(state, issue_id)

      {:error, _reason} ->
        handle_failed_agent_exit(state, issue_id, running_entry, session_id, reason)
    end
  end

  # The repository's `WORKFLOW.md` does not render on the running build
  # (`SymphonyElixir.WorkflowRenderHold`): trying again changes nothing, so the ticket is held until the
  # workflow or the build is another, with no retry and no failed attempt. A pull request's run has no
  # ticket to hold, so it fails, as does a run whose hold the store can't write.
  defp handle_abnormal_agent_exit(%State{} = state, issue_id, running_entry, session_id, {:workflow_unrenderable, %{} = fault} = reason) do
    repo_key = running_entry_repo_key(running_entry) || sole_repo_key()
    ticket = if not pr_run_entry?(running_entry), do: %{id: issue_id, identifier: running_entry.identifier}

    case WorkflowRenderHold.hold(repo_key, ticket, fault) do
      :ok ->
        persist_run_completion(running_entry, "waiting_for_workflow", run_end_sentence(running_entry, reason))
        Logger.info("Agent task for issue_id=#{issue_id} session_id=#{session_id} could not render its repository's WORKFLOW.md; holding until it changes")
        release_issue_claim(state, issue_id)

      {:error, _reason} ->
        handle_failed_agent_exit(state, issue_id, running_entry, session_id, reason)
    end
  end

  defp handle_abnormal_agent_exit(%State{} = state, issue_id, running_entry, session_id, reason) do
    handle_failed_agent_exit(state, issue_id, running_entry, session_id, reason)
  end

  # When the wait for CI on the commit started, from the ticket's store record; the first wait on a
  # commit records its start. A record the store can't read starts no clock, so the review keeps
  # waiting, bounded by the epic review's own limit on a stuck workflow run.
  defp ci_wait(repo_key, issue_id, %{sha: sha}) do
    record = TicketState.normalize(RunStore.get_ticket_state(issue_id))
    now = DateTime.utc_now()

    case CiWait.since(TicketState.signals(record), sha) do
      nil ->
        record_signal(repo_key, issue_id, CiWait.start_signal(), %{sha: sha})
        :wait

      since ->
        if CiWait.over?(since, now), do: {:over, since}, else: :wait
    end
  end

  # Past the limit the review is not started again: the ticket is paused on the wait for CI on the
  # commit (`CiWait.pause/3`), which a person lifts with Unblock. A pause the store fails to write
  # leaves the ticket unpaused and its wait unended, so the review starts again after CI and the next
  # exit, still over the limit, tries the pause again.
  defp hold_ci_wait(%State{} = state, issue_id, running_entry, repo_key, %{sha: sha} = info, since, error) do
    case CiWait.pause(repo_key, issue_id, sha) do
      {:ok, _pause} ->
        Logger.error("Holding #{running_entry.identifier} instead of waiting longer for CI: #{CiWait.describe(info, since, DateTime.utc_now())}")
        record_signal(repo_key, issue_id, CiWait.signal(), %{sha: sha})
        release_issue_claim(state, issue_id)

      {:error, reason} ->
        Logger.error("Failed to hold #{running_entry.identifier} after waiting for CI too long; retrying after CI: #{inspect(reason)}")
        retry_after_ci(state, issue_id, running_entry, repo_key, error)
    end
  end

  defp retry_after_ci(%State{} = state, issue_id, running_entry, repo_key, error) do
    schedule_issue_retry(state, issue_id, retry_attempt(Map.get(running_entry, :retry_attempt)), %{
      repo_key: repo_key,
      identifier: running_entry.identifier,
      title: running_entry_title(running_entry),
      error: error,
      worker_host: Map.get(running_entry, :worker_host),
      workspace_path: Map.get(running_entry, :workspace_path),
      delay_type: :ci_wait
    })
  end

  defp handle_failed_agent_exit(%State{} = state, issue_id, running_entry, session_id, reason) do
    error = run_end_sentence(running_entry, reason)
    persist_run_completion(running_entry, terminal_status_for_reason(reason), error)

    cond do
      pr_run_entry?(running_entry) ->
        # PR runs are explicit operator dispatches keyed by a synthetic
        # "pr:<repo>:<n>" id that has no ticket record. Scheduling a retry or
        # tracking it for watching would push the id through the ticket reads
        # and mis-tag the audit trail; let the operator redispatch instead.
        Logger.warning("PR agent task exited for issue_id=#{issue_id} session_id=#{session_id} reason=#{inspect(reason)}; PR runs are not retried")

        emit_run_failed(running_entry, error, nil)
        state

      Conductor.reads_failed_runs?(Config.conductor_settings()) ->
        Logger.warning("Agent task exited for issue_id=#{issue_id} session_id=#{session_id} reason=#{inspect(reason)}; the Conductor reads it before the next run")
        retry_failed_run(state, issue_id, running_entry, reason, error)

      terminal_tool_failure_circuit_breaker?(reason) ->
        Logger.error(
          "Agent task exited for issue_id=#{issue_id} session_id=#{session_id} " <>
            "reason=#{inspect(reason)}; repeated tool failure circuit breaker is not retried"
        )

        comment = fn -> maybe_comment_tool_failure_circuit_breaker(issue_id, running_entry, reason) end
        state = maybe_hold_blocked_issue(state, issue_id, running_entry, "the agent repeated a failing tool call until the circuit breaker tripped", comment)
        emit_run_failed(running_entry, error, nil)
        state

      setup_block?(reason) ->
        Logger.warning("Agent task exited for issue_id=#{issue_id} session_id=#{session_id} reason=#{inspect(reason)}; setup block goes to self-heal, not retried")
        heal_setup_block(state, issue_id, running_entry, reason, error)

      true ->
        Logger.warning("Agent task exited for issue_id=#{issue_id} session_id=#{session_id} reason=#{inspect(reason)}; scheduling retry")
        retry_failed_run(state, issue_id, running_entry, reason, error)
    end
  end

  defp retry_failed_run(%State{} = state, issue_id, running_entry, reason, error) do
    {next_attempt, retry_metadata} = failed_run_retry(running_entry, reason)
    emit_run_failed(running_entry, error, next_attempt)

    schedule_issue_retry(
      state,
      issue_id,
      next_attempt,
      Map.merge(
        %{
          repo_key: running_entry_repo_key(running_entry),
          identifier: running_entry.identifier,
          title: running_entry_title(running_entry),
          error: error,
          worker_host: Map.get(running_entry, :worker_host),
          workspace_path: Map.get(running_entry, :workspace_path)
        },
        retry_metadata
      )
    )
  end

  defp setup_block?({:setup_block, _cause}), do: true
  defp setup_block?(_reason), do: false

  # A run that failed in its own setup, before the agent's first turn (`SymphonyElixir.SetupBlock`),
  # would fail the same way again, so it is not retried: the self-heal lane names the broken
  # component, files or reuses its fix ticket and holds the ticket on it. It runs in a task so Linear
  # never holds up the orchestrator, and the claim stays held until it answers. A lane that asks for
  # another attempt, or could not record the block, falls back to the crash retry.
  defp heal_setup_block(%State{} = state, issue_id, running_entry, {:setup_block, cause} = reason, error) do
    repo_key = running_repo_key(state, running_entry)
    outcome = SetupBlock.outcome(cause)
    attempts = retry_attempt(Map.get(running_entry, :retry_attempt))
    heal_opts = [outcome: outcome, attempts: attempts, repo_key: repo_key] ++ state.self_heal_opts

    context = %{
      kind: :setup_block,
      issue_ids: [issue_id],
      repo_key: repo_key,
      running_entry: running_entry,
      reason: reason,
      error: error,
      outcome: outcome
    }

    start_tracker_task(state, context, fn -> run_setup_block_heal(Map.get(running_entry, :issue), heal_opts) end)
  end

  defp run_setup_block_heal(issue, heal_opts) do
    case SelfHeal.heal(issue, heal_opts) do
      :filed -> {:filed, fix_ticket_held_on(issue.id, heal_opts)}
      other -> other
    end
  end

  # The fix ticket self-heal just paused the ticket on, as its bookkeeping names it for the log line.
  defp fix_ticket_held_on(issue_id, opts) do
    case Keyword.get(opts, :store, RunStore).get_ticket_state(issue_id) do
      %{} = record -> get_in(TicketState.self_heal(record) || %{}, [:fix_ticket]) || "its fix ticket"
      _none -> "its fix ticket"
    end
  end

  defp finish_setup_block(%State{} = state, %{issue_ids: [issue_id]} = context, result) do
    %{running_entry: running_entry, outcome: outcome} = context
    component = SelfHeal.component(outcome)

    case setup_block_hold(result) do
      held when is_binary(held) ->
        Logger.warning("Setup block for #{running_entry.identifier}: #{component} — #{outcome.summary}; #{held} issue_id=#{issue_id}")
        emit_run_failed(running_entry, context.error, nil)
        record_signal(context.repo_key, issue_id, "blocked", %{reason: outcome.summary, held: true})
        release_issue_claim(state, issue_id)

      nil ->
        Logger.warning(
          "Setup block for #{running_entry.identifier}: #{component} — #{outcome.summary}; " <>
            "self-heal answered #{inspect(result)}, scheduling retry issue_id=#{issue_id}"
        )

        retry_failed_run(state, issue_id, running_entry, context.reason, context.error)
    end
  end

  defp setup_block_hold({:filed, fix_ticket}), do: "self-heal holds it on #{fix_ticket}"
  defp setup_block_hold(:escalated), do: "self-heal asks a person to decide"
  defp setup_block_hold(_result), do: nil

  # The run waited for Linear as long as it may and Linear was still rate-limited or
  # unreachable. That is not the issue's fault: keep its attempt and let
  # schedule_issue_retry/4 wait for Linear instead of backing off.
  defp failed_run_retry(running_entry, {:linear_unavailable, _reason}),
    do: {retry_attempt(Map.get(running_entry, :retry_attempt)), %{delay_type: :linear_wait}}

  defp failed_run_retry(running_entry, _reason), do: {next_retry_attempt_from_running(running_entry), %{}}

  # Not the issue's fault: the attempt stays, no backoff is added and no `run_failed` goes
  # out. The retry is held until the provider's limit resets, keeping the workspace.
  defp pause_for_usage_limit(%State{} = state, issue_id, running_entry, session_id, info) do
    {state, entry} = put_usage_limit(state, info, running_entry.identifier)

    cause =
      cond do
        UsageLimit.sign_in_failed?(entry) -> "could not sign in to the model API"
        UsageLimit.api_unreachable?(entry) -> "could not reach the model API"
        true -> "hit the usage limit"
      end

    issue = Map.get(running_entry, :issue)

    cond do
      pr_run_entry?(running_entry) ->
        Logger.warning("PR agent task #{cause} for issue_id=#{issue_id} session_id=#{session_id}; PR runs are not retried")
        state

      not UsageLimit.api_unreachable?(entry) and fallback_free?(state, issue) ->
        start_on_free_fallback(state, issue, running_entry, entry, cause, session_id)

      true ->
        hold_for_usage_limit(state, issue_id, running_entry, session_id, entry, cause)
    end
  end

  # The run's list has a provider no hold and no pause keeps off: its next run starts there, with
  # the attempt unchanged and no backoff, as soon as a slot is free (TP-1617).
  defp fallback_free?(%State{} = state, %Issue{} = issue),
    do: is_nil(usage_limit_hold(state, issue)) and is_nil(provider_pause_hold(state, issue))

  defp fallback_free?(_state, _issue), do: false

  defp start_on_free_fallback(%State{} = state, %Issue{} = issue, running_entry, entry, cause, session_id) do
    %{provider: next} = run_profile_for_issue(state, issue)

    Logger.info(
      "Agent task #{cause} for issue_id=#{issue.id} session_id=#{session_id}; provider=#{entry.provider} is held until " <>
        "#{DateTime.to_iso8601(entry.resume_at)}, the next run starts on provider=#{next}"
    )

    metadata = %{repo_key: running_entry_repo_key(running_entry), worker_host: Map.get(running_entry, :worker_host)}

    state
    |> wait_for_slot(
      issue,
      retry_attempt(Map.get(running_entry, :retry_attempt)),
      metadata,
      "#{UsageLimit.provider_name(entry.provider)} is held; the next run starts on #{UsageLimit.provider_name(next)}"
    )
    |> schedule_immediate_tick()
  end

  defp hold_for_usage_limit(%State{} = state, issue_id, running_entry, session_id, entry, cause) do
    Logger.info("Agent task #{cause} for issue_id=#{issue_id} session_id=#{session_id}; holding the retry until #{DateTime.to_iso8601(entry.resume_at)}")

    schedule_issue_retry(state, issue_id, retry_attempt(Map.get(running_entry, :retry_attempt)), %{
      repo_key: running_entry_repo_key(running_entry),
      identifier: running_entry.identifier,
      title: running_entry_title(running_entry),
      error: usage_limit_wait_error(state, Map.get(running_entry, :issue), entry),
      worker_host: Map.get(running_entry, :worker_host),
      workspace_path: Map.get(running_entry, :workspace_path),
      delay_type: :usage_limit,
      usage_limit_key: {entry.provider, entry.scope},
      usage_limit_delay_ms: UsageLimit.remaining_ms(entry, state.clock.())
    })
  end

  # A usage limit for another provider seen by a run on this one: recording the hold still pauses
  # that provider's runs, but this run is not held until the other provider resets. It backs off and
  # retries like any other failure. This is the OpenRouter case: an OpenRouter run through the Claude
  # runtime can see the Claude subscription's limit, which must not stop OpenRouter work.
  defp hold_other_provider_and_retry(%State{} = state, issue_id, running_entry, session_id, reason, info) do
    {state, entry} = put_usage_limit(state, info, running_entry.identifier)

    Logger.info(
      "Usage limit provider=#{entry.provider} scope=#{UsageLimit.scope_label(entry.scope)} does not hold " <>
        "this run's provider=#{run_profile_for_issue(state, running_entry.issue).provider}; retrying with backoff " <>
        "issue_id=#{issue_id} session_id=#{session_id}"
    )

    handle_failed_agent_exit(state, issue_id, running_entry, session_id, reason)
  end

  # Whether a usage limit for `info`'s provider holds a run for `running_entry`: only when the run's
  # own provider matches. An OpenRouter run (Claude runtime) never matches a Claude subscription
  # limit. An entry without an issue follows the old behavior and is held.
  defp usage_limit_holds_run?(%State{} = state, %{issue: %Issue{} = issue} = running_entry, info) do
    {provider, _scope} = UsageLimit.key(info)
    running_provider(state, issue, running_entry) == provider
  end

  defp usage_limit_holds_run?(_state, _running_entry, _info), do: true

  # The provider the run started on, which a fallback may have picked. An entry that kept no
  # profile is on its run kind's own choice.
  defp running_provider(_state, _issue, %{run_profile: %{provider: provider}}) when is_binary(provider), do: provider

  defp running_provider(%State{} = state, %Issue{} = issue, _running_entry) do
    repo_key = dispatch_repo_key(state, issue)
    AgentRunner.run_profile(issue, Config.settings_for_repo!(repo_key), repo_key: repo_key).provider
  end

  # Why the run ended, in one plain sentence (`SymphonyElixir.ErrorSentence`): the run record's
  # error and its `run.ended` exit. A run on a host reads its host's name and its `run.finished`,
  # which say where it ran and why Symphony ended it; the raw reason is in the run's log lines.
  defp run_end_sentence(running_entry, reason) do
    host_run = Map.get(running_entry, :host_run) || %{}
    context = %{host_name: Map.get(host_run, :host_name)}

    context =
      if ErrorSentence.host_run_end?(reason),
        do: Map.put(context, :run_finished, run_finished_payload(running_entry)),
        else: context

    ErrorSentence.describe(reason, context)
  end

  defp run_finished_payload(%{run_id: run_id, issue: %Issue{id: issue_id}}) when is_binary(run_id) and is_binary(issue_id),
    do: issue_id |> run_events("run.finished", &(&1[:run_id] == run_id)) |> List.last()

  defp run_finished_payload(_running_entry), do: nil

  defp terminal_tool_failure_circuit_breaker?({:tool_failure_circuit_breaker, _payload}), do: true
  defp terminal_tool_failure_circuit_breaker?(_reason), do: false

  defp maybe_comment_tool_failure_circuit_breaker(issue_id, running_entry, reason)
       when is_binary(issue_id) and is_map(running_entry) do
    body = tool_failure_circuit_breaker_comment(reason)

    case Tracker.create_comment(issue_id, body) do
      :ok ->
        :ok

      {:error, comment_reason} ->
        Logger.warning(
          "Failed to post tool-failure circuit-breaker comment for issue_id=#{issue_id}: " <>
            "#{inspect(comment_reason)}"
        )
    end
  rescue
    exception ->
      Logger.warning(
        "Failed to post tool-failure circuit-breaker comment for issue_id=#{issue_id}: " <>
          "#{Exception.message(exception)}"
      )
  end

  defp maybe_comment_tool_failure_circuit_breaker(_issue_id, _running_entry, _reason), do: :ok

  # The comment saying why and the pause run in one task, so they land in that order and Linear
  # never holds up the orchestrator; the claim stays held until the pause is set. The ticket keeps
  # its phase: the pause waits on a person's Unblock, as an agent's own block report does.
  defp maybe_hold_blocked_issue(%State{} = state, issue_id, running_entry, reason, comment)
       when is_binary(issue_id) and is_map(running_entry) do
    repo_key = running_repo_key(state, running_entry)
    context = %{kind: :blocked_hold, issue_ids: [issue_id], issue: Map.get(running_entry, :issue), reason: reason}

    start_tracker_task(state, context, fn ->
      comment.()

      with {:ok, _pause} <- Pauses.set({:ticket, repo_key, issue_id}, released_by_unblock("circuit_breaker", reason)), do: :ok
    end)
  end

  defp maybe_hold_blocked_issue(%State{} = state, _issue_id, _running_entry, _reason, _comment), do: state

  defp finish_blocked_hold(%State{} = state, %{issue_ids: [issue_id], issue: issue, reason: reason}, :ok) do
    record_signal(issue, "blocked", %{reason: reason, held: true})
    release_issue_claim(state, issue_id)
  end

  defp finish_blocked_hold(%State{} = state, %{issue_ids: [issue_id]}, {:error, reason}) do
    Logger.warning("Failed to hold a blocked issue: issue_id=#{issue_id} reason=#{inspect(reason)}")
    release_issue_claim(state, issue_id)
  end

  defp tool_failure_circuit_breaker_comment(reason) do
    """
    Symphony stopped this run without retrying because the agent repeated the same failing tool execution until the circuit breaker tripped.

    #{tool_failure_circuit_breaker_details(reason)}

    The ticket stays where it is on a Blocked hold until a person unblocks it.
    """
  end

  defp tool_failure_circuit_breaker_details({:tool_failure_circuit_breaker, payload}),
    do: tool_failure_circuit_breaker_details(payload)

  defp tool_failure_circuit_breaker_details(payload) when is_map(payload) do
    signature = Map.get(payload, :signature) || Map.get(payload, "signature") || %{}
    count = Map.get(payload, :count) || Map.get(payload, "count") || "unknown"
    threshold = Map.get(payload, :threshold) || Map.get(payload, "threshold") || "unknown"

    """
    Failing signature: #{tool_failure_signature_text(signature)}
    Consecutive failures: #{count}
    Configured threshold: #{threshold}
    """
  end

  defp tool_failure_circuit_breaker_details(_payload), do: "Failing signature: unknown"

  defp tool_failure_signature_text(signature) when is_map(signature) do
    kind = Map.get(signature, :kind) || Map.get(signature, "kind") || "unknown"
    name = Map.get(signature, :name) || Map.get(signature, "name") || "unknown"
    args_hash = Map.get(signature, :args_hash) || Map.get(signature, "args_hash") || "unknown"

    "kind=#{kind} name=#{inspect(name)} args_hash=#{args_hash}"
  end

  defp tool_failure_signature_text(_signature), do: "unknown"

  # A poll still reading took its records before whatever asked for this cycle: another runs once it ends.
  defp start_repo_poll_task(%State{repo_poll_task_ref: ref} = state, _now_ms) when is_reference(ref),
    do: {:skip, %{state | cycle_deferred: true}}

  defp start_repo_poll_task(%State{} = state, now_ms) do
    state = reconcile_stalled_running_issues(state)

    # While Linear is rate-limiting us, skip the whole cycle so no Linear call
    # leaves this node; finish_poll_cycle/2 schedules the next tick for when the
    # pause ends, and that cycle's first Linear call is the probe.
    if RateLimit.paused_until() do
      {:skip, state}
    else
      start_unpaused_repo_poll_task(state, now_ms)
    end
  end

  defp start_unpaused_repo_poll_task(%State{} = state, now_ms) do
    with :ok <- Config.validate!(),
         {:ok, repos} <- Config.repos() do
      start_repo_poll_task_for_repos(state, repos, now_ms)
    else
      {:error, reason} ->
        log_poll_error(reason)
        {:skip, record_tracker_poll_failure(state, reason)}
    end
  end

  defp start_repo_poll_task_for_repos(%State{} = state, repos, now_ms) do
    {input, state} = repo_poll_task_input(state, repos, now_ms)

    case start_async_task(fn -> {:repo_poll_result, run_repo_poll_task(input)} end) do
      {:ok, task} ->
        {:ok, task, state}

      {:error, reason} ->
        Logger.warning("Failed to start async repo poll task: #{inspect(reason)}")
        {:skip, state}
    end
  end

  # `list_records` stands in for the store's read of every ticket record.
  @doc false
  @spec run_repo_poll_task_for_test(State.t(), [term()], integer(), (-> [map()] | {:error, term()})) ::
          {map(), State.t()}
  def run_repo_poll_task_for_test(%State{} = state, repos, now_ms, list_records \\ &RunStore.list_all_ticket_states/0)
      when is_list(repos) do
    {input, state} = repo_poll_task_input(state, repos, now_ms)
    {run_repo_poll_task(Map.put(input, :list_records, list_records)), state}
  end

  defp repo_poll_task_input(%State{} = state, repos, now_ms) do
    state = sync_repo_poll_state(state, repos, now_ms)
    {due_repo, state} = take_due_repo(state, repos, now_ms)
    ids = %{running: Map.keys(state.running), watching: watching_issue_ids(state), stopped: stopped_issue_ids()}

    input = %{
      repos: repos,
      now_ms: now_ms,
      due_repo: due_repo,
      ids: ids,
      held: tick_read_source(state, ids),
      update_hold_cache: state.update_hold_cache
    }

    {input, state}
  end

  # The tickets an operator stopped, read from their pauses in the store.
  defp stopped_issue_ids, do: Enum.map(Pauses.stopped(), & &1.issue_id)

  defp run_repo_poll_task(%{ids: ids} = input) do
    RetiredStates.refresh_if_due()
    # When Linear was read for the due repo's new tickets.
    read_at = DateTime.utc_now()
    repo_result = fetch_due_repo_if_needed(input.due_repo)
    TicketPullRequest.Lookup.start(input.due_repo, repo_result)
    records = Map.get(input, :list_records, &RunStore.list_all_ticket_states/0).()
    read = recorded_tick_reader(records, input.held)
    {running_ids, running_result} = read.(ids.running)
    {watching_ids, watching_result} = read.(ids.watching)
    {stopped_ids, stopped_result} = read.(ids.stopped)

    %{
      repos: input.repos,
      now_ms: input.now_ms,
      read_at: read_at,
      running_ids: running_ids,
      running_result: running_result,
      watching_ids: watching_ids,
      watching_result: watching_result,
      stopped_ids: stopped_ids,
      stopped_result: stopped_result,
      repo_result: repo_result,
      update_hold_cache:
        input.due_repo
        |> holdable_issues(repo_result, records)
        |> resolve_update_holds(input.due_repo, input.update_hold_cache),
      base_commits: read_base_commits(input.repos),
      symphony_url: Dispatcher.read_symphony_url()
    }
  end

  # Runs in the poll task: each repository's base commit, read once for the poll's dispatch gates,
  # every repository at once and for a bounded time (`Dispatcher.read_base_commits/2`). The poll
  # reads the settings' repositories, so the clone failures of those that left them go with it.
  defp read_base_commits(repos) do
    repo_keys = Enum.map(repos, &repo_name/1)
    :ok = CloneFailures.erase_unlisted(repo_keys)
    Dispatcher.read_base_commits(repo_keys)
  end

  # The tick reads its running, watched and operator-stopped tickets from their records, with the
  # text Symphony already holds for each ticket (`with_held_text/2`), read here in the orchestrator.
  defp tick_read_source(%State{} = state, ids) do
    wanted = ids |> Map.values() |> List.flatten() |> MapSet.new()
    Map.filter(held_issues(state), fn {issue_id, _issue} -> MapSet.member?(wanted, issue_id) end)
  end

  # The issue Symphony already holds for each ticket, with the text only a Linear read gives: the
  # repo poll's, else the one a run holds.
  defp held_issues(%State{} = state) do
    running = for {issue_id, %{issue: %Issue{} = issue}} <- state.running, into: %{}, do: {issue_id, issue}
    polled = for {_repo, entry} <- state.repo_poll_cache, %Issue{id: issue_id} = issue <- Map.get(entry, :issues, []), into: %{}, do: {issue_id, issue}
    Map.merge(running, polled)
  end

  # Each ticket read from its record: one whose record is marked removed is left out, so its run
  # stops and its watch or stop ends. One with no observed record is not judged this tick, as a
  # failed read judges none.
  defp recorded_tick_reader(records, held) when is_list(records) do
    recorded = recorded_issues(records)

    fn issue_ids ->
      {known, issues} = Enum.reduce(issue_ids, {[], []}, &recorded_tick_issue(&1, &2, recorded, held))
      {Enum.reverse(known), {:ok, Enum.reverse(issues)}}
    end
  end

  defp recorded_tick_reader(error, _held), do: &{&1, error}

  defp recorded_tick_issue(issue_id, {known, issues}, recorded, held) do
    case Map.fetch(recorded, issue_id) do
      {:ok, :removed} -> {[issue_id | known], issues}
      {:ok, %Issue{} = issue} -> {[issue_id | known], [with_held_text(issue, Map.get(held, issue_id)) | issues]}
      :error -> {known, issues}
    end
  end

  # Each filed ticket's record (`observed_at` set), as the issue it describes (its sub-issues as
  # its children's records say them), or `:removed`.
  defp recorded_issues(records) do
    # A record stored for another ticket's Linear issue reads as unknown: a retry of it never starts a run.
    records = records |> TicketState.drop_external_relations() |> Enum.map(&TicketState.normalize/1)
    issues = records |> Candidates.issues_from_records() |> Map.new(&{&1.id, &1})

    records
    |> Enum.filter(&(is_binary(&1.issue_id) and &1.observed_at != nil))
    |> Map.new(fn
      %{removed_at: nil} = record -> {record.issue_id, Map.fetch!(issues, record.issue_id)}
      record -> {record.issue_id, :removed}
    end)
  end

  # The tickets `issue_ids` as their records describe them, in the shape a by-id read gives: the
  # ones with no observed record, or whose record is marked removed, are left out. Every read of a
  # known ticket's state goes here, never to Linear: Symphony's record is where a filed ticket's
  # state lives.
  defp recorded_issues_by_ids([]), do: {:ok, []}

  defp recorded_issues_by_ids(issue_ids) when is_list(issue_ids) do
    case RunStore.list_all_ticket_states() do
      records when is_list(records) ->
        recorded = recorded_issues(records)
        {:ok, for(issue_id <- issue_ids, %Issue{} = issue <- [Map.get(recorded, issue_id)], do: issue)}

      {:error, _reason} = error ->
        error
    end
  end

  defp fetch_due_repo_if_needed(nil), do: :not_due

  # The poll log keeps what the poll fetched for the Setup routing check, which reads no issues itself,
  # and for `RepoTeams`, whose last way to find a repo's team is the team of its polled issues.
  defp fetch_due_repo_if_needed(repo) do
    repo_name = repo_name(repo)
    {repo_name, PollLog.record(repo, Tracker.fetch_candidate_issues_for_repo(repo))}
  end

  # The tickets of the due repo a hold may be on: those dispatch would take from the records, a ticket only Symphony has
  # among them, and what the poll read that no record is for yet. A failed read of Linear leaves the records' own;
  # records that can't be read, the poll's. `:unread` when neither was read, or no repo is due.
  defp holdable_issues(nil, _repo_result, _records), do: :unread
  defp holdable_issues(_repo, {_repo_name, {:ok, polled}}, records) when is_list(polled) and not is_list(records), do: polled
  defp holdable_issues(_repo, _repo_result, records) when not is_list(records), do: :unread

  defp holdable_issues(repo, {repo_name, result}, records) do
    settings = Config.settings!()
    records = records |> TicketState.drop_external_relations() |> Enum.map(&TicketState.normalize/1)
    # A hold's own write makes a record of a ticket not filed yet: that one is still the poll's.
    filed = for %{observed_at: %DateTime{}} = record <- records, id <- [record.issue_id, TicketState.linear_id(record)], into: MapSet.new(), do: id
    of_repo = Enum.filter(records, &(&1.repo_key == repo_name))
    opts = [sub_tickets: TicketState.sub_tickets_by_parent(records)] ++ route_opts(repo, settings)
    unfiled = for {:ok, polled} <- [result], issue <- polled, not MapSet.member?(filed, issue.id), do: issue

    Candidates.from_records(repo_name, of_repo, settings, opts).candidates ++ unfiled
  end

  # Runs in the poll task: looks up the blockers of the polled repo's Todo tickets that
  # `UpdateHold.hold/4` needs and writes each ticket's wait for an app update on its pause, so the
  # gate and `put_blocked/2` only read it. Tickets of repos not polled this cycle were looked up and
  # written when they were.
  defp resolve_update_holds(issues, repo, cache) when is_list(issues) do
    repo_name = repo_name(repo)
    terminal_states = Config.settings!().tracker.terminal_states
    {_changed, cache} = sweep_dependencies(repo_name, issues, terminal_states, cache)
    build = BuildInfo.current()
    cache = UpdateHold.resolve(issues, build, cache, terminal_states, repo_key: repo_name)
    # Every ticket of the build's repository waits while the build is behind its base branch on the
    # files the prompt rendering must agree with, `skip-update-hold` or not.
    _behind = InstructionsHold.resolve(issues, repo_name, build: build)
    # A ticket whose repository's WORKFLOW.md did not render goes on once the workflow or the build is
    # another: the first cycle after an update finds the build changed.
    :ok = WorkflowRenderHold.resolve(issues, repo_name)
    # A red workflow on main turns green once its fix ticket is terminal, or the release build kept
    # since passed the gate.
    :ok = MainWorkflows.reconcile(issues, repo_name)
    # The release build of each fix a held ticket waits on: rerun when GitHub had no machine for it.
    :ok = ReleaseBuild.watch(issues, build, cache, repo_name, [])
    resolve_released_dependencies(build, cache)
  end

  defp resolve_update_holds(:unread, _repo, cache), do: cache

  # Whether the running build includes the merge of each Done ticket a stored `:released` dependency
  # names, looked up into the update hold's cache (`SymphonyElixir.Dispatch.DependsOn.resolve/4`), so
  # the dispatch gate only reads it.
  defp resolve_released_dependencies(build, cache), do: DependsOn.resolve(RunStore.list_all_ticket_states(), build, cache)

  # Runs in the poll task: lifts each polled ticket's pause reasons that wait on another ticket once
  # it no longer holds it (`SymphonyElixir.Pauses.Dependencies`): a fix ticket that landed, a block
  # report's dependency that is met, and the reasons of the retired hold on Linear's blocker links. A
  # fix merged into Symphony itself also waits for the running app, through the same cache as
  # `UpdateHold`. A ticket's stored dependencies need no pause: the dispatch gate reads them.
  defp sweep_dependencies(repo_name, issues, terminal_states, cache) do
    Dependencies.sweep(issues, terminal_states, repo_key: repo_name, update_hold_cache: cache)
  end

  defp apply_repo_poll_task_result(
         %State{} = state,
         %{
           repos: repos,
           now_ms: now_ms,
           read_at: read_at,
           running_ids: running_ids,
           running_result: running_result,
           watching_ids: watching_ids,
           watching_result: watching_result,
           repo_result: repo_result
         } = result
       ) do
    state =
      %{
        state
        | update_hold_cache: Map.get(result, :update_hold_cache, state.update_hold_cache),
          base_commits: Map.get(result, :base_commits, state.base_commits),
          symphony_url: Map.get(result, :symphony_url, state.symphony_url)
      }
      |> apply_running_issue_states_result(running_ids, running_result)
      |> apply_watching_issue_states_result(watching_ids, watching_result)
      |> apply_operator_stops_result(Map.get(result, :stopped_ids, []), Map.get(result, :stopped_result, {:ok, []}), read_at)

    case apply_repo_poll_result(state, repos, repo_result, now_ms, read_at) do
      {:ok, %{dispatchable: issues} = buckets, state} ->
        state =
          state
          |> prune_quality_gate_cache_to_active(issues)
          |> clear_running_quality_gate_cache_entries()
          |> release_slots(issues ++ Map.get(buckets, :conflicts, []), repo_poll_cache_warmed?(state, repos))
          |> put_blocked(issues)
          |> release_merging_ci_waits(issues)
          |> grant_step_turns()
          |> close_finished_parents(issues)
          |> tend_groomed_parents(issues)
          |> tend_owed_turns()

        if available_slots(state) > 0 or idle_slot_holders?(state) do
          issues
          |> reject_running_quality_gate_candidates(state)
          |> start_quality_gate_or_dispatch(state, :poll)
        else
          state |> put_dispatch_order(issues) |> finish_poll_cycle(now_ms)
        end

      {:error, reason, state} ->
        log_poll_error(reason)
        finish_poll_cycle(state, now_ms)
    end
  end

  defp apply_repo_poll_task_result(%State{} = state, _result), do: finish_poll_cycle(state, System.monotonic_time(:millisecond))

  defp finish_poll_cycle(%State{} = state, now_ms) do
    requests_total = RateLimit.requests_total()
    state = release_orphaned_claims(state)

    %{
      state
      | linear_requests_last_poll: max(requests_total - state.linear_requests_mark, 0),
        linear_requests_mark: requests_total
    }
    |> schedule_tick_unless_sooner(max(next_cycle_delay_ms(state, now_ms), RateLimit.remaining_pause_ms()))
    |> Map.merge(%{poll_check_in_progress: false, cycle_requested: false})
  end

  # A cycle that ends never pushes back a tick already due sooner. Two cycles can overlap: one that
  # found the gate's or the readiness check's task in flight ends at once and clears
  # `poll_check_in_progress` while the cycle that started the task goes on. A cycle asked for in
  # between (`request_cycle/1`, a deferred one when the task ends) is then a tick at 0, which the
  # first cycle's end would otherwise replace with the repo's next poll, 30 seconds away.
  defp schedule_tick_unless_sooner(%State{tick_timer_ref: ref, next_poll_due_at_ms: due_at_ms} = state, delay_ms)
       when is_reference(ref) and is_integer(due_at_ms) do
    if due_at_ms <= System.monotonic_time(:millisecond) + delay_ms, do: state, else: schedule_tick(state, delay_ms)
  end

  defp schedule_tick_unless_sooner(%State{} = state, delay_ms), do: schedule_tick(state, delay_ms)

  defp next_cycle_delay_ms(%State{cycle_requested: true}, _now_ms), do: 0
  defp next_cycle_delay_ms(%State{} = state, now_ms), do: next_repo_poll_delay_ms(state, now_ms)

  # A claim is only held by a running agent, a queued retry, a retry whose async quality gate or
  # dispatch readiness check is in flight, or a Linear task that keeps it until its answer is
  # handled (a retry's refresh, the post-PR move, the move to the blocked state). Any other claim is
  # orphaned: the poll skips claimed issues, so release it rather than leave the issue
  # undispatchable until a restart.
  defp release_orphaned_claims(%State{} = state) do
    held = claim_holders(state)

    state.claimed
    |> Enum.reject(&MapSet.member?(held, &1))
    |> Enum.reduce(state, fn issue_id, state ->
      Logger.warning("Releasing orphaned claim with no running agent, retry or slot wait: issue_id=#{issue_id}")
      release_issue_claim(state, issue_id)
    end)
  end

  defp claim_holders(%State{} = state) do
    in_flight_retries =
      Map.values(state.quality_gate_tasks) ++ Enum.map(Map.values(state.dispatch_readiness_tasks), & &1.kind)

    for({:active_retry, %Issue{id: issue_id}, _attempt, _metadata} <- in_flight_retries, do: issue_id)
    |> Enum.concat(Map.keys(state.running))
    |> Enum.concat(Map.keys(state.retry_attempts))
    |> Enum.concat(Map.keys(state.slot_waiting))
    |> Enum.concat(claim_holding_tracker_task_issue_ids(state))
    |> MapSet.new()
  end

  @claim_holding_tracker_task_kinds [:retry_refresh, :blocked_hold, :setup_block]

  defp claim_holding_tracker_task_issue_ids(%State{tracker_tasks: tasks}) do
    for {_ref, %{kind: kind, issue_ids: issue_ids}} <- tasks,
        kind in @claim_holding_tracker_task_kinds,
        issue_id <- issue_ids,
        do: issue_id
  end

  defp log_poll_error(:missing_linear_api_token), do: Logger.error("Linear API token missing in WORKFLOW.md")
  defp log_poll_error(:missing_linear_scoping_filter), do: Logger.error("Linear scoping filter missing in WORKFLOW.md")
  defp log_poll_error(:missing_tracker_kind), do: Logger.error("Tracker kind missing in WORKFLOW.md")

  defp log_poll_error({:unsupported_tracker_kind, kind}) do
    Logger.error("Unsupported tracker kind in WORKFLOW.md: #{inspect(kind)}")
  end

  defp log_poll_error({:invalid_workflow_config, message}), do: Logger.error("Invalid WORKFLOW.md config: #{message}")

  defp log_poll_error({:missing_workflow_file, path, reason}) do
    Logger.error("Missing WORKFLOW.md at #{path}: #{inspect(reason)}")
  end

  defp log_poll_error(:workflow_front_matter_not_a_map) do
    Logger.error("Failed to parse WORKFLOW.md: workflow front matter must decode to a map")
  end

  defp log_poll_error({:workflow_parse_error, reason}), do: Logger.error("Failed to parse WORKFLOW.md: #{inspect(reason)}")
  defp log_poll_error(reason), do: Logger.error("Failed to fetch from Linear: #{inspect(reason)}")

  defp record_tracker_poll_success(%State{} = state) do
    %{state | tracker_health: empty_tracker_health(current_tracker_kind())}
  end

  defp record_tracker_poll_failure(%State{} = state, reason) do
    health = state.tracker_health || %{}
    existing_failures = tracker_failure_count(health)
    consecutive_failures = existing_failures + 1

    since =
      case {existing_failures, Map.get(health, :since)} do
        {failures, %DateTime{} = since} when is_integer(failures) and failures > 0 -> since
        _ -> DateTime.utc_now()
      end

    %{
      state
      | tracker_health: %{
          tracker: current_tracker_kind(),
          reason: tracker_failure_reason(reason),
          since: since,
          consecutive_failures: consecutive_failures
        }
    }
  end

  defp empty_tracker_health(tracker) do
    %{tracker: normalize_tracker_kind(tracker), reason: nil, since: nil, consecutive_failures: 0}
  end

  defp tracker_failure_count(health) when is_map(health) do
    case Map.get(health, :consecutive_failures, 0) do
      failures when is_integer(failures) and failures > 0 -> failures
      _ -> 0
    end
  end

  defp current_tracker_kind do
    Config.settings!().tracker.kind
    |> normalize_tracker_kind()
  rescue
    exception in [ArgumentError, KeyError, MatchError, FunctionClauseError] ->
      Logger.error("tracker_config_failed reason=#{config_exception_reason(exception)}")
      :unknown
  end

  defp normalize_tracker_kind(:linear), do: :linear
  defp normalize_tracker_kind("linear"), do: :linear
  defp normalize_tracker_kind(:memory), do: :memory
  defp normalize_tracker_kind("memory"), do: :memory
  defp normalize_tracker_kind(tracker) when is_atom(tracker), do: tracker
  defp normalize_tracker_kind(_tracker), do: :unknown

  defp tracker_failure_reason(:missing_linear_api_token), do: :missing_linear_api_token
  defp tracker_failure_reason(:linear_api_request), do: :linear_api_request
  defp tracker_failure_reason({:linear_api_request, _reason}), do: :linear_api_request
  defp tracker_failure_reason(:missing_linear_scoping_filter), do: :missing_linear_scoping_filter
  defp tracker_failure_reason(:missing_tracker_kind), do: :missing_tracker_kind
  defp tracker_failure_reason(:workflow_front_matter_not_a_map), do: :workflow_front_matter_not_a_map
  defp tracker_failure_reason({:unsupported_tracker_kind, _kind} = reason), do: reason
  defp tracker_failure_reason({:missing_workflow_file, _path, _reason} = reason), do: reason
  defp tracker_failure_reason({:workflow_parse_error, _reason} = reason), do: reason

  defp tracker_failure_reason({:invalid_workflow_config, message}) when is_binary(message),
    do: {:invalid_workflow_config, message}

  defp tracker_failure_reason(_reason), do: :unknown

  @doc false
  @spec force_repo_due_for_test(State.t(), String.t() | nil, integer()) ::
          {:coalesced | {:poll_at, integer()}, State.t()}
  def force_repo_due_for_test(%State{} = state, repo_key, now_ms), do: force_repo_due(state, repo_key, now_ms)

  @doc false
  @spec apply_repo_poll_result_for_test(
          State.t(),
          [term()],
          {String.t(), {:ok, [Issue.t()]} | {:error, term()}},
          integer()
        ) ::
          {:ok, %{dispatchable: [Issue.t()], conflicts: [Issue.t()]}, State.t()}
          | {:error, term(), State.t()}
  def apply_repo_poll_result_for_test(%State{} = state, repos, repo_result, now_ms) do
    # A test's polled issues are tickets under their own ids and identifiers.
    state = %{state | poll_filing: [identity: :linear]}
    {result, buckets, state} = apply_repo_poll_result(state, repos, repo_result, now_ms, DateTime.utc_now())
    {result, buckets, %{state | poll_filing: []}}
  end

  @doc false
  @spec poll_candidate_issue_buckets_for_test(
          State.t(),
          [term()],
          (term() -> {:ok, [Issue.t()]} | {:error, term()}),
          integer(),
          keyword()
        ) ::
          {:ok, %{dispatchable: [Issue.t()], conflicts: [Issue.t()]}, State.t()}
          | {:error, term(), State.t()}
  def poll_candidate_issue_buckets_for_test(%State{} = state, repos, fetcher, now_ms, opts \\ [])
      when is_list(repos) and is_function(fetcher, 1) and is_integer(now_ms) do
    # A test's polled issues are tickets under their own ids and identifiers, unless it asks for the
    # poll's own filing (`identity: :issued`).
    filing = [identity: Keyword.get(opts, :identity, :linear)]
    {result, buckets, state} = poll_candidate_issue_buckets(%{state | poll_filing: filing}, repos, fetcher, now_ms)
    {result, buckets, %{state | poll_filing: []}}
  end

  @doc false
  @spec current_tracker_kind_for_test() :: atom()
  def current_tracker_kind_for_test do
    current_tracker_kind()
  end

  @doc false
  @spec review_agent_enabled_for_repo_for_test(String.t() | nil) :: boolean()
  def review_agent_enabled_for_repo_for_test(repo_key) do
    review_agent_enabled_for_repo(repo_key)
  end

  defp poll_candidate_issue_buckets(%State{} = state, repos, fetcher, now_ms)
       when is_list(repos) and is_function(fetcher, 1) and is_integer(now_ms) do
    state = sync_repo_poll_state(state, repos, now_ms)

    case take_due_repo(state, repos, now_ms) do
      {nil, state} ->
        buckets = candidate_buckets_from_cache(state, repos)
        {:ok, buckets, put_conflict_bucket(state, buckets.conflicts)}

      {repo, state} ->
        poll_due_repo(state, repos, repo, fetcher, now_ms)
    end
  end

  defp poll_due_repo(state, repos, repo, fetcher, now_ms) do
    repo_name = repo_name(repo)
    read_at = DateTime.utc_now()
    result = fetcher.(repo)
    apply_due_repo_fetch_result(state, repos, repo_name, result, now_ms, read_at)
  end

  defp apply_repo_poll_result(state, repos, :not_due, _now_ms, _read_at) do
    buckets = candidate_buckets_from_cache(state, repos)
    {:ok, buckets, put_conflict_bucket(state, buckets.conflicts)}
  end

  defp apply_repo_poll_result(state, repos, {repo_name, result}, now_ms, read_at) when is_binary(repo_name) do
    apply_due_repo_fetch_result(state, repos, repo_name, result, now_ms, read_at)
  end

  defp apply_repo_poll_result(state, _repos, result, _now_ms, _read_at), do: {:error, {:invalid_repo_poll_result, result}, state}

  # `read_at` is when Linear was read, taken just before the fetch. The poll files the tickets
  # Symphony had not seen as of then and projects again what the records mark as failed
  # (`TicketObservation.reconcile_all/3`).
  defp apply_due_repo_fetch_result(state, repos, repo_name, result, now_ms, read_at) do
    case result do
      {:ok, issues} when is_list(issues) ->
        observe_repo_poll(repo_name, issues, read_at, state.poll_filing)
        next_due_ms = now_ms + linear_poll_interval_ms(state) + first_poll_offset_ms(state, repos, repo_name)

        state =
          state
          |> put_repo_poll_cache(repo_name, issues, now_ms)
          |> put_repo_next_due(repo_name, next_due_ms)
          |> keep_forced_repo_due(repo_name)
          |> record_tracker_poll_success()

        buckets = candidate_buckets_from_cache(state, repos)
        {:ok, buckets, put_conflict_bucket(state, buckets.conflicts)}

      {:error, reason} ->
        state =
          state
          |> put_repo_next_due(repo_name, now_ms + repo_poll_retry_delay_ms(state, repos))
          |> keep_forced_repo_due(repo_name)
          |> record_tracker_poll_failure(reason)

        cond do
          repo_poll_cache_warmed?(state, repo_name) ->
            Logger.warning("Linear repo poll failed for #{repo_name}; using cached candidate issues: #{inspect(reason)}")
            buckets = candidate_buckets_from_cache(state, repos)
            {:ok, buckets, put_conflict_bucket(state, buckets.conflicts)}

          repo_poll_failure_count(state, repo_name) + 1 >= @repo_poll_cold_failure_warm_after ->
            failure_count = repo_poll_failure_count(state, repo_name) + 1

            Logger.warning("Linear repo poll failed for #{repo_name} #{failure_count} consecutive times; treating cold cache as empty: #{inspect(reason)}")

            state = put_repo_poll_cache(state, repo_name, [], now_ms)
            buckets = candidate_buckets_from_cache(state, repos)
            {:ok, buckets, put_conflict_bucket(state, buckets.conflicts)}

          true ->
            state = put_repo_cold_poll_failure(state, repo_name)
            {:error, reason, state}
        end
    end
  end

  # The dispatch candidates of the cycle, read on each cycle from each repo's ticket records
  # (`Dispatch.Candidates`), a store read with no Linear read. A repo whose records can't be read
  # gives no candidates that cycle. Nothing dispatches until every repo's cache is warm, so after a
  # start the first poll of each repo has filed the tickets Symphony had not seen.
  defp candidate_buckets_from_cache(%State{} = state, repos) when is_list(repos) do
    settings = Config.settings!()
    # One read of every repo's records for the cycle: each repo's candidates come from its own, and
    # every ticket's sub-tickets are indexed once from all of them (a sub-ticket may be in another repo).
    # A record stored for another ticket's Linear issue is that ticket's, never a candidate of its own.
    records = with records when not is_list(records) <- RunStore.list_all_ticket_states(), do: []
    records = TicketState.drop_external_relations(records)
    by_repo = Enum.group_by(records, &Map.get(&1, :repo_key))
    sub_tickets = TicketState.sub_tickets_by_parent(records)

    results =
      for repo <- repos do
        repo_name = repo_name(repo)
        {repo_name, record_dispatch_candidates(state, repo, settings, {Map.get(by_repo, repo_name, []), sub_tickets})}
      end

    buckets = Client.aggregate_repo_results(results)

    if repo_poll_cache_warmed?(state, repos) do
      buckets
    else
      %{buckets | dispatchable: []}
    end
  end

  defp record_dispatch_candidates(%State{} = state, repo, settings, {records, sub_tickets}) do
    repo_name = repo_name(repo)
    polled = state.repo_poll_cache |> Map.get(repo_name, %{}) |> Map.get(:issues, []) |> Map.new(&{&1.id, &1})
    opts = [sub_tickets: sub_tickets] ++ route_opts(repo, settings)
    candidates = Candidates.from_records(repo_name, records, settings, opts).candidates
    # The poll names an issue by Linear's id: a ticket with a Symphony-issued id is the polled
    # issue its `linear` reference names.
    linear_ids = Map.new(records, &{TicketState.normalize(&1).issue_id, TicketState.linear_id(&1)})
    for issue <- candidates, do: with_held_text(issue, Map.get(polled, Map.get(linear_ids, issue.id) || issue.id))
  end

  @record_issue_fields [
    :id,
    :identifier,
    :title,
    :description,
    :team,
    :project,
    :state,
    :labels,
    :priority,
    :assignee_id,
    :assigned_to_worker,
    :sub_issues,
    :parent,
    :url,
    :repo_key,
    :created_at
  ]

  # An issue rebuilt from its record (`Candidates.issue_from_record/1`) decides with what its record
  # says, its title and description included. What the record does not keep (linked issues and
  # branch) comes from the issue Symphony already holds for the ticket when it has one (the poll
  # cache's for a candidate, a run's or the started candidate's for the tick and the revalidation),
  # with the `updatedAt` it was read at, which the quality gate keys its verdict on.
  defp with_held_text(%Issue{} = issue, nil), do: issue
  defp with_held_text(%Issue{} = issue, %Issue{} = held), do: struct(held, Map.take(issue, @record_issue_fields))

  # The route's assignee, else the tracker's, as the poll filters by; `me` is the viewer's id.
  defp route_opts(repo, settings) do
    case String.trim(route_assignee(repo) || settings.tracker.assignee || "") do
      "me" -> [route: repo, assignee_ids: List.wrap(Client.known_viewer_id())]
      _assignee -> [route: repo]
    end
  end

  defp route_assignee(%{assignee: assignee}), do: assignee
  defp route_assignee(_repo), do: nil

  # A repo Symphony has not polled yet (every repo at boot, or one a config reload adds) is due at
  # once: startup is a trigger, and nothing dispatches until every repo's cache is warm. Its first
  # poll then puts its next one on its stagger slot (`first_poll_offset_ms/3`), so the timed polls
  # stay spread over the interval.
  defp sync_repo_poll_state(%State{} = state, repos, now_ms) do
    repo_names = Enum.map(repos, &repo_name/1)
    existing_due = state.repo_poll_due_at_ms || %{}
    existing_cache = state.repo_poll_cache || %{}
    repo_poll_due_at_ms = Map.new(repo_names, &{&1, Map.get(existing_due, &1, now_ms)})

    %{
      state
      | repo_poll_due_at_ms: repo_poll_due_at_ms,
        repo_poll_cache: Map.take(existing_cache, repo_names),
        repo_poll_forced: MapSet.intersection(state.repo_poll_forced, MapSet.new(repo_names)),
        repo_poll_forced_at_ms: Map.take(state.repo_poll_forced_at_ms, repo_names),
        conflicts: state.conflicts || %{}
    }
  end

  # A move marks its repo forced, so the next poll due by then takes it ahead of any other due repo.
  # A forcing whose poll has not started yet already covers the move. One whose poll started inside
  # the window may have read Linear before the move, so the move is polled again at the window's end;
  # later moves in the window share that poll. Outside the window the repo is due now.
  defp force_repo_due(%State{} = state, repo_key, now_ms) when is_binary(repo_key) do
    forced_at_ms = Map.get(state.repo_poll_forced_at_ms, repo_key)

    cond do
      MapSet.member?(state.repo_poll_forced, repo_key) ->
        {:coalesced, state}

      is_integer(forced_at_ms) and now_ms - forced_at_ms < @forced_poll_window_ms ->
        mark_repo_forced(state, repo_key, forced_at_ms + @forced_poll_window_ms)

      true ->
        mark_repo_forced(state, repo_key, now_ms)
    end
  end

  defp force_repo_due(%State{} = state, _repo_key, now_ms), do: {{:poll_at, now_ms}, state}

  defp mark_repo_forced(%State{} = state, repo_key, due_at_ms) do
    {{:poll_at, due_at_ms},
     %{
       state
       | repo_poll_due_at_ms: Map.update(state.repo_poll_due_at_ms, repo_key, due_at_ms, &min(&1, due_at_ms)),
         repo_poll_forced: MapSet.put(state.repo_poll_forced, repo_key),
         repo_poll_forced_at_ms: Map.put(state.repo_poll_forced_at_ms, repo_key, due_at_ms)
     }}
  end

  # The repo this poll fetches; its forced mark goes with it, so a move made while it is in flight
  # marks it again.
  defp take_due_repo(%State{} = state, repos, now_ms) do
    case next_due_repo(state, repos, now_ms) do
      nil -> {nil, state}
      repo -> {repo, %{state | repo_poll_forced: MapSet.delete(state.repo_poll_forced, repo_name(repo))}}
    end
  end

  # A repo forced while its poll was in flight stays due by its forcing: that poll may have read it
  # before the move.
  defp keep_forced_repo_due(%State{} = state, repo_name) do
    if MapSet.member?(state.repo_poll_forced, repo_name) do
      forced_at_ms = Map.fetch!(state.repo_poll_forced_at_ms, repo_name)
      %{state | repo_poll_due_at_ms: Map.update!(state.repo_poll_due_at_ms, repo_name, &min(&1, forced_at_ms))}
    else
      state
    end
  end

  # A forced repo whose forcing is due goes first, the oldest forcing first.
  defp next_due_repo(%State{} = state, repos, now_ms) do
    case Enum.filter(repos, &forced_repo_due?(state, repo_name(&1), now_ms)) do
      [] -> next_timed_due_repo(state, repos, now_ms)
      forced -> Enum.min_by(forced, &{Map.fetch!(state.repo_poll_forced_at_ms, repo_name(&1)), repo_name(&1)})
    end
  end

  defp forced_repo_due?(%State{} = state, repo_name, now_ms),
    do: MapSet.member?(state.repo_poll_forced, repo_name) and state.repo_poll_forced_at_ms[repo_name] <= now_ms

  defp next_timed_due_repo(%State{} = state, repos, now_ms) do
    # Repos due at the same time (every repo at boot) go in the order they are configured.
    sorted_repos =
      repos
      |> Enum.with_index()
      |> Enum.map(fn {repo, index} -> {repo, Map.get(state.repo_poll_due_at_ms, repo_name(repo), now_ms), index} end)
      |> Enum.sort_by(fn {_repo, due_at_ms, index} -> {due_at_ms, index} end)
      |> Enum.map(fn {repo, due_at_ms, _index} -> {repo, due_at_ms} end)

    sorted_repos
    |> Enum.find(fn {_repo, due_at_ms} -> due_at_ms <= now_ms end)
    |> case do
      {repo, _due_at_ms} ->
        repo

      nil ->
        nil
    end
  end

  defp repo_poll_cache_warmed?(%State{} = state, repos) when is_list(repos) do
    Enum.all?(repos, &repo_poll_cache_warmed?(state, repo_name(&1)))
  end

  defp repo_poll_cache_warmed?(%State{} = state, repo_name) when is_binary(repo_name) do
    case Map.get(state.repo_poll_cache, repo_name) do
      nil -> false
      cache_entry -> Map.get(cache_entry, :warmed?, true)
    end
  end

  defp put_repo_poll_cache(%State{} = state, repo_name, issues, now_ms) do
    cache_entry = %{issues: issues, fetched_at_ms: now_ms}
    %{state | repo_poll_cache: Map.put(state.repo_poll_cache, repo_name, cache_entry)}
  end

  defp put_repo_next_due(%State{} = state, repo_name, due_at_ms) do
    %{state | repo_poll_due_at_ms: Map.put(state.repo_poll_due_at_ms, repo_name, due_at_ms)}
  end

  defp repo_poll_failure_count(%State{} = state, repo_name) do
    state.repo_poll_cache
    |> Map.get(repo_name, %{})
    |> Map.get(:cold_failure_count, 0)
  end

  defp put_repo_cold_poll_failure(%State{} = state, repo_name) do
    failure_entry = %{
      issues: [],
      fetched_at_ms: nil,
      cold_failure_count: repo_poll_failure_count(state, repo_name) + 1,
      warmed?: false
    }

    %{state | repo_poll_cache: Map.put(state.repo_poll_cache, repo_name, failure_entry)}
  end

  # The poll files the tickets Symphony has not seen and takes nothing from Linear for one it holds
  # (`TicketObservation.reconcile_all/3`).
  defp observe_repo_poll(repo_name, issues, read_at, filing),
    do: TicketObservation.reconcile_all(repo_name, issues, [now: read_at] ++ filing)

  # A failed poll is tried again after `issues.poll_interval_ms`, so a cold cache, which holds
  # dispatch back, warms as soon as before.
  defp repo_poll_retry_delay_ms(%State{poll_interval_ms: interval_ms}, _repos)
       when is_integer(interval_ms) and interval_ms > 0 do
    interval_ms * RateLimit.poll_interval_multiplier()
  end

  defp repo_poll_retry_delay_ms(state, repos), do: repo_poll_stagger_ms(state, repos)

  # When a repo is polled again after a poll that read Linear: `linear.reconcile_interval_ms`, since
  # nothing waits on the poll any more and it only files new tickets and re-projects Symphony's
  # failed writes. A record change still asks for its repo's cycle at once (`request_refresh/3`).
  # Soft brake: stretch the interval while Linear reports little of the hourly budget left, so
  # Symphony rarely runs it down to zero.
  defp linear_poll_interval_ms(%State{}), do: Config.linear_reconcile_interval_ms() * RateLimit.poll_interval_multiplier()

  defp put_conflict_bucket(%State{} = state, conflicts) when is_list(conflicts) do
    conflict_map =
      conflicts
      |> Enum.reject(&(issue_id(&1) == nil))
      |> Map.new(fn issue -> {issue_id(issue), issue} end)

    %{state | conflicts: conflict_map}
  end

  defp next_repo_poll_delay_ms(%State{} = state, now_ms) when is_integer(now_ms) do
    state.repo_poll_due_at_ms
    |> case do
      due_at_ms when is_map(due_at_ms) and map_size(due_at_ms) > 0 ->
        due_at_ms
        |> Map.values()
        |> Enum.min()
        |> Kernel.-(now_ms)
        |> max(0)

      _ ->
        state.poll_interval_ms
    end
  end

  # A repo's first poll (its cache not warm yet) puts its next one on its stagger slot: the repo's
  # place in the config times `interval_ms / repo_count`, on either source. Every later poll is one
  # interval on, so each repo keeps its offset.
  defp first_poll_offset_ms(%State{} = state, repos, repo_name) do
    if repo_poll_cache_warmed?(state, repo_name) do
      0
    else
      index = Enum.find_index(repos, &(repo_name(&1) == repo_name)) || 0
      index * repo_poll_stagger_ms(state, repos)
    end
  end

  defp repo_poll_stagger_ms(%State{poll_interval_ms: interval_ms}, repos)
       when is_integer(interval_ms) and interval_ms > 0 and is_list(repos) do
    repo_count = max(length(repos), 1)
    max(1, div(interval_ms, repo_count))
  end

  defp repo_poll_stagger_ms(_state, _repos), do: 1

  defp repo_name(repo) when is_map(repo) do
    Map.get(repo, :name) || Map.get(repo, "name") || inspect(repo)
  end

  defp repo_name(repo), do: inspect(repo)

  defp issue_id(%Issue{id: id}) when is_binary(id) and id != "", do: id
  defp issue_id(_issue), do: nil

  defp apply_running_issue_states_result(%State{} = state, [], _result), do: state

  defp apply_running_issue_states_result(%State{} = state, running_ids, {:ok, issues})
       when is_list(running_ids) and is_list(issues) do
    issues
    |> reconcile_running_issue_states(
      state,
      active_state_set(),
      terminal_state_set()
    )
    |> reconcile_missing_running_issue_ids(running_ids, issues)
  end

  defp apply_running_issue_states_result(%State{} = state, _running_ids, {:error, reason}) do
    Logger.debug("Failed to refresh running issue states: #{inspect(reason)}; keeping active workers")
    state
  end

  defp apply_running_issue_states_result(%State{} = state, _running_ids, result) do
    Logger.debug("Ignoring invalid running issue state refresh result: #{inspect(result)}")
    state
  end

  @doc false
  @spec reconcile_issue_states_for_test([Issue.t()], term()) :: term()
  def reconcile_issue_states_for_test(issues, %State{} = state) when is_list(issues) do
    reconcile_running_issue_states(issues, state, active_state_set(), terminal_state_set())
  end

  def reconcile_issue_states_for_test(issues, state) when is_list(issues) do
    reconcile_running_issue_states(issues, state, active_state_set(), terminal_state_set())
  end

  @doc false
  @spec should_dispatch_issue_for_test(Issue.t(), term()) :: boolean()
  def should_dispatch_issue_for_test(%Issue{} = issue, %State{} = state) do
    should_dispatch_issue?(issue, state, active_state_set(), terminal_state_set())
  end

  @doc false
  @spec usage_read_gate_for_test(State.t(), Issue.t()) :: String.t() | nil
  def usage_read_gate_for_test(%State{} = state, %Issue{} = issue), do: usage_read_gate(state, issue)

  @doc false
  @spec run_profile_for_test(State.t(), Issue.t(), boolean()) :: Config.Runs.Run.t()
  def run_profile_for_test(%State{} = state, %Issue{} = issue, continuation?), do: run_profile_for_issue(state, issue, continuation?)

  @doc false
  @spec run_watchdogs_for_test(State.t()) :: State.t()
  def run_watchdogs_for_test(%State{} = state), do: state |> reconcile_stalled_running_issues() |> maybe_run_watchdog()

  @doc false
  @spec apply_operator_stops_result_for_test(State.t(), [String.t()], term(), DateTime.t()) :: State.t()
  def apply_operator_stops_result_for_test(%State{} = state, stopped_ids, result, read_at \\ DateTime.utc_now()) when is_list(stopped_ids),
    do: state |> apply_operator_stops_result(stopped_ids, result, read_at) |> await_tracker_tasks()

  @doc false
  @spec put_dispatch_order_for_test(State.t(), [Issue.t() | term()]) :: State.t()
  def put_dispatch_order_for_test(%State{} = state, issues) when is_list(issues), do: put_dispatch_order(state, issues)

  # The issues a test hands to dispatch stand for candidates, which the cycle builds from their
  # records: one with no filed record is filed as it is first, so dispatch's read of its record finds
  # it, under its own id and identifier (`identity: :linear`), so the test's issue is the ticket. A
  # filed record is left as it is, so a test can move it after the cycle chose the ticket.
  @doc false
  @spec dispatch_chosen_issues_for_test([Issue.t() | term()], State.t()) :: State.t()
  def dispatch_chosen_issues_for_test(issues, %State{} = state) when is_list(issues) do
    Enum.each(issues, &file_candidate_for_test(&1, state))
    issues |> dispatch_chosen_issues(state) |> await_tracker_tasks()
  end

  # The candidate is filed as a poll files it, and so is each sub-issue the test gave it: a record of
  # its own that names the candidate as parent (one with no record yet in the state the test lists
  # it in), which is where Symphony reads a ticket's sub-tickets from.
  defp file_candidate_for_test(%Issue{id: issue_id} = issue, %State{} = state) when is_binary(issue_id) do
    repo_key = issue_repo_key(issue) || state.repo_key || Config.repo_key!()
    _outcome = TicketObservation.observe(repo_key, issue, identity: :linear)

    for %{id: sub_id} = sub when is_binary(sub_id) <- List.wrap(issue.sub_issues), is_binary(issue.identifier) do
      new? = is_nil(RunStore.get_ticket_state(sub_id))
      :ok = TicketSignals.record_parent(repo_key, %{id: sub_id, identifier: Map.get(sub, :identifier)}, %{identifier: issue.identifier, title: issue.title})
      # One the test filed itself keeps the phase its own record holds.
      if new? and is_binary(Map.get(sub, :state)), do: RunStore.update_ticket_state(sub_id, %{phase: sub.state})
    end

    :ok
  end

  defp file_candidate_for_test(_issue, _state), do: :ok

  @doc false
  @spec start_usage_limit_canary_for_test(State.t(), UsageLimit.key(), ([String.t()] -> term())) :: State.t()
  def start_usage_limit_canary_for_test(%State{} = state, key, issue_fetcher) when is_function(issue_fetcher, 1) do
    state |> start_usage_limit_canary(key, Map.fetch!(state.usage_limits, key), issue_fetcher) |> await_tracker_tasks()
  end

  @doc false
  @spec release_merging_ci_waits_for_test(State.t(), [Issue.t()]) :: State.t()
  def release_merging_ci_waits_for_test(%State{} = state, issues) when is_list(issues), do: release_merging_ci_waits(state, issues)

  @doc false
  @spec release_slots_for_test(State.t(), [Issue.t()], boolean()) :: State.t()
  def release_slots_for_test(%State{} = state, issues, warm?) when is_list(issues), do: release_slots(state, issues, warm?)

  @doc false
  @spec dispatch_order_slots_for_test(State.t()) :: map()
  def dispatch_order_slots_for_test(%State{} = state), do: dispatch_order_slots(state)

  @doc false
  @spec available_slots_for_test(State.t()) :: non_neg_integer()
  def available_slots_for_test(%State{} = state), do: available_slots(state)

  @doc false
  @spec put_blocked_for_test(State.t(), [Issue.t()]) :: State.t()
  def put_blocked_for_test(%State{} = state, issues) when is_list(issues), do: put_blocked(state, issues)

  @doc false
  @spec sweep_dependencies_for_test(String.t(), [Issue.t()], [String.t()]) :: non_neg_integer()
  def sweep_dependencies_for_test(repo_name, issues, terminal_states) when is_list(issues) do
    {changed, _cache} = sweep_dependencies(repo_name, issues, terminal_states, UpdateHold.empty_cache())
    changed
  end

  @doc false
  @spec tend_owed_turns_for_test(term()) :: term()
  def tend_owed_turns_for_test(%State{} = state), do: state |> tend_owed_turns() |> await_tracker_tasks()

  @doc false
  @spec tend_groomed_parents_for_test([Issue.t()], term()) :: term()
  def tend_groomed_parents_for_test(issues, %State{} = state) when is_list(issues), do: state |> tend_groomed_parents(issues) |> await_tracker_tasks()

  @doc false
  @spec conductor_opts_for_test(term(), Issue.t()) :: keyword()
  def conductor_opts_for_test(%State{} = state, %Issue{} = issue), do: conductor_opts(state, issue)

  @doc false
  @spec close_finished_parents_for_test([Issue.t()], term()) :: term()
  def close_finished_parents_for_test(issues, %State{} = state) when is_list(issues) do
    Enum.each(issues, &file_candidate_for_test(&1, state))
    state |> close_finished_parents(issues) |> await_tracker_tasks()
  end

  @doc false
  @spec park_breakdown_parents_for_test([Issue.t()], term()) :: term()
  def park_breakdown_parents_for_test(issues, %State{} = state) when is_list(issues) do
    Enum.each(issues, &file_candidate_for_test(&1, state))
    issues |> park_breakdown_parents(state) |> await_tracker_tasks()
  end

  @doc false
  @spec revalidate_issue_for_dispatch_for_test(Issue.t(), ([String.t()] -> term())) ::
          {:ok, Issue.t()} | {:skip, Issue.t() | :missing} | {:error, term()}
  def revalidate_issue_for_dispatch_for_test(%Issue{} = issue, issue_fetcher)
      when is_function(issue_fetcher, 1) do
    revalidate_issue_for_dispatch(issue, issue_fetcher, terminal_state_set())
  end

  @doc false
  @spec hold_for_main_ci_for_test(State.t(), [Issue.t()], term()) :: [{Issue.t(), String.t() | nil}]
  def hold_for_main_ci_for_test(%State{} = state, issues, context) when is_list(issues) do
    candidates = main_ci_candidates(state, issues, context)
    hold_for_main_ci(candidates)
    candidates
  end

  @doc false
  @spec revalidate_issue_from_record_for_test(Issue.t(), String.t(), boolean()) ::
          {:ok, Issue.t()} | {:skip, Issue.t() | :missing} | {:error, term()}
  def revalidate_issue_from_record_for_test(%Issue{} = issue, repo_key, sticky_route? \\ false) do
    opts = [sticky_route?: sticky_route?, repo_key: repo_key]
    revalidate_issue_for_dispatch(issue, dispatch_issue_fetcher(repo_key), terminal_state_set(), opts)
  end

  @doc false
  @spec dispatch_refusal_for_test(Issue.t()) :: String.t()
  def dispatch_refusal_for_test(%Issue{} = issue), do: dispatch_refusal(issue, terminal_state_set())

  @doc false
  @spec dispatch_revalidated_issue_for_test(Issue.t(), boolean()) :: boolean()
  def dispatch_revalidated_issue_for_test(%Issue{} = issue, sticky_route?) when is_boolean(sticky_route?) do
    dispatch_revalidated_issue?(issue, terminal_state_set(), sticky_route?)
  end

  # Test-only entrypoint that exercises the active-retry path synchronously.
  # The production path goes through start_dispatch_readiness/3 (async Task),
  # but unit tests for retry routing only need the dispatch decision and run
  # against a bare State struct (no Orchestrator GenServer), so they invoke
  # handle_active_retry_after_readiness/4 directly via the *_sync_for_test
  # helpers below. Integration tests in OrchestratorStatusTest exercise the
  # full async chain via wait_for_orchestrator_state/3.
  @doc false
  @spec handle_retry_issue_for_test(State.t(), String.t(), non_neg_integer(), map(), ([String.t()] -> term())) ::
          {:noreply, State.t()}
  def handle_retry_issue_for_test(%State{} = state, issue_id, attempt, metadata, issue_fetcher)
      when is_binary(issue_id) and is_integer(attempt) and is_map(metadata) and is_function(issue_fetcher, 1) do
    {:noreply, state} = handle_retry_issue_sync_for_test(state, issue_id, attempt, metadata, issue_fetcher)
    {:noreply, await_tracker_tasks(state)}
  end

  @doc false
  @spec persist_run_start_for_test(Issue.t(), map(), non_neg_integer() | nil) :: :ok
  def persist_run_start_for_test(%Issue{} = issue, running_entry, attempt) when is_map(running_entry) do
    persist_run_start(issue, running_entry, attempt)
  end

  @doc false
  @spec active_state_set_for_test() :: MapSet.t(String.t())
  def active_state_set_for_test, do: active_state_set()

  @doc false
  @spec select_worker_host_for_test(term(), String.t() | nil) :: String.t() | nil | :no_worker_capacity
  def select_worker_host_for_test(%State{} = state, preferred_worker_host) do
    select_worker_host(state, preferred_worker_host)
  end

  @doc false
  @spec sibling_active_workspace_identifiers_for_test(State.t(), String.t(), String.t() | nil) :: [String.t()]
  def sibling_active_workspace_identifiers_for_test(%State{} = state, issue_id, repo_key) do
    sibling_active_workspace_identifiers(state, issue_id, repo_key)
  end

  @doc false
  @spec seed_watching_for_test(State.t()) :: State.t()
  def seed_watching_for_test(%State{} = state) do
    seed_watching_from_completed_run_metadata(state)
  end

  defp reconcile_running_issue_states([], state, _active_states, _terminal_states), do: state

  defp reconcile_running_issue_states([issue | rest], state, active_states, terminal_states) do
    reconcile_running_issue_states(
      rest,
      reconcile_issue_state(issue, state, active_states, terminal_states),
      active_states,
      terminal_states
    )
  end

  defp reconcile_issue_state(%Issue{} = issue, state, active_states, terminal_states) do
    cond do
      terminal_issue_state?(issue.state, terminal_states) and merging_terminal_grace?(state, issue) ->
        maybe_start_merging_terminal_grace(state, issue)

      terminal_issue_state?(issue.state, terminal_states) ->
        Logger.info("Issue moved to terminal state: #{issue_context(issue)} state=#{issue.state}; stopping active agent")

        running_entry = Map.get(state.running, issue.id)

        state
        |> terminate_running_issue(issue.id, remove_workspace: :terminal, issue_state: issue.state)
        |> finish_slot(issue, running_entry, "it moved to #{issue.state}")

      active_issue_state?(issue.state, active_states) ->
        refresh_running_issue_state(state, issue)

      fresh_dispatch_stale_state?(state, issue) ->
        Logger.debug("Ignoring non-active issue state during fresh dispatch grace: #{issue_context(issue)} state=#{issue.state}")

        state

      true ->
        Logger.info("Issue moved to non-active state: #{issue_context(issue)} state=#{issue.state}; stopping active agent")

        running_entry = Map.get(state.running, issue.id)
        :ok = record_stopped_run_ended(state, running_entry, issue.state)

        state
        |> terminate_running_issue(issue.id, track_completed_run: true)
        |> release_non_active_slot(issue)
        |> put_watching_issue(issue)
    end
  end

  defp reconcile_issue_state(_issue, state, _active_states, _terminal_states), do: state

  defp release_non_active_slot(state, %Issue{} = issue) do
    release_slot(state, issue.id, "it moved to #{issue.state}, which is not an active state")
  end

  defp merging_terminal_grace?(%State{} = state, %Issue{id: issue_id}) do
    case Map.get(state.running, issue_id) do
      %{terminal_grace_until_ms: grace_until_ms} when is_integer(grace_until_ms) ->
        System.monotonic_time(:millisecond) <= grace_until_ms

      %{issue: %Issue{state: running_state}} when is_binary(running_state) ->
        normalize_issue_state(running_state) == @merging_state

      _ ->
        false
    end
  end

  defp maybe_start_merging_terminal_grace(%State{} = state, %Issue{id: issue_id} = issue) do
    case Map.get(state.running, issue_id) do
      %{terminal_grace_until_ms: grace_until_ms} when is_integer(grace_until_ms) ->
        state

      running_entry ->
        Logger.info(
          "Issue moved to terminal state while landing: #{issue_context(issue)} state=#{issue.state}; " <>
            "letting active agent finish for up to #{@merging_terminal_grace_ms}ms"
        )

        grace_until_ms = System.monotonic_time(:millisecond) + @merging_terminal_grace_ms
        running = Map.put(state.running, issue_id, Map.put(running_entry, :terminal_grace_until_ms, grace_until_ms))
        %{state | running: running}
    end
  end

  defp fresh_dispatch_stale_state?(%State{} = state, %Issue{id: issue_id}) when is_binary(issue_id) do
    case Map.get(state.running, issue_id) do
      %{state_reconcile_grace_until_ms: grace_until_ms} when is_integer(grace_until_ms) ->
        System.monotonic_time(:millisecond) <= grace_until_ms

      _ ->
        false
    end
  end

  defp fresh_dispatch_stale_state?(_state, _issue), do: false

  defp watching_issue_ids(%State{} = state) do
    state.completed_run_metadata
    |> Map.keys()
    |> MapSet.new()
    |> MapSet.union(Map.keys(state.watching) |> MapSet.new())
    |> MapSet.to_list()
    |> Enum.filter(&watchable_linear_issue_id?/1)
    |> Enum.reject(&Map.has_key?(state.retry_attempts, &1))
  end

  defp apply_watching_issue_states_result(%State{} = state, [], _result), do: state

  defp apply_watching_issue_states_result(%State{} = state, issue_ids, {:ok, issues})
       when is_list(issue_ids) and is_list(issues) do
    issues
    |> reconcile_watching_issue_states(
      state,
      active_state_set(),
      terminal_state_set()
    )
    |> reconcile_missing_watching_issue_ids(issue_ids, issues)
  end

  defp apply_watching_issue_states_result(%State{} = state, _issue_ids, {:error, reason}) do
    Logger.warning("Failed to refresh watching issue states: #{inspect(reason)}; keeping watched issues")
    state
  end

  defp apply_watching_issue_states_result(%State{} = state, _issue_ids, result) do
    Logger.warning("Ignoring invalid watching issue state refresh result: #{inspect(result)}")
    state
  end

  defp reconcile_watching_issue_states([], state, _active_states, _terminal_states), do: state

  defp reconcile_watching_issue_states([issue | rest], state, active_states, terminal_states) do
    reconcile_watching_issue_states(
      rest,
      reconcile_watching_issue_state(issue, state, active_states, terminal_states),
      active_states,
      terminal_states
    )
  end

  defp reconcile_watching_issue_state(
         %Issue{id: issue_id, state: state_name} = issue,
         state,
         active_states,
         terminal_states
       )
       when is_binary(issue_id) and is_binary(state_name) do
    cond do
      terminal_issue_state?(state_name, terminal_states) ->
        Logger.info("Issue moved to terminal state: #{issue_context(issue)} state=#{state_name}; removing from watching")

        state
        |> maybe_emit_issue_completed(issue, Map.get(state.completed_run_metadata, issue_id, %{}))
        |> forget_completed_issue(issue_id)

      watching_issue_state?(state_name, active_states, terminal_states) ->
        put_watching_issue(state, issue)

      true ->
        %{state | watching: Map.delete(state.watching, issue_id)}
    end
  end

  defp reconcile_watching_issue_state(_issue, state, _active_states, _terminal_states), do: state

  defp reconcile_missing_watching_issue_ids(%State{} = state, requested_issue_ids, issues)
       when is_list(requested_issue_ids) and is_list(issues) do
    visible_issue_ids =
      issues
      |> Enum.flat_map(fn
        %Issue{id: issue_id} when is_binary(issue_id) -> [issue_id]
        _ -> []
      end)
      |> MapSet.new()

    Enum.reduce(requested_issue_ids, state, fn issue_id, state_acc ->
      if MapSet.member?(visible_issue_ids, issue_id) do
        state_acc
      else
        Logger.info("Issue no longer visible during watching-state refresh: issue_id=#{issue_id}; removing from watching")
        forget_completed_issue(state_acc, issue_id)
      end
    end)
  end

  defp reconcile_missing_watching_issue_ids(state, _requested_issue_ids, _issues), do: state

  defp reconcile_missing_running_issue_ids(%State{} = state, requested_issue_ids, issues)
       when is_list(requested_issue_ids) and is_list(issues) do
    visible_issue_ids =
      issues
      |> Enum.flat_map(fn
        %Issue{id: issue_id} when is_binary(issue_id) -> [issue_id]
        _ -> []
      end)
      |> MapSet.new()

    Enum.reduce(requested_issue_ids, state, fn issue_id, state_acc ->
      if MapSet.member?(visible_issue_ids, issue_id) do
        state_acc
      else
        log_missing_running_issue(state_acc, issue_id)
        terminate_running_issue(state_acc, issue_id)
      end
    end)
  end

  defp reconcile_missing_running_issue_ids(state, _requested_issue_ids, _issues), do: state

  defp log_missing_running_issue(%State{} = state, issue_id) when is_binary(issue_id) do
    case Map.get(state.running, issue_id) do
      %{identifier: identifier} ->
        Logger.info("Issue no longer visible during running-state refresh: issue_id=#{issue_id} issue_identifier=#{identifier}; stopping active agent")

      _ ->
        Logger.info("Issue no longer visible during running-state refresh: issue_id=#{issue_id}; stopping active agent")
    end
  end

  defp log_missing_running_issue(_state, _issue_id), do: :ok

  defp refresh_running_issue_state(%State{} = state, %Issue{} = issue) do
    case Map.get(state.running, issue.id) do
      %{issue: _} = running_entry ->
        refreshed_issue = freeze_issue_repo_key(issue, running_entry_repo_key(running_entry))
        %{state | running: Map.put(state.running, issue.id, %{running_entry | issue: refreshed_issue})}

      _ ->
        state
    end
  end

  # A run's stop removes its ticket's workspace only when `opts` name a reason the allow list holds
  # (`remove_workspace: :terminal`); every other stop keeps it (`SymphonyElixir.WorkspaceRemoval`).
  defp terminate_running_issue(%State{} = state, issue_id, opts \\ []) do
    case Map.get(state.running, issue_id) do
      nil ->
        release_issue_claim(state, issue_id)

      %{pid: pid, ref: ref, identifier: identifier} = running_entry ->
        state = record_session_completion_totals(state, running_entry)
        remove_workspace = Keyword.get(opts, :remove_workspace)
        state = maybe_track_completed_run(state, issue_id, running_entry, remove_workspace, opts)

        persist_run_completion(
          running_entry,
          Keyword.get(opts, :status, "stopped"),
          Keyword.get(opts, :error, @stopped_by_symphony)
        )

        # The run's end is written, and no DOWN will report it: the PR watcher reads the ticket now,
        # so its "a run is working" decision doesn't stand until the next timed tick.
        :ok = PrWatch.read_ticket(running_repo_key(state, running_entry), issue_id)

        if is_pid(pid) do
          terminate_task(pid)
        end

        if is_reference(ref) do
          Process.demonitor(ref, [:flush])
        end

        # A run on a host stops there too; its sandbox stays unless the workspace is removed below.
        :ok = Dispatcher.stop_ticket(%{issue_id: issue_id, identifier: identifier})

        cleanup_agent_session_for_terminated_issue(running_entry, opts)

        if Keyword.get(opts, :run_after_run_hook, false) do
          run_after_run_cleanup(running_entry)
        end

        Verification.release(Map.get(running_entry, :verification), Keyword.get(opts, :error, @stopped_by_symphony))

        worker_host = Map.get(running_entry, :worker_host)

        if remove_workspace do
          cleanup_issue_workspace(
            %{
              id: issue_id,
              identifier: identifier,
              repo_key: running_repo_key(state, running_entry),
              remove_reason: remove_workspace,
              state: Keyword.get(opts, :issue_state)
            },
            worker_host
          )
        end

        repo_key = running_repo_key(state, running_entry)

        %{
          state
          | running: Map.delete(state.running, issue_id),
            claimed: MapSet.delete(state.claimed, issue_id),
            retry_attempts: Map.delete(state.retry_attempts, issue_id)
        }
        |> delete_persisted_retry(issue_id, repo_key)

      _ ->
        release_issue_claim(state, issue_id)
    end
  end

  defp reconcile_stalled_running_issues(%State{} = state) do
    timeout_ms = Config.settings!().execution.stall_timeout_ms

    cond do
      timeout_ms <= 0 ->
        state

      map_size(state.running) == 0 ->
        state

      true ->
        now = DateTime.utc_now()

        Enum.reduce(state.running, state, fn {issue_id, running_entry}, state_acc ->
          restart_stalled_issue(state_acc, issue_id, running_entry, now, timeout_ms)
        end)
    end
  end

  defp restart_stalled_issue(state, issue_id, running_entry, now, timeout_ms) do
    elapsed_ms = first_turn_stall_elapsed_ms(running_entry, now)

    cond do
      not (is_integer(elapsed_ms) and elapsed_ms > timeout_ms) -> state
      observed_run?(running_entry) -> stall_restart(state, issue_id, running_entry, elapsed_ms)
      true -> log_unobserved_run(state, issue_id, running_entry, now)
    end
  end

  defp stall_restart(state, issue_id, running_entry, elapsed_ms) do
    identifier = Map.get(running_entry, :identifier, issue_id)
    session_id = running_entry_session_id(running_entry)

    Logger.warning("Issue stalled: issue_id=#{issue_id} issue_identifier=#{identifier} session_id=#{session_id} elapsed_ms=#{elapsed_ms}; restarting with backoff")

    next_attempt = next_retry_attempt_from_running(running_entry)
    error = "The agent showed no activity for #{max(div(elapsed_ms, 60_000), 1)} minutes, so Symphony restarted it."

    record_dispatch_outcome(running_entry, {:silent, error})

    state =
      terminate_running_issue(state, issue_id, status: "timeout", error: error)

    if pr_run_entry?(running_entry) do
      state
    else
      schedule_issue_retry(state, issue_id, next_attempt, %{
        repo_key: running_entry_repo_key(running_entry),
        identifier: identifier,
        title: running_entry_title(running_entry),
        error: error
      })
    end
  end

  # Silence is proven only once the orchestrator has heard from the run's agent: a session id, a
  # transcript event or a `tool_progress` heartbeat. A run it never heard from is unobserved, not
  # silent (TP-1273: a reviewer whose events never reached the orchestrator was killed while it
  # worked), so both watchdogs leave it to the exit path and the agent's own timeouts.
  defp observed_run?(%{session_id: session_id}) when is_binary(session_id), do: true
  defp observed_run?(%{last_codex_timestamp: %DateTime{}}), do: true
  defp observed_run?(%{agent_observed: true}), do: true
  defp observed_run?(_running_entry), do: false

  defp log_unobserved_run(state, _issue_id, %{unobserved_logged: true}, _now), do: state

  defp log_unobserved_run(state, issue_id, running_entry, now) do
    identifier = Map.get(running_entry, :identifier, issue_id)
    age_ms = max(0, DateTime.diff(now, Map.get(running_entry, :started_at) || now, :millisecond))

    Logger.warning(
      "watchdog.unobserved_run issue_id=#{issue_id} issue_identifier=#{identifier} run_kind=#{watchdog_run_kind(running_entry)} age_ms=#{age_ms}; no session or agent event seen, not restarting"
    )

    put_running_entry(state, issue_id, Map.put(running_entry, :unobserved_logged, true))
  end

  defp watchdog_run_kind(%{run_profile: %{kind: kind}}), do: to_string(kind)
  defp watchdog_run_kind(running_entry), do: if(pr_run_entry?(running_entry), do: "pr", else: "unknown")

  defp first_turn_stall_elapsed_ms(%{last_codex_timestamp: %DateTime{}}, _now), do: nil

  defp first_turn_stall_elapsed_ms(running_entry, now) do
    running_entry
    |> first_turn_started_at()
    |> after_linear_wait(running_entry)
    |> case do
      %DateTime{} = timestamp ->
        max(0, DateTime.diff(now, timestamp, :millisecond))

      _ ->
        nil
    end
  end

  # A workspace hook (`after_create` can take minutes) runs under its own timeout, so
  # while one runs the clock starts at its deadline, and once it has ended, at its end.
  defp first_turn_started_at(%{host_run: %{}}), do: nil
  defp first_turn_started_at(%{workspace_hook: %{deadline: %DateTime{} = deadline}}), do: deadline
  defp first_turn_started_at(%{step: %{mode: "machine", deadline: %DateTime{} = deadline}}), do: deadline
  defp first_turn_started_at(%{step: %{waiting: waiting}}) when not is_nil(waiting), do: nil

  defp first_turn_started_at(running_entry) when is_map(running_entry) do
    Map.get(running_entry, :last_event_at) || Map.get(running_entry, :started_at)
  end

  defp first_turn_started_at(_running_entry), do: nil

  defp maybe_run_watchdog(%State{} = state) do
    config = Config.settings!().watchdog

    cond do
      config.enabled != true ->
        state

      map_size(state.running) == 0 ->
        state

      true ->
        now = DateTime.utc_now()

        Enum.reduce(state.running, state, fn {issue_id, running_entry}, state_acc ->
          maybe_restart_stuck_issue(state_acc, issue_id, running_entry, now, config.no_progress_threshold_ms)
        end)
    end
  end

  defp maybe_restart_stuck_issue(state, issue_id, _running_entry, now, threshold_ms) do
    case Map.get(state.running, issue_id) do
      nil ->
        state

      running_entry ->
        elapsed_ms = watchdog_elapsed_ms(running_entry, now)

        cond do
          not (is_integer(elapsed_ms) and elapsed_ms >= threshold_ms) -> state
          observed_run?(running_entry) -> restart_stuck_issue(state, issue_id, running_entry, elapsed_ms)
          true -> log_unobserved_run(state, issue_id, running_entry, now)
        end
    end
  end

  defp watchdog_elapsed_ms(running_entry, now) do
    running_entry
    |> watchdog_clock_started_at()
    |> case do
      %DateTime{} = timestamp ->
        max(0, DateTime.diff(now, timestamp, :millisecond))

      _ ->
        nil
    end
  end

  # As for the first-turn stall check, a running workspace hook's clock starts at its deadline.
  # So does the clock of a run waiting on one of Symphony's own tool calls: the agent shows no
  # activity until the call returns, at the latest when its timeout stops it.
  # A run on a host is bounded on its host, which reports its end.
  defp watchdog_clock_started_at(%{host_run: %{}}), do: nil
  defp watchdog_clock_started_at(%{workspace_hook: %{deadline: %DateTime{} = deadline}}), do: deadline
  # A machine step runs under its own timeout, and a run waiting for its next turn's slot waits on
  # the orchestrator, so neither is stuck.
  defp watchdog_clock_started_at(%{step: %{mode: "machine", deadline: %DateTime{} = deadline}}), do: deadline
  defp watchdog_clock_started_at(%{step: %{waiting: waiting}}) when not is_nil(waiting), do: nil

  defp watchdog_clock_started_at(running_entry) do
    last_event_at = watchdog_last_event_at(running_entry)

    case pending_tool_deadline(running_entry) do
      %DateTime{} = deadline when is_struct(last_event_at, DateTime) -> Enum.max([last_event_at, deadline], DateTime)
      _no_deadline -> last_event_at
    end
  end

  defp watchdog_last_event_at(running_entry) when is_map(running_entry) do
    (Map.get(running_entry, :last_event_at) ||
       Map.get(running_entry, :last_codex_timestamp) ||
       Map.get(running_entry, :started_at))
    |> after_linear_wait(running_entry)
  end

  defp watchdog_last_event_at(_running_entry), do: nil

  # A run waiting out a Linear rate limit or outage is neither stalled nor stuck: the stall
  # and no-progress clocks start again when its latest wait ends.
  defp after_linear_wait(%DateTime{} = timestamp, %{linear_wait_until: %DateTime{} = wait_until}) do
    if DateTime.after?(wait_until, timestamp), do: wait_until, else: timestamp
  end

  defp after_linear_wait(timestamp, _running_entry), do: timestamp

  defp put_pending_tool_call(running_entry, {:started, call_id, call}) do
    Map.update(running_entry, :pending_tool_calls, %{call_id => call}, &Map.put(&1, call_id, call))
  end

  # As for a workspace hook, a tool call's end counts as an event.
  defp put_pending_tool_call(running_entry, {:finished, call_id}) do
    running_entry
    |> Map.update(:pending_tool_calls, %{}, &Map.delete(&1, call_id))
    |> Map.put(:last_event_at, DateTime.utc_now())
  end

  defp oldest_pending_tool_call(%{pending_tool_calls: calls}) when map_size(calls) > 0 do
    calls |> Map.values() |> Enum.min_by(& &1.started_at, DateTime)
  end

  defp oldest_pending_tool_call(_running_entry), do: nil

  # The latest deadline of the run's pending tool calls. A call without one (a `qa_*` tool, which
  # keeps its driver's timeout) does not hold the watchdog.
  defp pending_tool_deadline(running_entry) do
    running_entry
    |> Map.get(:pending_tool_calls, %{})
    |> Map.values()
    |> Enum.map(& &1.deadline)
    |> Enum.filter(&is_struct(&1, DateTime))
    |> Enum.max(DateTime, fn -> nil end)
  end

  # The snapshot shows a run's oldest pending tool call once it has run for
  # `watchdog.pending_tool_report_after_ms` (a minute by default).
  defp pending_tool(running_entry, %DateTime{} = now, report_after_ms) do
    with %{name: name, started_at: started_at} <- oldest_pending_tool_call(running_entry),
         age_ms when age_ms >= report_after_ms <- DateTime.diff(now, started_at, :millisecond) do
      %{name: name, started_at: started_at, age_ms: age_ms}
    else
      _ -> nil
    end
  end

  defp pending_tool_for_log(running_entry, %DateTime{} = now) do
    case oldest_pending_tool_call(running_entry) do
      %{name: name, started_at: started_at} ->
        " pending_tool=#{name} pending_tool_age_ms=#{max(0, DateTime.diff(now, started_at, :millisecond))}"

      nil ->
        ""
    end
  end

  defp restart_stuck_issue(state, issue_id, running_entry, elapsed_ms) do
    identifier = Map.get(running_entry, :identifier, issue_id)
    session_id = running_entry_session_id(running_entry)
    last_event_at = watchdog_last_event_at(running_entry)
    last_event_at_for_log = if is_struct(last_event_at, DateTime), do: DateTime.to_iso8601(last_event_at), else: "n/a"
    error = "stuck for #{elapsed_ms}ms without transcript activity"
    next_attempt = next_retry_attempt_from_running(running_entry)

    pending_tool = pending_tool_for_log(running_entry, DateTime.utc_now())

    Logger.warning(
      "Agent run stuck: issue_id=#{issue_id} issue_identifier=#{identifier} session_id=#{session_id} last_event_at=#{last_event_at_for_log} elapsed_ms=#{elapsed_ms}#{pending_tool}; restarting with backoff"
    )

    emit_run_stuck(running_entry, elapsed_ms, next_attempt)
    record_dispatch_outcome(running_entry, {:silent, error})

    state =
      terminate_running_issue(state, issue_id,
        status: "timeout",
        error: error,
        stop_agent_session: true,
        run_after_run_hook: true
      )

    if pr_run_entry?(running_entry) do
      state
    else
      schedule_issue_retry(state, issue_id, next_attempt, %{
        repo_key: running_entry_repo_key(running_entry),
        identifier: identifier,
        title: running_entry_title(running_entry),
        error: error,
        reason: :stuck,
        elapsed_ms: elapsed_ms,
        worker_host: Map.get(running_entry, :worker_host),
        workspace_path: Map.get(running_entry, :workspace_path)
      })
    end
  end

  defp terminate_task(pid) when is_pid(pid) do
    case Process.whereis(SymphonyElixir.TaskSupervisor) do
      supervisor when is_pid(supervisor) ->
        case Task.Supervisor.terminate_child(SymphonyElixir.TaskSupervisor, pid) do
          :ok ->
            :ok

          {:error, :not_found} ->
            Process.exit(pid, :shutdown)
        end

      nil ->
        Process.exit(pid, :shutdown)
    end
  end

  defp terminate_task(_pid), do: :ok

  defp start_quality_gate_or_dispatch(issues, %State{} = state, context) when is_list(issues) do
    if quality_gate_task_in_flight?(state) do
      defer_quality_gate_request(state, context)
    else
      case Config.settings!().quality_gate do
        %SymphonyElixir.Config.Schema.QualityGate{enabled: true} = gate_config ->
          start_quality_gate_task(issues, state, context, gate_config)

        _disabled ->
          state
          |> Map.put(:quality_gate_skipped_errors, %{})
          |> start_dispatch_readiness(issues, context)
      end
    end
  end

  defp quality_gate_task_in_flight?(%State{quality_gate_tasks: tasks}) when is_map(tasks),
    do: map_size(tasks) > 0

  defp quality_gate_task_in_flight?(_state), do: false

  defp defer_quality_gate_request(%State{} = state, :poll) do
    Logger.debug("Deferring poll dispatch: quality gate task already in flight")
    finish_poll_cycle(%{state | cycle_deferred: true}, System.monotonic_time(:millisecond))
  end

  defp defer_quality_gate_request(%State{} = state, {:active_retry, issue, attempt, metadata}) do
    Logger.debug("Deferring active retry dispatch: quality gate task already in flight for #{issue_context(issue)}")
    schedule_issue_retry(state, issue.id, attempt, deferred_retry_metadata(issue, metadata, "quality gate task already in flight; deferred"))
  end

  # `pop_retry_attempt_state/3` turns a continuation's `delay_type` into `continuation: true`, and
  # `schedule_issue_retry/4` reads only `delay_type`. Set it back, or the deferred retry waits the
  # failure backoff and a headroom hold sees a new run when it fires.
  defp deferred_retry_metadata(issue, metadata, error) do
    deferral = %{identifier: issue.identifier, title: issue.title, error: error}
    deferral = if metadata[:continuation] == true, do: Map.put(deferral, :delay_type, :continuation), else: deferral
    Map.merge(metadata, deferral)
  end

  defp start_quality_gate_task(issues, %State{} = state, context, gate_config) do
    cache = state.quality_gate_cache
    comment_keys = state.quality_gate_comment_keys

    case start_async_task(fn ->
           {:quality_gate_result, evaluate_quality_gate_with_comments(issues, gate_config, cache, comment_keys)}
         end) do
      {:ok, task} ->
        %{
          state
          | quality_gate_tasks: Map.put(state.quality_gate_tasks || %{}, task.ref, context)
        }

      {:error, reason} ->
        Logger.warning("Failed to start async quality gate task: #{inspect(reason)}")
        handle_quality_gate_exit(state, context, reason)
    end
  end

  defp evaluate_quality_gate_with_comments(issues, gate_config, cache, comment_keys) do
    questions = quality_gate_questions(issues)
    answers = Map.new(questions, fn {issue_id, {_ticket, ticket_questions}} -> {issue_id, QualityGate.Question.answers(ticket_questions)} end)

    %{passed: passed, skipped: skipped, awaiting_clarification: awaiting_clarification, cache: cache} =
      QualityGate.evaluate(issues, gate_config, cache, answers: answers)

    comment_keys = retain_quality_gate_comment_keys(comment_keys, issues)

    {cache, comment_keys, _awaiting_with_status} =
      post_quality_gate_clarification_comments(awaiting_clarification, gate_config, cache, comment_keys)

    sync_quality_gate_questions(questions, awaiting_clarification)

    {cache, comment_keys, skipped_with_status} =
      post_quality_gate_skip_comments(skipped, gate_config, cache, comment_keys)

    error_skips_index =
      skipped_with_status
      |> Enum.filter(&match?(%{kind: :error}, &1))
      |> Enum.reduce(%{}, fn entry, acc -> Map.put(acc, entry.issue_id, entry) end)

    %{
      passed: passed,
      cache: cache,
      comment_keys: comment_keys,
      error_skips_index: error_skips_index
    }
  end

  # The Questions on each gated ticket's record (`QualityGate.Question`): the answers the gate reads,
  # and the open gate Question a scoring that ends its round withdraws. A ticket with no repo key to
  # name its record has none.
  defp quality_gate_questions(issues) do
    for %Issue{id: issue_id} = issue <- issues,
        is_binary(issue_id),
        repo_key = hold_repo_key(issue),
        is_binary(repo_key),
        into: %{} do
      ticket = {:ticket, repo_key, issue_id}
      {issue_id, {ticket, QualityGate.Question.questions(ticket)}}
    end
  end

  defp sync_quality_gate_questions(questions, awaiting_clarification) do
    awaiting = Map.new(awaiting_clarification, &{&1.issue_id, &1})

    for {issue_id, {ticket, ticket_questions}} <- questions do
      QualityGate.Question.sync(ticket, ticket_questions, Map.get(awaiting, issue_id))
    end
  end

  defp apply_quality_gate_evaluation_result(%State{} = state, %{
         cache: cache,
         comment_keys: comment_keys,
         error_skips_index: error_skips_index
       }) do
    persist_quality_gate_cache(cache)
    persist_quality_gate_comment_keys(comment_keys)

    %{
      state
      | quality_gate_cache: cache,
        quality_gate_comment_keys: comment_keys,
        quality_gate_skipped_errors: error_skips_index
    }
  end

  defp handle_quality_gate_result(%State{} = state, {:active_retry, issue, attempt, metadata}, %{passed: passed} = result)
       when is_list(passed) do
    state = apply_quality_gate_evaluation_result(state, result)

    if Enum.any?(passed, fn
         %Issue{id: id} -> id == issue.id
         _ -> false
       end) do
      start_dispatch_readiness(state, passed, {:active_retry, issue, attempt, metadata})
    else
      Logger.info("Skipping retry dispatch after quality gate rejected #{issue_context(issue)}")
      state = release_issue_claim(state, issue.id)
      notify_dashboard()
      state
    end
  end

  defp handle_quality_gate_result(%State{} = state, context, %{passed: passed} = result) when is_list(passed) do
    state
    |> apply_quality_gate_evaluation_result(result)
    |> start_dispatch_readiness(passed, context)
  end

  defp handle_quality_gate_result(%State{} = state, context, result) do
    Logger.warning("Ignoring invalid async quality gate result: #{inspect(result)}")
    handle_quality_gate_exit(state, context, {:invalid_result, result})
  end

  defp handle_quality_gate_exit(%State{} = state, :poll, reason) do
    Logger.warning("Skipping dispatch after quality gate task failure: #{inspect(reason)}")
    state = finish_poll_cycle(state, System.monotonic_time(:millisecond))
    notify_dashboard()
    state
  end

  # Task crash is not a quality gate rejection: keep the claim and schedule a
  # retry, mirroring handle_dispatch_readiness_exit/3 so poll and retry cannot
  # race to re-dispatch the same issue while the timer is still pending.
  defp handle_quality_gate_exit(%State{} = state, {:active_retry, issue, attempt, metadata}, reason) do
    Logger.warning("Skipping retry dispatch after quality gate task failure #{issue_context(issue)} reason=#{inspect(reason)}")

    state =
      schedule_issue_retry(
        state,
        issue.id,
        attempt,
        Map.merge(metadata, %{
          identifier: issue.identifier,
          title: issue.title,
          error: ErrorSentence.describe_failure("Symphony could not finish its quality check before the run.", reason)
        })
      )

    notify_dashboard()
    state
  end

  defp post_quality_gate_clarification_comments(awaiting, gate_config, cache, comment_keys) do
    Enum.reduce(awaiting, {cache, comment_keys, []}, fn entry, {cache_acc, keys_acc, entries} ->
      case post_quality_gate_comment_if_needed(entry, gate_config, cache_acc, keys_acc) do
        {:posted, updated_cache, updated_keys} ->
          {updated_cache, updated_keys, [%{entry | comment_posted?: true} | entries]}

        {:skipped_post, cache_next, keys_next} ->
          entry = %{entry | comment_posted?: entry.comment_posted? or MapSet.member?(keys_next, quality_gate_comment_key(entry))}
          {cache_next, keys_next, [entry | entries]}
      end
    end)
    |> then(fn {cache_acc, keys_acc, entries_rev} -> {cache_acc, keys_acc, Enum.reverse(entries_rev)} end)
  end

  defp post_quality_gate_skip_comments(skipped, gate_config, cache, comment_keys) do
    Enum.reduce(skipped, {cache, comment_keys, []}, fn entry, {cache_acc, keys_acc, entries} ->
      case post_quality_gate_comment_if_needed(entry, gate_config, cache_acc, keys_acc) do
        {:posted, updated_cache, updated_keys} ->
          {updated_cache, updated_keys, [%{entry | comment_posted?: true} | entries]}

        {:skipped_post, cache_next, keys_next} ->
          entry = %{entry | comment_posted?: entry.comment_posted? or MapSet.member?(keys_next, quality_gate_comment_key(entry))}
          {cache_next, keys_next, [entry | entries]}
      end
    end)
    |> then(fn {cache_acc, keys_acc, entries_rev} -> {cache_acc, keys_acc, Enum.reverse(entries_rev)} end)
  end

  defp post_quality_gate_comment_if_needed(%{comment_posted?: true}, _config, cache, comment_keys),
    do: {:skipped_post, cache, comment_keys}

  defp post_quality_gate_comment_if_needed(entry, gate_config, cache, comment_keys) do
    body = quality_gate_comment_body(entry, gate_config)
    comment_key = quality_gate_comment_key(entry)

    if MapSet.member?(comment_keys, comment_key) do
      {:skipped_post, cache, comment_keys}
    else
      case Tracker.create_comment(entry.issue_id, body) do
        :ok ->
          {:posted, QualityGate.mark_comment_posted(cache, entry, DateTime.utc_now()), MapSet.put(comment_keys, comment_key)}

        {:error, reason} ->
          Logger.warning("QualityGate #{quality_gate_comment_kind(entry)} post failed issue=#{entry.identifier || entry.issue_id} reason=#{inspect(reason)}")

          {:skipped_post, cache, comment_keys}
      end
    end
  end

  defp quality_gate_comment_body(%{kind: :clarification} = entry, gate_config),
    do: QualityGate.clarification_comment_body(entry, gate_config)

  defp quality_gate_comment_body(entry, gate_config), do: QualityGate.skip_comment_body(entry, gate_config)

  defp quality_gate_comment_kind(%{kind: :clarification}), do: "clarification-comment"
  defp quality_gate_comment_kind(_entry), do: "skip-comment"

  defp quality_gate_comment_key(entry) do
    updated_at =
      case Map.get(entry, :updated_at) do
        %DateTime{} = value -> DateTime.to_iso8601(value)
        value when is_binary(value) -> value
        _ -> "unknown"
      end

    kind =
      case entry.kind do
        :scored -> "score"
        :error -> "error"
        :clarification -> "clarification"
      end

    comment_signature = Map.get(entry, :comment_signature) || "none"

    "#{entry.issue_id}:#{updated_at}:#{comment_signature}:#{kind}"
  end

  defp retain_quality_gate_comment_keys(comment_keys, issues) when is_struct(comment_keys, MapSet) and is_list(issues) do
    active_ids =
      issues
      |> Enum.flat_map(fn
        %Issue{id: id} when is_binary(id) -> [id]
        _ -> []
      end)
      |> MapSet.new()

    comment_keys
    |> Enum.filter(fn key ->
      [issue_id | _rest] = String.split(key, ":", parts: 2)
      MapSet.member?(active_ids, issue_id)
    end)
    |> MapSet.new()
  end

  defp retain_quality_gate_comment_keys(_comment_keys, _issues), do: MapSet.new()

  defp reject_running_quality_gate_candidates(issues, %State{running: running})
       when is_list(issues) and is_map(running) do
    running_ids = running |> Map.keys() |> MapSet.new()

    Enum.reject(issues, fn
      %Issue{id: issue_id} when is_binary(issue_id) -> MapSet.member?(running_ids, issue_id)
      _issue -> false
    end)
  end

  defp reject_running_quality_gate_candidates(issues, _state), do: issues

  defp prune_quality_gate_cache_to_active(%State{quality_gate_cache: cache} = state, issues)
       when is_list(issues) do
    pruned = QualityGate.retain_active_issues(cache, issues)

    if map_size(pruned) == map_size(cache) do
      state
    else
      persist_quality_gate_cache(pruned)
      %{state | quality_gate_cache: pruned}
    end
  end

  defp clear_running_quality_gate_cache_entries(%State{running: running} = state)
       when is_map(running) do
    clear_quality_gate_blocking_cache_entries(state, Map.keys(running))
  end

  defp clear_running_quality_gate_cache_entries(state), do: state

  defp clear_quality_gate_blocking_cache_entry(%State{} = state, issue_id) when is_binary(issue_id) do
    clear_quality_gate_blocking_cache_entries(state, [issue_id])
  end

  defp clear_quality_gate_blocking_cache_entries(%State{quality_gate_cache: cache} = state, issue_ids)
       when is_map(cache) and is_list(issue_ids) do
    {cache, changed?} =
      Enum.reduce(issue_ids, {cache, false}, fn issue_id, {cache_acc, changed?} ->
        if quality_gate_blocking_cache_entry?(Map.get(cache_acc, issue_id)) do
          {Map.delete(cache_acc, issue_id), true}
        else
          {cache_acc, changed?}
        end
      end)

    quality_gate_skipped_errors =
      case state.quality_gate_skipped_errors do
        skipped_errors when is_map(skipped_errors) -> Map.drop(skipped_errors, issue_ids)
        _skipped_errors -> %{}
      end

    state = %{state | quality_gate_skipped_errors: quality_gate_skipped_errors}

    if changed? do
      persist_quality_gate_cache(cache)
      %{state | quality_gate_cache: cache}
    else
      state
    end
  end

  defp clear_quality_gate_blocking_cache_entries(state, _issue_ids), do: state

  defp quality_gate_blocking_cache_entry?(%{passed?: false}), do: true
  defp quality_gate_blocking_cache_entry?(_entry), do: false

  defp quality_gate_snapshot_cache(%State{quality_gate_cache: cache, running: running})
       when is_map(cache) and is_map(running) do
    running_ids = running |> Map.keys() |> MapSet.new()

    cache
    |> Enum.reject(fn {issue_id, _entry} -> MapSet.member?(running_ids, issue_id) end)
    |> Map.new()
  end

  defp quality_gate_snapshot_cache(%State{quality_gate_cache: cache}) when is_map(cache), do: cache
  defp quality_gate_snapshot_cache(_state), do: %{}

  defp quality_gate_snapshot_skipped_errors(%State{quality_gate_skipped_errors: skipped_errors, running: running})
       when is_map(skipped_errors) and is_map(running) do
    Map.drop(skipped_errors, Map.keys(running))
  end

  defp quality_gate_snapshot_skipped_errors(%State{quality_gate_skipped_errors: skipped_errors})
       when is_map(skipped_errors),
       do: skipped_errors

  defp quality_gate_snapshot_skipped_errors(_state), do: %{}

  defp snapshot_awaiting_clarification_entry(entry) do
    %{
      kind: entry.kind,
      issue_id: entry.issue_id,
      repo_key: Map.get(entry, :repo_key),
      identifier: entry.identifier,
      title: Map.get(entry, :title),
      url: URLUtils.present_url(entry.url),
      state: Map.get(entry, :state),
      score: Map.get(entry, :score),
      reason: Map.get(entry, :reason),
      rounds_asked: Map.get(entry, :rounds_asked, 0),
      max_rounds: Map.get(entry, :max_rounds),
      pass_threshold: Map.get(entry, :pass_threshold),
      questions: Map.get(entry, :questions, []),
      scored_at: Map.get(entry, :scored_at),
      updated_at: Map.get(entry, :updated_at)
    }
  end

  defp snapshot_skipped_entry(entry) do
    %{
      kind: entry.kind,
      issue_id: entry.issue_id,
      repo_key: Map.get(entry, :repo_key),
      identifier: entry.identifier,
      title: Map.get(entry, :title),
      url: URLUtils.present_url(entry.url),
      state: Map.get(entry, :state),
      score: Map.get(entry, :score),
      reason: Map.get(entry, :reason),
      error: Map.get(entry, :error),
      rounds_asked: Map.get(entry, :rounds_asked),
      max_rounds: Map.get(entry, :max_rounds),
      pass_threshold: Map.get(entry, :pass_threshold),
      scored_at: Map.get(entry, :scored_at),
      updated_at: Map.get(entry, :updated_at)
    }
  end

  defp start_dispatch_readiness(%State{} = state, issues, context) when is_list(issues) do
    if dispatch_readiness_task_in_flight?(state) do
      defer_dispatch_readiness_request(state, context)
    else
      do_start_dispatch_readiness(state, issues, context)
    end
  end

  defp dispatch_readiness_task_in_flight?(%State{dispatch_readiness_tasks: tasks}) when is_map(tasks),
    do: map_size(tasks) > 0

  defp dispatch_readiness_task_in_flight?(_state), do: false

  defp defer_dispatch_readiness_request(%State{} = state, :poll) do
    Logger.debug("Deferring poll dispatch: dispatch readiness task already in flight")
    finish_poll_cycle(%{state | cycle_deferred: true}, System.monotonic_time(:millisecond))
  end

  # A continuation stays a retry so its continuation flag reaches the headroom check; waiting for
  # a slot would send it back through candidate selection, where a headroom hold sees a new run.
  defp defer_dispatch_readiness_request(%State{} = state, {:active_retry, issue, attempt, %{continuation: true} = metadata}) do
    Logger.debug("Deferring continuation retry dispatch: dispatch readiness task already in flight for #{issue_context(issue)}")
    schedule_issue_retry(state, issue.id, attempt, deferred_retry_metadata(issue, metadata, "dispatch readiness task already in flight; deferred"))
  end

  defp defer_dispatch_readiness_request(%State{} = state, {:active_retry, issue, attempt, metadata}) do
    Logger.debug("Deferring active retry dispatch: dispatch readiness task already in flight for #{issue_context(issue)}")
    wait_for_slot(state, issue, attempt, metadata, "dispatch readiness task already in flight")
  end

  defp do_start_dispatch_readiness(%State{} = state, issues, context) do
    now_ms = System.monotonic_time(:millisecond)
    state = reset_daily_budget_if_needed(state)

    task_input = %{
      repo_keys: configured_repo_keys(state.repo_key),
      active_workspace_identifiers_by_repo: active_workspace_identifiers_by_repo(state),
      run_age_gc?: workspace_age_gc_due?(state, now_ms),
      main_ci: main_ci_candidates(state, issues, context),
      now_ms: now_ms
    }

    case start_async_task(fn ->
           {:dispatch_readiness_result, run_dispatch_readiness_checks(task_input)}
         end) do
      {:ok, task} ->
        task_context = %{kind: context, issues: issues}
        %{state | dispatch_readiness_tasks: Map.put(state.dispatch_readiness_tasks || %{}, task.ref, task_context)}

      {:error, reason} ->
        Logger.warning("Failed to start async dispatch readiness task: #{inspect(reason)}")
        handle_dispatch_readiness_exit(state, %{kind: context, issues: issues}, reason)
    end
  end

  # An epic review the pass may start waits for CI on its base branch first
  # (`SymphonyElixir.EpicReview.MainCi`): the epic whose base branch head has workflow runs still
  # going is paused on that commit here, in the readiness task, so the pass that follows skips it and
  # no run starts. A poll checks only the epics whose dispatch gates are open now; a retry its own.
  defp main_ci_candidates(%State{} = state, issues, :poll) do
    active_states = active_state_set()
    terminal_states = terminal_state_set()

    for %Issue{} = issue <- issues,
        epic_review_candidate?(issue),
        dispatch_gates_open?(issue, state, active_states, terminal_states),
        do: {issue, hold_repo_key(issue)}
  end

  defp main_ci_candidates(_state, _issues, {:active_retry, %Issue{} = issue, _attempt, _metadata}) do
    if epic_review_candidate?(issue), do: [{issue, hold_repo_key(issue)}], else: []
  end

  defp epic_review_candidate?(%Issue{} = issue) do
    settings = Config.settings!()
    RunKind.classify(issue, terminal_states: settings.tracker.terminal_states, settings: settings) == :epic_review
  end

  defp hold_for_main_ci(candidates), do: Enum.each(candidates, fn {issue, repo_key} -> MainCi.hold(issue, repo_key) end)

  defp run_dispatch_readiness_checks(%{
         repo_keys: repo_keys,
         active_workspace_identifiers_by_repo: active_identifiers_by_repo,
         run_age_gc?: run_age_gc?,
         main_ci: main_ci,
         now_ms: now_ms
       }) do
    hold_for_main_ci(main_ci)

    %{
      now_ms: now_ms,
      age_gc_result:
        if(run_age_gc?,
          do: {:ran, workspace_age_gc_result(repo_keys, active_identifiers_by_repo)},
          else: :skipped
        ),
      quota: workspace_quota_status_from_config()
    }
  end

  defp handle_dispatch_readiness_result(%State{} = state, %{kind: context, issues: issues}, result) do
    state =
      state
      |> apply_dispatch_readiness_result(result)
      |> continue_after_dispatch_readiness(context, issues)

    notify_dashboard()
    state
  end

  defp handle_dispatch_readiness_exit(%State{} = state, %{kind: :poll}, reason) do
    Logger.warning("Skipping dispatch after readiness task failure: #{inspect(reason)}")
    state = finish_poll_cycle(state, System.monotonic_time(:millisecond))
    notify_dashboard()
    state
  end

  defp handle_dispatch_readiness_exit(%State{} = state, %{kind: {:active_retry, issue, attempt, metadata}}, reason) do
    Logger.warning("Retry dispatch readiness failed for #{issue_context(issue)} reason=#{inspect(reason)}")

    state =
      schedule_issue_retry(
        state,
        issue.id,
        attempt,
        Map.merge(metadata, %{identifier: issue.identifier, title: issue.title, error: ErrorSentence.describe_failure("Symphony could not check that the ticket was ready to run.", reason)})
      )

    notify_dashboard()
    state
  end

  defp apply_dispatch_readiness_result(%State{} = state, %{now_ms: now_ms, age_gc_result: age_gc_result, quota: quota}) do
    state
    |> apply_workspace_age_gc_result(age_gc_result, now_ms)
    |> apply_workspace_quota_result(quota)
  end

  defp apply_dispatch_readiness_result(%State{} = state, result) do
    Logger.warning("Ignoring invalid dispatch readiness result: #{inspect(result)}")
    state
  end

  defp continue_after_dispatch_readiness(%State{} = state, :poll, issues) do
    state =
      issues
      |> park_breakdown_parents(release_pause_held_retries(state))
      |> check_update_window()

    state =
      case dispatch_pass_pause(state) do
        {reason, :symphony_pause} ->
          state |> log_dispatch_pause() |> skip_paused_pass(issues, reason, :symphony_pause)

        {reason, :workspace_quota} ->
          state |> log_workspace_quota_pause() |> skip_paused_pass(issues, reason, :workspace_quota)

        {reason, :daily_budget} ->
          state
          |> log_daily_budget_pause()
          |> skip_paused_pass(issues, reason, :daily_budget)

        nil ->
          dispatch_chosen_issues(issues, state)
      end

    state |> put_dispatch_order(issues) |> finish_poll_cycle(System.monotonic_time(:millisecond))
  end

  defp continue_after_dispatch_readiness(%State{} = state, {:active_retry, issue, attempt, metadata}, _issues) do
    handle_active_retry_after_readiness(state, issue, attempt, metadata)
  end

  # What stops a whole dispatch pass, as `{reason, rule}`, or nil when the pass runs: Symphony's
  # pause, the workspace quota, then the daily token budget.
  defp dispatch_pass_pause(%State{} = state) do
    cond do
      operator_paused?(state) -> {Pauses.dispatch_skip_reason(symphony_pause()), :symphony_pause}
      workspace_quota_paused?(state) -> {"new dispatch is paused: #{workspace_quota_error(state)}", :workspace_quota}
      daily_budget_paused?(state) -> {"the daily token budget is spent (agent.max_tokens_per_day)", :daily_budget}
      true -> nil
    end
  end

  # A `breakdown` parent left `In Progress` with open sub-issues moves to the waiting state, so
  # `In Progress` only holds issues an agent is working. Candidates come from the repo poll cache,
  # so a parent stays in `parked_parents` until the cache stops showing it `In Progress`, and each
  # one is read again first. The reads and moves run in a task; the parents it parks join
  # `parked_parents` when it answers.
  defp park_breakdown_parents(issues, %State{} = state) do
    settings = Config.settings!()
    terminal_states = terminal_state_set()
    parkable = Enum.filter(issues, &SubIssueWait.park?(&1, terminal_states, settings))
    state = %{state | parked_parents: MapSet.intersection(state.parked_parents, MapSet.new(parkable, & &1.id))}

    case Enum.reject(parkable, &(MapSet.member?(state.parked_parents, &1.id) or parent_busy?(state, :park_parents, &1.id))) do
      [] ->
        state

      candidates ->
        waiting_state = SubIssueWait.state(settings)

        start_tracker_task(state, %{kind: :park_parents, issue_ids: Enum.map(candidates, & &1.id)}, fn ->
          {:ok, candidates |> still_parkable() |> Enum.filter(&park_breakdown_parent(&1, waiting_state, settings)) |> Enum.map(& &1.id)}
        end)
    end
  end

  defp parent_busy?(%State{} = state, kind, issue_id),
    do: issue_claimed_or_running?(state, issue_id) or tracker_task_in_flight?(state, kind, issue_id)

  defp still_parkable(issues) do
    case recorded_issues_by_ids(Enum.map(issues, & &1.id)) do
      {:ok, fresh_issues} ->
        in_progress = for %Issue{id: id} = fresh <- fresh_issues, SubIssueWait.parked_from?(fresh), into: MapSet.new(), do: id
        Enum.filter(issues, &MapSet.member?(in_progress, &1.id))

      {:error, reason} ->
        Logger.warning("Failed to refresh breakdown parents before parking; retrying next poll reason=#{inspect(reason)}")
        []
    end
  end

  # An issue that waits on its sub-issues after its PR merged (not a `breakdown` parent) moves to
  # Done once every sub-issue is terminal; its PR is merged, so no run is needed. It runs on every
  # poll, before the slot check: the move takes no slot, and a close that waited for a dispatch pass
  # waited as long as every slot stayed busy (MOT-93, TP-1560). The first poll after a start closes
  # one left waiting while Symphony was down. Each candidate's record is read again first: a
  # sub-issue filed meanwhile keeps it waiting, and a person may have moved it on.
  defp close_finished_parents(%State{} = state, issues) do
    settings = Config.settings!()
    terminal_states = terminal_state_set()

    closeable? = &(SubIssueWait.close?(&1, terminal_states, settings) and not parent_busy?(state, :close_parents, &1.id))

    case Enum.filter(issues, closeable?) do
      [] ->
        state

      closeable ->
        issue_ids = Enum.map(closeable, & &1.id)
        repo_keys = Map.new(closeable, &{&1.id, issue_repo_key(&1)})
        close = fn -> close_finished_parents_fresh(issue_ids, repo_keys, terminal_states, settings) end
        start_tracker_task(state, %{kind: :close_parents, issue_ids: issue_ids}, close)
    end
  end

  # A fresh issue with no repo key takes its candidate's: without it the close would move Linear and
  # not the record (MOT-93, TP-1565).
  defp close_finished_parents_fresh(issue_ids, repo_keys, terminal_states, settings) do
    case recorded_issues_by_ids(issue_ids) do
      {:ok, fresh_issues} ->
        for %Issue{} = fresh <- fresh_issues,
            issue = freeze_issue_repo_key(fresh, issue_repo_key(fresh) || Map.get(repo_keys, fresh.id)),
            SubIssueWait.close?(issue, terminal_states, settings),
            do: close_finished_parent(issue)

      {:error, reason} ->
        Logger.warning("Failed to refresh issues waiting on sub-issues before closing them; retrying next poll reason=#{inspect(reason)}")
    end
  end

  # A groomed ticket waiting on its sub-tickets is owed a Conductor turn each time one of them ends
  # (`Conductor.Tree.due/3`): a look at what is left of its plan while others are open, and the final
  # check, which closes it or adds what is missing, once the last one ended; and, with no turn, one
  # more try to start a sub-ticket Symphony created and left in Backlog. Like the close
  # above it takes no slot and runs on every poll, one at a time per ticket, on a fresh read of the
  # ticket. A paused ticket (a question the check asked) waits for its pause to lift. A ticket in any
  # other state but a terminal one is owed the turn on a sub-ticket that ended when that sub-ticket
  # blocked it (`Conductor.Tree.blocker_ended?/3`, TP-1692): a ticket a run or the Conductor filed to
  # split off from it. That turn runs whatever holds the ticket, a question included: what ended may
  # have answered it, and the turn settles it and moves the ticket on.
  defp tend_groomed_parents(%State{} = state, issues) do
    settings = Config.settings!()
    terminal_states = terminal_state_set()

    Enum.reduce(issues, state, &tend_groomed_parent(&2, &1, settings, terminal_states))
  end

  defp tend_groomed_parent(%State{} = state, issue, settings, terminal_states) do
    with %Issue{id: issue_id} <- issue,
         false <- parent_busy?(state, :tree_turn, issue_id) or is_map_key(state.stopped_turns, issue_id),
         junction when is_binary(junction) <- tree_junction(issue, settings, terminal_states),
         false <- junction != "sub_ticket_ended" and hold?(issue) do
      conducting = conductor_opts(state, issue)
      repo_key = hold_repo_key(issue)

      turn = tree_turn(issue, junction, repo_key, terminal_states, conducting)
      context = %{kind: :tree_turn, issue_ids: [issue_id], junction: junction, started_at: DateTime.utc_now()}
      start_tracker_task(state, context, turn)
    else
      _not_owed -> state
    end
  end

  # A ticket held on its stored dependencies, or on a turn of its Conductor that comes before its next run.
  defp blocker_gate(%Issue{} = issue, %State{} = state, terminal_states) do
    open_gate(depends_on_reason(issue, state.update_hold_cache), :depends_on) ||
      open_gate(blocker_turn_reason(issue, state, terminal_states) || owed_turn_reason(issue, state), :conductor_turn)
  end

  # A ticket owed the Conductor's turn on a blocker of it that ended (`Conductor.Tree.blocker_ended?/3`),
  # or whose such turn runs now, starts no run until that turn decided where it goes on (TP-1692):
  # the blocker's end lifts its other holds at the same poll.
  defp blocker_turn_reason(%Issue{id: issue_id} = issue, %State{tracker_tasks: tasks}, terminal_states) do
    in_flight? = Enum.any?(tasks, fn {_ref, context} -> context.kind == :tree_turn and context[:junction] == "sub_ticket_ended" and issue_id in context.issue_ids end)
    if in_flight? or ConductorTree.blocker_ended?(issue, terminal_states, []), do: "the Conductor reads the sub-ticket that ended before it runs again"
  end

  # A ticket whose Conductor reads a message, or is owed that turn, starts no run until the turn ended: what
  # it reads may send the ticket elsewhere, and a run started beside it would work on what is about to change.
  defp owed_turn_reason(%Issue{id: issue_id}, %State{} = state) do
    if MapSet.member?(state.conductor_owed, issue_id) or tracker_task_in_flight?(state, :tree_turn, issue_id),
      do: "the Conductor reads what was written to it before its next run"
  end

  # A groomed ticket is also owed a turn for a person's message with no reply and for a new ask of
  # its parent (`Conductor.Message.owed/1`). It runs as the same kind of task as a tree turn, so one
  # Conductor turn works on a ticket at a time: a ticket whose turn is in flight waits in
  # `conductor_owed`, and is taken up when that turn ends. One still owed afterwards (its turn
  # failed, or no provider can take it now) waits there for the next poll. The first poll reads the
  # tickets owed a turn from the records, so none is lost over a restart.
  defp tend_owed_turns(%State{conductor_owed_read: false} = state) do
    state = %{state | conductor_owed_read: true}
    start_tracker_task(state, %{kind: :conductor_owed, issue_ids: []}, fn -> {:ok, ConductorMessage.owed_tickets()} end)
  end

  defp tend_owed_turns(%State{} = state), do: Enum.reduce(state.conductor_owed, state, &tend_owed_turn(&2, &1))

  # `continues: true` for a turn that starts as the one before it ended (the next step of a Grooming): the
  # Conductor works on the ticket all through, between the two turns too (`SymphonyElixir.Situation`).
  defp tend_owed_turn(%State{} = state, issue_id, opts \\ []) do
    if tracker_task_in_flight?(state, :tree_turn, issue_id) do
      %{state | conductor_owed: MapSet.put(state.conductor_owed, issue_id)}
    else
      state = %{state | conductor_owed: MapSet.delete(state.conductor_owed, issue_id)}
      {context, work} = owed_turn(state, issue_id, Keyword.get(opts, :continues, false))
      start_tracker_task(state, Map.merge(%{kind: :tree_turn, issue_ids: [issue_id]}, context), work)
    end
  end

  # A turn that stopped is counted on the ticket first, with its cause, which bounds a turn that stops every time.
  # The count is no turn of the Conductor: it has no `started_at`, so no ticket reads as worked on by it.
  defp owed_turn(%State{stopped_turns: stopped} = state, issue_id, continues?) do
    case stopped do
      %{^issue_id => %{junction: junction, reason: reason, since: since}} ->
        {%{counts_stopped: true}, fn -> {:ok, Conductor.record_stopped_turn(issue_id, junction, reason, since)} end}

      _none ->
        conducting = conductor_opts(state, %Issue{id: issue_id})
        {%{started_at: DateTime.utc_now(), continues: continues?}, fn -> {:ok, ConductorMessage.tend(issue_id, conducting)} end}
    end
  end

  # A turn on the ticket ended: one asked for meanwhile, or the next step of its Grooming, starts now;
  # one still owed waits for a poll. What the turn decided, or the ticket it held meanwhile
  # (`blocker_turn_reason/3`, `owed_turn_reason/2`), is dispatched at once, and what the last pass said of that
  # hold ends with it. One whose task stopped is counted at once, and what is still owed waits for a poll; a
  # count that failed, and a turn whose task never started, wait for a poll too.
  defp finish_tree_turn(%State{} = state, %{issue_ids: [issue_id], started_at: started_at} = context, {:error, {:task_exit, reason}}) do
    stopped = %{junction: context[:junction], reason: reason, since: started_at}
    tend_owed_turn(%{state | stopped_turns: Map.put(state.stopped_turns, issue_id, stopped)}, issue_id)
  end

  defp finish_tree_turn(%State{} = state, %{issue_ids: [issue_id]}, {status, left}) when status == :error or (is_tuple(left) and elem(left, 0) == :error) do
    Logger.warning("A Conductor turn could not start, or one that stopped could not be counted; retrying next poll: issue_id=#{issue_id} reason=#{inspect(left)}")
    %{state | conductor_owed: MapSet.put(state.conductor_owed, issue_id)}
  end

  defp finish_tree_turn(%State{} = state, %{issue_ids: [issue_id]} = context, result) do
    state = if context[:counts_stopped], do: %{state | stopped_turns: Map.delete(state.stopped_turns, issue_id)}, else: state

    cond do
      MapSet.member?(state.conductor_owed, issue_id) or result == {:ok, :again} -> tend_owed_turn(state, issue_id, continues: true)
      result == {:ok, :owed} -> %{state | conductor_owed: MapSet.put(state.conductor_owed, issue_id)}
      true -> state |> drop_conductor_turn_skip(issue_id) |> request_cycle()
    end
  end

  # A turn outside any run held its ticket in Merging while it worked (R9b of the PR watcher's rules):
  # its end is published, then the watcher reads the ticket, so what waited for it follows at once.
  # Another turn that started on the ticket as this one ended holds it on.
  defp release_merging(%State{} = state, %{issue_ids: [issue_id]}) do
    with false <- tracker_task_in_flight?(state, :tree_turn, issue_id),
         %{phase: phase, repo_key: repo_key} <- RunStore.get_ticket_state(issue_id),
         true <- merging_state?(phase) do
      publish_snapshot(state)
      PrWatch.read_ticket(repo_key, issue_id)
    else
      _held_on_or_elsewhere -> :ok
    end
  end

  defp drop_conductor_turn_skip(%State{dispatch_skipped: skipped} = state, issue_id) do
    if match?(%{^issue_id => %{gate: :conductor_turn}}, skipped), do: %{state | dispatch_skipped: Map.delete(skipped, issue_id)}, else: state
  end

  # A turn no provider can take now is not worth a read of the ticket: it says that it waits.
  defp tree_turn(issue, junction, repo_key, terminal_states, conducting) do
    case junction != "start" && Conductor.unavailable(repo_key, conducting[:available?], conducting) do
      why when is_binary(why) -> fn -> Conductor.wait(issue, junction, repo_key, why) end
      _can_run -> fn -> tend_fresh(issue, junction, repo_key, terminal_states, conducting) end
    end
  end

  # The turn a ticket is owed on its sub-tickets: a groomed one in the waiting state's (`Tree.due/2`),
  # else, outside a terminal state, the look at a blocker of it that ended.
  defp tree_junction(issue, settings, terminal_states) do
    cond do
      SubIssueWait.in_state?(issue, settings) and SubIssueWait.groomed?(issue) -> due_junction(ConductorTree.due(issue, terminal_states))
      terminal_issue_state?(issue.state, terminal_states) -> nil
      ConductorTree.blocker_ended?(issue, terminal_states, []) -> "sub_ticket_ended"
      true -> nil
    end
  end

  defp due_junction(:final_check), do: "final_check"
  defp due_junction(:sub_ticket_ended), do: "sub_ticket_ended"
  defp due_junction(:start), do: "start"
  defp due_junction(_close_or_none), do: nil

  defp tend_fresh(%Issue{id: issue_id} = issue, junction, repo_key, terminal_states, conducting) do
    with {:ok, [%Issue{} = fresh | _rest]} <- recorded_issues_by_ids([issue_id]),
         fresh = %{fresh | repo_key: fresh.repo_key || repo_key},
         ^junction <- tree_junction(fresh, Config.settings!(), terminal_states) do
      Conductor.tend(fresh, junction, repo_key, conducting)
    else
      {:error, reason} -> Logger.warning("Failed to refresh a ticket before its Conductor turn; retrying next poll: #{issue_context(issue)} reason=#{inspect(reason)}")
      _no_longer_owed -> :ok
    end
  end

  defp close_finished_parent(%Issue{} = issue) do
    case SubIssueWait.close(issue, Tracker) do
      :ok ->
        record_signal(issue, "merge settled", %{sub_issues: length(issue.sub_issues)})

      {:error, reason} ->
        Logger.warning("Failed to move an issue whose sub-issues are finished to Done; retrying next poll: #{issue_context(issue)} reason=#{inspect(reason)}")
    end
  end

  # A landing run that ended on pending checks stays held in `Merging` until the CI poller sees
  # that head go green, or every check its base branch requires pass (`CiPoller.landing_action/1`),
  # the issue leaves `Merging` (a red head takes the CI-failure path), or
  # `ci.merging_wait_timeout_ms` passes. Releasing it lets this poll dispatch the landing agent.
  defp release_merging_ci_waits(%State{merging_ci_waits: waits} = state, _issues) when map_size(waits) == 0, do: state

  defp release_merging_ci_waits(%State{} = state, issues) do
    issues_by_id = Map.new(issues, &{&1.id, &1})
    now = DateTime.utc_now()
    timeout_ms = Config.settings!().ci.merging_wait_timeout_ms

    waits =
      Map.filter(state.merging_ci_waits, fn {issue_id, wait} ->
        case merging_ci_wait_release(Map.get(issues_by_id, issue_id), issue_id, wait, now, timeout_ms) do
          nil ->
            true

          reason ->
            Logger.info("Releasing Merging CI hold: issue_id=#{issue_id} issue_identifier=#{wait.identifier} commit_sha=#{wait.commit_sha} reason=#{reason}")
            false
        end
      end)

    %{state | merging_ci_waits: waits}
  end

  defp merging_ci_wait_release(issue, issue_id, wait, now, timeout_ms) do
    cond do
      not match?(%Issue{}, issue) or not merging_state?(issue.state) -> "left Merging"
      DateTime.diff(now, wait.since, :millisecond) >= timeout_ms -> "timed out after #{timeout_ms}ms"
      merging_ci_head_green?(issue_id, wait) -> "CI green"
      true -> nil
    end
  end

  defp merging_ci_head_green?(issue_id, wait) do
    opts = if is_binary(wait.repo_key), do: [repo_key: wait.repo_key], else: []

    case CiPoller.observed_head(issue_id, opts) do
      %{commit_sha: commit_sha, conclusion: "SUCCESS"} -> commit_sha == wait.commit_sha
      _observed -> is_binary(wait.commit_sha) and CiPoller.landing_ready_head(issue_id, opts) == wait.commit_sha
    end
  end

  defp issue_claimed_or_running?(%State{} = state, issue_id) do
    MapSet.member?(state.claimed, issue_id) or Map.has_key?(state.running, issue_id)
  end

  defp park_breakdown_parent(%Issue{id: issue_id} = issue, waiting_state, settings) do
    case TransitionGuard.perform(issue_id, :parent_park, %{settings: settings, repo_key: issue_repo_key(issue)}) do
      :ok ->
        Logger.info("Moved breakdown parent to #{waiting_state} while its sub-issues are open: #{issue_context(issue)}")
        true

      {:error, reason} ->
        Logger.warning("Failed to move breakdown parent to #{waiting_state}: #{issue_context(issue)} reason=#{inspect(reason)}")
        false
    end
  end

  # Candidates go out in the stored queue order alone (`order_for_dispatch/1`), sub-tickets right
  # after their parent; a gate skips a ticket and the walk goes on to the next place. A ticket that
  # holds a slot always starts its next run, a sub-ticket starts through its ancestor's slot while
  # no other sub-ticket uses it, and any other starts only on a free slot (`slot_decision/2`). The
  # first ticket of the queue that waits on a dependency or its sub-tickets takes the free slot with
  # no run (`queue_head/4`, `wait_in_slot/4`). `slot_waiting` is rebuilt from the pass, keeping the
  # attempt of any retry that was waiting for a slot. `dispatch_skipped` is rebuilt the same way:
  # every candidate the pass neither starts nor leaves waiting for a slot gets the reason, and one it
  # walks past while a ticket lower in the queue takes a free slot has it on its record too
  # (`note_passed_over/3`).
  defp dispatch_chosen_issues(issues, state) do
    issues = Enum.map(issues, &with_record_repo_key/1)
    active_states = active_state_set()
    terminal_states = terminal_state_set()
    previous_waiting = state.slot_waiting || %{}
    previous_skipped = state.dispatch_skipped || %{}

    state = state |> refresh_slot_parents(issues) |> ask_spent_budgets(issues)
    ordered = order_for_dispatch(issues)
    head = queue_head(ordered, state, active_states, terminal_states)

    walked =
      Enum.reduce(ordered, %{state | slot_waiting: %{}, dispatch_skipped: %{}, usage_read_waits: []}, fn issue, acc ->
        maybe_dispatch_chosen_issue(issue, acc, previous_waiting, {active_states, terminal_states, head})
      end)

    walked
    |> used_usage_reads()
    |> note_passed_over(ordered, state)
    |> settle_dispatch_skipped(previous_skipped)
    |> tell_waiting_for_mac(previous_skipped)
    |> recover_usage_limit_canaries()
    |> hold_stalled_runs(issues)
  end

  # No silent pass-over (TP-1660): below the lowest candidate of the pass that took a slot it did not
  # hold before (a run started, a wait in its slot, a catch-up), every candidate above it that held no
  # slot either and that the pass skipped has the gate's reason on its own record, as a signal naming
  # the ticket that took the slot, once per reason. `dispatch_skipped` lists it with the same reason.
  defp note_passed_over(%State{} = walked, ordered, %State{} = before) do
    took_slot? = fn %Issue{id: id} -> slot_cost(before, id) == 1 and slot_cost(walked, id) == 0 end

    case ordered |> Enum.filter(&match?(%Issue{}, &1)) |> Enum.reverse() |> Enum.drop_while(&(not took_slot?.(&1))) do
      [] ->
        walked

      [taker | above] ->
        for %Issue{id: id} = issue <- above, slot_cost(before, id) == 1, %{reason: reason} <- [Map.get(walked.dispatch_skipped, id)], not passed_over_recorded?(issue, reason) do
          record_signal(issue, @passed_over_signal, %{reason: reason, started: taker.identifier})
        end

        walked
    end
  end

  # Whether the newest pass-over on the ticket's record is for the same reason.
  defp passed_over_recorded?(%Issue{id: issue_id}, reason) do
    case RunStore.get_ticket_state(issue_id) do
      %{} = record -> match?(%{details: %{reason: ^reason}}, record |> TicketState.signals() |> Enum.find(&(&1.name == @passed_over_signal)))
      _none_or_error -> false
    end
  end

  # No silent state: a candidate the pass neither started nor left waiting for a slot, and passed over
  # for nothing but the watcher's own gate (or for nothing at all), whose watcher decision needs a run
  # that has not started for two poll cycles, is one no run can start. It pauses with a reason the
  # Inbox lists (`SymphonyElixir.PrWatch.StalledRun.hold/3`). A ticket held back by a rule, a pause, a
  # build or a run of its own waits on that, and is left as it is.
  defp hold_stalled_runs(%State{} = state, issues) do
    for %Issue{id: issue_id} = issue <- issues,
        not Enum.any?([state.running, state.slot_waiting, state.retry_attempts], &Map.has_key?(&1, issue_id)),
        stalled_skip?(Map.get(state.dispatch_skipped, issue_id), issue),
        repo_key = hold_repo_key(issue),
        is_binary(repo_key) do
      StalledRun.hold({:ticket, repo_key, issue_id}, PrWatch.watch(issue_id, repo_key: repo_key))
    end

    state
  end

  defp stalled_skip?(skip, issue), do: is_nil(skip) or (is_nil(skip.rule) and skip.reason == watch_gate_reason(issue))

  # The order a dispatch pass walks its candidates in, and the dispatch order read
  # (`put_dispatch_order/2`) with it: the stored queue order alone (`SymphonyElixir.Dispatch.Queue`),
  # where a ticket's sub-tickets sit right after it. A store that can't be read gives no places: the
  # walk is by creation time alone.
  defp order_for_dispatch(issues), do: Queue.order(issues, queue_facts().places)

  defp queue_facts do
    case RunStore.queue_facts() do
      %{} = facts -> facts
      _error -> %{places: %{}, parents: %{}, ids: %{}}
    end
  end

  # Each ticket's parent, by issue id (`slot_parents`), as each ticket's own record names it (and
  # the candidates' own parent): what tells which ticket a sub-ticket runs through, at any depth
  # (`SymphonyElixir.Dispatch.Slots`). A sub-ticket's record names its parent from the read that files it.
  defp refresh_slot_parents(%State{} = state, issues) do
    facts = queue_facts()
    ids = Map.merge(facts.ids, for(%Issue{id: id, identifier: identifier} when is_binary(id) and is_binary(identifier) <- issues, into: %{}, do: {identifier, id}))
    named = Map.merge(facts.parents, own_parents(issues))
    parents = for {id, parent} <- named, parent_id = Map.get(ids, parent), is_binary(parent_id), parent_id != id, into: %{}, do: {id, parent_id}
    {parents, loans} = lend_slots(parents, state, ids)
    store_loans(%{state | slot_parents: parents, slot_loans: loans})
  end

  # Each holder's record names the holder that lends it its slot, as the loans now are: one that
  # ended (the lender waits no more, or holds no slot) is cleared, and one known only by the slot's
  # number (a borrower stored before loans were) is written.
  defp store_loans(%State{} = state) do
    Enum.reduce(state.slot_holders, state, fn {issue_id, holder}, state ->
      lent_by = Map.get(state.slot_loans, issue_id)

      if Map.get(holder, :lent_by) == lent_by do
        state
      else
        persist_slot_holder(issue_id, holder.since, Map.get(holder, :slot), lent_by)
        %{state | slot_holders: Map.put(state.slot_holders, issue_id, Map.put(holder, :lent_by, lent_by))}
      end
    end)
  end

  defp own_parents(issues), do: for(%Issue{id: id, parent: %{identifier: parent}} when is_binary(parent) <- issues, into: %{}, do: {id, parent})

  # A slot holder that waits on a ticket outside its own tree (a run's block report on another
  # ticket, a fix ticket filed under another ticket and reused, a Conductor blocker that already
  # existed, a stored dependency added mid-work, a competing pull request) lends its slot to that
  # ticket: the ticket runs through the holder's slot as a sub-ticket does, so a holder never waits
  # on a ticket that no slot is free for. A ticket that runs through an ancestor of its own keeps
  # that one, but for a sibling under the same epic: the holder already counts as the epic's
  # sub-ticket in progress, so the sibling it waits on borrows the holder's turn of the epic's slot
  # instead of needing one more (TP-1635). A ticket already in progress on its own slot borrows none
  # (only one the holder lent its slot to keeps the loan, as its record says: `lent_already?/3`), and
  # neither does the holder's own ancestor, which would make a cycle of the parents. Gives the parents
  # with the loans in them, and the loans alone.
  defp lend_slots(parents, %State{} = state, ids) do
    in_progress = occupied_slot_ids(state)

    Enum.reduce(state.slot_holders, {parents, %{}}, fn {holder_id, holder}, lent ->
      holder_id
      |> waited_on(holder, ids)
      |> Enum.reduce(lent, &lend_slot(&1, &2, holder_id, in_progress, state.slot_holders))
    end)
  end

  defp lend_slot(waited, {parents, loans}, holder_id, in_progress, holders) do
    if lends?(waited, holder_id, in_progress, parents, holders),
      do: {Map.put(parents, waited, holder_id), Map.put(loans, waited, holder_id)},
      else: {parents, loans}
  end

  # The issue ids of the tickets a slot holder waits on: its pause's `:ticket` reasons and its open
  # stored dependencies.
  defp waited_on(issue_id, holder, ids) do
    paused = for %{kind: :ticket, waits_on: %{identifier: identifier}} <- pause_reasons({:ticket, holder[:repo_key], issue_id}), id = Map.get(ids, identifier), is_binary(id), do: id
    depends = for {%{issue_id: id}, _record} <- DependsOn.open_for(issue_id), is_binary(id), do: id
    Enum.uniq(paused ++ depends)
  end

  defp lends?(waited, holder_id, in_progress, parents, holders) do
    via = Slots.through(waited, in_progress, parents)

    waited != holder_id and waited not in Slots.ancestors(holder_id, parents) and
      (is_nil(via) or via == Slots.through(holder_id, in_progress, parents)) and
      (not MapSet.member?(in_progress, waited) or lent_already?(waited, holder_id, holders))
  end

  # Whether the ticket in progress `waited` works in the slot `holder_id` lent it: its record names
  # the lender, or, stored before loans were, it took the number of the lender's slot after it
  # (`SymphonyElixir.Dispatch.Slots.shares_lent_slot?/2`).
  defp lent_already?(waited, holder_id, holders) do
    borrower = Map.get(holders, waited)
    match?(%{lent_by: ^holder_id}, borrower) or Slots.shares_lent_slot?(borrower, Map.fetch!(holders, holder_id))
  end

  # The ticket whose turn it is, by issue id, among the pass's `ordered` candidates: the first one in
  # progress, running through an ancestor's slot, free to start, held only by a wait on a
  # dependency or its sub-tickets (`SymphonyElixir.Dispatch.Slots.waits_in_slot?/1`), or held only
  # until its hosts have room (`SymphonyElixir.Dispatch.HostHold.ends_by_itself?/1`): no ticket below
  # it takes the slot to wait in. A ticket a
  # rule, a pause or anything else holds is passed over: it is not its turn. So is a ticket that has
  # not started and waits on a dependency that needs a slot to run (`yields_slot?/2`): the dependency
  # goes first, through the slot it would have taken (TP-1635). Nil when none is.
  defp queue_head(ordered, %State{} = state, active_states, terminal_states) do
    Enum.find_value(ordered, fn
      %Issue{id: issue_id} = issue ->
        if slot_cost(state, issue_id) == 0 do
          issue_id
        else
          head_id(issue, dispatch_gate_closed(issue, state, active_states, terminal_states), state)
        end

      _other ->
        nil
    end)
  end

  defp head_id(%Issue{id: issue_id}, nil, _state), do: issue_id

  defp head_id(%Issue{id: issue_id} = issue, {_reason, _rule, hold} = gate, state) do
    waits_in_slot? = Slots.waits_in_slot?(gate) and is_nil(taken_gate(issue, state)) and not yields_slot?(state, issue)
    if waits_in_slot? or HostHold.ends_by_itself?(hold), do: issue_id
  end

  # Whether a ticket that has not started (still in Todo: its work begins with the move to In
  # Progress, and a Conductor turn before it leaves it there) waits on an open stored dependency that
  # is not in progress (`SymphonyElixir.Dispatch.DependsOn.open_for/1`): one that needs a slot to
  # run. Such a ticket holds no slot, its own or its epic's, so the dependency can start through it
  # (TP-1635). A dependency done and waiting for its release is not open, and one in progress runs on
  # a slot of its own: the ticket may take the free slot and wait there for either.
  defp yields_slot?(%State{} = state, %Issue{id: issue_id, state: issue_state}) do
    is_binary(issue_state) and normalize_issue_state(issue_state) == "todo" and dependency_needs_slot?(state, issue_id)
  end

  defp dependency_needs_slot?(%State{} = state, issue_id) do
    in_progress = occupied_slot_ids(state)
    Enum.any?(DependsOn.open_for(issue_id), fn {%{issue_id: id}, _record} -> not MapSet.member?(in_progress, id) end)
  end

  # The first ticket of the queue that cannot start because it waits on a dependency or on its
  # sub-tickets takes the free slot with no run and waits there; its run starts once the wait is
  # over, on the slot it holds. Any other ticket a gate holds takes none.
  defp wait_in_slot(%State{} = state, %Issue{id: issue_id} = issue, gate, issue_id) do
    if Slots.waits_in_slot?(gate) and slot_cost(state, issue_id) == 1 and available_slots(state) > 0,
      do: take_slot(state, issue, hold_repo_key(issue)),
      else: state
  end

  defp wait_in_slot(%State{} = state, _issue, _gate, _head), do: state

  # The dispatch order read (`SymphonyElixir.Dispatch.Order`), kept on the state for the snapshot: the
  # poll's candidates in the order a pass walks them (`order_for_dispatch/1`), each with what a pass run
  # now would do with it, through the pass's own gates and slot decision (`slot_decision/2`). A ticket
  # the pass would start takes its slot in a copy of the state, so the next one sees the slots left.
  # It is recomputed at the end of each poll cycle, after its pass, and never on a timer of its own.
  defp put_dispatch_order(%State{} = state, issues) do
    pause = dispatch_pass_pause(state)
    {active_states, terminal_states} = {active_state_set(), terminal_state_set()}
    issues = Enum.filter(issues, &match?(%Issue{}, &1))
    state = refresh_slot_parents(state, issues)
    pass = %{state | slot_waiting: %{}}
    ordered = order_for_dispatch(issues)
    gates = {active_states, terminal_states, queue_head(ordered, state, active_states, terminal_states)}

    {walked, _pass} =
      Enum.reduce(ordered, {[], pass}, fn issue, {walked, pass} ->
        {outcome, pass} = dispatch_order_outcome(issue, pass, pause, gates)
        outcome = follow_in_slot(outcome, issue, state, walked, pause)
        {[Map.merge(dispatch_order_ticket(issue, state), outcome) | walked], pass}
      end)

    entries = Enum.reverse(walked)
    order = %{computed_at: DateTime.utc_now(), entries: Order.place(entries, list_turns(entries, state)), slots: dispatch_order_slots(state)}
    %{state | dispatch_order: order, dispatch_candidates: issues}
  end

  # The tickets in line in the order the slots go to them (`SymphonyElixir.Dispatch.Slots.list_in_turn/4`).
  defp list_turns(entries, %State{} = state) do
    line = for entry <- entries, Order.in_line?(entry), do: entry.issue_id
    Slots.list_in_turn(line, occupied_slot_ids(state), state.slot_parents, max_total(state))
  end

  # A sub-ticket held only on dependencies that go before it in the slot it works through (in progress
  # there, or in line for it) is in line: the slot passes to it as they end. Any other held ticket is
  # out of line, and so is one whose dependency has to be released, not only done.
  defp follow_in_slot(%{outcome: :held, reason: reason} = outcome, %Issue{id: issue_id} = issue, %State{} = state, walked, pause) do
    held_on_dependency? = match?({_reason, _rule, :depends_on}, hold_reason(issue, state, terminal_state_set()))

    if held_on_dependency? and follows_in_slot?(issue_id, state, walked) and is_nil(taken_gate(issue, state)) do
      case pause do
        {paused, rule} -> %{outcome: :paused, reason: paused, rule: rule}
        nil -> %{outcome: :waits, reason: reason, wait: @slots_full_reason}
      end
    else
      outcome
    end
  end

  defp follow_in_slot(outcome, _issue, _state, _walked, _pause), do: outcome

  defp follows_in_slot?(issue_id, %State{} = state, walked) do
    occupied = occupied_slot_ids(state)
    owner_of = &Slots.owner(&1, occupied, state.slot_parents)
    slot_owner = owner_of.(issue_id)
    before = for entry <- walked, Order.in_line?(entry), into: occupied, do: entry.issue_id
    dependencies = if slot_owner == issue_id, do: [], else: DependsOn.open_for(issue_id)

    dependencies != [] and
      Enum.all?(dependencies, fn {%{issue_id: id, kind: kind}, _record} -> kind == :done and MapSet.member?(before, id) and owner_of.(id) == slot_owner end)
  end

  # The dispatch order read walked again over the last cycle's candidates, after a write that changes
  # it outside a cycle (a queue move, a new slot count), and published at once, so every read shows
  # it before the write's answer. Before the first walk there is nothing to walk again.
  defp rewalk_dispatch_order(%State{dispatch_order: nil} = state), do: state

  defp rewalk_dispatch_order(%State{} = state) do
    state = put_dispatch_order(state, state.dispatch_candidates)
    publish_snapshot(state)
    state
  end

  defp dispatch_order_outcome(%Issue{} = issue, %State{} = pass, pause, {active_states, terminal_states, head}) do
    cond do
      Map.has_key?(pass.running, issue.id) ->
        {%{outcome: :running, reason: "already running", slot: @slot_label}, pass}

      gate = dispatch_gate_closed(issue, pass, active_states, terminal_states) ->
        {reason, rule, _gate} = gate
        {%{outcome: :held, reason: reason, rule: rule}, order_wait_in_slot(pass, issue, gate, head)}

      provider = provider_pause_hold(pass, issue) ->
        {%{outcome: :held, reason: Pauses.provider_skip_reason(provider), rule: :provider_pause}, pass}

      limit = usage_limit_hold(pass, issue) ->
        {%{outcome: :held, reason: usage_limit_hold_line(pass, issue, limit), rule: :usage_limit}, pass}

      pause ->
        {reason, rule} = pause
        {%{outcome: :paused, reason: reason, rule: rule}, pass}

      true ->
        dispatch_order_slot(issue, pass)
    end
  end

  defp dispatch_order_slot(%Issue{} = issue, %State{} = pass) do
    case slot_decision(pass, issue) do
      :start ->
        {%{outcome: :starts, slot: @slot_label}, take_order_slot(pass, issue)}

      {:wait, reason} ->
        {%{outcome: :waits, reason: reason}, %{pass | slot_waiting: Map.put(pass.slot_waiting, issue.id, %{})}}
    end
  end

  # The head of the queue waiting on a dependency takes its slot in the read's copy of the state as
  # the pass takes it (`wait_in_slot/4`), so the tickets after it see the slots left; nothing is written.
  defp order_wait_in_slot(%State{} = pass, %Issue{id: issue_id} = issue, gate, issue_id) do
    if Slots.waits_in_slot?(gate) and slot_cost(pass, issue_id) == 1 and available_slots(pass) > 0,
      do: %{pass | slot_holders: Map.put(pass.slot_holders, issue_id, %{identifier: issue.identifier, state: issue.state, repo_key: hold_repo_key(issue), since: nil})},
      else: pass
  end

  defp order_wait_in_slot(%State{} = pass, _issue, _gate, _head), do: pass

  # The run a started ticket would be, as far as the slot counts read it: its ticket holds a slot,
  # and the worker host it would run on is taken.
  defp take_order_slot(%State{} = pass, %Issue{} = issue) do
    host = pass |> select_worker_host(nil) |> then(&if(is_binary(&1), do: &1))
    put_running_entry(pass, issue.id, %{issue: issue, identifier: issue.identifier, run_profile: %{kind: :work}, worker_host: host})
  end

  defp dispatch_order_ticket(%Issue{} = issue, %State{} = state) do
    %{
      issue_id: issue.id,
      identifier: issue.identifier,
      title: issue.title,
      state: issue.state,
      repo_key: issue_repo_key(issue) || state.repo_key,
      rule: nil,
      slot: nil
    }
  end

  # The slots the reads report (`SymphonyElixir.Dispatch.Slots.read/3`): the slot count and the
  # tickets that hold a slot, with a live run or without one.
  defp dispatch_order_slots(%State{} = state) do
    Slots.read(max_total(state), slot_holder_list(state), concurrency_snapshot(state), used_slots(state))
  end

  # Every slot taken: each holder, and each other run under way (a PR run), as `Slots.read/3` takes them.
  defp slot_holder_list(%State{} = state) do
    holders =
      for {issue_id, holder} <- state.slot_holders do
        holder
        |> Map.put_new(:slot, nil)
        |> Map.merge(%{issue_id: issue_id, state: running_state(state, issue_id) || holder.state, running: Map.has_key?(state.running, issue_id)})
      end

    others =
      for {issue_id, entry} <- state.running, not Map.has_key?(state.slot_holders, issue_id) do
        %{
          issue_id: issue_id,
          identifier: Map.get(entry, :identifier),
          state: running_state(state, issue_id),
          repo_key: Map.get(entry, :repo_key),
          since: Map.get(entry, :started_at),
          slot: nil,
          running: true
        }
      end

    holders ++ others
  end

  defp running_state(%State{} = state, issue_id) do
    case Map.get(state.running, issue_id) do
      %{issue: %Issue{state: issue_state}} -> issue_state
      _none -> nil
    end
  end

  defp maybe_dispatch_chosen_issue(%Issue{} = issue, state, previous_waiting, {active_states, terminal_states, head}) do
    waiting = Map.get(previous_waiting, issue.id, %{})

    cond do
      gate = dispatch_gate_closed(issue, state, active_states, terminal_states) ->
        {reason, rule, closed} = gate

        state
        |> catch_up(issue, gate)
        |> wait_in_slot(issue, gate, head)
        |> note_blocked_flow_head(issue)
        |> put_dispatch_skipped(issue, reason, rule, closed)

      # A retry that started waiting for a slot while a dispatch readiness task ran is held again
      # with its attempt, as a retry that comes due during the hold is: on a paused provider, as on
      # a usage limit.
      provider = waiting_retry_provider_pause(waiting, issue, state) ->
        hold_waiting_retry_for_provider_pause(state, issue, waiting, provider)

      waiting_retry_held?(waiting, issue, state) ->
        hold_waiting_retry_for_usage_limit(state, issue, waiting)

      provider = provider_pause_hold(state, issue) ->
        put_dispatch_skipped(state, issue, Pauses.provider_skip_reason(provider), :provider_pause)

      usage_limit_held?(issue, state) ->
        line = usage_limit_hold_line(state, issue, usage_limit_hold(state, issue))
        put_dispatch_skipped(state, issue, line, :usage_limit)

      true ->
        state
        |> dispatch_or_wait_for_slot(issue, waiting)
        |> note_dropped_at_dispatch(issue)
    end
  end

  defp maybe_dispatch_chosen_issue(_issue, acc, _previous_waiting, _gates), do: acc

  # A ticket without a slot whose PR watcher decision waits for one (`PrWatch.waits_for_slot?/1`: the
  # upkeep or the step its PR needs next is held back until it holds a slot) takes a free slot in its
  # place in the walk, with no run, and the watcher reads its PR at once: it catches up with its base
  # then (an update-branch, a conflict fix, a rerun, a QA build), and its run starts once the watcher
  # lets it. Only the watcher's gate may hold it back, and none of the gates a fresh pick passes
  # (a run of its own, a claim, a spent budget, the priority filter).
  defp catch_up(%State{} = state, %Issue{id: issue_id} = issue, {_reason, nil, :watch}) do
    repo_key = hold_repo_key(issue)

    if catches_up?(state, issue, repo_key) do
      state = take_slot(state, issue, repo_key)
      :ok = PrWatch.read_ticket(repo_key, issue_id)
      state
    else
      state
    end
  end

  defp catch_up(%State{} = state, _issue, _gate), do: state

  defp catches_up?(%State{} = state, %Issue{id: issue_id} = issue, repo_key) do
    not holds_slot?(state, issue_id) and dispatch_slots_available?(issue, state) and
      is_nil(taken_gate(issue, state)) and PrWatch.waits_for_slot?(PrWatch.watch(issue_id, repo_key: repo_key))
  end

  # Dispatch read the issue again from Linear and found it no longer dispatchable, or found no
  # worker free; each case is logged where it happens.
  defp note_dropped_at_dispatch(%State{} = state, %Issue{id: issue_id} = issue) do
    if Settle.settling?(state.dispatch_settle, issue_id) or
         Enum.any?([state.running, state.slot_waiting, state.retry_attempts], &Map.has_key?(&1, issue_id)),
       do: state,
       else: put_dispatch_skipped(state, issue, "not started: the issue read again before dispatch was no longer dispatchable, or no worker was free", nil, :dropped)
  end

  # A pause starts no dispatch pass, so its candidates are listed here: each with the gate that
  # would hold it anyway, else the pause. Issues waiting for a slot keep their `slot_waiting` entry.
  defp skip_paused_pass(%State{} = state, issues, pause_reason, pause_rule) do
    active_states = active_state_set()
    terminal_states = terminal_state_set()

    issues
    |> Enum.filter(&match?(%Issue{}, &1))
    |> Enum.reject(&Map.has_key?(state.slot_waiting, &1.id))
    |> Enum.reduce(%{state | dispatch_skipped: %{}}, fn issue, acc ->
      {reason, rule, closed} =
        dispatch_gate_closed(issue, acc, active_states, terminal_states) || {pause_reason, pause_rule, nil}

      put_dispatch_skipped(acc, issue, reason, rule, closed)
    end)
    |> list_pause_held_retries(pause_reason, pause_rule)
    |> settle_dispatch_skipped(state.dispatch_skipped || %{})
    |> tell_waiting_for_mac(state.dispatch_skipped || %{}, [])
  end

  # The tickets that wait for one of a Mac's places, which GitHub's jobs take in the queue's order with them
  # (`SymphonyElixir.RemoteRuns.MacQueue`). While nothing dispatches none waits: the jobs go on.
  defp tell_waiting_for_mac(%State{dispatch_skipped: skipped} = state, previous),
    do: tell_waiting_for_mac(state, previous, waiting_for_mac(skipped))

  defp tell_waiting_for_mac(%State{} = state, previous, waiting) do
    if waiting != [] or waiting_for_mac(previous) != [], do: GitHubRunners.tickets_wait_for_mac(waiting)
    state
  end

  defp waiting_for_mac(skipped) do
    for {issue_id, %{gate: gate, identifier: identifier}} <- skipped,
        gate in HostHold.mac_place_gates(),
        do: %{issue_id: issue_id, identifier: identifier}
  end

  # `rule` names the rule that stops the ticket being dispatched (`dispatch_gate_closed/4`); nil for a
  # skip no rule is behind: a run already on it, CI, its own pause. `gate` names which of those
  # others closed (`:sub_tickets`, `:claimed`, `:watch`…), so a ticket read words it from what
  # Symphony knows and never from the reason's text (`SymphonyElixir.Situation`); nil for a rule's.
  # A skip for a paused provider names the provider (`provider`), so the ticket's situation says which
  # one the Director paused.
  defp put_dispatch_skipped(%State{} = state, %Issue{} = issue, reason, rule, gate \\ nil) do
    entry = %{
      identifier: issue.identifier,
      title: issue.title,
      state: issue.state,
      repo_key: issue.repo_key,
      reason: reason,
      rule: rule,
      gate: gate,
      connected: Connected.build(issue, nil)
    }

    entry = if rule == :provider_pause, do: Map.put(entry, :provider, paused_provider_of(state, issue)), else: entry
    entry = if rule == :usage_limit, do: Map.merge(entry, reserve_of(usage_limit_hold(state, issue))), else: entry
    %{state | dispatch_skipped: Map.put(state.dispatch_skipped, issue.id, entry)}
  end

  # A skip for a provider at its reserve names the provider and the reserve, so the ticket's situation
  # says which provider and where it stops new runs; a skip for an agent that can't sign in names the
  # provider, its message and since when; a skip for a reached limit names neither.
  defp reserve_of(%{phase: :headroom, provider: provider} = hold), do: %{provider: provider, reserve: Map.get(hold, :reserve)}
  defp reserve_of(%{provider: provider} = hold) when is_binary(provider), do: sign_in_facts(hold)
  defp reserve_of(_hold), do: %{}

  # What a ticket held on an agent that can't sign in says about the hold (`Situation`).
  defp sign_in_facts(hold) do
    if UsageLimit.sign_in_failed?(hold),
      do: %{provider: hold.provider, cause: :sign_in, error: Map.get(hold, :error), sign_in_since: Map.get(hold, :since)},
      else: %{}
  end

  defp retry_sign_in_facts(%State{} = state, %{usage_limit_key: key}) when not is_nil(key) do
    case Map.get(state.usage_limits, key) || Map.get(state.api_outages, key) do
      %{} = hold -> if UsageLimit.sign_in_failed?(hold), do: sign_in_facts(hold)
      nil -> nil
    end
  end

  defp retry_sign_in_facts(_state, _retry), do: nil

  # An entry keeps its `since` while its reason stays the same; a new or changed reason is logged once.
  defp settle_dispatch_skipped(%State{dispatch_skipped: skipped} = state, previous) do
    now = DateTime.utc_now()

    settled =
      Map.new(skipped, fn {issue_id, entry} ->
        case Map.get(previous, issue_id) do
          %{reason: reason, since: since} when reason == entry.reason ->
            {issue_id, Map.put(entry, :since, since)}

          _new_or_changed ->
            Logger.debug("Skipping dispatch: issue_id=#{issue_id} issue_identifier=#{entry.identifier} state=#{inspect(entry.state)}; #{entry.reason}")
            {issue_id, Map.put(entry, :since, now)}
        end
      end)

    %{state | dispatch_skipped: settled}
  end

  defp dispatch_or_wait_for_slot(%State{} = state, %Issue{} = issue, waiting) do
    case slot_decision(state, issue) do
      :start -> start_or_wait_for_usage_read(state, issue, waiting)
      {:wait, reason} -> put_slot_waiting(state, issue, waiting, reason)
    end
  end

  defp start_or_wait_for_usage_read(%State{} = state, %Issue{} = issue, waiting) do
    case usage_read_gate(state, issue) do
      nil -> dispatch_waiting_issue(state, issue, waiting)
      provider -> wait_for_usage_read(state, issue, waiting, provider)
    end
  end

  # Whether a candidate whose gates are open starts now or waits, and why: a ticket that holds a slot,
  # or runs through its ancestor's, starts whenever a worker host is free; any other needs a free
  # slot too.
  defp slot_decision(%State{} = state, %Issue{} = issue) do
    if issue_dispatch_slots_available?(issue, state), do: :start, else: {:wait, slot_wait_reason(issue, state)}
  end

  defp slot_wait_reason(%Issue{} = issue, %State{} = state), do: if(dispatch_slots_available?(issue, state), do: "no worker host is free", else: @slots_full_reason)

  defp dispatch_waiting_issue(%State{} = state, %Issue{} = issue, waiting) do
    dispatch_issue(state, freeze_issue_repo_key(issue, Map.get(waiting, :repo_key)), Map.get(waiting, :attempt), Map.get(waiting, :worker_host))
  end

  defp put_slot_waiting(%State{} = state, %Issue{} = issue, waiting, reason) do
    entry =
      Map.merge(waiting, %{
        identifier: issue.identifier,
        issue_repo_key: issue.repo_key,
        title: issue.title,
        state: issue.state,
        reason: reason,
        since: Map.get(waiting, :since) || DateTime.utc_now(),
        connected: Connected.build(issue, nil)
      })

    %{state | slot_waiting: Map.put(state.slot_waiting, issue.id, entry)}
  end

  defp should_dispatch_issue?(%Issue{} = issue, %State{} = state, active_states, terminal_states) do
    dispatch_eligible?(issue, state, active_states, terminal_states) and
      issue_dispatch_slots_available?(issue, state) and
      !agent_left_running?(issue)
  end

  # An agent a previous Symphony left running may still be working in the issue's workspace.
  defp agent_left_running?(%{identifier: identifier} = issue) do
    case AgentProcesses.dispatch_blocked_reason(identifier) do
      nil ->
        false

      reason ->
        Logger.debug("Skipping dispatch; an agent from a previous Symphony may still be running for #{issue_context(issue)}: #{reason}")
        true
    end
  end

  defp dispatch_eligible?(%Issue{} = issue, %State{} = state, active_states, terminal_states) do
    dispatch_gates_open?(issue, state, active_states, terminal_states) and is_nil(provider_pause_hold(state, issue)) and
      !usage_limit_held?(issue, state)
  end

  # Every dispatch gate but the usage limit.
  defp dispatch_gates_open?(%Issue{} = issue, %State{} = state, active_states, terminal_states),
    do: is_nil(dispatch_gate_closed(issue, state, active_states, terminal_states))

  # The first closed dispatch gate (every one but the usage limit) as `{reason, rule}`, or nil when
  # all are open. `rule` names a gate that is a rule's pause, which a ticket read says as
  # `paused_by_rule` (`SymphonyElixir.Situation`), and is nil for one that is no rule's.
  # `/api/v1/state` lists it under `dispatch_skipped`, so no candidate is passed over in silence.
  # An issue in any active phase waits until every blocker is terminal
  # (`Issue.blocked?/2`), a ticket with a hold waits for it to lift, and a `breakdown` parent waits
  # on its sub-issues (see `issue_held?/2`). The review flow parks a Code Review ticket whose repo has no reviewer
  # enabled, and a Code Review or QA ticket the PR watcher holds back: the reviewer and the QA agent
  # run beside CI, but not on a conflict, a branch about to be updated or, for QA, a failure to fix
  # first. A `Merging` issue waits for CI after its landing run, or is landed by GitHub auto-merge.
  # Symphony's own pause starts no pass at all; a repository's pause is the first gate of its candidates.
  defp dispatch_gate_closed(%Issue{} = issue, %State{} = state, active_states, terminal_states) do
    if candidate_issue?(issue, active_states, terminal_states) do
      pause_gate(issue, state, terminal_states) || flow_gate(issue, state) || taken_gate(issue, state) ||
        groom_gate(issue, state)
    else
      not_candidate_gate(issue, active_states, terminal_states)
    end
  end

  defp pause_gate(%Issue{} = issue, %State{} = state, terminal_states) do
    closed_gate(repository_pause_reason(issue), :repository_pause) ||
      closed_gate(no_repo_key_reason(issue), :no_repo_key) ||
      hold_reason(issue, state, terminal_states)
  end

  defp flow_gate(%Issue{} = issue, %State{} = state) do
    closed_gate(reviewer_off_reason(issue), :reviewer_off) || review_flow_reason(issue, state)
  end

  defp taken_gate(%Issue{} = issue, %State{} = state) do
    taken_reason(issue, state) || closed_gate(spent_budget_reason(issue, state), :token_budget) ||
      closed_gate(priority_gate_reason(issue, state), :priority)
  end

  # A ticket whose next run Grooming comes before, while no provider of `runs.conductor` can take its
  # turn: the run's own provider may be free, and the ticket would be dispatched into the same wait.
  # A traced draft is published without a turn, so it goes on.
  defp groom_gate(%Issue{id: issue_id} = issue, %State{} = state) do
    conducting = conductor_opts(state, issue)

    # Nil for a repository symphony.yml no longer names too, so its run's profile is never read.
    with why when is_binary(why) <- Conductor.unavailable(hold_repo_key(issue), conducting[:available?], conducting),
         %{kind: :implementation} <- run_profile_for_issue(state, issue, false),
         true <- "grooming" in Config.conductor_settings().junctions,
         {:ok, events} <- ConductorFacts.read_events(issue_id),
         true <- Grooming.due?(:implementation, events),
         ticket = {:ticket, hold_repo_key(issue), issue_id},
         false <- PlanTrace.next_step(events, Questions.open(ticket) ++ Questions.answered(ticket)) == :publish do
      closed_gate(why, :usage_limit)
    else
      _open -> nil
    end
  end

  # A rule's gate is named by its rule; any other gate by what closed it (`put_dispatch_skipped/5`).
  defp closed_gate(nil, _rule), do: nil
  defp closed_gate(reason, rule), do: {reason, rule, nil}

  defp open_gate(nil, _gate), do: nil
  defp open_gate(reason, gate), do: {reason, nil, gate}

  defp no_repo_key_reason(%Issue{} = issue) do
    if is_nil(hold_repo_key(issue)), do: "it has no repo key and several repos are configured, so its pause can't be read"
  end

  # The Director's pause of the issue's repository (`SymphonyElixir.Pauses`, subject
  # `{:repository, repo_key}`), read from its record so a restart keeps it; nil when it has none.
  defp repository_pause_reason(%Issue{} = issue) do
    with repo_key when is_binary(repo_key) <- hold_repo_key(issue),
         %{} = pause <- repository_pause(repo_key),
         do: Pauses.repository_skip_reason(pause)
  end

  defp hold_reason(%Issue{} = issue, %State{} = state, terminal_states) do
    repo_key = hold_repo_key(issue)

    cond do
      paused?(repo_key, issue) -> open_gate(pause_reason(repo_key, issue), :paused)
      waiting_on_sub_issues?(issue, terminal_states) -> open_gate("waiting on its sub-tickets", :sub_tickets)
      gate = blocker_gate(issue, state, terminal_states) -> gate
      reason = instructions_hold_reason(repo_key, issue) -> open_gate(reason, :instructions_hold)
      reason = update_hold_reason(repo_key, issue, state.update_hold_cache) -> open_gate(reason, :update_hold)
      hold = host_hold(repo_key, issue, state, terminal_states) -> hold_in_turn(hold, issue, state)
      true -> nil
    end
  end

  # Whether the hosts have room for a run matters once the ticket has its turn: one that needs a slot of
  # its own while none is free waits for the slot, whatever room the hosts have now. Nor does it matter
  # before the ticket is planned: the Conductor plans on this Mac, and the run takes its place on a host
  # after that (`take_host_place/4`).
  defp hold_in_turn({_reason, _rule, gate} = hold, %Issue{id: issue_id} = issue, %State{} = state) do
    waits_for_slot? = slot_cost(state, issue_id) == 1 and available_slots(state) == 0
    if HostHold.ends_by_itself?(gate) and (waits_for_slot? or planned_next?(issue, state)), do: nil, else: hold
  end

  # Whether the ticket's next dispatch is a step of its Grooming, or carries its split out
  # (`SymphonyElixir.Conductor.plan/4`), and that turn can be planned now.
  defp planned_next?(%Issue{} = issue, %State{} = state) do
    %{kind: kind} = run_profile_for_issue(state, issue, false)
    plan = Conductor.plan(issue, kind, hold_repo_key(issue), conductor_opts(state, issue))
    match?(%{junction: "grooming"}, plan) and not Map.has_key?(plan, :unavailable)
  end

  # A ticket whose run lives or waits on a host is not dispatched again
  # (`SymphonyElixir.Dispatch.HostRunHold`). A run that goes to a host's sandbox waits for a
  # manifest, a host of its kind and a free slot there (`SymphonyElixir.Dispatch.HostHold`), read at
  # the base commit the last poll read for its repository; none read yet is read there. Symphony's
  # address is the one the last poll read, never read here.
  defp host_hold(repo_key, %Issue{} = issue, %State{} = state, terminal_states) do
    gate_options = [terminal_states: terminal_states] ++ host_gate_reads(repo_key, state)

    case HostRunHold.reason(issue.id) || HostHold.reason(issue, repo_key, gate_options) do
      {reason, gate} -> open_gate(reason, gate)
      nil -> nil
    end
  end

  # What the last poll read for the hosts' gate: Symphony's address, and the repository's base commit
  # when it read one.
  defp host_gate_reads(repo_key, %State{base_commits: base_commits, symphony_url: symphony_url}) do
    base_commit = if Map.has_key?(base_commits, repo_key), do: [base_commit: Map.fetch!(base_commits, repo_key)], else: []
    [symphony_url: symphony_url] ++ base_commit
  end

  # A paused ticket waits for its pause to lift (`SymphonyElixir.Pauses`): stopped, held back by its
  # blockers, waiting on a fix ticket, a person or a question. A wait for an app update alone is
  # `UpdateHold`'s, read with what its fix's release build is at (`update_hold_reason/3`).
  defp paused?(repo_key, %Issue{id: issue_id}) do
    {:ticket, repo_key, issue_id} |> pause_reasons() |> Enum.any?(&(&1.kind != :build))
  end

  # The pause reads as every reason's line, whatever its kind, in the order they were set
  # (`SymphonyElixir.Pauses.why/1`). The PR watch sweep (`SymphonyElixir.PrWatch.Sweep`) labels it.
  defp pause_reason(repo_key, %Issue{id: issue_id}), do: {:ticket, repo_key, issue_id} |> Pauses.why() |> Enum.join("; ")

  defp pause_reasons(ticket) do
    case Pauses.get(ticket) do
      {:ok, %{reasons: reasons}} -> reasons
      _none -> []
    end
  end

  # A ticket whose stored dependencies are not all met (`SymphonyElixir.Dispatch.DependsOn`), decided
  # on every pass from the records alone, with what the update hold's cache knows of the running
  # build: the gate writes nothing, and the first pass that finds them met lets the ticket start.
  defp depends_on_reason(%Issue{id: issue_id}, cache) do
    with [_ | _] = dependencies <- RunStore.dependencies(issue_id),
         records = for({entry, %{} = record} <- dependencies, into: %{}, do: {entry.issue_id, record}),
         [_ | _] = unmet <- DependsOn.unmet(Enum.map(dependencies, &elem(&1, 0)), records, BuildInfo.current(), cache) do
      DependsOn.reason(unmet)
    else
      _met -> nil
    end
  end

  # A Todo ticket waiting for the running app to include a blocker's fix reads as that wait's lines
  # on its pause (`SymphonyElixir.UpdateHold`), each saying what the fix's release build is at.
  defp update_hold_reason(repo_key, %Issue{id: issue_id} = issue, cache) do
    case UpdateHold.reasons(repo_key, issue_id) do
      [] -> nil
      reasons -> issue |> UpdateHold.lines(reasons, cache) |> Enum.join("; ")
    end
  end

  # A ticket held while the running build is behind its base branch on the files the prompt
  # rendering must agree with (`SymphonyElixir.InstructionsHold`), whatever its labels.
  defp instructions_hold_reason(repo_key, %Issue{id: issue_id}) do
    case InstructionsHold.reasons(repo_key, issue_id) do
      [] -> nil
      reasons -> reasons |> InstructionsHold.lines() |> Enum.join("; ")
    end
  end

  defp reviewer_off_reason(%Issue{} = issue) do
    if code_review_reviewer_disabled?(issue), do: "the reviewer is turned off for its repo"
  end

  defp review_flow_reason(%Issue{id: issue_id} = issue, %State{merging_ci_waits: merging_ci_waits}) do
    if is_map_key(merging_ci_waits, issue_id) do
      open_gate("held in Merging until CI settles on #{merging_ci_waits[issue_id].commit_sha}", :merging_ci)
    else
      open_gate(watch_gate_reason(issue), :watch)
    end
  end

  defp taken_reason(%Issue{id: issue_id}, %State{} = state) do
    cond do
      Map.has_key?(state.running, issue_id) -> open_gate("already running", :running)
      provider = held_provider(state, issue_id) -> closed_gate(Pauses.provider_skip_reason(provider), :provider_pause)
      MapSet.member?(state.claimed, issue_id) -> open_gate("claimed by a retry or a Linear update in flight", :claimed)
      true -> nil
    end
  end

  defp spent_budget_reason(%Issue{id: issue_id}, %State{} = state) do
    if MapSet.member?(state.budget_exhausted, issue_id), do: "its token budget is spent (agent.max_tokens_per_issue)"
  end

  defp priority_gate_reason(%Issue{} = issue, %State{} = state) do
    if not priority_allowed?(issue, state), do: priority_reason(issue)
  end

  defp not_candidate_gate(%Issue{assigned_to_worker: false}, _active_states, _terminal_states), do: {"not assigned to this Symphony's worker", :not_assigned, nil}

  defp not_candidate_gate(%Issue{state: state_name}, active_states, terminal_states) do
    reason =
      cond do
        terminal_issue_state?(state_name, terminal_states) -> "#{state_name} is a terminal state"
        not active_issue_state?(state_name, active_states) and is_binary(state_name) -> "#{state_name} is not an active state"
        not active_issue_state?(state_name, active_states) -> "Its state is not an active one"
        true -> "Linear returned it without an id, identifier or title"
      end

    {reason, nil, :not_candidate}
  end

  defp priority_reason(%Issue{priority: priority}) do
    names = Schema.Tickets.priority_names()
    allowed = Enum.join(Config.settings!().tickets.priorities, ", ")
    "priority #{Enum.at(names, priority || 0, priority)} is not in tickets.priorities (#{allowed})"
  end

  # `tickets.priorities` narrows which priorities may start new work. A retry that is waiting for a
  # slot (its claim is released while it waits) bypasses it, so the filter only gates fresh picks and
  # never stalls work already under way.
  defp priority_allowed?(%Issue{id: issue_id, priority: priority}, %State{} = state) do
    case Config.ticket_priority_filter() do
      nil ->
        true

      allowed ->
        Map.has_key?(state.slot_waiting, issue_id) or holds_slot?(state, issue_id) or
          MapSet.member?(allowed, priority || 0)
    end
  end

  defp issue_dispatch_slots_available?(%Issue{} = issue, %State{} = state) do
    dispatch_slots_available?(issue, state) and worker_slots_available?(state)
  end

  # Candidates held in any active phase by their open stored dependencies
  # (`SymphonyElixir.Dispatch.DependsOn.open_for/1`), held by self-heal on a fix ticket, or waiting
  # for a blocker's fix the running app does not include yet (the `UpdateHold` reasons on their
  # pauses), recomputed on every poll tick for the snapshot.
  defp put_blocked(%State{} = state, issues) do
    terminal_states = terminal_state_set()
    open = for %Issue{id: id} = issue <- issues, into: %{}, do: {id, open_dependencies(issue, terminal_states)}
    blocked? = &(Map.get(open, &1.id, []) != [])

    blocked =
      for %Issue{} = issue <- issues, blocked?.(issue) do
        %{
          issue_id: issue.id,
          identifier: issue.identifier,
          title: issue.title,
          state: issue.state,
          blockers: open |> Map.fetch!(issue.id) |> Enum.map(&blocker_snapshot/1)
        }
      end

    fix_ticket_held =
      for %Issue{} = issue <- issues,
          not blocked?.(issue),
          (waits = fix_ticket_waits(issue)) != [] do
        %{
          issue_id: issue.id,
          identifier: issue.identifier,
          title: issue.title,
          state: issue.state,
          kind: :hold,
          reason: Enum.map_join(waits, "; ", & &1.text),
          blockers: for(%{waits_on: %{identifier: key}} <- waits, do: %{identifier: key, state: "fix ticket"})
        }
      end

    update_blocked =
      for %Issue{} = issue <- issues,
          not blocked?.(issue),
          (reasons = UpdateHold.reasons(hold_repo_key(issue), issue.id)) != [] do
        %{
          issue_id: issue.id,
          identifier: issue.identifier,
          title: issue.title,
          state: issue.state,
          kind: :app_update,
          reason: issue |> UpdateHold.lines(reasons, state.update_hold_cache) |> Enum.join("; "),
          build_line: issue |> UpdateHold.blockers(reasons, state.update_hold_cache) |> Enum.find_value(&ReleaseBuild.line(&1.merge_sha, nil)),
          blockers: issue |> UpdateHold.blockers(reasons, state.update_hold_cache) |> Enum.map(&update_blocker_snapshot/1)
        }
      end

    update_held = MapSet.new(update_blocked, & &1.issue_id)

    instructions_held =
      for %Issue{} = issue <- issues,
          not blocked?.(issue),
          not MapSet.member?(update_held, issue.id),
          (reasons = InstructionsHold.reasons(hold_repo_key(issue), issue.id)) != [] do
        %{
          issue_id: issue.id,
          identifier: issue.identifier,
          title: issue.title,
          state: issue.state,
          kind: :app_update,
          reason: reasons |> InstructionsHold.lines() |> Enum.join("; "),
          build_line: Enum.find_value(reasons, &ReleaseBuild.line(&1.waits_on.commit, nil)),
          blockers: []
        }
      end

    blocked = Enum.sort_by(blocked ++ fix_ticket_held ++ update_blocked ++ instructions_held, & &1.identifier)
    %{state | blocked: blocked}
  end

  defp update_blocker_snapshot(%{merge_sha: nil} = blocker), do: %{identifier: blocker.identifier, state: "merged in PR ##{blocker.pull_request}"}
  defp update_blocker_snapshot(blocker), do: %{identifier: blocker.identifier, state: "merged in #{BuildInfo.short_sha(blocker.merge_sha)}"}

  # The reasons of the ticket's pause that wait on a fix ticket the self-heal lane filed.
  defp fix_ticket_waits(%Issue{} = issue) do
    case hold_repo_key(issue) do
      repo_key when is_binary(repo_key) -> {:ticket, repo_key, issue.id} |> pause_reasons() |> Enum.filter(&(Pauses.ticket_source(&1) == :fix_ticket))
      nil -> []
    end
  end

  # A start reads the ticket by identifier from its record, never from Linear: the run works in the
  # repository the record holds, never the primary one (MOT-104, TP-1566). A ticket with no record
  # is not found.
  defp fetch_issue_to_start(identifier) do
    case TicketRecord.fetch(identifier) do
      {:ok, %Issue{} = issue} -> {:ok, issue}
      {:error, reason} -> if TicketRecord.not_found?(reason), do: {:error, :issue_not_found}, else: {:error, reason}
    end
  end

  # Start now (`start_issue/3`) answers with the same reason the state payload's `start` field
  # shows (`SymphonyElixir.StartNow`): checked in the caller, before the claim, so a refusal
  # starts nothing, and again in the orchestrator for a click that races a change. A run already
  # working on the ticket only the orchestrator knows, so the caller's check leaves it to the
  # orchestrator's.
  defp refute_start(server, %Issue{} = issue) do
    unmet = DependsOn.start_refusal(issue.identifier, issue.id, BuildInfo.current(), published_update_hold_cache(server))

    case StartNow.check(start_facts(issue, false, unmet)) do
      :ok -> :ok
      {:error, reason} -> {:error, {:start_refused, reason}}
    end
  end

  # The update hold's cache the orchestrator `server` last published in its snapshot; an empty one
  # when none is published, so a `:released` dependency of a Done ticket reads unmet until it is.
  defp published_update_hold_cache(server) do
    case snapshot_cache_entry(server) do
      {:ok, %{snapshot: %{update_hold_cache: %{} = cache}}} -> cache
      _none -> UpdateHold.empty_cache()
    end
  end

  # The facts `SymphonyElixir.StartNow.check/1` judges a start on: the ticket's phase, the refusal of
  # its first unmet stored dependency, the lines of the pauses that stop it, whether a Question is
  # open on it, whether a run works on it and whether a run of it lives on a host. Both checks
  # judge a `:released` dependency with the
  # running build and the update hold's cache, as the dispatch gate does: the caller's with the
  # cache the orchestrator published, the orchestrator's with its own.
  defp start_facts(%Issue{} = issue, running?, unmet_dependency) do
    %{
      phase: issue.state,
      unmet_dependency: unmet_dependency,
      symphony_pause: Pauses.dispatch_skip_reason(symphony_pause()),
      repository_pause: repository_pause_reason(issue),
      open_question?: start_open_question?(issue),
      running?: running?,
      host_run?: match?({_reason, :host_run}, HostRunHold.reason(issue.id))
    }
  end

  # An open Question holds the ticket as a `:question` pause reason: the ask and the pause never
  # disagree (`SymphonyElixir.Questions`).
  defp start_open_question?(%Issue{} = issue) do
    case hold_repo_key(issue) do
      repo_key when is_binary(repo_key) -> {:ticket, repo_key, issue.id} |> pause_reasons() |> Enum.any?(&(&1.kind == :question))
      _no_repo -> false
    end
  end

  # A ticket in Todo is claimed first, as a run's start claims it (`SymphonyElixir.RunClaim`), so the run starts on
  # a ticket already in progress.
  defp claim_for_start(%Issue{state: state} = issue) do
    if normalize_issue_state(state) == "todo" do
      case TransitionGuard.perform(issue.id, :claim, %{repo_key: Map.get(issue, :repo_key)}) do
        :ok -> {:ok, %{issue | state: @start_in_progress_state}}
        {:error, reason} -> {:error, {:start_claim, reason}}
      end
    else
      {:ok, issue}
    end
  end

  defp blocker_snapshot({entry, record}), do: %{identifier: entry.identifier || record_value(record, :issue_identifier), state: record_value(record, :phase)}

  defp record_value(%{} = record, key), do: Map.get(record, key)
  defp record_value(nil, _key), do: nil

  # A ticket outside a terminal state waits on its open stored dependencies, each with the record of
  # the ticket it names.
  defp open_dependencies(%Issue{state: state, id: issue_id}, terminal_states) do
    if terminal_issue_state?(state, terminal_states), do: [], else: DependsOn.open_for(issue_id)
  end

  # The slots taken (`SymphonyElixir.Dispatch.Slots`): every ticket that holds one (`slot_holders`),
  # with a run under way (on a machine step and between its turns too) or with none, and every other
  # run under way (a PR run takes a slot while it runs).
  defp occupied_slot_ids(%State{} = state) do
    state.running
    |> Map.keys()
    |> MapSet.new()
    |> MapSet.union(state.slot_holders |> Map.keys() |> MapSet.new())
    |> MapSet.union(MapSet.new(state.usage_read_waits))
  end

  defp holds_slot?(%State{} = state, issue_id), do: Map.has_key?(state.running, issue_id) or Map.has_key?(state.slot_holders, issue_id)

  # The slots in use (`SymphonyElixir.Dispatch.Slots.used/2`): a parent and the one sub-ticket in
  # progress that runs through its slot use one.
  defp used_slots(%State{} = state), do: Slots.used(occupied_slot_ids(state), state.slot_parents || %{})

  # The slots a ticket adds if it starts now (`SymphonyElixir.Dispatch.Slots.cost/3`): none when it
  # is in progress or runs through its ancestor's slot, else one.
  defp slot_cost(%State{} = state, issue_id), do: Slots.cost(issue_id, occupied_slot_ids(state), state.slot_parents || %{})

  # A ticket that holds a slot with no run: the pass runs even with no slot free, so its next run starts.
  defp idle_slot_holders?(%State{} = state), do: Enum.any?(Map.keys(state.slot_holders), &(not Map.has_key?(state.running, &1)))

  defp max_total(%State{} = state), do: state.max_concurrent_agents || Config.settings!().execution.max_concurrent_agents

  # A store that can't be read starts with no holder: its error is the store's, logged where it fails.
  # A holder stored before slots had numbers gets one now, written to its record (`Slots.number_holders/1`).
  defp hydrate_slot_holders do
    holders = RunStore.slot_holders() |> then(&if(is_map(&1), do: &1, else: %{}))

    holders
    |> Slots.number_holders()
    |> Enum.reduce(holders, fn {issue_id, number}, holders ->
      holder = Map.fetch!(holders, issue_id)
      persist_slot_holder(issue_id, holder.since, number, holder.lent_by)
      Map.put(holders, issue_id, Map.put(holder, :slot, number))
    end)
  end

  @doc false
  @spec hydrate_slot_holders_for_test() :: map()
  def hydrate_slot_holders_for_test, do: hydrate_slot_holders()

  @doc false
  @spec share_owner_numbers_for_test(State.t()) :: State.t()
  def share_owner_numbers_for_test(%State{} = state), do: share_owner_numbers(state)

  # A ticket takes a slot as its run is dispatched; one that holds it already keeps it, with the time
  # it took it and its number. Its run's end leaves it there: only `release_slot/3` takes it away. A
  # new holder takes the number it is given (a person's Start naming a slot), else its ancestor's when
  # it runs through that slot at no cost, else the lowest no holder uses (`slot_number_for/2`).
  # A slot taken by the dispatch pass tells the open streams at once (`announce_slot/3`); a person's
  # Start sends its own notice (`start_reply/5`).
  defp take_slot(%State{} = state, %Issue{id: issue_id} = issue, repo_key, number \\ nil, announce? \\ true) do
    holder = %{identifier: issue.identifier, state: issue.state, repo_key: repo_key}

    case Map.get(state.slot_holders, issue_id) do
      %{since: since} = held ->
        %{state | slot_holders: Map.put(state.slot_holders, issue_id, Map.merge(held, Map.put(holder, :since, since)))}

      nil ->
        since = DateTime.utc_now()
        number = number || slot_number_for(state, issue_id)
        lent_by = Map.get(state.slot_loans, issue_id)
        persist_slot_holder(issue_id, since, number, lent_by)
        Logger.info("Ticket takes a dispatch slot: #{issue_context(issue)} repo_key=#{repo_key} slot=#{number}")
        if announce?, do: announce_slot(state, issue, number)
        %{state | slot_holders: Map.put(state.slot_holders, issue_id, Map.merge(holder, %{since: since, slot: number, lent_by: lent_by}))}
    end
  end

  # The `slots` notice of a slot the dispatch pass gave: `by: pass` when the ticket works through the
  # slot another holder keeps (an epic's next sub-ticket, `through` naming the epic), `by: take` when
  # it took a free slot.
  defp announce_slot(%State{} = state, %Issue{id: issue_id} = issue, number) do
    notice = %{issue_id: issue_id, issue_identifier: issue.identifier, slot: number}

    notice =
      case slot_keeper(state, issue_id, number) do
        nil -> Map.put(notice, :by, "take")
        keeper -> Map.merge(notice, %{by: "pass", through: keeper})
      end

    ObservabilityPubSub.broadcast_queue_change("slots", notice)
  end

  # The number of the slot `issue_id` takes: its slot owner's when it runs through an ancestor's slot
  # no other sub-ticket works on (`Slots.shared_number/4`), else the lowest number no holder uses.
  defp slot_number_for(%State{} = state, issue_id) do
    occupied = state |> occupied_slot_ids() |> MapSet.delete(issue_id)

    Slots.shared_number(issue_id, state.slot_holders, occupied, state.slot_parents || %{}) ||
      Slots.free_number(for {_id, %{slot: number}} <- state.slot_holders, is_integer(number), do: number)
  end

  # Once, at Symphony's start: a holder whose number is above the slot count while no sub-ticket works
  # on its slot owner's number takes that number. A Symphony before this rule gave a new number to
  # the sub-ticket that started after the one sharing its parent's slot was done, so a parent and two
  # sub-tickets read as three slots of two.
  defp share_owner_numbers(%State{} = state) do
    total = max_total(state)

    state.slot_holders
    |> Enum.filter(fn {_issue_id, holder} -> is_integer(Map.get(holder, :slot)) and holder.slot > total end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.reduce(state, fn {issue_id, holder}, state ->
      case Slots.shared_number(issue_id, state.slot_holders, occupied_slot_ids(state), state.slot_parents || %{}) do
        nil ->
          state

        number ->
          persist_slot_holder(issue_id, holder.since, number, Map.get(holder, :lent_by))
          %{state | slot_holders: Map.put(state.slot_holders, issue_id, Map.put(holder, :slot, number))}
      end
    end)
  end

  # The number of the slot `issue_id` holds, nil when it holds none or none is known.
  defp slot_number(%State{} = state, issue_id) do
    case Map.get(state.slot_holders, issue_id) do
      %{slot: number} when is_integer(number) -> number
      _none -> nil
    end
  end

  # A ticket gives up its slot (`SymphonyElixir.Dispatch.Slots`), and a cycle runs at once so the next
  # ticket takes it without waiting for a poll.
  defp release_slot(%State{} = state, issue_id, why) do
    if Map.has_key?(state.slot_holders, issue_id) do
      %{identifier: identifier} = Map.fetch!(state.slot_holders, issue_id)
      persist_slot_holder(issue_id, nil)
      Logger.info("Ticket gives up its dispatch slot: issue_id=#{issue_id} issue_identifier=#{identifier}; #{why}")
      request_cycle(%{state | slot_holders: Map.delete(state.slot_holders, issue_id)})
    else
      state
    end
  end

  defp persist_slot_holder(issue_id, since, number \\ nil, lent_by \\ nil) do
    case RunStore.put_slot_holder(issue_id, since, number, lent_by) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("Failed to record a dispatch slot on the ticket's record: issue_id=#{issue_id} reason=#{inspect(reason)}")
    end
  end

  # Each cycle, every ticket that holds a slot with no run is judged from the cycle's candidates: one
  # no longer among them (done, moved out of the active states, removed; a plan in its review waits
  # on the person and keeps it) gives its slot up, and so does one a person stopped
  # (`Slots.releases?/2`). A ticket that waits on the person, on its sub-tickets or on another ticket
  # keeps it, but for a ticket that has not started and got a stored dependency that needs the slot
  # (`yields_slot?/2`): it gives the slot back, in the cycle the dependency's write asks for, so the
  # dependency starts through it (TP-1635). Only a warm read judges absence: a cold one offers no
  # candidates at all.
  defp release_slots(%State{} = state, issues, warm?) do
    by_id = for %Issue{id: issue_id} = issue <- issues, into: %{}, do: {issue_id, issue}
    active_states = active_state_set()
    terminal_states = terminal_state_set()
    state = refresh_slot_parents(state, issues)

    state.slot_holders
    |> Enum.reject(fn {issue_id, _holder} -> Map.has_key?(state.running, issue_id) end)
    |> Enum.reduce(state, fn {issue_id, holder}, state ->
      case Map.get(by_id, issue_id) do
        nil when warm? -> release_absent_slot(state, issue_id)
        nil -> state
        %Issue{} = issue -> judge_slot(state, issue, holder, active_states, terminal_states)
      end
    end)
    |> release_late_takers()
  end

  # With more slots in use than the count, a ticket that took a slot's number while another already
  # worked in that slot (`Slots.list_late_takers/2`) gives it up with the tickets that work through it,
  # once none of them has a run: no run is stopped for it. It keeps its place in the queue and its
  # work, and goes on when a slot is free. A lowered count alone releases nobody: its holders have a
  # number each.
  defp release_late_takers(%State{} = state) do
    parents = state.slot_parents || %{}
    late = if slot_count_exceeded?(state), do: Slots.list_late_takers(state.slot_holders, parents), else: []

    Enum.reduce(late, state, fn issue_id, state ->
      working = Slots.working_through(issue_id, Map.keys(state.slot_holders), parents)

      if Enum.any?(working, &Map.has_key?(state.running, &1)),
        do: state,
        else: Enum.reduce(working, state, &release_slot(&2, &1, "it took the slot while another ticket worked in it"))
    end)
  end

  defp slot_count_exceeded?(%State{} = state), do: used_slots(state) > max_total(state)

  # A ticket the poll no longer offers whose record is in a terminal phase has ended between its
  # runs: it ends in its slot as one the poll sees done does (`finish_slot/4`).
  defp release_absent_slot(state, issue_id) do
    record = RunStore.get_ticket_state(issue_id)
    phase = if is_map(record), do: Map.get(record, :phase)

    if terminal_issue_state?(phase, terminal_state_set()),
      do: finish_slot(state, record_issue(issue_id, record), %{}, "it moved to #{phase}"),
      else: release_slot(state, issue_id, "it is no longer a dispatch candidate")
  end

  # The issue a ticket record describes, for a ticket the poll no longer offers.
  defp record_issue(issue_id, record) do
    %Issue{id: issue_id, identifier: Map.get(record, :issue_identifier), title: Map.get(record, :title), state: Map.get(record, :phase), repo_key: Map.get(record, :repo_key)}
  end

  defp judge_slot(state, %Issue{id: issue_id} = issue, holder, active_states, terminal_states) do
    gate = dispatch_gate_closed(issue, state, active_states, terminal_states)
    reasons = pause_reasons({:ticket, hold_repo_key(issue), issue_id})

    cond do
      terminal_issue_state?(issue.state, terminal_states) ->
        finish_slot(state, issue, Map.get(state.completed_run_metadata, issue_id, %{}), "it moved to #{issue.state}")

      Slots.releases?(gate, reasons) ->
        release_slot(state, issue_id, elem(gate, 0))

      yields_slot?(state, issue) ->
        release_slot(state, issue_id, "it waits, before its first run, on a dependency that needs the slot")

      true ->
        holder = %{holder | state: issue.state, identifier: issue.identifier}
        %{state | slot_holders: Map.put(state.slot_holders, issue_id, holder)}
    end
  end

  # A ticket in a slot that reached a terminal state, with a live run or between its runs
  # (TP-1638). A done one is noted done first (its `issue_completed`), so a Home read made right
  # after gives it first in Recently done. Its slot is given up and a cycle runs at once
  # (`release_slot/3`): an epic keeps the slot its sub-ticket worked through, and its next sub-ticket
  # that can start takes it in that cycle (`take_slot/5` tells the streams, `by: pass`); an ordinary
  # ticket's slot is free and goes down the queue. The reads are walked again, and the open streams
  # hear of it at once: a `slots` notice `by: done` (`ended` for another terminal state) with the
  # slot's number, whether it is `freed`, and the ticket that keeps it (`held_by`) when it is not.
  defp finish_slot(%State{} = state, %Issue{id: issue_id} = issue, source, why) do
    state = maybe_emit_issue_completed(state, issue, source)

    case Map.fetch(state.slot_holders, issue_id) do
      {:ok, holder} ->
        number = Map.get(holder, :slot)
        keeper = slot_keeper(state, issue_id, number)
        state = state |> release_slot(issue_id, why) |> rewalk_dispatch_order()
        by = if done_state?(issue.state), do: "done", else: "ended"

        notice =
          %{
            issue_id: issue_id,
            issue_identifier: issue.identifier || holder.identifier,
            by: by,
            slot: number,
            freed: is_nil(keeper)
          }
          |> put_present(:held_by, keeper)

        ObservabilityPubSub.broadcast_queue_change("slots", notice)
        state

      :error ->
        state
    end
  end

  # The identifier of the other holder of the slot numbered `number` (the epic a sub-ticket worked
  # through); nil when no other holder shares it.
  defp slot_keeper(_state, _issue_id, nil), do: nil

  defp slot_keeper(%State{} = state, issue_id, number) do
    Enum.find_value(state.slot_holders, fn
      {id, %{slot: ^number} = holder} when id != issue_id -> holder.identifier || id
      _other -> nil
    end)
  end

  defp put_step(running_entry, {:machine, step}) do
    Map.merge(running_entry, %{step: Map.put(step, :waiting, nil), session_id: nil, agent_session: nil, last_event_at: DateTime.utc_now()})
  end

  defp put_step(running_entry, {:turn_wanted, pid, step}) do
    Map.put(running_entry, :step, Map.merge(step, %{waiting: :slot, waiter: pid, started_at: DateTime.utc_now()}))
  end

  defp put_step(running_entry, {:answer_wanted, pid, step, question_id}) do
    now = DateTime.utc_now()
    step = Map.merge(step, %{waiting: :answer, waiter: pid, question_id: question_id, started_at: now})
    Map.merge(running_entry, %{step: step, session_id: nil, agent_session: nil, last_event_at: now})
  end

  # The runs waiting for the slot of their next agent turn get one, the longest waiting first, before
  # any ticket is dispatched: one while Symphony is paused waits for the pause to lift (decision 1 of
  # TP-1085; its machine steps still ran), one with no free slot for one to free. A run whose step
  # paused on a Question waits for its answer first, read from the ticket's record
  # (`SymphonyElixir.Questions`): once it is answered the run waits for a slot like any other; a
  # Question withdrawn (Cancel) or gone ends the run.
  defp grant_step_turns(%State{} = state) do
    state = check_update_window(state)
    paused? = operator_paused?(state)

    state.running
    |> Enum.filter(fn {_issue_id, entry} -> match?(%{step: %{waiting: waiting}} when not is_nil(waiting), entry) end)
    |> Enum.sort_by(fn {_issue_id, entry} -> entry.step.started_at end, DateTime)
    |> Enum.reduce(state, fn
      {issue_id, %{step: %{waiting: :answer}} = entry}, acc -> await_step_answer(acc, issue_id, entry, paused?)
      {_issue_id, %{step: %{waiting: :ended}}}, acc -> acc
      {issue_id, entry}, acc -> grant_step_turn(acc, issue_id, entry, paused?)
    end)
  end

  defp await_step_answer(state, issue_id, %{step: step} = entry, paused?) do
    case Questions.find({:ticket, running_entry_repo_key(entry) || state.repo_key, issue_id}, step.question_id) do
      %{state: :answered} ->
        grant_step_turn(state, issue_id, entry, paused?)

      %{state: :open} ->
        state

      _withdrawn_or_gone ->
        send(step.waiter, {:run_step_question_ended, issue_id})
        put_running_entry(state, issue_id, put_in(entry, [:step, :waiting], :ended))
    end
  end

  defp grant_step_turn(state, issue_id, entry, true) do
    record_update_wait(state, issue_id, entry)
    put_running_entry(state, issue_id, put_in(entry, [:step, :waiting], :pause))
  end

  # The run's ticket holds its slot through every step, so its next turn waits on nothing but a pause
  # or an answer.
  defp grant_step_turn(state, issue_id, entry, false) do
    send(entry.step.waiter, {:run_step_turn, issue_id})
    step = Map.drop(entry.step, [:waiter, :started_at]) |> Map.put(:waiting, nil)
    notify_dashboard()
    put_running_entry(state, issue_id, Map.merge(entry, %{step: step, last_event_at: DateTime.utc_now()}))
  end

  # A run an update's pause starts holding says so on its ticket, once per hold: it has no session
  # while the update drains, and the Director would show only a long run. The drain does not wait
  # for it (`counts.between_turns` of `/api/v1/state`), and its next run starts its list again.
  defp record_update_wait(_state, _issue_id, %{step: %{waiting: :pause}}), do: :ok

  defp record_update_wait(state, issue_id, %{step: step} = entry) do
    reasons = Pauses.dispatch_reasons(symphony_pause())

    case for(%{kind: :build, waits_on: %{version: version}} <- reasons, do: version) do
      [version | _rest] -> record_signal(running_entry_repo_key(entry) || state.repo_key, issue_id, "update_wait", %{version: version, step: step.id})
      [] -> :ok
    end
  end

  defp candidate_issue?(
         %Issue{
           id: id,
           identifier: identifier,
           title: title,
           state: state_name
         } = issue,
         active_states,
         terminal_states
       )
       when is_binary(id) and is_binary(identifier) and is_binary(title) and is_binary(state_name) do
    issue_routable_to_worker?(issue) and
      active_issue_state?(state_name, active_states) and
      !terminal_issue_state?(state_name, terminal_states)
  end

  defp candidate_issue?(_issue, _active_states, _terminal_states), do: false

  defp issue_routable_to_worker?(%Issue{assigned_to_worker: assigned_to_worker})
       when is_boolean(assigned_to_worker),
       do: assigned_to_worker

  defp issue_routable_to_worker?(_issue), do: true

  # A retry or continuation starts new work, so like a fresh dispatch it needs the issue still
  # assigned to this Symphony's worker: unassigning a ticket takes it away from Symphony.
  defp active_retry_issue?(%Issue{state: state_name} = issue, terminal_states) do
    issue_routable_to_worker?(issue) and
      active_issue_state?(state_name, active_state_set()) and
      !terminal_issue_state?(state_name, terminal_states) and
      !issue_held?(issue, terminal_states)
  end

  defp active_retry_issue?(_issue, _terminal_states), do: false

  # A paused issue waits for its pause to lift (one in any active phase on its open blockers, see
  # `SymphonyElixir.Pauses.Dependencies`). A `plan` parent waits while its sub-issues are
  # worked, in the waiting state or, when that
  # is off, in its active state; it is dispatched again for close-out once every sub-issue is terminal.
  #
  # A ticket that waits on a blocker is held the same way on every path that starts a run, as the
  # poll's gate holds it (TP-1692): its open stored dependencies (a ticket its own run filed to block
  # it, `SymphonyElixir.Dispatch.DependsOn.open_for/1`), and a blocker of it that ended and that the
  # Conductor has not read yet (`Conductor.Tree.blocker_ended?/3`). So a retry or a continuation of
  # the run that filed it starts no run, and the claim goes: the poll starts it once the wait is over.
  defp issue_held?(issue, terminal_states) do
    hold?(issue) or waiting_on_sub_issues?(issue, terminal_states) or waits_on_blocker?(issue, terminal_states)
  end

  defp waits_on_blocker?(%Issue{} = issue, terminal_states) do
    open_dependencies(issue, terminal_states) != [] or ConductorTree.blocker_ended?(issue, terminal_states, [])
  end

  defp waiting_on_sub_issues?(issue, terminal_states) do
    Issue.waiting_on_sub_issues?(issue, terminal_states) or SubIssueWait.held?(issue, terminal_states, Config.settings!())
  end

  # A pause holds the ticket in its phase and lifts when what it waits on does — a blocker or a fix
  # ticket going terminal, a person's Unblock, an answer to its question; the ticket then dispatches
  # again from where it stopped. The store is the truth; the board label is only its projection.
  # The store is keyed by repo, so an issue whose repo can't be told (`hold_repo_key/1`) is held
  # rather than read as unheld.
  #
  # A wait for a build (`SymphonyElixir.InstructionsHold`, `SymphonyElixir.UpdateHold`) holds it
  # too, as it holds a fresh dispatch (`hold_reason/3`): a continuation or a retry of a run such a
  # hold stopped would otherwise start the ticket again a second later, and stop again (TP-1527).
  defp hold?(%Issue{} = issue) do
    case hold_repo_key(issue) do
      nil -> true
      repo_key -> paused?(repo_key, issue) or build_held?(repo_key, issue)
    end
  end

  defp build_held?(repo_key, %Issue{id: issue_id}) do
    InstructionsHold.reasons(repo_key, issue_id) != [] or UpdateHold.reasons(repo_key, issue_id) != []
  end

  # The repo a ticket's holds are read under: its own, else the only configured repo. With several
  # repos an issue with no repo key could be any of them.
  defp hold_repo_key(%Issue{} = issue), do: issue_repo_key(issue) || sole_repo_key()

  defp sole_repo_key do
    case Config.repos() do
      {:ok, [%{name: name}]} when is_binary(name) and name != "" -> name
      _none_or_several -> nil
    end
  end

  defp terminal_issue_state?(state_name, terminal_states) when is_binary(state_name) do
    MapSet.member?(terminal_states, normalize_issue_state(state_name))
  end

  defp terminal_issue_state?(_state_name, _terminal_states), do: false

  defp active_issue_state?(state_name, active_states) when is_binary(state_name) do
    MapSet.member?(active_states, normalize_issue_state(state_name))
  end

  defp active_issue_state?(_state_name, _active_states), do: false

  defp watching_issue_state?(state_name, active_states, terminal_states) when is_binary(state_name) do
    !active_issue_state?(state_name, active_states) and
      !terminal_issue_state?(state_name, terminal_states)
  end

  defp watching_issue_state?(_state_name, _active_states, _terminal_states), do: false

  defp normalize_issue_state(state_name) when is_binary(state_name) do
    String.downcase(String.trim(state_name))
  end

  defp terminal_state_set, do: terminal_state_set(Config.settings!())

  @doc """
  The terminal states of `settings`, trimmed and lowercased: the set the dispatch gate and the
  reconciliation read. Public so the candidates from the record (`SymphonyElixir.Dispatch.Candidates`)
  use the same one.
  """
  @spec terminal_state_set(Schema.t()) :: MapSet.t(String.t())
  def terminal_state_set(%Schema{} = settings) do
    settings.tracker.terminal_states
    |> Enum.map(&normalize_issue_state/1)
    |> Enum.filter(&(&1 != ""))
    |> MapSet.new()
  end

  defp active_state_set, do: active_state_set(Config.settings!())

  @doc """
  The machine's active states of `settings` (the dispatch gate and the reconciliation filter), trimmed
  and lowercased: the flow's active states, the waiting state and the phase states
  (`StateMachine.tracker_active_states/1`). Public for the same reason as `terminal_state_set/1`.
  """
  @spec active_state_set(Schema.t()) :: MapSet.t(String.t())
  def active_state_set(%Schema{} = settings) do
    settings.tracker
    |> StateMachine.tracker_active_states()
    |> Enum.map(&normalize_issue_state/1)
    |> Enum.filter(&(&1 != ""))
    |> MapSet.new()
  end

  # A ticket Linear created a moment ago waits for its relations before its first dispatch
  # (`Dispatch.Settle`): one timer for the end of its settle, and nothing starts until its settle
  # ends, at that timer or at its record's next change.
  defp dispatch_issue(%State{} = state, issue, attempt, preferred_worker_host) do
    now = DateTime.utc_now()
    settle_ms = Config.dispatch_settle_ms()
    state = %{state | dispatch_settle: Settle.prune(state.dispatch_settle, now, settle_ms)}

    if Settle.pending?(state.dispatch_settle, issue, now, settle_ms) do
      state
      |> start_dispatch_settle(issue, now, settle_ms)
      |> put_dispatch_skipped(issue, @settle_reason, nil, :settle)
      |> release_undispatched_claim(issue.id)
    else
      dispatch_settled_issue(state, issue, attempt, preferred_worker_host)
    end
  end

  defp start_dispatch_settle(%State{} = state, %Issue{id: issue_id} = issue, now, settle_ms) do
    if Settle.settling?(state.dispatch_settle, issue_id) do
      state
    else
      delay_ms = Settle.delay_ms(issue, now, settle_ms)
      Logger.info("Holding the first dispatch of a new ticket for its relations: #{issue_context(issue)} settle_ms=#{delay_ms}")
      timer = Process.send_after(self(), {:dispatch_settle, issue_id}, delay_ms)
      %{state | dispatch_settle: Settle.start(state.dispatch_settle, issue, timer, dispatch_repo_key(state, issue))}
    end
  end

  # Settles a settling ticket and asks for a cycle, which judges it from its record. A ticket with no
  # settle under way is left alone.
  defp settle_dispatch(%State{} = state, issue_id) do
    case Settle.finish(state.dispatch_settle, issue_id) do
      {:settling, %{timer: timer}, settle} ->
        Process.cancel_timer(timer)
        request_cycle(%{state | dispatch_settle: settle})

      :not_settling ->
        state
    end
  end

  # A stored dependency that reaches a ticket's record while its run is starting (dispatched, no
  # agent session yet) stops that start: the run is stopped before its first turn, and the dependency
  # gate holds the ticket in its phase. A run whose session started finishes its turn.
  defp stop_blocked_start(%State{} = state, issue_id) do
    with running_entry when is_map(running_entry) <- Map.get(state.running, issue_id),
         true <- Settle.starting?(running_entry) and not pr_run_entry?(running_entry),
         %{} = record <- RunStore.get_ticket_state(issue_id),
         %Issue{} = recorded <- Candidates.issue_from_record(record),
         false <- terminal_issue_state?(recorded.state, terminal_state_set()),
         reason when is_binary(reason) <- depends_on_reason(recorded, state.update_hold_cache) do
      Logger.info("Stopping the start of #{issue_context(recorded)}; a dependency reached it before its first turn: #{reason}")
      :ok = record_stopped_run_ended(state, running_entry, recorded.state)
      terminate_running_issue(state, issue_id, status: "stopped", error: "The run stopped before its first turn: its ticket is blocked.")
    else
      _not_a_blocked_start -> state
    end
  end

  defp dispatch_settled_issue(%State{} = state, issue, attempt, preferred_worker_host) do
    repo_key = dispatch_repo_key(state, issue)
    sticky_route? = retry_attempt?(attempt)
    terminal_states = terminal_state_set()
    issue_fetcher = dispatch_issue_fetcher(repo_key)

    revalidate_opts = [sticky_route?: sticky_route?, repo_key: repo_key]

    case revalidate_issue_for_dispatch(issue, issue_fetcher, terminal_states, revalidate_opts) do
      {:ok, %Issue{} = refreshed_issue} ->
        do_dispatch_issue(state, refreshed_issue, attempt, preferred_worker_host, repo_key)

      {:skip, :missing} ->
        Logger.info("Skipping dispatch; issue no longer active or visible: #{issue_context(issue)}")
        release_undispatched_claim(state, issue.id)

      {:skip, %Issue{} = refreshed_issue} ->
        Logger.info(
          "Skipping stale dispatch after issue refresh: #{issue_context(refreshed_issue)} state=#{inspect(refreshed_issue.state)} assigned_to_worker=#{refreshed_issue.assigned_to_worker} sub_issues=#{length(refreshed_issue.sub_issues)} refused_by=#{inspect(dispatch_refusal(refreshed_issue, terminal_states))}"
        )

        # A Code Review or QA ticket held back on its head records why, as the poll does.
        state
        |> note_blocked_flow_head(refreshed_issue)
        |> release_undispatched_claim(issue.id)
        |> retry_refused_dispatch(attempt)

      {:error, reason} ->
        skip_dispatch_after_refresh_failure(state, issue, attempt, preferred_worker_host, repo_key, reason)
    end
  end

  # A retry refused here has left the retry queue, and what refused it is usually a race with the
  # finished run's teardown, so the next cycle judges the ticket again instead of leaving it to a
  # timer. That cycle's own refusal asks for no other, so this never loops.
  defp retry_refused_dispatch(%State{} = state, attempt) do
    if retry_attempt?(attempt), do: request_cycle(state), else: state
  end

  # Which check of the revalidation refused the issue, for the log.
  defp dispatch_refusal(%Issue{} = issue, terminal_states) do
    cond do
      not candidate_issue?(issue, active_state_set(), terminal_states) -> "candidate_issue?"
      issue_held?(issue, terminal_states) -> "issue_held?"
      code_review_reviewer_disabled?(issue) -> "flow_gated?: the reviewer is turned off"
      reason = watch_gate_reason(issue) -> "flow_gated?: #{reason}"
      true -> "unmoved_since?"
    end
  end

  # Dispatch revalidates with the issue's record in its repo.
  defp dispatch_issue_fetcher(repo_key), do: fn [issue_id] -> recorded_dispatch_issue(repo_key, issue_id) end

  # The issue's record, through the filter its candidacy went through (`Candidates.from_records/4`:
  # observed, not removed, assigned to the worker, not terminal) with its own phase as the only
  # active one, so the revalidation sees whether it moved. No record, or one the filter leaves out,
  # reads as a ticket that is gone.
  defp recorded_dispatch_issue(repo_key, issue_id) do
    # One read: the ticket's record and every ticket's sub-tickets come from the same list.
    case RunStore.list_all_ticket_states() do
      records when is_list(records) ->
        case Enum.find(records, &(Map.get(&1, :issue_id) == issue_id)) do
          nil ->
            {:ok, []}

          record ->
            settings = Config.settings!()
            record = TicketState.normalize(record)
            opts = route_opts(dispatch_route(repo_key), settings) ++ [states: List.wrap(record.phase)]
            sub_tickets = %{record.issue_identifier => TicketState.sub_tickets(records, record.issue_identifier)}
            opts = [sub_tickets: sub_tickets] ++ opts
            {:ok, Candidates.from_records(repo_key, [record], settings, opts).candidates}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp dispatch_route(repo_key) do
    case Config.repo(repo_key) do
      {:ok, route} -> route
      {:error, _reason} -> nil
    end
  end

  # A retry reaches dispatch with its retry entry already popped and its claim
  # still held. When dispatch starts nothing, release the claim, or the poll skips
  # the issue as claimed until a restart even after it returns to an active state.
  defp release_undispatched_claim(%State{} = state, issue_id) do
    if MapSet.member?(state.claimed, issue_id), do: release_issue_claim(state, issue_id), else: state
  end

  # A retry that skips dispatch here has already left the retry queue while its
  # claim stays; schedule it again so the issue is not stuck claimed with no retry.
  # The ticket's record could not be read: nothing starts, and a retry is tried again at its next
  # attempt.
  defp skip_dispatch_after_refresh_failure(%State{} = state, issue, attempt, worker_host, repo_key, reason) do
    Logger.warning("Skipping dispatch; reading the ticket's record failed for #{issue_context(issue)}: #{inspect(reason)}")

    if retry_attempt?(attempt) do
      metadata = %{
        identifier: issue.identifier,
        title: issue.title,
        worker_host: worker_host,
        repo_key: repo_key,
        error: ErrorSentence.describe_failure("Symphony could not read the ticket's record before its retry.", reason)
      }

      schedule_issue_retry(state, issue.id, retry_attempt(attempt) + 1, metadata)
    else
      state
    end
  end

  defp do_dispatch_pr(%State{} = state, target, opts) when is_binary(target) and is_list(opts) do
    cond do
      operator_paused?(state) ->
        {:error, :dispatch_paused, state}

      workspace_quota_paused?(state) ->
        {:error, workspace_quota_error(state), state}

      true ->
        with :ok <- Config.validate!(),
             {:ok, %{issue: issue, pr: pr, repo_key: repo_key} = resolved} <- PrRun.resolve(target, opts),
             :ok <- ensure_pr_dispatch_available(state, issue),
             subject = pull_request_subject(resolved),
             :ok <- ensure_pull_request_host(issue, repo_key, subject, state.symphony_url),
             worker_host <- select_worker_host(state, Keyword.get(opts, :worker_host)),
             :ok <- ensure_worker_available(worker_host),
             {:ok, state} <- spawn_pr_on_worker_host(state, issue, pr, worker_host, repo_key, subject) do
          {:ok,
           %{
             issue_id: issue.id,
             identifier: issue.identifier,
             pull_request_url: ticket_pr_url(issue, repo_key),
             repo_key: repo_key,
             worker_host: worker_host
           }, state}
        else
          {:error, reason} -> {:error, reason, state}
        end
    end
  end

  defp do_dispatch_pr(state, _target, _opts), do: {:error, :invalid_pr_target, state}

  defp ensure_pr_dispatch_available(%State{} = state, %Issue{id: issue_id} = issue) do
    cond do
      Map.has_key?(state.running, issue_id) ->
        {:error, :pr_run_already_running}

      !dispatch_slots_available?(issue, state) ->
        {:error, :no_available_orchestrator_slots}

      provider = provider_pause_hold(state, issue) ->
        {:error, {:provider_paused, provider}}

      usage_limit_hold(state, issue) ->
        {:error, :usage_limited}

      true ->
        :ok
    end
  end

  # A pull request's run is a coding run, which runs on a host (`SymphonyElixir.RemoteRuns.HostRun`):
  # the pull request it works on is its subject, at the head it was dispatched at.
  defp pull_request_subject(%{issue: %Issue{pr_context: context}, repository: repository}),
    do: {:pull_request, %{repository: repository, number: context.number, head_sha: Map.get(context, :head_sha)}}

  # A pull request whose run no host can take now is refused, saying why, rather than started to fail.
  # Held up front, as the dispatch gate holds a ticket's run, with the address the last poll read.
  defp ensure_pull_request_host(%Issue{} = issue, repo_key, subject, symphony_url) do
    ticket = %{repo_key: repo_key, issue_id: issue.id, identifier: issue.identifier}

    case HostRun.dispatcher().hold(ticket, subject: subject, symphony_url: symphony_url) do
      nil -> :ok
      reason -> {:error, {:host_held, reason}}
    end
  end

  defp ensure_worker_available(:no_worker_capacity), do: {:error, :no_worker_capacity}
  defp ensure_worker_available(_worker_host), do: :ok

  defp spawn_pr_on_worker_host(%State{} = state, issue, pr, worker_host, repo_key, {:pull_request, pull_request} = subject) do
    run_id = new_pull_request_run_id(repo_key, pull_request.number)
    settings = Config.settings_for_repo!(repo_key)

    case Verification.allocate_for_dispatch(issue, run_id, worker_host,
           repo_key: repo_key,
           settings: settings
         ) do
      {:ok, verification} ->
        runner_opts = [
          prompt_mode: :pr,
          pr_context: Map.get(issue, :pr_context) || pr,
          subject: subject
        ]

        running_attrs = %{
          run_kind: :pr,
          pr_context: Map.get(issue, :pr_context) || pr,
          pull_request_url: ticket_pr_url(issue, repo_key)
        }

        next_state =
          spawn_allocated_agent_on_worker_host(state, issue, %{
            attempt: nil,
            recipient: self(),
            worker_host: worker_host,
            run_id: run_id,
            verification: verification,
            repo_key: repo_key,
            runner_opts: runner_opts,
            running_attrs: running_attrs
          })

        {:ok, next_state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp do_dispatch_issue(%State{} = state, issue, attempt, preferred_worker_host, repo_key) do
    case dispatch_loop(issue, repo_key) do
      :ok -> dispatch_issue_to_worker(state, issue, attempt, preferred_worker_host, repo_key)
      {:loop, loop, record} -> hold_dispatch_loop(state, issue, repo_key, loop, record)
    end
  end

  # The dispatch-loop guard (`SymphonyElixir.DispatchLoop`): the runs of this kind the ticket got
  # since its last progress, against the `watchdog` limits. A record the store can't read lists no
  # runs, so a store error never stops a dispatch.
  defp dispatch_loop(%Issue{id: issue_id, state: issue_state} = issue, repo_key) do
    record = TicketState.normalize(RunStore.get_ticket_state(issue_id))
    kind = AgentRunner.run_profile(issue, Config.settings_for_repo!(repo_key), repo_key: repo_key).kind
    attempt = %{kind: kind, state: issue_state, head: branch_head(issue_id, repo_key)}

    case DispatchLoop.check(TicketState.dispatches(record), attempt, DispatchLoop.limits(Config.settings!().watchdog), DateTime.utc_now()) do
      :ok -> :ok
      {:loop, loop} -> {:loop, loop, record}
    end
  end

  # Past a limit the ticket is held instead of dispatched again: Symphony asks what now
  # (`DispatchLoop.question_attrs/2`), which pauses the ticket on the question, which a person
  # answers with Unblock or Restart. A question that can't be asked pauses it on a reason naming the
  # loop, which a person releases with Unblock. A store write that fails leaves the ticket unheld, so
  # the next dispatch finds the same loop and tries again; the question, still open, is not asked
  # twice.
  defp hold_dispatch_loop(%State{} = state, %Issue{id: issue_id} = issue, repo_key, loop, record) do
    attrs = DispatchLoop.hold_attrs(loop, TicketState.signals(record))
    pause_on_question(repo_key, issue, DispatchLoop.question_attrs(loop, issue.identifier || issue_id), DispatchLoop.hold_type(), attrs.reason)
    RuleActions.record(repo_key, issue_id, "Dispatch-loop guard", "paused", attrs.reason)
    Logger.error("Holding #{issue_context(issue)} instead of dispatching it again: #{attrs.reason}")
    record_signal(repo_key, issue_id, DispatchLoop.hold_type(), %{kind: loop.kind, count: loop.count, window_ms: loop.window_ms})
    release_undispatched_claim(state, issue_id)
  end

  # The head the ticket's branch is on now (`TicketState.branch_head_in/2`): the last push its events
  # hold, unless the CI watcher has read a newer one. What a run's start and end record, and what the
  # dispatch-loop guard compares with them, so both read it the same way.
  defp branch_head(issue_id, repo_key) do
    events = List.wrap(with {:error, _reason} <- RunStore.list_ticket_events(issue_id, types: TicketState.branch_head_events()), do: [])
    TicketState.branch_head_in(events, Map.get(CiPoller.observed_head(issue_id, repo_key: repo_key) || %{}, :commit_sha))
  end

  defp dispatch_issue_to_worker(%State{} = state, issue, attempt, preferred_worker_host, repo_key) do
    recipient = self()

    case select_worker_host(state, preferred_worker_host) do
      :no_worker_capacity ->
        Logger.debug("No SSH worker slots available for #{issue_context(issue)} preferred_worker_host=#{inspect(preferred_worker_host)}")
        release_undispatched_claim(state, issue.id)

      worker_host ->
        spawn_issue_on_worker_host(state, issue, attempt, recipient, worker_host, repo_key)
    end
  end

  defp spawn_issue_on_worker_host(%State{} = state, issue, attempt, recipient, worker_host, repo_key) do
    run_id = new_run_id(issue.id)
    settings = Config.settings_for_repo!(repo_key)

    case Verification.allocate_for_dispatch(issue, run_id, worker_host,
           repo_key: repo_key,
           settings: settings
         ) do
      {:ok, verification} ->
        spawn_allocated_issue_on_worker_host(
          state,
          issue,
          attempt,
          recipient,
          worker_host,
          run_id,
          verification,
          repo_key
        )

      {:error, :exhausted} ->
        Logger.warning("Verification port allocation exhausted for #{issue_context(issue)}; waiting for a free port")

        schedule_issue_retry(state, issue.id, retry_attempt(attempt), %{
          repo_key: repo_key,
          identifier: issue.identifier,
          title: issue.title,
          error: "Every verification port is in use, so the run waits for one.",
          worker_host: worker_host
        })

      {:error, reason} ->
        Logger.warning("Verification port allocation failed for #{issue_context(issue)}: #{inspect(reason)}")

        schedule_issue_retry(state, issue.id, retry_attempt(attempt), %{
          repo_key: repo_key,
          identifier: issue.identifier,
          title: issue.title,
          error: ErrorSentence.describe_failure("Symphony could not give the run a verification port.", reason),
          worker_host: worker_host
        })
    end
  end

  defp spawn_allocated_issue_on_worker_host(%State{} = state, issue, attempt, recipient, worker_host, run_id, verification, repo_key) do
    spawn_allocated_agent_on_worker_host(state, issue, %{
      attempt: attempt,
      recipient: recipient,
      worker_host: worker_host,
      run_id: run_id,
      verification: verification,
      repo_key: repo_key,
      runner_opts: [],
      running_attrs: %{}
    })
  end

  defp spawn_allocated_agent_on_worker_host(%State{} = state, issue, dispatch) do
    attempt = Map.fetch!(dispatch, :attempt)
    recipient = Map.fetch!(dispatch, :recipient)
    worker_host = Map.fetch!(dispatch, :worker_host)
    run_id = Map.fetch!(dispatch, :run_id)
    verification = Map.fetch!(dispatch, :verification)
    repo_key = Map.fetch!(dispatch, :repo_key)
    runner_opts = Map.get(dispatch, :runner_opts, [])
    running_attrs = Map.get(dispatch, :running_attrs, %{})
    # Read from the current workflow on every dispatch, so a config edit applies to the next run.
    settings = Config.settings_for_repo!(repo_key)
    # The run kind's own choice, or the first fallback whose provider can take the run now.
    run_profile = run_profile_for_issue(state, issue, state.continuation_dispatch == issue.id)
    reviewer_run_profile = if run_profile.kind == :code_review and review_agent_enabled?(settings), do: Config.run(settings, :code_review)
    conductor = conductor_plan(state, issue, run_profile, repo_key, running_attrs)
    own_start = own_start(conductor, run_profile, running_attrs)
    started_at = DateTime.utc_now()

    running_entry = fn pid, ref ->
      issue
      |> new_running_entry(pid, ref, %{
        run_id: run_id,
        repo_key: repo_key,
        worker_host: worker_host,
        run_profile: run_profile,
        reviewer_run_profile: reviewer_run_profile,
        verification: verification,
        attempt: attempt,
        started_at: started_at
      })
      |> Map.merge(running_attrs)
      |> Map.merge(own_start)
    end

    # The run as its ticket and the history show it from here on: after the Conductor's turn when one
    # comes first, and once it has its place on a host when it goes to one, so a run that either keeps
    # from starting leaves none behind.
    record_started = fn pid ->
      persist_run_start(issue, running_entry.(pid, nil), attempt)
      record_dispatch(issue, repo_key, run_id, run_profile, running_attrs)
    end

    start_run = fn ->
      :ok = take_host_place(own_start, state, issue, %{repo_key: repo_key, run_id: run_id, kind: run_profile.kind})
      record_own_start(own_start, record_started)
    end

    case Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn ->
           :ok = wait_until_watched()
           siblings = sibling_active_workspace_identifiers(state, issue.id, repo_key)
           conductor_opts = [worker_host: worker_host, active_workspace_identifiers: siblings]
           :ok = conduct_before_run(conductor, issue, start_run, conductor_opts)

           opts =
             [
               attempt: attempt,
               repo_key: repo_key,
               worker_host: worker_host,
               run_id: run_id,
               run_profile: run_profile,
               reviewer_run_profile: reviewer_run_profile,
               verification: verification,
               active_workspace_identifiers: siblings
             ] ++ runner_opts

           AgentRunner.run(issue, recipient, opts)
         end) do
      {:ok, pid} ->
        ref = Process.monitor(pid)
        send(pid, :watched)

        Logger.info(
          "Dispatching issue to agent: #{issue_context(issue)} pid=#{inspect(pid)} attempt=#{inspect(attempt)} worker_host=#{worker_host || "local"} slot=#{@slot_label} #{run_profile_log_fields(run_profile)}#{trigger_comment_log_fields(issue, run_profile, repo_key)}"
        )

        if not own_start.records_own_start, do: record_started.(pid)
        state = delete_persisted_retry(state, issue.id, repo_key)

        state = clear_quality_gate_blocking_cache_entry(state, issue.id)
        state = if Map.get(running_attrs, :run_kind) == :pr, do: state, else: take_slot(state, issue, repo_key)
        running = Map.put(state.running, issue.id, running_entry.(pid, ref))

        %{
          state
          | running: running,
            watching: Map.delete(state.watching, issue.id),
            claimed: MapSet.put(state.claimed, issue.id),
            retry_attempts: Map.delete(state.retry_attempts, issue.id)
        }

      {:error, reason} ->
        Verification.release(verification, "agent task spawn failed")
        Logger.error("Unable to spawn agent for #{issue_context(issue)}: #{inspect(reason)}")
        next_attempt = if is_integer(attempt), do: attempt + 1, else: nil

        schedule_issue_retry(state, issue.id, next_attempt, %{
          repo_key: repo_key,
          identifier: issue.identifier,
          title: issue.title,
          error: ErrorSentence.describe_failure("Symphony could not start the run.", reason),
          worker_host: worker_host
        })
    end
  end

  # A run's entry among the running as it starts, before anything of it was heard: `run` names the
  # run (its id, repository, worker host, profiles, verification, attempt and start).
  defp new_running_entry(%Issue{} = issue, pid, ref, run) do
    %{
      pid: pid,
      ref: ref,
      run_id: run.run_id,
      repo_key: run.repo_key,
      identifier: issue.identifier,
      issue: issue,
      worker_host: run.worker_host,
      run_profile: run.run_profile,
      reviewer_run_profile: run.reviewer_run_profile,
      verification: run.verification,
      workspace_path: nil,
      session_id: nil,
      transcript_path: nil,
      transcript_buffer: :queue.new(),
      transcript_buffer_size: 0,
      last_codex_message: nil,
      last_codex_timestamp: nil,
      last_codex_event: nil,
      last_event_at: run.started_at,
      codex_app_server_pid: nil,
      agent_module: nil,
      agent_session: nil,
      uncached_input_tokens: 0,
      cached_input_tokens: 0,
      cache_creation_input_tokens: 0,
      output_tokens: 0,
      total_tokens: 0,
      reviewer_uncached_input_tokens: 0,
      reviewer_cached_input_tokens: 0,
      reviewer_cache_creation_input_tokens: 0,
      reviewer_output_tokens: 0,
      reviewer_total_tokens: 0,
      codex_input_tokens: 0,
      codex_cached_input_tokens: 0,
      codex_cache_creation_input_tokens: 0,
      codex_output_tokens: 0,
      codex_total_tokens: 0,
      reviewer_input_tokens: 0,
      review_agent_enabled: review_agent_enabled_for_repo(run.repo_key, issue),
      state_reconcile_grace_until_ms: state_reconcile_grace_until_ms(),
      last_reported_uncached_input_tokens: 0,
      last_reported_cached_input_tokens: 0,
      last_reported_cache_creation_input_tokens: 0,
      last_reported_output_tokens: 0,
      last_reported_total_tokens: 0,
      codex_last_reported_input_tokens: 0,
      codex_last_reported_cached_input_tokens: 0,
      codex_last_reported_cache_creation_input_tokens: 0,
      codex_last_reported_output_tokens: 0,
      codex_last_reported_total_tokens: 0,
      turn_count: 0,
      retry_attempt: normalize_retry_attempt(run.attempt),
      started_at: run.started_at
    }
  end

  # The Conductor's turn at a junction of the ticket's life (`SymphonyElixir.Conductor`), planned as
  # the next run is dispatched, with the providers that can take a run now; it runs in that run's own
  # task before its agent starts, so the run's prompt carries its instructions. Nil when the
  # Conductor is off or no junction is due; a PR run has no ticket.
  defp conductor_plan(_state, _issue, _run_profile, _repo_key, %{run_kind: :pr}), do: nil

  defp conductor_plan(%State{} = state, %Issue{} = issue, %{kind: kind}, repo_key, _running_attrs),
    do: Conductor.plan(issue, kind, repo_key, conductor_opts(state, issue))

  # What the run's task does itself before the run starts: a ticket's run that goes to a host takes its
  # place there (`take_host_place/4`), and such a run, or one after a Conductor's turn, records its start.
  defp own_start(conductor, run_profile, running_attrs) do
    takes_host_place? = run_profile.kind in RunKind.host_kinds() and Map.get(running_attrs, :run_kind) != :pr
    %{takes_host_place: takes_host_place?, records_own_start: takes_host_place? or conductor != nil}
  end

  defp record_own_start(%{records_own_start: false}, _record_started), do: :ok

  defp record_own_start(%{records_own_start: true}, record_started) do
    record_started.(self())
    :ok
  end

  # Only a task watched from before its first step tells why it ended: one no host has a place for ends at once.
  defp wait_until_watched do
    receive do: (:watched -> :ok)
  end

  # The Conductor's turn runs in the run's task before its agent, and the run's `run.started` is
  # recorded once the turn is done, so the turn sits before the run on the timeline. A turn that asked
  # the person a question paused the ticket: the run ends here, before it starts, and the orchestrator
  # reads its normal end as held. A step of Grooming that cannot run now ends it too, to be dispatched
  # later (`wait_for_conductor/4`). A Grooming turn (`SymphonyElixir.Conductor.Grooming`) that left the
  # ticket to its next dispatch, or a turn that moved the ticket to another stage itself, ends the
  # run here too, with an end of its own (`held_exit/2`): no
  # continuation follows it, and a cycle dispatches the ticket again at once, as a first run.
  # `opts` say where the run's workspace is made, which Grooming reads.
  defp conduct_before_run(nil, _issue, start_run, _opts), do: start_run.()

  defp conduct_before_run(plan, issue, start_run, opts) do
    case Conductor.run(plan, issue, opts) do
      :held -> exit(:normal)
      :again -> exit({:shutdown, :groom_again})
      {:wait, why} -> exit({:shutdown, {:conductor_wait, why}})
      :ok -> start_run.()
    end
  end

  # Reserves the run's place on a host for its task, which the run's dispatch then sends it to
  # (`SymphonyElixir.RemoteRuns.Dispatcher.hold/2`), read as the gate read it. A GitHub job, or another
  # ticket, may have taken the last one since the gate's read, and a retry passes no gate: the run ends
  # here, before it starts.
  defp take_host_place(%{takes_host_place: false}, _state, _issue, _run), do: :ok

  defp take_host_place(_own_start, %State{} = state, %Issue{} = issue, %{repo_key: repo_key, run_id: run_id, kind: kind}) do
    ticket = %{repo_key: repo_key, issue_id: issue.id, identifier: issue.identifier}
    opts = [kind: kind, reserve_for: run_id] ++ host_gate_reads(repo_key, state)

    case HostRun.dispatcher().hold(ticket, opts) do
      nil -> :ok
      hold -> exit({:shutdown, {:host_held, hold}})
    end
  end

  # A QA or Code Review run that carried its ticket into Merging meets the `before_merge` junction,
  # and no run may follow it: the Conductor's turn runs on its own (`Conductor.plan_after_run/4`),
  # tracked as every turn outside a dispatch is. The PR watcher moves nothing in Merging while the published
  # state shows a turn on the ticket, so the turn is published here, before the store says that the
  # run ended: the watcher finds the run or the turn at work, never neither.
  defp start_conductor_after_run(%State{} = state, %{issue: %Issue{} = issue, run_profile: %{kind: kind}} = running_entry, :normal) do
    repo_key = running_entry_repo_key(running_entry)

    case Conductor.plan_after_run(issue, kind, repo_key, conductor_opts(state, issue)) do
      nil ->
        state

      plan ->
        context = %{kind: :tree_turn, issue_ids: [issue.id], junction: plan.junction, started_at: DateTime.utc_now()}
        state = start_tracker_task(state, context, fn -> conduct_after_run(plan, issue) end)
        publish_snapshot(state)
        state
    end
  end

  defp start_conductor_after_run(state, _running_entry, _reason), do: state

  # Nothing follows the turn but what it held in Merging, whatever it decided.
  defp conduct_after_run(plan, issue) do
    _left = Conductor.run(plan, issue, [])
    {:ok, :done}
  end

  # What the Conductor plans a turn with: a provider can take its turn when it is not paused and no
  # usage limit holds it (`available?`); when every provider of `runs.conductor` is held at its usage
  # limit, the wait names them all and the earliest reset (`held_line`, TP-1617).
  defp conductor_opts(%State{} = state, %Issue{} = issue) do
    [
      available?: fn profile -> conductor_free?(state, issue, profile) end,
      held_line: fn candidates -> conductor_held_line(state, issue, candidates) end
    ]
  end

  defp conductor_free?(%State{} = state, %Issue{} = issue, profile) do
    not MapSet.member?(state.paused_providers, profile.provider) and
      is_nil(usage_limit_holding(state, issue, profile, false))
  end

  # Nil when a provider of the list is free of a usage limit (a Director's pause keeps it off).
  defp conductor_held_line(%State{} = state, %Issue{} = issue, candidates) do
    holds = Enum.map(candidates, &usage_limit_holding(state, issue, &1, false))

    if Enum.all?(holds) do
      holds |> Enum.uniq_by(&{&1.provider, &1.scope}) |> UsageLimit.all_held_line(state.clock.(), [])
    end
  end

  # Every run started for a ticket is recorded as its `run.started` event, best effort, which the
  # dispatch-loop guard reads (`TicketState.dispatches/1`). A PR run is an operator's explicit
  # dispatch with no Linear ticket behind it.
  defp record_dispatch(_issue, _repo_key, _run_id, _run_profile, %{run_kind: :pr}), do: :ok

  defp record_dispatch(%Issue{id: issue_id, state: issue_state}, repo_key, run_id, %{kind: kind} = run_profile, _running_attrs),
    do:
      record_run_started(repo_key, issue_id, %{
        kind: kind,
        run_id: run_id,
        state: issue_state,
        head: branch_head(issue_id, repo_key),
        model: Map.get(run_profile, :model),
        effort: Map.get(run_profile, :effort)
      })

  # The run's `run.started` event, keyed by its run id. Its number counts the ticket's earlier runs
  # of the same kind; its `model` and `effort` are the run profile's (`RunKind.profile/2`), left out
  # when the profile resolves none and the runtime keeps its own default.
  defp record_run_started(repo_key, issue_id, %{kind: kind, run_id: run_id, state: issue_state, head: head} = run) do
    run_kind = to_string(kind)
    run_number = length(run_events(issue_id, "run.started", &(&1[:run_kind] == run_kind))) + 1

    payload = %{
      run_id: run_id,
      run_kind: run_kind,
      run_number: run_number,
      state: issue_state,
      head: head,
      model: run.model,
      effort: run.effort
    }

    TicketSignals.record_event(repo_key, issue_id, "run.started", payload, phase: issue_state, run_id: run_id)
  end

  # The run's `run.ended` event, keyed by its run id, with how it ended, how long it ran, the tokens
  # it spent, its transcript and the head its workspace held that no remote has (`unpushed_head`),
  # which the next run's `SymphonyElixir.WorkspaceSync` compares. A run a usage limit, an
  # unreachable model API, a CI wait or its ticket's hold stopped records `counted: false`, as its
  # dispatch outcome is dropped.
  # A run the Conductor's turn came before, or that takes a place on a host, records its start after it
  # (`conduct_before_run/4`): one the turn's question held, one no host had a place for, or one stopped
  # before that, never started, and records no end.
  defp record_run_ended(repo_key, issue_id, run_id, %{records_own_start: true} = running_entry, reason) do
    if run_events(issue_id, "run.started", &(&1[:run_id] == run_id)) == [],
      do: :ok,
      else: record_run_ended(repo_key, issue_id, run_id, Map.delete(running_entry, :records_own_start), reason)
  end

  defp record_run_ended(repo_key, issue_id, run_id, running_entry, reason) do
    head = branch_head(issue_id, repo_key)
    started = run_events(issue_id, "run.started", &(&1[:run_id] == run_id)) |> List.first() || %{}

    payload = %{
      run_id: run_id,
      run_kind: started[:run_kind],
      run_number: started[:run_number],
      model: started[:model],
      effort: started[:effort],
      exit: run_exit(reason, repo_key, issue_id, head, running_entry),
      head: head,
      unpushed_head: WorkspaceHead.unpushed_head(Map.get(running_entry, :workspace_path), Map.get(running_entry, :worker_host)),
      duration_ms: run_duration_ms(Map.get(running_entry, :started_at)),
      tokens: Map.get(running_entry, :total_tokens),
      counted: not uncounted_exit?(reason)
    }

    # A failed run says so: the Conductor reads it before the next one starts (`after_run_failed`).
    payload = if payload.exit != @handoff_exit and failure?(reason), do: Map.put(payload, :failed, true), else: payload

    # A run that spent its budget says so, with the limit and the run's totals.
    payload =
      case reason do
        {:budget_exhausted, budget} -> Map.put(payload, :budget_exhausted, budget)
        _other -> payload
      end

    opts = [run_id: run_id, at: DateTime.utc_now()]
    record_run_changed(repo_key, issue_id, run_id, running_entry, opts)

    case run_transcript(issue_id, run_id, running_entry) do
      {:ok, path} -> record_run_ended_with_transcript(repo_key, issue_id, path, payload, opts)
      :none -> record_run_ended_without_transcript(repo_key, issue_id, payload, opts)
    end
  end

  # A run on a host had its runner send its sessions, before its end or, a stopped one, after it.
  defp record_run_ended_without_transcript(repo_key, issue_id, payload, opts) do
    TicketSignals.record_event(repo_key, issue_id, "run.ended", payload, opts)
    SessionTranscripts.attach_after_run_ended(issue_id)
  end

  # What a run that changed code changed, as its `run.changed` event, read from git alone
  # (`WorkspaceHead.changes/3`): the head its workspace held before its first turn, which the agent
  # runner reported (`:start_head`), against the head and the working tree it ended with. A run
  # that changed nothing, one with no start head (a review, a QA pass, an SSH worker's) and a read
  # that fails record none; a failure is logged and never holds up the run's end.
  defp record_run_changed(repo_key, issue_id, run_id, running_entry, opts) do
    case Map.get(running_entry, :start_head) do
      start_head when is_binary(start_head) ->
        case read_run_changes(running_entry, start_head) do
          %{commit_count: 0, file_count: 0} -> :ok
          %{} = changes -> TicketSignals.record_event(repo_key, issue_id, "run.changed", Map.put(changes, :run_id, run_id), opts)
          nil -> Logger.info("Run changes unread from git issue_id=#{issue_id} issue_identifier=#{Map.get(running_entry, :identifier)} run_id=#{run_id} start_head=#{start_head}")
        end

      _no_start_head ->
        :ok
    end
  rescue
    error ->
      Logger.warning("Run changes read failed issue_id=#{issue_id} issue_identifier=#{Map.get(running_entry, :identifier)} run_id=#{run_id}: #{Exception.message(error)}")
      :ok
  end

  defp read_run_changes(running_entry, start_head) do
    reader = Application.get_env(:symphony_elixir, :run_changes_reader, &WorkspaceHead.changes/3)
    reader.(Map.get(running_entry, :workspace_path), Map.get(running_entry, :worker_host), start_head)
  end

  # A local Claude Code run's transcript (`Transcript.locate/4`), else its session's file wherever
  # it ran (`Transcript.find_session/2`): a QA pass runs in a worktree of its own, not the ticket's
  # workspace. A run whose end was already recorded keeps it, so a repeated end ingests nothing a
  # second time.
  defp run_transcript(issue_id, run_id, running_entry) do
    with nil <- Map.get(running_entry, :worker_host),
         true <- claude_run?(running_entry),
         {:ok, path} <- locate_run_transcript(running_entry),
         [] <- run_events(issue_id, "run.ended", &(&1[:run_id] == run_id)) do
      {:ok, path}
    else
      _none -> :none
    end
  end

  # A run that walks its turns reports the agent it started; a Code Review or QA run starts its
  # agent itself and reports none, so its run profile's harness says it.
  defp claude_run?(running_entry) do
    case Map.get(running_entry, :agent_module) do
      SymphonyElixir.ClaudeCode.AppServer -> true
      nil -> match?(%{harness: "claude"}, Map.get(running_entry, :run_profile))
      _other -> false
    end
  end

  defp locate_run_transcript(running_entry) do
    session_id = Map.get(running_entry, :session_id)

    case Transcript.locate(:claude, Map.get(running_entry, :workspace_path), session_id, Map.get(running_entry, :transcript_path)) do
      {:ok, path} -> {:ok, path}
      :none -> Transcript.find_session(:claude, session_id)
    end
  end

  # The transcript is copied and hashed in a task, so a large one never holds up the orchestrator;
  # the event keeps the time the run ended. One larger than an artifact goes in parts. A transcript the
  # store refuses, or a task that can't start, leaves the event without it, and the ticket says why.
  defp record_run_ended_with_transcript(repo_key, issue_id, path, payload, opts) do
    case start_task_supervisor_child(fn -> ingest_run_transcript(repo_key, issue_id, path, payload, opts) end) do
      {:ok, _pid} -> :ok
      {:error, reason} -> record_run_ended_and_why(repo_key, issue_id, reason, payload, opts)
    end
  end

  defp ingest_run_transcript(repo_key, issue_id, path, payload, opts) do
    case keep_run_transcript(path, %{repo_key: repo_key, issue_id: issue_id, kind: "transcript", run_id: payload.run_id}) do
      {:ok, [first | _parts] = ids} ->
        TicketSignals.record_event(repo_key, issue_id, "run.ended", Map.put(payload, :transcript, first), [artifacts: ids] ++ opts)

      {:error, reason} ->
        record_run_ended_and_why(repo_key, issue_id, reason, payload, opts)
    end
  end

  # Only a file under Claude Code's projects folder is read: `Artifacts.ingest/3` looks at where it is before its size.
  defp keep_run_transcript(path, meta) do
    case Artifacts.ingest(path, meta, roots: [Transcript.root(:claude)]) do
      {:ok, %{id: id}} ->
        {:ok, [id]}

      {:error, reason} when reason in [:too_large, :unsupported_mime] ->
        with {:ok, bytes} <- File.read(path), do: LocalSink.ingest_session(meta, bytes, "Agent session #{Path.basename(path, ".jsonl")}")

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp record_run_ended_and_why(repo_key, issue_id, reason, payload, opts) do
    Logger.warning("Recording run.ended without its transcript on issue_id=#{issue_id} run_id=#{payload.run_id}: #{inspect(reason)}")
    TicketSignals.record_event(repo_key, issue_id, "run.ended", payload, opts)
    text = "The agent's session of run #{payload.run_id} could not be kept: #{FailureCause.describe(reason)}."
    TicketSignals.record_event(repo_key, issue_id, "note", %{text: String.slice(text, 0, 2_000)}, run_id: payload.run_id, idempotency: "session_not_kept:#{payload.run_id}")
  end

  defp run_events(issue_id, type, keep?) do
    case RunStore.list_ticket_events(issue_id, types: [type]) do
      events when is_list(events) -> events |> Enum.map(& &1.payload) |> Enum.filter(keep?)
      {:error, _reason} -> []
    end
  end

  defp run_exit({:stopped, state_name}, _repo_key, _issue_id, _head, _running_entry), do: "stopped: its ticket moved to #{state_name}"
  defp run_exit(:held, _repo_key, _issue_id, _head, _running_entry), do: "stopped: its ticket waits on a hold"
  defp run_exit({:host_held, hold}, _repo_key, _issue_id, _head, _running_entry), do: "held: #{HostHold.describe(hold)}"
  defp run_exit({:usage_limited, _info}, _repo_key, _issue_id, _head, _running_entry), do: "usage limit"
  defp run_exit({:model_api_unreachable, _info}, _repo_key, _issue_id, _head, _running_entry), do: "model API unreachable"
  defp run_exit({:workflow_unrenderable, %{error: error}}, _repo_key, _issue_id, _head, _running_entry), do: "held: its repository's WORKFLOW.md can't be rendered (#{error})"
  defp run_exit({:host_restarted, _error}, _repo_key, _issue_id, _head, _running_entry), do: "cut off: its host restarted"
  defp run_exit({:out_of_memory, _error}, _repo_key, _issue_id, _head, _running_entry), do: "cut off: its host ran out of memory for its runs"
  defp run_exit({:symphony_unreachable, _error}, _repo_key, _issue_id, _head, _running_entry), do: "cut off: its host could not reach Symphony"
  defp run_exit({:ci_pending, _info}, _repo_key, _issue_id, _head, _running_entry), do: "waiting for CI"
  defp run_exit({:budget_exhausted, %{limit: limit, tokens: tokens}}, _repo_key, _issue_id, _head, _running_entry), do: TokenBudget.exit_text(tokens.total_tokens, limit)

  defp run_exit({:silent, error}, _repo_key, _issue_id, _head, _running_entry), do: "failed (#{error})"

  defp run_exit(reason, repo_key, issue_id, head, running_entry) do
    cond do
      handed_off?(reason, repo_key, issue_id, head, running_entry) -> @handoff_exit
      reason == :normal -> "ended normally"
      true -> "failed (#{run_end_sentence(running_entry, reason)})"
    end
  end

  # Whether the run ends as a handoff. One that failed does only when it handed the head off itself:
  # a QA pass, a review or a rework that fails before its push runs on a head an earlier run handed off.
  defp handed_off?(_reason, _repo_key, _issue_id, head, _running_entry) when not is_binary(head), do: false

  defp handed_off?(reason, repo_key, issue_id, head, running_entry) do
    case {failure?(reason), Map.get(running_entry, :started_at)} do
      {false, _started_at} -> Handoff.emitted?(repo_key, issue_id, head)
      {true, %DateTime{} = started_at} -> Handoff.emitted_since?(repo_key, issue_id, head, started_at)
      {true, _unknown} -> false
    end
  end

  # Whether a run's end is a failure: not an end it was meant to have, a person's or Symphony's stop,
  # a hold, or a wait Symphony knows the end of (a usage limit, a model API or Linear out of reach,
  # CI still running, a build to come).
  defp failure?(reason) when reason in [:normal, :held], do: false

  defp failure?({known, _details})
       when known in @known_ends,
       do: false

  defp failure?(_reason), do: true

  defp uncounted_exit?({uncounted, _info}) when uncounted in [:usage_limited, :model_api_unreachable, :ci_pending, :workflow_unrenderable, :host_restarted, :out_of_memory, :symphony_unreachable],
    do: true

  defp uncounted_exit?({:host_held, {:start_refused, _host, _why}}), do: true
  defp uncounted_exit?({:host_held, :no_free_slot}), do: true
  defp uncounted_exit?({:host_held, {:last_host_full, _host}}), do: true
  defp uncounted_exit?({:host_held, {held, _host}}) when held in [:kept_for_github, :mac_full, :mac_place_for_github, :host_updating, :host_resizing], do: true
  defp uncounted_exit?({:host_held, {:low_memory, _host, _free, _needed}}), do: true
  defp uncounted_exit?({:host_held, claude}) when claude in [:claude_not_connected, :claude_connection_expired], do: true
  defp uncounted_exit?(:held), do: true
  defp uncounted_exit?(_reason), do: false

  defp run_duration_ms(%DateTime{} = started_at), do: max(DateTime.diff(DateTime.utc_now(), started_at, :millisecond), 0)
  defp run_duration_ms(_started_at), do: nil

  # A run stopped because its ticket left the active states ends here: the stop drops the task's
  # DOWN, which would otherwise record the run's end, so its `run.ended` is recorded now, under the
  # repo key the stop itself uses. A review run records none, as on its DOWN.
  defp record_stopped_run_ended(%State{} = state, %{run_id: run_id, issue: %Issue{id: issue_id}} = running_entry, state_name)
       when is_binary(run_id) and is_binary(issue_id) do
    if pr_run_entry?(running_entry) do
      :ok
    else
      repo_key = running_repo_key(state, running_entry)
      record_run_ended(repo_key, issue_id, run_id, running_entry, {:stopped, state_name})
    end
  end

  defp record_stopped_run_ended(_state, _running_entry, _state_name), do: :ok

  # How the run ended, as its `run.ended` event, which the dispatch-loop guard's hold reason reads
  # (`TicketState.dispatches/1`): its exit and the PR head it left. A run stopped by a usage limit or
  # an unreachable model API counts no attempt, and an epic review waiting for CI is not a loop
  # (`SymphonyElixir.CiWait` bounds that wait), so the event says `counted: false` and the guard
  # drops it.
  defp record_dispatch_outcome(%{run_id: run_id, issue: %Issue{id: issue_id}} = running_entry, reason) when is_binary(run_id) do
    if pr_run_entry?(running_entry),
      do: :ok,
      else: record_run_ended(running_entry_repo_key(running_entry), issue_id, run_id, running_entry, reason)
  end

  defp record_dispatch_outcome(_running_entry, _reason), do: :ok

  defp run_profile_log_fields(%{kind: kind, model: model, effort: effort}) do
    "run_kind=#{kind} model=#{model} effort=#{effort || "default"}"
  end

  # Names the PR comment a review_feedback run answers, so a run started by a stray
  # comment can be traced to it.
  defp trigger_comment_log_fields(%Issue{id: issue_id}, %{kind: :review_feedback}, repo_key) do
    " " <> PrReviewPoller.trigger_comment_log_fields(issue_id, repo_key_opt(repo_key))
  end

  defp trigger_comment_log_fields(_issue, _run_profile, _repo_key), do: ""

  defp state_reconcile_grace_until_ms do
    System.monotonic_time(:millisecond) + @fresh_dispatch_state_grace_ms
  end

  defp revalidate_issue_for_dispatch(%Issue{id: issue_id} = issue, issue_fetcher, terminal_states)
       when is_binary(issue_id) and is_function(issue_fetcher, 1) do
    revalidate_issue_for_dispatch(issue, issue_fetcher, terminal_states, [])
  end

  defp revalidate_issue_for_dispatch(issue, _issue_fetcher, _terminal_states), do: {:ok, issue}

  # A refreshed issue with no repo key takes the dispatch's before its gates are read again: without
  # it its holds would read as none, and a held ticket would dispatch.
  defp revalidate_issue_for_dispatch(%Issue{id: issue_id} = issue, issue_fetcher, terminal_states, opts)
       when is_binary(issue_id) and is_function(issue_fetcher, 1) and is_list(opts) do
    case issue_fetcher.([issue_id]) do
      {:ok, [%Issue{} = refreshed_issue | _]} ->
        refreshed_issue = freeze_issue_repo_key(refreshed_issue, issue_repo_key(refreshed_issue) || Keyword.get(opts, :repo_key) || issue_repo_key(issue))
        judge_revalidated_issue(refreshed_issue, issue, terminal_states, opts)

      {:ok, []} ->
        {:skip, :missing}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp revalidate_issue_for_dispatch(issue, _issue_fetcher, _terminal_states, _opts), do: {:ok, issue}

  defp judge_revalidated_issue(refreshed_issue, issue, terminal_states, opts) do
    if dispatch_revalidated_issue?(refreshed_issue, terminal_states, Keyword.get(opts, :sticky_route?, false)) and
         unmoved_since?(refreshed_issue, issue) do
      {:ok, with_held_text(refreshed_issue, issue)}
    else
      {:skip, refreshed_issue}
    end
  end

  # The issue starts only when its record still holds the phase the candidate was chosen in. The
  # record is the ticket's state: Linear's `updatedAt` is no part of the judgement, since a filed
  # ticket's record no longer takes it and Symphony's own moves change it. The run starts with the
  # record's fields over the text the candidate carries, as dispatch from the record builds it.
  defp unmoved_since?(%Issue{} = recorded, %Issue{} = issue) do
    normalize_issue_state(recorded.state) == normalize_issue_state(issue.state)
  end

  defp dispatch_revalidated_issue?(%Issue{} = issue, terminal_states, true),
    do: active_retry_issue?(issue, terminal_states) and !flow_gated?(issue)

  defp dispatch_revalidated_issue?(%Issue{} = issue, terminal_states, _sticky_route?), do: retry_candidate_issue?(issue, terminal_states)

  defp complete_issue(%State{} = state, issue_id, running_entry) do
    state = delete_persisted_retry(state, issue_id, running_repo_key(state, running_entry))
    state = remember_completed_run(state, issue_id, running_entry)

    %{state | retry_attempts: Map.delete(state.retry_attempts, issue_id)}
  end

  defp schedule_issue_retry(%State{} = state, issue_id, attempt, metadata)
       when is_binary(issue_id) and is_map(metadata) do
    previous_retry = Map.get(state.retry_attempts, issue_id, %{attempt: 0})
    next_attempt = if is_integer(attempt), do: attempt, else: previous_retry.attempt + 1
    delay_ms = max(retry_delay(next_attempt, metadata), RateLimit.remaining_pause_ms())
    old_timer = Map.get(previous_retry, :timer_ref)
    identifier = pick_retry_identifier(issue_id, previous_retry, metadata)
    title = pick_retry_title(state, issue_id, previous_retry, metadata)
    error = pick_retry_error(previous_retry, metadata)
    worker_host = pick_retry_worker_host(previous_retry, metadata)
    workspace_path = pick_retry_workspace_path(previous_retry, metadata)
    reason = metadata[:reason] || Map.get(previous_retry, :reason)
    elapsed_ms = metadata[:elapsed_ms] || Map.get(previous_retry, :elapsed_ms)
    delay_type = retry_delay_type(metadata)
    repo_key = retry_repo_key(state, metadata, previous_retry, issue_id)
    usage_limit_key = if delay_type == :usage_limit, do: metadata[:usage_limit_key]

    if is_reference(old_timer) do
      Process.cancel_timer(old_timer)
    end

    persist_retry(%{
      repo_key: repo_key,
      issue_id: issue_id,
      identifier: identifier,
      title: title,
      attempt: next_attempt,
      due_at: DateTime.add(DateTime.utc_now(), delay_ms, :millisecond),
      error: error,
      worker_host: worker_host,
      workspace_path: workspace_path,
      reason: reason,
      elapsed_ms: elapsed_ms,
      delay_type: delay_type,
      usage_limit_key: usage_limit_key,
      updated_at: DateTime.utc_now()
    })

    retry_token = make_ref()
    timer_ref = Process.send_after(self(), {:retry_issue, issue_id, retry_token}, delay_ms)
    due_at_ms = System.monotonic_time(:millisecond) + delay_ms
    error_suffix = if is_binary(error), do: " error=#{error}", else: ""

    Logger.warning("Retrying issue_id=#{issue_id} issue_identifier=#{identifier} in #{delay_ms}ms (attempt #{next_attempt})#{error_suffix}")

    # A ticket with a retry ahead stays claimed, also one whose run was just stopped, so no poll
    # starts it before the retry is due.
    %{
      state
      | claimed: MapSet.put(state.claimed, issue_id),
        retry_attempts:
          Map.put(state.retry_attempts, issue_id, %{
            attempt: next_attempt,
            timer_ref: timer_ref,
            retry_token: retry_token,
            due_at_ms: due_at_ms,
            identifier: identifier,
            title: title,
            error: error,
            worker_host: worker_host,
            workspace_path: workspace_path,
            reason: reason,
            elapsed_ms: elapsed_ms,
            delay_type: delay_type,
            usage_limit_key: usage_limit_key,
            repo_key: repo_key
          })
    }
  end

  defp pop_retry_attempt_state(%State{} = state, issue_id, retry_token) when is_reference(retry_token) do
    case Map.get(state.retry_attempts, issue_id) do
      %{attempt: attempt, retry_token: ^retry_token} = retry_entry ->
        metadata = %{
          identifier: Map.get(retry_entry, :identifier),
          title: Map.get(retry_entry, :title),
          error: Map.get(retry_entry, :error),
          worker_host: Map.get(retry_entry, :worker_host),
          workspace_path: Map.get(retry_entry, :workspace_path),
          reason: Map.get(retry_entry, :reason),
          elapsed_ms: Map.get(retry_entry, :elapsed_ms),
          continuation: Map.get(retry_entry, :delay_type) == :continuation,
          repo_key: Map.get(retry_entry, :repo_key)
        }

        state = delete_persisted_retry(state, issue_id, retry_repo_key(state, retry_entry, %{}, issue_id))
        {:ok, attempt, metadata, %{state | retry_attempts: Map.delete(state.retry_attempts, issue_id)}}

      _ ->
        :missing
    end
  end

  # The issue's record is read again in a task; its claim stays held until the answer is handled, so
  # no poll dispatches it meanwhile.
  defp handle_retry_issue(%State{} = state, issue_id, attempt, metadata) do
    context = %{kind: :retry_refresh, issue_ids: [issue_id], attempt: attempt, metadata: metadata}
    {:noreply, start_tracker_task(state, context, fn -> recorded_issues_by_ids([issue_id]) end)}
  end

  defp handle_retry_refresh_result(%State{} = state, issue_id, attempt, metadata, {:ok, issues}) do
    issues
    |> find_issue_by_id(issue_id)
    |> handle_retry_issue_lookup(state, issue_id, attempt, metadata)
  end

  defp handle_retry_refresh_result(%State{} = state, issue_id, attempt, metadata, {:error, reason}),
    do: retry_issue_refresh_failed(state, issue_id, attempt, metadata, reason)

  defp retry_issue_refresh_failed(%State{} = state, issue_id, attempt, metadata, reason) do
    Logger.warning("Retry issue refresh failed for issue_id=#{issue_id} issue_identifier=#{metadata[:identifier] || issue_id}: #{inspect(reason)}")

    {:noreply,
     schedule_issue_retry(
       state,
       issue_id,
       retry_attempt_after_refresh_failure(attempt, reason),
       metadata
       |> Map.merge(%{error: ErrorSentence.describe_failure("Symphony could not read the ticket from Linear before its retry.", reason)})
       |> linear_wait_metadata(reason)
     )}
  end

  # A Linear rate limit or a dropped connection is not the issue's fault; keep its
  # attempt where it was and let schedule_issue_retry/4 wait for Linear.
  defp retry_attempt_after_refresh_failure(attempt, reason) do
    if TransientRetry.transient?(reason), do: retry_attempt(attempt), else: retry_attempt(attempt) + 1
  end

  defp handle_retry_issue_sync_for_test(%State{} = state, issue_id, attempt, metadata, issue_fetcher)
       when is_function(issue_fetcher, 1) do
    case issue_fetcher.([issue_id]) do
      {:ok, issues} ->
        # The fetcher stands for the read of the ticket's record, which dispatch reads again.
        Enum.each(issues, &file_candidate_for_test(&1, state))

        issues
        |> find_issue_by_id(issue_id)
        |> handle_retry_issue_lookup_sync_for_test(state, issue_id, attempt, metadata)

      {:error, reason} ->
        retry_issue_refresh_failed(state, issue_id, attempt, metadata, reason)
    end
  end

  defp handle_retry_issue_lookup_sync_for_test(%Issue{} = issue, state, issue_id, attempt, metadata) do
    terminal_states = terminal_state_set()
    # As `handle_retry_issue_lookup/5`: the repo key first, so the hold read is its repository's.
    issue = freeze_issue_repo_key(issue, issue_repo_key(issue) || retry_repo_key(state, metadata, %{}, issue_id))

    if active_retry_issue?(issue, terminal_states) do
      {:noreply, handle_active_retry_after_readiness(state, issue, attempt, metadata)}
    else
      handle_retry_issue_lookup(issue, state, issue_id, attempt, metadata)
    end
  end

  defp handle_retry_issue_lookup_sync_for_test(nil, state, issue_id, attempt, metadata) do
    handle_retry_issue_lookup(nil, state, issue_id, attempt, metadata)
  end

  defp handle_retry_issue_lookup(%Issue{} = issue, state, issue_id, attempt, metadata) do
    terminal_states = terminal_state_set()
    # A refetched issue carries no repo key; without the retry's, its repo's settings (the phase
    # state names, the reviewer) would not be read.
    issue = freeze_issue_repo_key(issue, issue_repo_key(issue) || retry_repo_key(state, metadata, %{}, issue_id))

    cond do
      terminal_issue_state?(issue.state, terminal_states) ->
        Logger.info("Issue state is terminal: issue_id=#{issue_id} issue_identifier=#{issue.identifier} state=#{issue.state}; removing associated workspace")

        state = maybe_emit_issue_completed(state, issue)

        issue
        |> terminal_workspace_context(retry_repo_key(state, metadata, %{}, issue_id))
        |> cleanup_issue_workspace(metadata[:worker_host])

        {:noreply, state |> forget_completed_issue(issue_id) |> release_issue_claim(issue_id)}

      not issue_routable_to_worker?(issue) ->
        Logger.info("Dropping retry of #{issue_context(issue)}: not assigned to this Symphony's worker; releasing its claim")
        {:noreply, %{state | watching: Map.delete(state.watching, issue_id)} |> release_issue_claim(issue_id)}

      active_retry_issue?(issue, terminal_states) ->
        issue = freeze_issue_repo_key(issue, retry_repo_key(state, metadata, %{}, issue_id))
        handle_quality_gated_active_retry(state, issue, attempt, metadata)

      true ->
        Logger.debug("Issue left active states, removing claim issue_id=#{issue_id} issue_identifier=#{issue.identifier}")

        state =
          if watching_issue_state?(issue.state, active_state_set(), terminal_states) do
            put_watching_issue(state, issue)
          else
            %{state | watching: Map.delete(state.watching, issue_id)}
          end

        {:noreply, release_issue_claim(state, issue_id)}
    end
  end

  defp handle_retry_issue_lookup(nil, state, issue_id, _attempt, _metadata) do
    Logger.debug("Issue no longer visible, removing claim issue_id=#{issue_id}")
    {:noreply, state |> forget_completed_issue(issue_id) |> release_issue_claim(issue_id)}
  end

  # The question that pauses the ticket, asked through the one writer (`SymphonyElixir.Questions`).
  # One that can't be asked pauses it on a reason the Director releases with Unblock instead, named by
  # `condition` and worded as `text`.
  defp pause_on_question(repo_key, %Issue{id: issue_id} = issue, request, condition, text) do
    with {:error, reason} <- Questions.ask({:ticket, repo_key, issue_id}, request) do
      Logger.warning("Failed to ask the question for #{issue_context(issue)}: #{inspect(reason)}")
      Pauses.set({:ticket, repo_key, issue_id}, released_by_unblock(condition, text))
    end
  end

  # A reason the Director releases with Unblock: what the ticket waits on, named by `condition`, in
  # `text`'s words.
  defp released_by_unblock(condition, text) do
    %{kind: :environment, waits_on: %{condition: condition}, text: String.slice(text, 0, 300), releasable: true}
  end

  # The removal runs the repo's before_remove hook and git under the repo's fetch lock, which
  # can take minutes, so it is queued with WorkspaceCleanup and the orchestrator moves on. A run
  # of the same issue waits for it before it creates the workspace again.
  # `WorkspaceRemoval` decides it (only the ticket's end reaches here) and records it on the ticket,
  # so a later rebuild of its workspace names why the folder is gone (`WorkspaceRebuild`).
  defp cleanup_issue_workspace(%{identifier: identifier} = issue, worker_host) when is_binary(identifier) do
    _ = WorkspaceRemoval.remove(issue, worker_host, Map.get(issue, :remove_reason))
    :ok
  end

  defp cleanup_issue_workspace(_identifier, _worker_host), do: :ok

  # Symphony's pause and the issue's repository's are checked before the quality gate and readiness
  # tasks, so a pause is reported whatever else is in flight.
  defp handle_quality_gated_active_retry(%State{} = state, %Issue{} = issue, attempt, metadata) do
    held = pause_held_retry(state, issue, attempt, metadata)
    {:noreply, held || start_quality_gate_or_dispatch([issue], state, {:active_retry, issue, attempt, metadata})}
  end

  defp check_tracker_workflow_states do
    settings = Config.settings!()

    case Config.repos() do
      {:ok, repos} ->
        teams = StateProvisioning.configured_teams(settings, repos)
        # The machine-owned states and labels are created before the checks that read them, so a
        # state a later feature needs exists by the time that feature looks for it.
        StateProvisioning.provision(settings, teams)
        SubIssueWait.check_tracker_state(settings, teams)

      {:error, reason} ->
        Logger.warning("Skipping the waiting-on-sub-issues state check; failed to load repositories: #{inspect(reason)}")
    end

    RetiredStates.report()
  end

  # The startup cleanup's tickets come from Symphony's records, never from Linear: the ones in the
  # active states are tracked, the ones in the terminal states have their workspaces removed.
  defp startup_record_issues do
    with {:ok, repos} <- Config.repos() do
      Enum.reduce_while(repos, {:ok, []}, &add_startup_record_issues/2)
    end
  end

  defp add_startup_record_issues(%{name: repo_key}, {:ok, acc}) do
    case RunStore.list_ticket_states(repo_key) do
      records when is_list(records) ->
        filed = Enum.filter(records, &is_nil(Map.get(&1, :removed_at)))
        {:cont, {:ok, acc ++ Candidates.issues_from_records(filed)}}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  defp startup_issues_in({:ok, issues}, states) do
    wanted = MapSet.new(states, &normalize_issue_state/1)
    {:ok, Enum.filter(issues, &(is_binary(&1.state) and MapSet.member?(wanted, normalize_issue_state(&1.state))))}
  end

  defp startup_issues_in({:error, _reason} = error, _states), do: error

  defp log_startup_terminal_workspace_cleanup_result({:ok, _issues}), do: :ok

  defp log_startup_terminal_workspace_cleanup_result({:error, reason}) do
    Logger.warning("Skipping startup terminal workspace cleanup; failed to read the terminal tickets' records: #{inspect(reason)}")
  end

  defp run_terminal_workspace_cleanup(repo_key, {:ok, issues}) do
    issues
    |> Enum.each(fn
      %Issue{} = issue ->
        issue
        |> terminal_workspace_context(repo_key)
        |> cleanup_issue_workspace(nil)

      _ ->
        :ok
    end)
  end

  defp run_terminal_workspace_cleanup(_repo_key, {:error, _reason}), do: :ok

  defp start_startup_workspace_lifecycle_task(repo_keys, now_ms) when is_list(repo_keys) do
    start_async_task(fn ->
      check_tracker_workflow_states()
      tracker_settings = Config.settings!().tracker
      record_issues = startup_record_issues()
      candidate_issues_result = startup_issues_in(record_issues, StateMachine.tracker_active_states(tracker_settings))
      terminal_issues_result = startup_issues_in(record_issues, tracker_settings.terminal_states)

      tracked_issue_identifiers_result =
        startup_tracked_issue_identifiers(candidate_issues_result, terminal_issues_result)

      log_startup_terminal_workspace_cleanup_result(terminal_issues_result)

      repo_results =
        Enum.map(repo_keys, fn repo_key ->
          run_terminal_workspace_cleanup(repo_key, terminal_issues_result)

          {repo_key,
           %{
             orphan_sweep_result: startup_orphan_sweep_result(repo_key, tracked_issue_identifiers_result),
             age_gc_scan: Workspace.scan_stale_workspaces(repo_key, DateTime.utc_now())
           }}
        end)

      {:startup_workspace_lifecycle_result,
       %{
         now_ms: now_ms,
         repo_results: repo_results,
         quota: workspace_quota_status_from_config()
       }}
    end)
  end

  defp apply_startup_workspace_lifecycle_result(%State{} = state, %{
         now_ms: now_ms,
         repo_results: repo_results,
         quota: quota
       }) do
    state
    |> apply_startup_orphan_sweep_results(repo_results)
    |> apply_startup_workspace_age_gc_scans(repo_results, now_ms)
    |> Map.put(:workspace_lifecycle_last_check_at_ms, now_ms)
    |> apply_workspace_quota_result(quota)
  end

  defp apply_startup_workspace_lifecycle_result(%State{} = state, result) do
    Logger.warning("Ignoring invalid startup workspace lifecycle result: #{inspect(result)}")
    state
  end

  defp startup_orphan_sweep_result(repo_key, tracked_issue_identifiers_result) do
    with {:ok, tracked_identifiers} <-
           startup_tracked_workspace_identifiers(repo_key, tracked_issue_identifiers_result) do
      case Workspace.sweep_orphan_workspaces(repo_key, tracked_identifiers) do
        {:ok, actions} -> {:ok, actions}
        {:error, reason} -> {:workspace_error, reason}
      end
    end
  end

  defp apply_startup_orphan_sweep_results(%State{} = state, repo_results) when is_list(repo_results) do
    Enum.reduce(repo_results, state, fn
      {_repo_key, %{orphan_sweep_result: orphan_sweep_result}}, acc ->
        apply_startup_orphan_sweep_result(acc, orphan_sweep_result)

      result, acc ->
        Logger.warning("Ignoring invalid startup repo lifecycle result: #{inspect(result)}")
        acc
    end)
  end

  defp apply_startup_orphan_sweep_result(%State{} = state, {:ok, actions}) do
    log_workspace_lifecycle_summary("startup orphan sweep", actions)
    state
  end

  defp apply_startup_orphan_sweep_result(%State{} = state, {:workspace_error, reason}) do
    Logger.warning("Skipping startup orphan workspace sweep; failed to scan workspace root: #{inspect(reason)}")
    state
  end

  defp apply_startup_orphan_sweep_result(%State{} = state, {:error, reason}) do
    Logger.warning("Skipping startup orphan workspace sweep; failed to fetch tracked issue identifiers: #{inspect(reason)}")
    state
  end

  defp apply_startup_orphan_sweep_result(%State{} = state, result) do
    Logger.warning("Ignoring invalid startup orphan sweep result: #{inspect(result)}")
    state
  end

  # The scan ran in the async startup task; only the cheap protected-identifier
  # filter and the bounded deletes run here, against the current active set, so
  # workspaces that became active during startup are never reclaimed.
  defp apply_startup_workspace_age_gc_scans(%State{} = state, repo_results, now_ms) when is_list(repo_results) do
    Enum.reduce(repo_results, state, fn
      {repo_key, %{age_gc_scan: age_gc_scan}}, acc ->
        apply_startup_workspace_age_gc_scan(acc, repo_key, age_gc_scan, now_ms)

      result, acc ->
        Logger.warning("Ignoring invalid startup repo age GC result: #{inspect(result)}")
        acc
    end)
  end

  defp apply_startup_workspace_age_gc_scan(%State{} = state, repo_key, {:ok, stale_entries}, now_ms) do
    actions = Workspace.delete_stale_workspaces(stale_entries, active_workspace_identifiers_for_repo(state, repo_key))
    apply_workspace_age_gc_result(state, {:ran, {:ok, actions}}, now_ms)
  end

  defp apply_startup_workspace_age_gc_scan(%State{} = state, _repo_key, {:error, reason}, now_ms) do
    apply_workspace_age_gc_result(state, {:ran, {:error, reason}}, now_ms)
  end

  defp apply_startup_workspace_age_gc_scan(%State{} = state, _repo_key, other, now_ms) do
    apply_workspace_age_gc_result(state, {:ran, other}, now_ms)
  end

  defp startup_tracked_issue_identifiers({:ok, candidate_issues}, {:ok, terminal_issues}) do
    {:ok, issue_identifiers(candidate_issues ++ terminal_issues)}
  end

  defp startup_tracked_issue_identifiers({:error, reason}, _terminal_issues_result), do: {:error, reason}
  defp startup_tracked_issue_identifiers(_candidate_issues_result, {:error, reason}), do: {:error, reason}

  defp startup_tracked_workspace_identifiers(repo_key, {:ok, tracked_issue_identifiers}) do
    with run_identifiers when is_list(run_identifiers) <- RunStore.list_run_identifiers(repo_key),
         retries when is_list(retries) <- RunStore.list_retries(repo_key) do
      identifiers =
        tracked_issue_identifiers ++ run_identifiers ++ retry_identifiers(retries)

      {:ok, identifiers}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp startup_tracked_workspace_identifiers(_repo_key, {:error, reason}), do: {:error, reason}

  defp workspace_age_gc_due?(%State{} = state, now_ms) do
    lifecycle = Config.settings!().workspace.lifecycle

    lifecycle.age_gc_enabled == true and
      (is_nil(state.workspace_lifecycle_last_check_at_ms) or
         now_ms - state.workspace_lifecycle_last_check_at_ms >= lifecycle.gc_interval_ms)
  end

  defp workspace_age_gc_result(repo_keys, active_identifiers_by_repo) when is_list(repo_keys) do
    action_chunks =
      Enum.reduce(repo_keys, [], fn repo_key, action_chunks ->
        active_identifiers = Map.get(active_identifiers_by_repo, repo_key, [])

        case Workspace.reclaim_stale_workspaces(repo_key, active_identifiers) do
          {:ok, repo_actions} ->
            [repo_actions | action_chunks]

          {:error, reason} ->
            Logger.warning("Skipping workspace age GC for repo_key=#{repo_key}; failed to scan workspace root: #{inspect(reason)}")
            action_chunks
        end
      end)

    {:ok, action_chunks |> Enum.reverse() |> List.flatten()}
  end

  defp apply_workspace_age_gc_result(%State{} = state, :skipped, _now_ms), do: state

  defp apply_workspace_age_gc_result(%State{} = state, {:ran, {:ok, actions}}, now_ms) do
    log_workspace_lifecycle_summary("age GC", actions)
    WorkspaceRebuild.record_reclaims(actions)
    %{state | workspace_lifecycle_last_check_at_ms: now_ms}
  end

  defp apply_workspace_age_gc_result(%State{} = state, {:ran, {:error, reason}}, now_ms) do
    Logger.warning("Skipping workspace age GC; failed to scan workspace root: #{inspect(reason)}")
    %{state | workspace_lifecycle_last_check_at_ms: now_ms}
  end

  defp apply_workspace_age_gc_result(%State{} = state, result, _now_ms) do
    Logger.warning("Ignoring invalid workspace age GC result: #{inspect(result)}")
    state
  end

  defp log_workspace_lifecycle_summary(_label, []), do: :ok

  defp log_workspace_lifecycle_summary(label, actions) when is_list(actions) do
    counts =
      actions
      |> Enum.map(&Map.get(&1, :action, :unknown))
      |> Enum.frequencies()

    Logger.warning("Workspace #{label} completed count=#{length(actions)} actions=#{inspect(counts)}")
  end

  defp active_workspace_identifiers_for_repo(%State{} = state, repo_key) do
    state
    |> active_workspace_identifiers_by_repo()
    |> Map.get(repo_key, [])
  end

  # The workspaces the age GC never reclaims: a running ticket's, a ticket's whose retry is due,
  # and a watched ticket's whose PR is open (its review, QA or landing run is still to come).
  defp active_workspace_identifiers_by_repo(%State{} = state) do
    running = state.running |> Map.values() |> Enum.map(&{&1, running_workspace_identifiers(&1)})
    retrying = state.retry_attempts |> Map.values() |> Enum.map(&{&1, retry_identifiers([&1])})

    watching =
      for {_id, %{pull_request_url: url} = entry} <- state.watching, is_binary(url) do
        {entry, retry_identifiers([entry])}
      end

    Enum.reduce(running ++ retrying ++ watching, %{}, fn {entry, identifiers}, acc ->
      repo_key = Map.get(entry, :repo_key) || state.repo_key
      Map.update(acc, repo_key, identifiers, &(identifiers ++ &1))
    end)
  end

  # Workspaces other running or retrying issues in the same repo own, a retry whose issue is being
  # read again included. The dispatched agent must not detach their worktrees to take over a shared
  # PR branch (see `Workspace.create_for_issue/4`).
  defp sibling_active_workspace_identifiers(%State{} = state, issue_id, repo_key) do
    running =
      state.running
      |> Enum.reject(fn {running_id, _entry} -> running_id == issue_id end)
      |> Enum.filter(fn {_id, entry} -> (Map.get(entry, :repo_key) || state.repo_key) == repo_key end)
      |> Enum.flat_map(fn {_id, entry} -> running_workspace_identifiers(entry) end)

    refreshing =
      for {_ref, %{kind: :retry_refresh, issue_ids: [retry_id], metadata: metadata}} <- state.tracker_tasks,
          do: {retry_id, metadata}

    retrying =
      state.retry_attempts
      |> Enum.concat(refreshing)
      |> Enum.reject(fn {retry_id, _retry} -> retry_id == issue_id end)
      |> Enum.filter(fn {_id, retry} -> (Map.get(retry, :repo_key) || state.repo_key) == repo_key end)
      |> Enum.map(fn {_id, retry} -> retry end)
      |> retry_identifiers()

    Enum.uniq(running ++ retrying)
  end

  defp running_workspace_identifiers(running_entry) do
    [
      Map.get(running_entry, :identifier),
      running_entry |> Map.get(:issue) |> issue_identifier(),
      running_entry |> Map.get(:workspace_path) |> workspace_identifier_from_path()
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp issue_identifiers(issues) when is_list(issues) do
    Enum.flat_map(issues, fn
      %Issue{identifier: identifier} when is_binary(identifier) -> [identifier]
      %{identifier: identifier} when is_binary(identifier) -> [identifier]
      _ -> []
    end)
  end

  defp retry_identifiers(retries) when is_list(retries) do
    Enum.flat_map(retries, fn retry ->
      [
        Map.get(retry, :identifier),
        retry |> Map.get(:workspace_path) |> workspace_identifier_from_path()
      ]
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp workspace_identifier_from_path(path) when is_binary(path), do: Path.basename(path)
  defp workspace_identifier_from_path(_path), do: nil

  defp notify_dashboard do
    StatusDashboard.notify_update()
  end

  defp notify_transcript(repo_key, issue_id, event) when is_binary(repo_key) and is_binary(issue_id) do
    ObservabilityPubSub.broadcast_transcript_event(repo_key, issue_id, event)
  end

  defp notify_transcript(_repo_key, _issue_id, _event), do: :ok

  # The audit writes go to AuditLog.Writer: done here, they held up every update (and the state
  # API) for as long as the audit log's lock and the disk took.
  defp audit_agent_update(running_entry, update, token_delta) do
    AuditLog.Writer.record_agent_update(running_entry, update, token_delta)
  end

  defp maybe_emit_pr_opened(previous_entry, updated_entry) when is_map(updated_entry) do
    pr_url = URLUtils.pull_request_url(updated_entry)

    if is_nil(URLUtils.pull_request_url(previous_entry)) and is_binary(pr_url) do
      AuditLog.Writer.record_pr_opened(updated_entry, pr_url)
      emit_running_event(:pr_opened, updated_entry)
    end
  end

  defp maybe_emit_issue_completed(state, issue, source \\ %{})

  defp maybe_emit_issue_completed(%State{} = state, %Issue{state: issue_state} = issue, source) do
    if done_state?(issue_state) do
      attrs = completion_attrs(issue)
      maybe_emit_lifecycle_event(state, :issue_completed, issue, source, close_watch: true, attrs: attrs)
    else
      state
    end
  end

  defp maybe_emit_issue_completed(state, _issue, _source), do: state

  # The plan the ticket belongs to, kept on its run record for `/api/v1/shipped` after the plan
  # leaves the Initiatives (7 days after it is done).
  defp completion_attrs(%Issue{id: issue_id}), do: put_present(%{}, :initiative, Initiatives.parent_of(issue_id))

  defp maybe_emit_lifecycle_event(%State{} = state, event, %Issue{id: issue_id} = issue, source, opts)
       when is_binary(issue_id) do
    marker = lifecycle_notification_marker(event)
    metadata = lifecycle_metadata(state, issue_id, source)

    if lifecycle_event_notified?(metadata, marker) do
      state
    else
      Notifications.emit_issue_event(event, issue, lifecycle_notification_attrs(state, metadata))

      state
      |> mark_lifecycle_event_notified(issue_id, metadata, marker, issue.state, opts)
      |> maybe_record_shipped(event, issue, metadata)
    end
  end

  # Today's shipped tickets for `/api/v1/state`; entries from an earlier local day are dropped.
  defp maybe_record_shipped(%State{} = state, :issue_completed, %Issue{id: issue_id} = issue, metadata) do
    now = DateTime.utc_now()

    entry = %{
      issue_id: issue_id,
      identifier: issue.identifier,
      title: issue.title,
      repo_key: issue.repo_key || Map.get(metadata, :repo_key),
      completed_at: now
    }

    %{state | shipped: ShippedToday.record(state.shipped, entry, now)}
  end

  defp lifecycle_notification_marker(:issue_completed), do: :issue_completed_notified_at

  defp lifecycle_event_notified?(metadata, marker) when is_map(metadata), do: present_value?(Map.get(metadata, marker))

  defp lifecycle_metadata(%State{} = state, issue_id, source) do
    state.completed_run_metadata
    |> Map.get(issue_id, %{})
    |> Map.merge(lifecycle_source_metadata(source))
    |> maybe_merge_lifecycle_run_store_metadata(issue_id)
    |> Map.put_new(:repo_key, state.repo_key)
  end

  defp maybe_merge_lifecycle_run_store_metadata(%{run_id: run_id} = metadata, _issue_id) when is_binary(run_id), do: metadata

  defp maybe_merge_lifecycle_run_store_metadata(metadata, issue_id) do
    issue_id
    |> lifecycle_run_store_metadata()
    |> Map.merge(metadata)
  end

  @watchable_run_statuses ["success", "stopped"]

  defp lifecycle_run_store_metadata(issue_id) when is_binary(issue_id) do
    case RunStore.list_all_runs(500) do
      runs when is_list(runs) ->
        runs
        |> Enum.find(&(Map.get(&1, :issue_id) == issue_id and Map.get(&1, :status) in @watchable_run_statuses))
        |> lifecycle_source_metadata()

      _ ->
        %{}
    end
  end

  defp lifecycle_source_metadata(source) when is_map(source) do
    %{}
    |> put_present(:repo_key, Map.get(source, :repo_key))
    |> put_present(:run_id, Map.get(source, :run_id))
    |> put_present(:session_id, Map.get(source, :session_id))
    |> put_present(:pull_request_url, URLUtils.pull_request_url(source))
    |> put_present(:issue_completed_notified_at, Map.get(source, :issue_completed_notified_at))
    |> put_present(:watch_closed_at, Map.get(source, :watch_closed_at))
    |> put_present(:tokens, lifecycle_tokens(source))
  end

  defp lifecycle_source_metadata(_source), do: %{}

  defp lifecycle_tokens(%{tokens: tokens}) when is_map(tokens), do: tokens

  defp lifecycle_tokens(source) when is_map(source) do
    if Map.has_key?(source, :codex_total_tokens), do: run_tokens(source)
  end

  defp lifecycle_notification_attrs(%State{} = state, metadata) when is_map(metadata) do
    %{}
    |> put_present(:repo_key, Map.get(metadata, :repo_key) || state.repo_key)
    |> put_present(:run_id, Map.get(metadata, :run_id))
    |> put_present(:session_id, Map.get(metadata, :session_id))
    |> put_present(:pr_url, URLUtils.pull_request_url(metadata))
    |> put_present(:tokens, Map.get(metadata, :tokens))
  end

  defp mark_lifecycle_event_notified(%State{} = state, issue_id, metadata, marker, issue_state, opts) do
    now = DateTime.utc_now()

    attrs =
      %{
        marker => now,
        last_observed_state: issue_state,
        updated_at: now
      }
      |> maybe_put_watch_closed_at(now, Keyword.get(opts, :close_watch, false))
      |> Map.merge(Keyword.get(opts, :attrs, %{}))

    persist_lifecycle_event_marker(state, metadata, attrs)
    update_completed_run_metadata(state, issue_id, attrs, Keyword.get(opts, :close_watch, false))
  end

  defp maybe_put_watch_closed_at(attrs, now, true), do: Map.put(attrs, :watch_closed_at, now)
  defp maybe_put_watch_closed_at(attrs, _now, _close_watch?), do: attrs

  defp persist_lifecycle_event_marker(%State{} = state, metadata, attrs) when is_map(metadata) do
    repo_key = Map.get(metadata, :repo_key) || state.repo_key
    run_id = Map.get(metadata, :run_id)

    if is_binary(repo_key) and is_binary(run_id) do
      repo_key
      |> RunStore.update_run(run_id, attrs)
      |> ignore_missing_run()
      |> log_run_store_error("persist lifecycle notification marker")
    end
  end

  defp update_completed_run_metadata(%State{} = state, issue_id, attrs, _close_watch?) do
    if Map.has_key?(state.completed_run_metadata, issue_id) do
      %{state | completed_run_metadata: Map.update!(state.completed_run_metadata, issue_id, &Map.merge(&1, attrs))}
    else
      state
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, _key, ""), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp emit_run_failed(running_entry, reason, next_attempt) when is_map(running_entry) do
    emit_running_event(:run_failed, running_entry, %{
      reason: reason,
      attempt: next_attempt,
      metadata: %{source: "orchestrator"}
    })
  end

  defp emit_run_stuck(running_entry, elapsed_ms, next_attempt) when is_map(running_entry) do
    emit_running_event(:run_stuck, running_entry, %{
      reason: "stuck",
      attempt: next_attempt,
      metadata: %{source: "orchestrator", reason: "stuck", elapsed_ms: elapsed_ms}
    })
  end

  defp maybe_emit_daily_budget_exceeded(
         %State{} = state_after_tokens,
         %State{} = state_before_tokens,
         issue_id,
         running_entry
       ) do
    daily_budget_just_logged? =
      state_before_tokens.budget_daily_paused_logged != true and
        state_after_tokens.budget_daily_paused_logged == true

    if daily_budget_just_logged? do
      limit = Config.settings!().execution.max_tokens_per_day

      emit_running_event(:budget_exceeded, running_entry, %{
        reason: "Symphony spent its daily token budget: #{TokenBudget.compact(state_after_tokens.budget_daily_used)} tokens of a #{TokenBudget.compact(limit)} limit.",
        issue_id: issue_id,
        tokens: %{total_tokens: state_after_tokens.budget_daily_used},
        metadata: %{source: "orchestrator", scope: "day", limit: limit}
      })
    end

    state_after_tokens
  end

  defp maybe_emit_daily_budget_exceeded(state, _state_before_tokens, _issue_id, _running_entry), do: state

  defp emit_budget_exceeded(running_entry, attrs) when is_map(running_entry) and is_map(attrs) do
    attrs = Map.merge(%{metadata: %{source: "orchestrator", scope: "issue"}}, attrs)
    emit_running_event(:budget_exceeded, running_entry, attrs)
  end

  defp emit_running_event(event, running_entry, attrs \\ %{}) when is_map(running_entry) and is_map(attrs) do
    issue = Map.get(running_entry, :issue)

    attrs =
      attrs
      |> Map.put_new(:run_id, Map.get(running_entry, :run_id))
      |> Map.put_new(:repo_key, Map.get(running_entry, :repo_key))
      |> Map.put_new(:session_id, Map.get(running_entry, :session_id))
      |> Map.put_new(:pr_url, running_entry_pr_url(running_entry))
      |> Map.put_new(:tokens, run_tokens(running_entry))

    Notifications.emit_issue_event(event, issue, attrs)
  end

  defp done_state?(state_name) when is_binary(state_name), do: normalize_issue_state(state_name) == "done"
  defp done_state?(_state_name), do: false

  # A continuation is marked for the length of its dispatch, so it starts on its run kind's
  # own choice where a new run would take a fallback.
  defp dispatch_retry(state, issue, attempt, %{continuation: true} = metadata) do
    state = dispatch_issue(%{state | continuation_dispatch: issue.id}, issue, attempt, metadata[:worker_host])
    %{state | continuation_dispatch: nil}
  end

  defp dispatch_retry(state, issue, attempt, metadata), do: dispatch_issue(state, issue, attempt, metadata[:worker_host])

  defp handle_active_retry_after_readiness(state, issue, attempt, metadata) do
    cond do
      held = held_retry(state, issue, attempt, metadata) ->
        held

      workspace_quota_paused?(state) ->
        state = log_workspace_quota_pause(state)

        schedule_issue_retry(
          state,
          issue.id,
          attempt,
          Map.merge(metadata, %{
            identifier: issue.identifier,
            title: issue.title,
            error: workspace_quota_error(state)
          })
        )

      agent_left_running?(issue) ->
        schedule_issue_retry(
          state,
          issue.id,
          attempt,
          Map.merge(metadata, %{
            identifier: issue.identifier,
            title: issue.title,
            error: "An agent from a previous Symphony may still be running in the workspace."
          })
        )

      active_retry_issue?(issue, terminal_state_set()) and
        dispatch_slots_available?(issue, state) and
          worker_slots_available?(state, metadata[:worker_host]) ->
        retry_or_take_turn(state, issue, attempt, metadata)

      true ->
        Logger.debug("No available slots for retrying #{issue_context(issue)}; waiting for a slot")
        wait_for_slot(state, issue, attempt, metadata, "no available orchestrator slots")
    end
  end

  # A retry whose ticket holds a slot, or runs through its ancestor's, starts its run at once. One that
  # needs a free slot takes it only when no candidate of the last cycle is ahead of it in the queue
  # and could take it too; else it waits for a slot with its attempt and asks for a cycle, whose pass
  # gives the slot to the first ticket in queue order that can start (TP-1660).
  #
  # A retry that would start on a provider whose fresh read it needs first (`usage_read_gate/2`)
  # waits for a slot the same way, with its attempt, and asks for the read: the cycle the answer asks
  # for gives it to the dispatch walk, which starts it or holds it at the reserve. A continuation goes
  # out without the read, since a reserve hold lets it through.
  defp retry_or_take_turn(%State{} = state, %Issue{} = issue, attempt, metadata) do
    cond do
      behind_in_queue?(state, issue) ->
        state |> wait_for_slot(issue, attempt, metadata, @queue_turn_reason) |> request_cycle()

      provider = retry_usage_read_gate(state, issue, metadata) ->
        state |> ask_usage_read(provider) |> wait_for_slot(issue, attempt, metadata, usage_read_reason(provider))

      true ->
        dispatch_retry(state, issue, attempt, metadata)
    end
  end

  defp retry_usage_read_gate(_state, _issue, %{continuation: true}), do: nil
  defp retry_usage_read_gate(%State{} = state, %Issue{} = issue, _metadata), do: usage_read_gate(state, issue)

  defp behind_in_queue?(%State{} = state, %Issue{id: issue_id} = issue) do
    others = for %Issue{id: id} = other <- state.dispatch_candidates || [], id != issue_id, do: other

    slot_cost(state, issue_id) == 1 and
      [issue | others]
      |> order_for_dispatch()
      |> Enum.take_while(&(&1.id != issue_id))
      |> Enum.any?(&(not Map.has_key?(state.running, &1.id) and slot_cost(state, &1.id) == 1))
  end

  defp held_retry(state, issue, attempt, metadata) do
    pause_held_retry(state, issue, attempt, metadata) || provider_held_retry(state, issue, attempt, metadata)
  end

  # A retry whose provider the Director paused, or a usage limit holds, waits on that provider:
  # the held state, or nil when the provider can take it.
  defp provider_held_retry(state, issue, attempt, metadata) do
    continuation? = metadata[:continuation] == true

    cond do
      provider = provider_pause_hold(state, issue, continuation?) ->
        hold_retry_for_provider_pause(state, issue, attempt, metadata, provider)

      hold = usage_limit_hold(state, issue, continuation?) ->
        hold_retry_for_usage_limit(state, issue, attempt, metadata, hold)

      true ->
        nil
    end
  end

  # A pause is not a failure. A retry that comes due while Symphony is paused stays in the queue as
  # it was, its attempt, error and persisted due time unchanged, with no timer; its ticket is listed
  # under `dispatch_skipped` with the pause's reason, and the lift sends it on at once
  # (`release_pause_held_retries/1`).
  defp due_during_pause?(%State{} = state, issue_id, retry_token) do
    operator_paused?(state) and match?(%{retry_token: ^retry_token}, Map.get(state.retry_attempts, issue_id))
  end

  defp hold_retry_for_pause(%State{} = state, issue_id) do
    retry = Map.put(Map.fetch!(state.retry_attempts, issue_id), :held_by_pause, true)
    Logger.info("Not dispatching retry of issue_id=#{issue_id} issue_identifier=#{retry[:identifier]} while Symphony is paused; it waits for the pause to lift")

    %{log_dispatch_pause(state) | retry_attempts: Map.put(state.retry_attempts, issue_id, retry)}
    |> list_pause_held_retries(Pauses.dispatch_skip_reason(symphony_pause()), :symphony_pause)
    |> settle_dispatch_skipped(state.dispatch_skipped || %{})
  end

  # Each retry the pause holds is listed under `dispatch_skipped` with the pause's reason; a ticket
  # already listed keeps its entry, with the pause's reason.
  defp list_pause_held_retries(%State{} = state, reason, rule) do
    entries =
      for {issue_id, %{held_by_pause: true} = retry} <- state.retry_attempts, into: %{} do
        {issue_id,
         %{
           identifier: Map.get(retry, :identifier) || issue_id,
           title: Map.get(retry, :title),
           state: nil,
           repo_key: Map.get(retry, :repo_key),
           reason: reason,
           rule: rule,
           gate: nil,
           connected: nil
         }}
      end

    %{state | dispatch_skipped: Map.merge(entries, state.dispatch_skipped, fn _issue_id, _held, listed -> Map.merge(listed, %{reason: reason, rule: rule, gate: nil}) end)}
  end

  # Once no Symphony-wide reason stops dispatch, every retry the pause held is sent on at once, with
  # the attempt it had, and dispatched or left waiting for a slot as any retry is.
  defp release_pause_held_retries(%State{} = state) do
    if operator_paused?(state) do
      state
    else
      Enum.reduce(state.retry_attempts, state, fn
        {issue_id, %{held_by_pause: true, retry_token: retry_token} = retry}, acc ->
          send(self(), {:retry_issue, issue_id, retry_token})
          %{acc | retry_attempts: Map.put(acc.retry_attempts, issue_id, Map.delete(retry, :held_by_pause))}

        _retry, acc ->
          acc
      end)
    end
  end

  # A retry already read again when Symphony's pause was set waits for a slot with its attempt, as
  # one held for a slot does: the first pass after the lift dispatches it. The pause of the issue's
  # repository releases its claim, and so does a run of the ticket that lives or waits on a host
  # (`SymphonyElixir.Dispatch.HostRunHold`): the decision on that run's end dispatches the next.
  # Nil when none holds it.
  defp pause_held_retry(%State{} = state, %Issue{} = issue, attempt, metadata) do
    cond do
      operator_paused?(state) -> wait_for_lift(state, issue, attempt, metadata)
      reason = repository_pause_reason(issue) -> release_for_repository_pause(state, issue, reason)
      hold = HostRunHold.reason(issue.id) -> release_for_host_run(state, issue, elem(hold, 0))
      true -> nil
    end
  end

  defp wait_for_lift(%State{} = state, %Issue{} = issue, attempt, metadata) do
    wait_for_slot(log_dispatch_pause(state), issue, attempt, metadata, Pauses.dispatch_skip_reason(symphony_pause()))
  end

  # A paused repository's ticket finishes its run and is not dispatched again: its claim is released,
  # and each poll lists it under `dispatch_skipped` with the pause's line until the repository resumes.
  defp release_for_repository_pause(%State{} = state, %Issue{} = issue, reason) do
    Logger.info("Not dispatching #{issue_context(issue)} again: #{reason}; releasing its claim")
    release_issue_claim(state, issue.id)
  end

  defp release_for_host_run(%State{} = state, %Issue{} = issue, reason) do
    Logger.info("Not dispatching #{issue_context(issue)} again: #{reason}; releasing its claim")
    release_issue_claim(state, issue.id)
  end

  # A retry whose run waits on a paused provider keeps its claim and its attempt, with no timer, and
  # a continuation keeps its run kind's own choice: Resume sends it on at once
  # (`release_provider_held_retries/2`). Its ticket is listed under `dispatch_skipped` naming the
  # provider, never as a retry.
  defp hold_retry_for_provider_pause(%State{} = state, %Issue{} = issue, attempt, metadata, provider) do
    Logger.info("Not dispatching retry of #{issue_context(issue)}: #{Pauses.provider_skip_reason(provider)}; it waits for the provider to resume")
    delay_type = if metadata[:continuation] == true, do: :continuation
    metadata = Map.merge(metadata, %{identifier: issue.identifier, title: issue.title, delay_type: delay_type})
    state = schedule_issue_retry(state, issue.id, retry_attempt(attempt), metadata)
    retry = Map.fetch!(state.retry_attempts, issue.id)
    Process.cancel_timer(retry.timer_ref)
    retry = retry |> Map.put(:timer_ref, nil) |> Map.put(:held_by_provider, provider)

    %{state | claimed: MapSet.put(state.claimed, issue.id), retry_attempts: Map.put(state.retry_attempts, issue.id, retry)}
    |> put_dispatch_skipped(issue, Pauses.provider_skip_reason(provider), :provider_pause)
  end

  # Each retry the provider's pause held is sent on at once, with the attempt it had, and dispatched
  # or left waiting for a slot as any retry is.
  defp release_provider_held_retries(%State{} = state, provider) do
    Enum.reduce(state.retry_attempts, state, fn
      {issue_id, %{held_by_provider: ^provider, retry_token: retry_token} = retry}, acc ->
        send(self(), {:retry_issue, issue_id, retry_token})
        %{acc | retry_attempts: Map.put(acc.retry_attempts, issue_id, Map.delete(retry, :held_by_provider))}

      _retry, acc ->
        acc
    end)
  end

  defp held_provider(%State{} = state, issue_id) do
    case Map.get(state.retry_attempts, issue_id) do
      %{held_by_provider: provider} -> provider
      _none -> nil
    end
  end

  defp hold_retry_for_usage_limit(%State{} = state, %Issue{} = issue, attempt, metadata, entry) do
    Logger.debug("Holding retry for #{issue_context(issue)}; usage limit provider=#{entry.provider} scope=#{UsageLimit.scope_label(entry.scope)}")

    schedule_issue_retry(
      state,
      issue.id,
      retry_attempt(attempt),
      Map.merge(metadata, %{
        identifier: issue.identifier,
        title: issue.title,
        error: usage_limit_wait_error(state, issue, entry),
        delay_type: :usage_limit,
        usage_limit_key: {entry.provider, entry.scope},
        usage_limit_delay_ms: held_retry_delay_ms(entry, state.clock.())
      })
    )
  end

  # A canary hold has no time left, so a retry that comes due during the canary waits the
  # unknown-reset interval; the canary's outcome releases it sooner.
  defp held_retry_delay_ms(%{phase: :canary}, _now), do: unknown_reset_retry_ms()
  defp held_retry_delay_ms(entry, now), do: UsageLimit.remaining_ms(entry, now)

  defp unknown_reset_retry_ms, do: Config.settings!().execution.usage_limit.unknown_reset_retry_seconds * 1000

  # Waiting for a slot is not a failure: the retry leaves the backoff queue with its attempt
  # unchanged, and the poll dispatches it in stage order as soon as a slot is free.
  defp wait_for_slot(%State{} = state, %Issue{} = issue, attempt, metadata, reason) do
    waiting = %{
      attempt: attempt,
      repo_key: retry_repo_key(state, metadata, %{}, issue.id),
      worker_host: metadata[:worker_host],
      since: DateTime.utc_now()
    }

    state
    |> release_issue_claim(issue.id)
    |> put_slot_waiting(issue, waiting, reason)
  end

  defp release_issue_claim(%State{} = state, issue_id) do
    state = delete_persisted_retry(state, issue_id)
    %{state | claimed: MapSet.delete(state.claimed, issue_id)}
  end

  defp retry_delay(attempt, metadata) when is_integer(attempt) and attempt > 0 and is_map(metadata) do
    case retry_delay_type(metadata) do
      :continuation when attempt == 1 -> @continuation_retry_delay_ms
      :linear_wait -> @linear_wait_retry_delay_ms
      :ci_wait -> @ci_wait_retry_delay_ms
      :host_restart -> @continuation_retry_delay_ms
      :usage_limit -> Map.get(metadata, :usage_limit_delay_ms, 0)
      _delay_type -> failure_retry_delay(attempt)
    end
  end

  defp retry_delay_type(%{delay_type: :continuation}), do: :continuation
  defp retry_delay_type(%{delay_type: "continuation"}), do: :continuation
  defp retry_delay_type(%{delay_type: :linear_wait}), do: :linear_wait
  defp retry_delay_type(%{delay_type: "linear_wait"}), do: :linear_wait
  defp retry_delay_type(%{delay_type: :ci_wait}), do: :ci_wait
  defp retry_delay_type(%{delay_type: "ci_wait"}), do: :ci_wait
  defp retry_delay_type(%{delay_type: :host_restart}), do: :host_restart
  defp retry_delay_type(%{delay_type: "host_restart"}), do: :host_restart
  defp retry_delay_type(%{delay_type: :usage_limit}), do: :usage_limit
  defp retry_delay_type(%{delay_type: "usage_limit"}), do: :usage_limit
  defp retry_delay_type(_metadata), do: nil

  defp linear_wait_metadata(metadata, reason) do
    if TransientRetry.transient?(reason), do: Map.put(metadata, :delay_type, :linear_wait), else: metadata
  end

  defp failure_retry_delay(attempt) do
    max_delay_power = min(attempt - 1, 10)
    min(@failure_retry_base_ms * (1 <<< max_delay_power), Config.settings!().execution.max_retry_backoff_ms)
  end

  defp normalize_retry_attempt(attempt) when is_integer(attempt) and attempt > 0, do: attempt
  defp normalize_retry_attempt(_attempt), do: 0

  defp next_retry_attempt_from_running(running_entry) do
    case Map.get(running_entry, :retry_attempt) do
      attempt when is_integer(attempt) and attempt > 0 -> attempt + 1
      _ -> nil
    end
  end

  defp pick_retry_identifier(issue_id, previous_retry, metadata) do
    metadata[:identifier] || Map.get(previous_retry, :identifier) || issue_id
  end

  defp pick_retry_title(%State{} = state, issue_id, previous_retry, metadata) do
    metadata[:title] ||
      Map.get(previous_retry, :title) ||
      running_entry_title(Map.get(state.running, issue_id)) ||
      Map.get(state.completed_run_metadata, issue_id, %{}) |> Map.get(:title) ||
      Map.get(state.watching, issue_id, %{}) |> Map.get(:title) ||
      conflict_issue_title(state, issue_id)
  end

  defp conflict_issue_title(%State{conflicts: conflicts}, issue_id) when is_map(conflicts) do
    case Map.get(conflicts, issue_id) do
      %Issue{title: title} -> title
      _ -> nil
    end
  end

  defp conflict_issue_title(_state, _issue_id), do: nil

  defp pick_retry_error(previous_retry, metadata) do
    metadata[:error] || Map.get(previous_retry, :error)
  end

  defp pick_retry_worker_host(previous_retry, metadata) do
    metadata[:worker_host] || Map.get(previous_retry, :worker_host)
  end

  defp pick_retry_workspace_path(previous_retry, metadata) do
    metadata[:workspace_path] || Map.get(previous_retry, :workspace_path)
  end

  # The runner reports a workspace hook as it starts, with the deadline of the hook's
  # own timeout, and as it ends (`nil`). Both count as activity.
  defp maybe_put_workspace_hook(running_entry, %{workspace_hook: workspace_hook}) do
    running_entry
    |> Map.put(:workspace_hook, workspace_hook)
    |> Map.put(:last_event_at, DateTime.utc_now())
  end

  defp maybe_put_workspace_hook(running_entry, _runtime_info), do: running_entry

  defp maybe_put_runtime_value(running_entry, _key, nil), do: running_entry

  defp maybe_put_runtime_value(running_entry, key, value) when is_map(running_entry) do
    Map.put(running_entry, key, value)
  end

  defp select_worker_host(%State{} = state, preferred_worker_host) do
    case Config.settings!().worker.ssh_hosts do
      [] ->
        nil

      hosts ->
        available_hosts = Enum.filter(hosts, &worker_host_slots_available?(state, &1))

        cond do
          available_hosts == [] ->
            :no_worker_capacity

          preferred_worker_host_available?(preferred_worker_host, available_hosts) ->
            preferred_worker_host

          true ->
            least_loaded_worker_host(state, available_hosts)
        end
    end
  end

  defp preferred_worker_host_available?(preferred_worker_host, hosts)
       when is_binary(preferred_worker_host) and is_list(hosts) do
    preferred_worker_host != "" and preferred_worker_host in hosts
  end

  defp preferred_worker_host_available?(_preferred_worker_host, _hosts), do: false

  defp least_loaded_worker_host(%State{} = state, hosts) when is_list(hosts) do
    hosts
    |> Enum.with_index()
    |> Enum.min_by(fn {host, index} ->
      {running_worker_host_count(state.running, host), index}
    end)
    |> elem(0)
  end

  defp running_worker_host_count(running, worker_host) when is_map(running) and is_binary(worker_host) do
    Enum.count(running, fn
      {_issue_id, %{worker_host: ^worker_host}} -> true
      _ -> false
    end)
  end

  defp worker_slots_available?(%State{} = state) do
    select_worker_host(state, nil) != :no_worker_capacity
  end

  defp worker_slots_available?(%State{} = state, preferred_worker_host) do
    select_worker_host(state, preferred_worker_host) != :no_worker_capacity
  end

  defp worker_host_slots_available?(%State{} = state, worker_host) when is_binary(worker_host) do
    case Config.settings!().worker.max_concurrent_agents_per_host do
      limit when is_integer(limit) and limit > 0 ->
        running_worker_host_count(state.running, worker_host) < limit

      _ ->
        true
    end
  end

  defp find_issue_by_id(issues, issue_id) when is_binary(issue_id) do
    Enum.find(issues, fn
      %Issue{id: ^issue_id} ->
        true

      _ ->
        false
    end)
  end

  defp find_issue_id_for_ref(running, ref) do
    running
    |> Enum.find_value(fn {issue_id, %{ref: running_ref}} ->
      if running_ref == ref, do: issue_id
    end)
  end

  defp find_running_issue(running, issue_id_or_identifier)
       when is_map(running) and is_binary(issue_id_or_identifier) do
    Enum.find_value(running, fn
      {issue_id, %{identifier: identifier} = running_entry}
      when issue_id == issue_id_or_identifier or identifier == issue_id_or_identifier ->
        {issue_id, running_entry}

      _entry ->
        nil
    end)
  end

  defp find_running_issue(_running, _issue_id_or_identifier), do: nil

  defp running_entry_repo_key(%{repo_key: repo_key}) when is_binary(repo_key), do: repo_key
  defp running_entry_repo_key(_running_entry), do: nil

  defp pr_run_entry?(%{run_kind: :pr}), do: true
  defp pr_run_entry?(%{run_kind: "pr"}), do: true
  defp pr_run_entry?(%{issue: %Issue{run_kind: :pr}}), do: true
  defp pr_run_entry?(%{issue: %Issue{run_kind: "pr"}}), do: true
  defp pr_run_entry?(_running_entry), do: false

  # A candidate read without a repo key takes its record's before any gate reads it, so its pause,
  # its hold and its run are its own repository's, never the primary one's (TP-1566).
  defp with_record_repo_key(issue) do
    with %Issue{id: issue_id} <- issue,
         nil <- issue_repo_key(issue),
         repo_key when is_binary(repo_key) <- RunStore.ticket_repo_key(issue_id) do
      %{issue | repo_key: repo_key}
    else
      _carried_or_none -> issue
    end
  end

  # A ticket's repository: the key it carries, else its record's (a read by id or identifier carries
  # none), else the primary one, for a ticket Symphony has no record of yet (TP-1566).
  defp dispatch_repo_key(%State{} = state, %Issue{} = issue), do: issue_repo_key(issue) || RunStore.ticket_repo_key(issue.id) || state.repo_key

  defp freeze_issue_repo_key(%Issue{} = issue, repo_key) when is_binary(repo_key) and repo_key != "" do
    %{issue | repo_key: repo_key}
  end

  defp freeze_issue_repo_key(%Issue{} = issue, _repo_key), do: issue

  defp running_repo_key(%State{} = state, running_entry) when is_map(running_entry) do
    running_entry_repo_key(running_entry) || state.repo_key
  end

  defp running_repo_key(%State{} = state, _running_entry), do: state.repo_key

  # A retry's repository: the run's, else the ticket's record's (TP-1566), else the primary one.
  defp retry_repo_key(%State{} = state, metadata, previous_retry, issue_id) do
    repo_key_from(metadata) || repo_key_from(previous_retry) || RunStore.ticket_repo_key(issue_id) || state.repo_key
  end

  defp retry_repo_key_from_state(%State{} = state, issue_id) when is_binary(issue_id) do
    state.retry_attempts
    |> Map.get(issue_id, %{})
    |> repo_key_from()
    |> Kernel.||(RunStore.ticket_repo_key(issue_id))
    |> Kernel.||(state.repo_key)
  end

  defp retry_repo_key_from_state(%State{} = state, _issue_id), do: state.repo_key

  defp issue_repo_key(%Issue{repo_key: repo_key}) when is_binary(repo_key) and repo_key != "", do: repo_key
  defp issue_repo_key(_issue), do: nil

  # The ticket's in-flight PR, from Symphony's record. A run entry's issue may carry no repo key, so
  # the entry's own finds the record.
  defp ticket_pr_url(%Issue{} = issue, repo_key), do: TicketPullRequest.current_url(%{issue | repo_key: issue_repo_key(issue) || repo_key})
  defp ticket_pr_url(_issue, _repo_key), do: nil

  # The PR URL the run reported, else the ticket's from Symphony's record.
  defp running_entry_pr_url(running_entry) do
    URLUtils.pull_request_url(running_entry) ||
      ticket_pr_url(Map.get(running_entry, :issue), running_entry_repo_key(running_entry))
  end

  defp repo_key_from(%{repo_key: repo_key}) when is_binary(repo_key) and repo_key != "", do: repo_key
  defp repo_key_from(%{"repo_key" => repo_key}) when is_binary(repo_key) and repo_key != "", do: repo_key
  defp repo_key_from(_value), do: nil

  defp cleanup_agent_session_for_terminated_issue(running_entry, opts) do
    if Keyword.get(opts, :stop_agent_session, false) do
      stop_agent_session_for_stuck_issue(running_entry)
    else
      start_stop_agent_session_cleanup(running_entry, Keyword.get(opts, :error, @stopped_by_symphony))
    end
  end

  defp start_stop_agent_session_cleanup(%{run_id: run_id} = running_entry, cleanup_context) do
    if stop_agent_session_configured?(running_entry),
      do: start_stop_agent_session_cleanup_task(running_entry, run_id, cleanup_context),
      else: :ok
  end

  defp start_stop_agent_session_cleanup(_running_entry, _cleanup_context), do: :ok

  defp start_stop_agent_session_cleanup_task(running_entry, run_id, cleanup_context) do
    case running_entry_repo_key(running_entry) do
      repo_key when is_binary(repo_key) ->
        start_stop_agent_session_cleanup_task(running_entry, run_id, repo_key, cleanup_context)

      _repo_key ->
        :ok
    end
  end

  defp start_stop_agent_session_cleanup_task(running_entry, run_id, repo_key, cleanup_context) do
    case start_task_supervisor_child(fn ->
           running_entry
           |> stop_agent_session_with_timeout(@stop_session_cleanup_timeout_ms)
           |> record_stop_agent_session_cleanup_result(repo_key, run_id, cleanup_context)
         end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        record_stop_agent_session_cleanup_result(
          {:error, {:cleanup_task_start_failed, reason}},
          repo_key,
          run_id,
          cleanup_context
        )
    end
  end

  defp stop_agent_session_configured?(%{agent_module: agent_module, agent_session: session})
       when is_atom(agent_module) and not is_nil(session) do
    function_exported?(agent_module, :stop_session, 1)
  end

  defp stop_agent_session_configured?(_running_entry), do: false

  defp stop_agent_session_for_stuck_issue(running_entry) do
    if stop_agent_session_configured?(running_entry) do
      case stop_agent_session_with_timeout(running_entry, @stop_session_cleanup_timeout_ms) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "Agent stop_session cleanup failed while restarting stuck issue issue_identifier=#{Map.get(running_entry, :identifier)} session_id=#{running_entry_session_id(running_entry)} reason=#{inspect(reason)}"
          )

          :ok
      end
    else
      :ok
    end
  end

  defp run_after_run_cleanup(%{workspace_path: workspace} = running_entry)
       when is_binary(workspace) and workspace != "" do
    case start_task_supervisor_child(fn ->
           Workspace.run_after_run_hook(
             workspace,
             Map.get(running_entry, :issue) || Map.get(running_entry, :identifier),
             Map.get(running_entry, :worker_host),
             repo_key: Map.get(running_entry, :repo_key)
           )
         end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Unable to start async after_run cleanup while restarting stuck issue issue_identifier=#{Map.get(running_entry, :identifier)} session_id=#{running_entry_session_id(running_entry)} reason=#{inspect(reason)}"
        )

        :ok
    end
  end

  defp run_after_run_cleanup(_running_entry), do: :ok

  defp stop_agent_session_with_timeout(running_entry, timeout_ms) do
    case start_stop_agent_session_task(running_entry) do
      {:ok, task} ->
        case Task.yield(task, timeout_ms) do
          {:ok, result} ->
            normalize_stop_session_result(result)

          {:exit, reason} ->
            {:error, {:exit, reason}}

          nil ->
            task
            |> Task.shutdown(:brutal_kill)
            |> normalize_stop_session_shutdown(timeout_ms)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp start_stop_agent_session_task(running_entry),
    do: start_async_task(fn -> stop_agent_session(running_entry) end)

  defp normalize_stop_session_shutdown({:ok, result}, _timeout_ms), do: normalize_stop_session_result(result)
  defp normalize_stop_session_shutdown({:exit, reason}, _timeout_ms), do: {:error, {:exit, reason}}
  defp normalize_stop_session_shutdown(nil, timeout_ms), do: {:error, {:timeout, timeout_ms}}

  defp stop_agent_session(%{agent_module: agent_module, agent_session: session})
       when is_atom(agent_module) and not is_nil(session) do
    if function_exported?(agent_module, :stop_session, 1) do
      agent_module.stop_session(session)
    end
  rescue
    exception ->
      {:error, Exception.format(:error, exception, __STACKTRACE__)}
  catch
    kind, reason ->
      {:error, {kind, reason}}
  end

  defp stop_agent_session(_running_entry), do: :ok

  defp normalize_stop_session_result(:ok), do: :ok
  defp normalize_stop_session_result(nil), do: :ok
  defp normalize_stop_session_result({:error, reason}), do: {:error, reason}
  defp normalize_stop_session_result(other), do: {:error, {:unexpected_result, other}}

  defp record_stop_agent_session_cleanup_result(:ok, _repo_key, _run_id, _cleanup_context), do: :ok

  defp record_stop_agent_session_cleanup_result({:error, reason}, repo_key, run_id, cleanup_context)
       when is_binary(repo_key) and is_binary(run_id) do
    message = ErrorSentence.describe_failure("#{cleanup_context} Symphony could not close the agent's session.", reason)
    Logger.warning("Agent stop_session cleanup failed while stopping issue run_id=#{run_id} reason=#{inspect(reason)}")

    repo_key
    |> RunStore.update_run(run_id, %{error: message, updated_at: DateTime.utc_now()})
    |> ignore_missing_run()
    |> log_run_store_error("record stop_session cleanup failure")
  end

  defp record_stop_agent_session_cleanup_result({:error, reason}, _repo_key, _run_id, _cleanup_context) do
    Logger.warning("Agent stop_session cleanup failed while stopping issue reason=#{inspect(reason)}")
    :ok
  end

  # The step a walking run is on (`SymphonyElixir.PhaseSteps`): its id, title and mode, when a
  # machine step started, and what its next agent turn waits for (`answer` to the Question it names,
  # then `slot` and `pause`; `ended` once that Question was withdrawn), else nil.
  # A run on a host has no step here: it shows the question it waits on, so the Inbox lists it.
  defp snapshot_step(%{host_run: %{}, run_id: run_id, issue: issue} = metadata),
    do: HostRun.waiting_step(Map.get(metadata, :repo_key), issue.id, run_id)

  defp snapshot_step(metadata), do: snapshot_walk_step(Map.get(metadata, :step))

  defp snapshot_walk_step(%{id: id} = step) do
    %{
      id: id,
      title: Map.get(step, :title),
      mode: Map.get(step, :mode),
      started_at: if(Map.get(step, :mode) == "machine", do: Map.get(step, :started_at)),
      waiting: step |> Map.get(:waiting) |> then(&(&1 && Atom.to_string(&1))),
      question_id: if(Map.get(step, :waiting) == :answer, do: Map.get(step, :question_id))
    }
  end

  defp snapshot_walk_step(_none), do: nil

  defp running_entry_session_id(%{session_id: session_id}) when is_binary(session_id),
    do: session_id

  defp running_entry_session_id(_running_entry), do: "n/a"

  defp issue_context(%Issue{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end

  # The free slots: the slot count less the slots taken. A count lowered below the holders evicts
  # nobody; no new ticket starts until fewer hold one.
  defp available_slots(%State{} = state), do: max(max_total(state) - used_slots(state), 0)

  defp ensure_run_store_started do
    case RunStore.ensure_started() do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("Run store unavailable; continuing without durable state reason=#{inspect(reason)}")
        :ok
    end
  end

  defp persisted_codex_totals do
    case RunStore.get_codex_totals() do
      %{} = totals ->
        Map.merge(@empty_codex_totals, totals)

      nil ->
        @empty_codex_totals

      {:error, reason} ->
        Logger.warning("Failed to read persisted codex totals: #{inspect(reason)}")
        @empty_codex_totals
    end
  end

  # Symphony's own pause (`SymphonyElixir.Pauses`, subject `:symphony`), read from its record so a
  # restart keeps it; one that can't be read is none.
  defp symphony_pause do
    case Pauses.get(:symphony) do
      {:ok, %{} = pause} -> pause
      _none_or_unreadable -> nil
    end
  end

  defp symphony_pause_status, do: Pauses.dispatch_status(symphony_pause())

  defp resume_dispatch_reasons(%State{} = state, lifted?) do
    case Pauses.clear_reasons(:symphony, lifted?, by: @director_setter) do
      {:ok, _pause} ->
        # A Resume calls off a restart's or an update's handover: Conductor turns may start again.
        ConductorGate.reopen()
        pause = symphony_pause_status()
        log_resume(pause)
        notify_dashboard()
        {:reply, {:ok, pause}, schedule_tick(release_pause_held_retries(%{state | operator_pause_logged: false}), 0)}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  defp log_resume(%{paused: false}), do: Logger.warning("Operator resumed dispatch")

  defp log_resume(%{reasons: reasons}) do
    Logger.warning("Lifted a dispatch pause reason; dispatch stays paused reasons=#{inspect(Enum.map(reasons, & &1.text))}")
  end

  # The update the app has ready decides at each run end and poll whether its moment has come
  # (`SymphonyElixir.UpdateWindow`): holding dispatch sets Symphony's pause on the update's reason,
  # lifting it clears that reason alone. A pause that can't be written leaves the update as it was,
  # to try again at the next check.
  defp check_update_window(%State{update_window: nil} = state), do: state

  defp check_update_window(%State{update_window: window} = state) do
    now = state.clock.()

    case UpdateWindow.decide(window, active_run_starts(state.running, now), now) do
      {:none, window} ->
        %{state | update_window: window}

      {:hold, held} ->
        apply_update_decision(state, held, Pauses.set(:symphony, update_reason(held.version), set_by: @update_setter), "holds dispatch")

      {decision, after_window} ->
        result = Pauses.clear_reasons(:symphony, &lifted_by?(&1, {:build, window.version}), by: @update_setter)
        apply_update_decision(state, after_window, result, if(decision == :lift, do: "lifted its hold", else: "was called off"))
    end
  end

  defp apply_update_decision(state, window, {:ok, _pause}, what) do
    Logger.warning("Update to v#{(window || state.update_window).version} #{what}")
    notify_dashboard()
    %{state | update_window: window}
  end

  defp apply_update_decision(state, _window, {:error, reason}, what) do
    Logger.warning("Update to v#{state.update_window.version} #{what} failed reason=#{inspect(reason)}")
    state
  end

  # The start of each active agent run; one between turns is not active (`GET /api/v1/drain`).
  # A run on a host is not active here either: nothing of it runs on this Mac, and it goes on
  # through Symphony's restart, its reports applied once Symphony is back.
  defp active_run_starts(running, now) do
    for {_issue_id, entry} <- running, not between_turns?(entry), not on_host?(entry), do: active_since(entry, now)
  end

  defp on_host?(%{host_run: %{}}), do: true
  defp on_host?(_entry), do: false

  defp active_since(entry, now) do
    case Map.get(entry, :started_at) do
      %DateTime{} = started_at -> started_at
      _unknown -> now
    end
  end

  defp between_turns?(%{step: %{waiting: waiting}}) when waiting in [:slot, :pause, :answer], do: true
  defp between_turns?(_entry), do: false

  # The reason the app's own update pause gives (`Pauses.dispatch_reason/1` of `updating to v<version>`).
  defp update_reason(version), do: %{kind: :build, waits_on: %{version: version}, text: "updating to v" <> version}

  # A newer version ready while the update holds dispatch takes over its pause: the new reason is
  # set before the old one is cleared, so dispatch never runs between them.
  defp retarget_update_pause(%UpdateWindow{phase: :holding, version: old}, %UpdateWindow{version: new}) when old != new do
    with {:ok, _pause} <- Pauses.set(:symphony, update_reason(new), set_by: @update_setter),
         {:ok, _pause} <- Pauses.clear_reasons(:symphony, &lifted_by?(&1, {:build, old}), by: @update_setter),
         do: :ok
  end

  defp retarget_update_pause(_previous, _window), do: :ok

  defp disarm_update(%State{update_window: %UpdateWindow{version: version}} = state, {:build, version}), do: %{state | update_window: nil}
  defp disarm_update(state, _reason), do: state

  # The reason a targeted resume lifts: an update's for its version, or the Director's.
  defp lifted_by?(%{kind: :build, waits_on: %{version: version}}, {:build, version}), do: true
  defp lifted_by?(%{kind: :person}, :person), do: true
  defp lifted_by?(_reason, _lift), do: false

  # Symphony's pause when every reason it holds is one Resume can't clear (a usage limit's, an
  # environment's); nil when it isn't paused or Resume has a reason to clear.
  defp unliftable_pause(%{reasons: [_reason | _more] = reasons} = pause) do
    if Enum.any?(reasons, &(&1.kind in [:person, :build])), do: nil, else: pause
  end

  defp unliftable_pause(_none), do: nil

  defp configured_repository(repo_key) do
    if repo_key in configured_repo_keys(), do: :ok, else: {:error, :repository_not_found}
  end

  defp configured_repo_keys do
    case Config.repos() do
      {:ok, repos} -> for %{name: name} <- repos, is_binary(name) and name != "", do: name
      {:error, _reason} -> []
    end
  end

  # Each configured repository with its pause (nil when it has none), read from its record.
  defp repositories_snapshot, do: Enum.map(configured_repo_keys(), &repository_status(&1, repository_pause(&1)))

  # A repository's pause, nil when it has none or its record can't be read.
  defp repository_pause(repo_key) do
    case Pauses.get({:repository, repo_key}) do
      {:ok, pause} -> pause
      {:error, _unreadable} -> nil
    end
  end

  defp repository_status(repo_key, pause), do: %{repo_key: repo_key, pause: pause}

  defp known_provider(provider) do
    if provider in Harnesses.all_providers(), do: :ok, else: {:error, {:provider_not_found, provider}}
  end

  defp provider_status(provider, pause), do: %{provider: provider, pause: pause}

  # The providers the Director paused, read from the run store so a restart keeps them.
  defp persisted_paused_providers do
    for provider <- Harnesses.all_providers(), Pauses.paused?({:provider, provider}), into: MapSet.new(), do: provider
  end

  # The app's update pause waits on the build it installs: once Symphony runs that build (or a
  # later one), the install finished and its reason is cleared.
  defp clear_installed_update_pause(running_version) do
    running = version_parts(running_version)

    installed? = fn
      %{kind: :build, waits_on: %{version: version}} -> running != nil and running >= version_parts(version)
      _reason -> false
    end

    with({:ok, _pause} <- Pauses.clear_reasons(:symphony, installed?), do: :ok)
    |> log_run_store_error("clear the installed update's reason from Symphony's pause")
  end

  defp version_parts(version) do
    parts = version |> String.split(".") |> Enum.map(&Integer.parse/1)
    if Enum.all?(parts, &match?({_number, ""}, &1)), do: Enum.map(parts, &elem(&1, 0))
  end

  defp hydrate_quality_gate_cache do
    case RunStore.get_quality_gate_cache() do
      %{} = cache ->
        cache

      nil ->
        %{}

      {:error, reason} ->
        Logger.warning("Failed to read persisted quality gate cache: #{inspect(reason)}")
        %{}
    end
  end

  defp persist_quality_gate_cache(cache) when is_map(cache) do
    cache
    |> RunStore.put_quality_gate_cache()
    |> log_run_store_error("persist quality gate cache")
  end

  defp persist_quality_gate_cache(_cache), do: :ok

  defp hydrate_quality_gate_comment_keys do
    case RunStore.get_quality_gate_comment_keys() do
      %MapSet{} = keys ->
        keys

      nil ->
        MapSet.new()

      {:error, reason} ->
        Logger.warning("Failed to read persisted quality gate comment keys: #{inspect(reason)}")
        MapSet.new()
    end
  end

  defp persist_quality_gate_comment_keys(%MapSet{} = keys) do
    keys
    |> RunStore.put_quality_gate_comment_keys()
    |> log_run_store_error("persist quality gate comment keys")
  end

  defp hydrate_retry_attempts do
    case RunStore.list_retries(:all) do
      retries when is_list(retries) ->
        now = DateTime.utc_now()
        now_ms = System.monotonic_time(:millisecond)

        Enum.reduce(retries, {%{}, MapSet.new()}, fn retry, {retry_attempts, claimed} ->
          hydrate_retry_attempt(retry, retry_attempts, claimed, now, now_ms)
        end)

      {:error, reason} ->
        Logger.warning("Failed to hydrate retry queue from run store: #{inspect(reason)}")
        {%{}, MapSet.new()}
    end
  end

  defp hydrate_retry_attempt(%{issue_id: issue_id} = retry, retry_attempts, claimed, now, now_ms)
       when is_binary(issue_id) do
    delay_ms = retry_due_delay_ms(Map.get(retry, :due_at), now)
    retry_token = make_ref()
    timer_ref = Process.send_after(self(), {:retry_issue, issue_id, retry_token}, delay_ms)
    attempt = retry_attempt(Map.get(retry, :attempt))

    retry_entry = %{
      repo_key: Map.get(retry, :repo_key),
      attempt: attempt,
      timer_ref: timer_ref,
      retry_token: retry_token,
      due_at_ms: now_ms + delay_ms,
      identifier: Map.get(retry, :identifier) || issue_id,
      title: Map.get(retry, :title),
      error: Map.get(retry, :error),
      worker_host: Map.get(retry, :worker_host),
      workspace_path: Map.get(retry, :workspace_path),
      reason: Map.get(retry, :reason),
      elapsed_ms: Map.get(retry, :elapsed_ms),
      delay_type: retry_delay_type(retry),
      usage_limit_key: Map.get(retry, :usage_limit_key)
    }

    {Map.put(retry_attempts, issue_id, retry_entry), MapSet.put(claimed, issue_id)}
  end

  defp hydrate_retry_attempt(_retry, retry_attempts, claimed, _now, _now_ms), do: {retry_attempts, claimed}

  # The newest runs, read once at start for the completed run metadata and today's shipped tickets.
  defp hydrate_recent_runs do
    case RunStore.list_all_runs(500) do
      runs when is_list(runs) ->
        runs

      {:error, reason} ->
        Logger.warning("Failed to hydrate completed run metadata from run store: #{inspect(reason)}")
        []
    end
  end

  defp hydrate_completed_run_metadata(runs, retry_attempts) when is_map(retry_attempts) do
    runs
    |> Enum.filter(&(Map.get(&1, :status) in @watchable_run_statuses))
    |> Enum.reject(&(watch_closed_run?(&1) or Map.has_key?(retry_attempts, Map.get(&1, :issue_id))))
    |> Enum.filter(&(Map.get(&1, :issue_id) |> watchable_linear_issue_id?()))
    |> Enum.group_by(&Map.get(&1, :issue_id))
    |> Enum.reduce(%{}, fn {issue_id, issue_runs}, acc ->
      most_recent = List.first(issue_runs)

      metadata = %{
        repo_key: Map.get(most_recent, :repo_key) || Config.repo_key_or_nil(),
        run_id: Map.get(most_recent, :run_id),
        identifier: Map.get(most_recent, :issue_identifier),
        title: Map.get(most_recent, :title),
        state: Map.get(most_recent, :last_observed_state) || Map.get(most_recent, :state),
        url: nil,
        pull_request_url: URLUtils.pull_request_url(most_recent),
        last_ran_at: Map.get(most_recent, :ended_at) || Map.get(most_recent, :started_at),
        issue_completed_notified_at: Map.get(most_recent, :issue_completed_notified_at),
        watch_closed_at: Map.get(most_recent, :watch_closed_at),
        session_id: Map.get(most_recent, :session_id),
        started_at: Map.get(most_recent, :started_at),
        last_event_at: Map.get(most_recent, :last_event_at) || Map.get(most_recent, :ended_at),
        turn_count: Map.get(most_recent, :turn_count, 0),
        tokens: Map.get(most_recent, :tokens, %{}),
        transcript_path: Map.get(most_recent, :transcript_path),
        transcript_buffer: transcript_buffer_list(most_recent),
        transcript_buffer_size: transcript_buffer_size(most_recent)
      }

      Map.put(acc, issue_id, metadata)
    end)
  end

  defp hydrate_completed_run_metadata(_runs, _retry_attempts), do: %{}

  defp seed_watching_from_completed_run_metadata(%State{} = state) do
    active_states = active_state_set()
    terminal_states = terminal_state_set()

    Enum.reduce(state.completed_run_metadata, state, fn {issue_id, metadata}, state_acc ->
      cond do
        !watchable_linear_issue_id?(issue_id) ->
          state_acc

        Map.has_key?(state_acc.retry_attempts, issue_id) ->
          state_acc

        metadata |> Map.get(:state) |> watching_issue_state?(active_states, terminal_states) ->
          put_watching_issue(state_acc, completed_metadata_issue(issue_id, metadata))

        true ->
          state_acc
      end
    end)
  end

  defp completed_metadata_issue(issue_id, metadata) when is_binary(issue_id) and is_map(metadata) do
    %Issue{
      id: issue_id,
      repo_key: Map.get(metadata, :repo_key),
      identifier: Map.get(metadata, :identifier),
      title: Map.get(metadata, :title),
      state: Map.get(metadata, :state),
      url: URLUtils.present_url(Map.get(metadata, :url))
    }
  end

  defp watch_closed_run?(run) when is_map(run) do
    present_value?(Map.get(run, :watch_closed_at)) or present_value?(Map.get(run, :issue_completed_notified_at))
  end

  defp watch_closed_run?(_run), do: false

  defp present_value?(nil), do: false
  defp present_value?(""), do: false
  defp present_value?(_value), do: true

  # The tokens the day's runs used, in all and by provider: a run that kept no provider counts in
  # the total only.
  defp hydrate_daily_tokens(%Date{} = day) do
    case RunStore.list_runs_started_on(day) do
      runs when is_list(runs) ->
        Enum.reduce(runs, {0, %{}}, fn run, {total, by_provider} ->
          tokens = run_total_tokens(run)
          {total + tokens, add_provider_tokens(by_provider, Map.get(run, :provider), tokens)}
        end)

      {:error, reason} ->
        Logger.warning("Failed to hydrate daily token budget usage from run store: #{inspect(reason)}")
        {0, %{}}
    end
  end

  defp add_provider_tokens(by_provider, provider, tokens) when is_binary(provider) and tokens > 0,
    do: Map.update(by_provider, provider, tokens, &(&1 + tokens))

  defp add_provider_tokens(by_provider, _provider, _tokens), do: by_provider

  defp hydrate_budget_exhausted do
    case Config.settings!().execution.max_tokens_per_issue do
      limit when is_integer(limit) and limit > 0 ->
        hydrate_budget_exhausted(limit)

      _limit ->
        MapSet.new()
    end
  end

  defp hydrate_budget_exhausted(limit) do
    case RunStore.list_runs_with_status("budget_exhausted") do
      runs when is_list(runs) ->
        runs
        |> Enum.flat_map(&budget_exhausted_issue_id(&1, limit))
        |> MapSet.new()

      {:error, reason} ->
        Logger.warning("Failed to hydrate budget-exhausted issues from run store: #{inspect(reason)}")
        MapSet.new()
    end
  end

  # A spent run holds its ticket while it is still over the limit, is the ticket's newest run (one
  # given another budget, or started over, has a newer run) and no person answered its question
  # since it started (an answer whose run has not started yet).
  defp budget_exhausted_issue_id(%{status: "budget_exhausted", issue_id: issue_id} = run, limit)
       when is_binary(issue_id),
       do: if(budget_exhausted_run_over_limit?(run, limit) and unsettled_spent_run?(run), do: [issue_id], else: [])

  defp budget_exhausted_issue_id(_run, _limit), do: []

  defp budget_exhausted_run_over_limit?(%{tokens: %{total_tokens: total}}, limit)
       when is_integer(total) do
    max(total, 0) >= limit
  end

  defp budget_exhausted_run_over_limit?(_run, _limit), do: true

  defp unsettled_spent_run?(%{issue_id: issue_id} = run) do
    newest = newest_run(Map.get(run, :repo_key), issue_id) || run
    questions = TicketState.normalize(RunStore.get_ticket_state(issue_id)).questions
    name = Map.get(run, :issue_identifier) || issue_id

    Map.get(newest, :run_id) == Map.get(run, :run_id) and not TokenBudget.answered_since?(questions, name, Map.get(run, :started_at))
  end

  defp run_total_tokens(%{tokens: %{total_tokens: total}}) when is_integer(total), do: max(total, 0)
  defp run_total_tokens(_run), do: 0

  defp retry_due_delay_ms(%DateTime{} = due_at, %DateTime{} = now) do
    max(0, DateTime.diff(due_at, now, :millisecond))
  end

  defp retry_due_delay_ms(_due_at, _now), do: 0

  defp retry_attempt?(attempt) when is_integer(attempt) and attempt > 0, do: true
  defp retry_attempt?(_attempt), do: false

  defp retry_attempt(attempt) when is_integer(attempt) and attempt > 0, do: attempt
  defp retry_attempt(_attempt), do: 1

  # Symphony's start is a trigger: a ticket's run on a host whose spec Symphony kept
  # (`SymphonyElixir.RemoteRuns.HostRun.kept/0`) went on while Symphony was stopped, and is the same
  # running run after the start as before it. Each one is among the running again, with what its
  # row in the run list kept of it (its start, kind, model, session, turns, tokens and live lines),
  # its host and its setup, and a task waits on it again (`SymphonyElixir.AgentRunner.resume_on_host/4`),
  # so its end, a Stop, the watch and the snapshot find it as they find any run. Its ticket keeps
  # its slot and its claim. A run with no row, or of no known kind, is left to the dispatch gate
  # (`SymphonyElixir.Dispatch.HostRunHold`), which a Start does not pass either.
  defp take_back_host_runs(%State{} = state, kept_runs, recipient), do: Enum.reduce(kept_runs, state, &take_back_host_run(&2, &1, recipient))

  @doc false
  @spec take_back_host_runs_for_test(term(), [HostRun.kept()], pid() | nil) :: term()
  def take_back_host_runs_for_test(%State{} = state, kept_runs, recipient), do: take_back_host_runs(state, kept_runs, recipient)

  defp take_back_host_run(%State{} = state, %{run_id: run_id, ticket: %{repo_key: repo_key, issue_id: issue_id}} = kept, recipient) do
    with %{} = record <- kept_run_record(repo_key, issue_id, run_id),
         %{} = run_profile <- kept_run_profile(record, kept),
         issue = kept_run_issue(record, kept),
         wait = fn -> AgentRunner.resume_on_host(issue, recipient, kept) end,
         {:ok, pid} <- Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, wait) do
      ref = Process.monitor(pid)
      Logger.info("Taking back the run on a host: #{issue_context(issue)} run_id=#{run_id} host_id=#{kept.host_id} pid=#{inspect(pid)}")
      if Map.get(record, :status) != "running", do: RunStore.update_run(repo_key, run_id, %{status: "running", ended_at: nil, error: nil}) |> log_run_store_error("reopen the run taken back")

      running_entry =
        issue
        |> new_running_entry(pid, ref, %{
          run_id: run_id,
          repo_key: repo_key,
          worker_host: nil,
          run_profile: run_profile,
          reviewer_run_profile: nil,
          verification: nil,
          attempt: Map.get(record, :attempt),
          started_at: Map.get(record, :started_at) || DateTime.utc_now()
        })
        |> Map.merge(kept_run_progress(record))
        |> Map.put(:host_run, %{host_id: kept.host_id, host_name: kept.host_name, setup: SetupSteps.view(kept.setup)})
        |> Map.put(:records_own_start, false)

      state = state |> delete_persisted_retry(issue_id, repo_key) |> take_slot(issue, repo_key)

      %{
        state
        | running: Map.put(state.running, issue_id, running_entry),
          watching: Map.delete(state.watching, issue_id),
          claimed: MapSet.put(state.claimed, issue_id),
          retry_attempts: Map.delete(state.retry_attempts, issue_id)
      }
    else
      not_taken ->
        Logger.warning("The run on a host was not taken back: issue_id=#{issue_id} run_id=#{run_id} host_id=#{kept.host_id} reason=#{inspect(not_taken)}")
        state
    end
  end

  # The run's row in the run list, whatever its status: a Symphony before this one ended the row of
  # a run that lived on its host ("failure", the restart's error).
  defp kept_run_record(repo_key, issue_id, run_id) do
    case RunStore.list_issue_runs(repo_key, issue_id) do
      runs when is_list(runs) -> Enum.find(runs, :no_run_record, &(Map.get(&1, :run_id) == run_id))
      {:error, reason} -> {:run_records_unread, reason}
    end
  end

  # What the run started with, as its row and its spec say: the configuration may have changed since.
  defp kept_run_profile(record, kept) do
    name = Map.get(record, :run_kind) || kept.kind
    agent = kept.agent

    case Enum.find(RunKind.kinds(), &(Atom.to_string(&1) == name)) do
      nil -> {:unknown_run_kind, name}
      kind -> %{kind: kind, model: Map.get(record, :model) || agent[:model], effort: Map.get(record, :effort) || agent[:effort], provider: Map.get(record, :provider), harness: agent[:harness]}
    end
  end

  # The ticket as the run's row holds it; the next poll reads it again from the tracker.
  defp kept_run_issue(record, %{ticket: ticket}) do
    %Issue{
      id: ticket.issue_id,
      identifier: Map.get(record, :issue_identifier) || ticket.identifier,
      title: Map.get(record, :title),
      state: Map.get(record, :state),
      repo_key: ticket.repo_key
    }
  end

  # What the run's row kept of the run while it worked.
  defp kept_run_progress(record) do
    lines = record |> Map.get(:transcript_buffer) |> List.wrap()

    %{
      session_id: Map.get(record, :session_id),
      turn_count: Map.get(record, :turn_count) || 0,
      last_codex_event: Map.get(record, :last_event),
      last_event_at: Map.get(record, :last_event_at) || Map.get(record, :started_at) || DateTime.utc_now(),
      pull_request_url: Map.get(record, :pull_request_url),
      transcript_buffer: :queue.from_list(lines),
      transcript_buffer_size: length(lines)
    }
    |> Map.merge(kept_run_tokens(Map.get(record, :tokens)))
    |> Map.merge(kept_reported_tokens(Map.get(record, :reported_tokens)))
  end

  # A row an earlier build wrote says nothing of how far the count was read.
  defp kept_reported_tokens(%{usage_series: series} = reported), do: reported |> last_reported_fields() |> Map.put(:usage_series, series)
  defp kept_reported_tokens(_none), do: %{}

  defp kept_run_tokens(%{} = tokens) do
    count = fn key -> if is_integer(tokens[key]) and tokens[key] > 0, do: tokens[key], else: 0 end
    uncached = count.(:uncached_input_tokens)
    cached = count.(:cached_input_tokens)
    creation = count.(:cache_creation_input_tokens)
    {output, total} = {count.(:output_tokens), count.(:total_tokens)}

    %{
      uncached_input_tokens: uncached,
      cached_input_tokens: cached,
      cache_creation_input_tokens: creation,
      output_tokens: output,
      total_tokens: total,
      codex_input_tokens: uncached + cached + creation,
      codex_cached_input_tokens: cached,
      codex_cache_creation_input_tokens: creation,
      codex_output_tokens: output,
      codex_total_tokens: total
    }
  end

  defp kept_run_tokens(_none), do: %{}

  defp mark_interrupted_runs_for_configured_repos(default_repo_key, kept_run_ids) do
    default_repo_key
    |> configured_repo_keys()
    |> Enum.each(&mark_interrupted_runs(&1, kept_run_ids))
  end

  defp configured_repo_keys(default_repo_key) do
    case Config.repos() do
      {:ok, repos} ->
        repos
        |> Enum.map(&Map.get(&1, :name))
        |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
        |> Enum.uniq()
        |> case do
          [] -> [default_repo_key]
          repo_keys -> repo_keys
        end

      {:error, reason} ->
        Logger.warning("Failed to read configured repos for startup run interruption; using primary repo #{default_repo_key}: #{inspect(reason)}")

        [default_repo_key]
    end
  end

  defp mark_interrupted_runs(repo_key, kept_run_ids) do
    case RunStore.interrupt_running_runs(repo_key, RunStore.restart_error(), kept_run_ids) do
      {:ok, 0} ->
        :ok

      {:ok, count} ->
        Logger.warning("Marked #{count} previously running agent run(s) as failed after orchestrator startup repo_key=#{repo_key}")
        :ok

      {:error, reason} ->
        Logger.warning("Failed to mark interrupted runs in run store repo_key=#{repo_key}: #{inspect(reason)}")
        :ok
    end
  end

  defp persisted_run_history(repo_key) do
    case RunStore.list_runs(repo_key, 50) do
      runs when is_list(runs) ->
        runs

      {:error, reason} ->
        Logger.warning("Failed to read persisted run history: #{inspect(reason)}")
        []
    end
  end

  defp persist_run_start(%Issue{} = issue, running_entry, attempt) when is_map(running_entry) do
    issue
    |> run_record(running_entry, "running", attempt_count(attempt))
    |> RunStore.put_run()
    |> log_run_store_error("persist run start")
  end

  defp persist_running_entry(running_entry) when is_map(running_entry) do
    case {running_entry_repo_key(running_entry), Map.get(running_entry, :run_id)} do
      {repo_key, run_id} when is_binary(repo_key) and is_binary(run_id) ->
        running_entry
        |> run_update_from_entry()
        |> then(&RunStore.update_run(repo_key, run_id, &1))
        |> ignore_missing_run()
        |> log_run_store_error("persist running metadata")

      _ ->
        :ok
    end
  end

  # An agent streams many events a second, and each durable write syncs the Mnesia log, so its run's
  # metadata is written when a field that names the run changes (its session, PR, workspace, host or
  # turn) and otherwise at most once every `running_metadata_persist_ms`. The run's completion
  # writes everything (persist_run_completion/3).
  defp persist_running_metadata(%State{running: running} = state, issue_id) do
    with %{} = entry <- Map.get(running, issue_id),
         key = running_metadata_key(entry),
         now_ms = System.monotonic_time(:millisecond),
         true <- running_metadata_due?(entry, key, now_ms) do
      persist_running_entry(entry)
      entry = Map.merge(entry, %{persisted_metadata_key: key, persisted_metadata_at_ms: now_ms})
      %{state | running: Map.put(running, issue_id, entry)}
    else
      _not_due -> state
    end
  end

  defp running_metadata_due?(%{persisted_metadata_key: key, persisted_metadata_at_ms: at_ms}, key, now_ms),
    do: now_ms - at_ms >= running_metadata_persist_ms()

  defp running_metadata_due?(_entry, _key, _now_ms), do: true

  defp running_metadata_key(entry) do
    {Map.get(entry, :session_id), URLUtils.pull_request_url(entry), Map.get(entry, :workspace_path), Map.get(entry, :worker_host), Map.get(entry, :turn_count, 0)}
  end

  defp running_metadata_persist_ms,
    do: Application.get_env(:symphony_elixir, :orchestrator_running_metadata_persist_ms, @running_metadata_persist_ms)

  defp persist_run_completion(running_entry, status, error) when is_map(running_entry) and is_binary(status) do
    case {running_entry_repo_key(running_entry), Map.get(running_entry, :run_id)} do
      {repo_key, run_id} when is_binary(repo_key) and is_binary(run_id) ->
        now = DateTime.utc_now()

        attrs =
          running_entry
          |> run_update_from_entry()
          |> Map.merge(%{
            status: status,
            ended_at: now,
            error: error,
            runtime_seconds: running_seconds(Map.get(running_entry, :started_at), now),
            updated_at: now
          })

        repo_key
        |> RunStore.update_run(run_id, attrs)
        |> ignore_missing_run()
        |> log_run_store_error("persist run completion")

        persist_quality_eval_async(Map.merge(running_entry, attrs), status, error)

      _ ->
        :ok
    end
  end

  defp persist_run_completion(_running_entry, _status, _error), do: :ok

  defp persist_quality_eval_async(%{run_id: run_id} = running_entry, status, error)
       when is_binary(run_id) and is_binary(status) do
    start_quality_eval_task(running_entry, status, error)
  end

  defp persist_quality_eval_async(_running_entry, _status, _error), do: :ok

  defp start_quality_eval_task(running_entry, status, error) do
    case start_task_supervisor_child(fn ->
           Quality.persist_run_eval(running_entry, status, error)
         end) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.warning("Unable to start async quality eval logger: #{inspect(reason)}")
        :ok
    end
  rescue
    exception ->
      Logger.warning("Unable to start async quality eval logger: #{Exception.message(exception)}")
      :ok
  catch
    kind, reason ->
      Logger.warning("Unable to start async quality eval logger: #{inspect({kind, reason})}")
      :ok
  end

  defp start_task_supervisor_child(fun) when is_function(fun, 0) do
    case Process.whereis(SymphonyElixir.TaskSupervisor) do
      pid when is_pid(pid) ->
        Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fun)

      _ ->
        {:error, :task_supervisor_unavailable}
    end
  catch
    :exit, reason -> {:error, {:task_supervisor_exit, reason}}
  end

  defp handle_tracker_task_result(%State{} = state, %{kind: :retry_refresh, issue_ids: [issue_id]} = context, result) do
    {:noreply, state} = handle_retry_refresh_result(state, issue_id, context.attempt, context.metadata, result)
    state
  end

  defp handle_tracker_task_result(%State{} = state, %{kind: :blocked_hold} = context, result), do: finish_blocked_hold(state, context, result)
  defp handle_tracker_task_result(%State{} = state, %{kind: :setup_block} = context, result), do: finish_setup_block(state, context, result)
  defp handle_tracker_task_result(%State{} = state, %{kind: :usage_limit_canary} = context, result), do: finish_usage_limit_canary_read(state, context, result)

  defp handle_tracker_task_result(%State{} = state, %{kind: :tree_turn} = context, result) do
    state = finish_tree_turn(state, context, result)
    release_merging(state, context)
    state
  end

  defp handle_tracker_task_result(%State{} = state, %{kind: :conductor_owed}, {:ok, issue_ids}), do: Enum.reduce(issue_ids, state, &tend_owed_turn(&2, &1))

  # The tickets owed a turn are read once, so a read that failed is made again at the next poll.
  defp handle_tracker_task_result(%State{} = state, %{kind: :conductor_owed}, {:error, reason}) do
    Logger.warning("Failed to read the tickets owed a Conductor turn; retrying next poll reason=#{inspect(reason)}")
    %{state | conductor_owed_read: false}
  end

  defp handle_tracker_task_result(%State{} = state, %{kind: :park_parents}, {:ok, parked_ids}),
    do: %{state | parked_parents: MapSet.union(state.parked_parents, MapSet.new(parked_ids))}

  # A comment, a failed park, and the close of finished parents change nothing here: the next poll
  # tries again where it needs to.
  defp handle_tracker_task_result(%State{} = state, _context, _result), do: state

  # Linear work whose answer the orchestrator needs runs in a task, so a slow or retrying Linear
  # call never holds up its callbacks, its callers or the snapshot. The context names what the
  # result is for (see handle_tracker_task_result/3), and the issues it is about, so a poll does not
  # start the same work again while it is in flight. A task that exits, or never starts, answers
  # `{:error, reason}`.
  defp start_tracker_task(%State{} = state, %{kind: kind} = context, fun) when is_function(fun, 0) do
    case start_async_task(fn -> {:tracker_task_result, fun.()} end) do
      {:ok, task} ->
        %{state | tracker_tasks: Map.put(state.tracker_tasks, task.ref, context)}

      {:error, reason} ->
        Logger.warning("Failed to start async Linear task #{kind}: #{inspect(reason)}")
        handle_tracker_task_result(state, context, {:error, reason})
    end
  end

  defp tracker_task_in_flight?(%State{tracker_tasks: tasks}, kind, issue_id) do
    Enum.any?(tasks, fn {_ref, context} -> context.kind == kind and issue_id in Map.get(context, :issue_ids, []) end)
  end

  # The test hooks that run on a bare State, with no orchestrator to receive the results, wait for
  # the tasks they started and apply each result as the orchestrator would.
  defp await_tracker_tasks(%State{tracker_tasks: tasks} = state) when map_size(tasks) == 0, do: state

  defp await_tracker_tasks(%State{tracker_tasks: tasks} = state) do
    receive do
      {ref, {:tracker_task_result, _result}} = message when is_map_key(tasks, ref) ->
        {:noreply, state} = handle_info_message(message, state)
        await_tracker_tasks(state)

      {:DOWN, ref, :process, _pid, _reason} = message when is_map_key(tasks, ref) ->
        {:noreply, state} = handle_info_message(message, state)
        await_tracker_tasks(state)
    end
  end

  defp start_async_task(fun) when is_function(fun, 0) do
    case Process.whereis(SymphonyElixir.TaskSupervisor) do
      pid when is_pid(pid) ->
        {:ok, Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fun)}

      _ ->
        {:error, :task_supervisor_unavailable}
    end
  catch
    :exit, reason -> {:error, {:task_supervisor_exit, reason}}
  end

  defp persist_retry(retry) when is_map(retry) do
    retry
    |> RunStore.put_retry()
    |> log_run_store_error("persist retry")
  end

  defp persist_codex_totals(totals) when is_map(totals) do
    totals
    |> RunStore.put_codex_totals()
    |> log_run_store_error("persist codex totals")
  end

  defp delete_persisted_retry(%State{} = state, issue_id) do
    delete_persisted_retry(state, issue_id, retry_repo_key_from_state(state, issue_id))
  end

  defp delete_persisted_retry(%State{} = state, issue_id, repo_key) do
    repo_key = repo_key_from(%{repo_key: repo_key}) || state.repo_key

    if is_binary(issue_id) do
      repo_key
      |> RunStore.delete_retry(issue_id)
      |> log_run_store_error("delete retry")
    end

    state
  end

  defp run_record(%Issue{} = issue, running_entry, status, attempt_count) do
    now = DateTime.utc_now()
    started_at = Map.get(running_entry, :started_at) || now

    %{
      run_id: Map.fetch!(running_entry, :run_id),
      repo_key: Map.fetch!(running_entry, :repo_key),
      issue_id: issue.id,
      issue_identifier: issue.identifier,
      title: issue.title,
      state: issue.state,
      status: status,
      attempt: attempt_count,
      started_at: started_at,
      ended_at: nil,
      error: nil,
      worker_host: Map.get(running_entry, :worker_host),
      verification_port: verification_port(running_entry),
      workspace_path: Map.get(running_entry, :workspace_path),
      session_id: Map.get(running_entry, :session_id),
      transcript_path: Map.get(running_entry, :transcript_path),
      codex_app_server_pid: Map.get(running_entry, :codex_app_server_pid),
      turn_count: Map.get(running_entry, :turn_count, 0),
      tokens: run_tokens(running_entry),
      reported_tokens: reported_tokens(running_entry),
      reviewer_tokens: reviewer_tokens(running_entry),
      transcript_buffer: transcript_buffer_list(running_entry),
      transcript_buffer_size: transcript_buffer_size(running_entry),
      runtime_seconds: 0,
      last_event: Map.get(running_entry, :last_codex_event),
      last_event_at: Map.get(running_entry, :last_event_at) || Map.get(running_entry, :last_codex_timestamp),
      pull_request_url: running_entry_pr_url(Map.put(running_entry, :issue, issue)),
      updated_at: now
    }
    |> Map.merge(run_profile_record(Map.get(running_entry, :run_profile)))
    |> Map.merge(reviewer_profile_record(Map.get(running_entry, :reviewer_run_profile)))
  end

  # Code Review's reviewer runs inside the Code Review run, so the run's record keeps its profile.
  defp reviewer_profile_record(nil), do: %{}
  defp reviewer_profile_record(profile), do: %{reviewer_profile: run_profile_record(profile)}

  defp run_profile_record(%{kind: kind, model: model, effort: effort} = profile),
    do: %{run_kind: Atom.to_string(kind), model: model, effort: effort, provider: Map.get(profile, :provider)}

  defp run_profile_record(nil), do: %{}

  defp run_update_from_entry(running_entry) when is_map(running_entry) do
    %{
      worker_host: Map.get(running_entry, :worker_host),
      verification_port: verification_port(running_entry),
      workspace_path: Map.get(running_entry, :workspace_path),
      session_id: Map.get(running_entry, :session_id),
      transcript_path: Map.get(running_entry, :transcript_path),
      codex_app_server_pid: Map.get(running_entry, :codex_app_server_pid),
      turn_count: Map.get(running_entry, :turn_count, 0),
      tokens: run_tokens(running_entry),
      reported_tokens: reported_tokens(running_entry),
      reviewer_tokens: reviewer_tokens(running_entry),
      transcript_buffer: transcript_buffer_list(running_entry),
      transcript_buffer_size: transcript_buffer_size(running_entry),
      runtime_seconds: running_seconds(Map.get(running_entry, :started_at), DateTime.utc_now()),
      last_event: Map.get(running_entry, :last_codex_event),
      last_event_at: Map.get(running_entry, :last_event_at) || Map.get(running_entry, :last_codex_timestamp),
      pull_request_url: running_entry_pr_url(running_entry),
      updated_at: DateTime.utc_now()
    }
  end

  defp run_tokens(running_entry) when is_map(running_entry) do
    %{
      input_tokens: entry_input_tokens(running_entry),
      uncached_input_tokens: entry_uncached_input_tokens(running_entry),
      cached_input_tokens: entry_cached_input_tokens(running_entry),
      cache_creation_input_tokens: entry_cache_creation_input_tokens(running_entry),
      output_tokens: entry_output_tokens(running_entry),
      total_tokens: entry_total_tokens(running_entry)
    }
  end

  # How far the run's current count was read (`usage_series` names it, `start_usage_series/2`): what the
  # next report of that count is measured against. It is written with the totals it is part of
  # (`run_tokens/1`), so a run taken back adds only what came since (`kept_reported_tokens/1`).
  defp reported_tokens(running_entry) when is_map(running_entry) do
    %{
      usage_series: Map.get(running_entry, :usage_series),
      uncached_input_tokens: last_reported_token(running_entry, :uncached_input),
      cached_input_tokens: last_reported_token(running_entry, :cached_input),
      cache_creation_input_tokens: last_reported_token(running_entry, :cache_creation_input),
      output_tokens: last_reported_token(running_entry, :output),
      total_tokens: last_reported_token(running_entry, :total)
    }
  end

  defp reviewer_tokens(running_entry) when is_map(running_entry) do
    %{
      input_tokens: reviewer_input_tokens(running_entry),
      uncached_input_tokens: reviewer_uncached_input_tokens(running_entry),
      cached_input_tokens: reviewer_cached_input_tokens(running_entry),
      cache_creation_input_tokens: reviewer_cache_creation_input_tokens(running_entry),
      output_tokens: reviewer_output_tokens(running_entry),
      total_tokens: reviewer_total_tokens(running_entry)
    }
  end

  defp entry_uncached_input_tokens(entry) when is_map(entry) do
    case Map.get(entry, :uncached_input_tokens) do
      value when is_integer(value) -> max(value, 0)
      _ -> max(Map.get(entry, :codex_input_tokens, 0) - Map.get(entry, :codex_cached_input_tokens, 0), 0)
    end
  end

  defp entry_input_tokens(entry) when is_map(entry) do
    if Map.has_key?(entry, :uncached_input_tokens) do
      entry_uncached_input_tokens(entry) + entry_cached_input_tokens(entry) + entry_cache_creation_input_tokens(entry)
    else
      max(Map.get(entry, :codex_input_tokens, 0), 0)
    end
  end

  defp entry_cached_input_tokens(entry) when is_map(entry),
    do: max(Map.get(entry, :cached_input_tokens, Map.get(entry, :codex_cached_input_tokens, 0)), 0)

  defp entry_cache_creation_input_tokens(entry) when is_map(entry),
    do: max(Map.get(entry, :cache_creation_input_tokens, Map.get(entry, :codex_cache_creation_input_tokens, 0)), 0)

  defp entry_output_tokens(entry) when is_map(entry),
    do: max(Map.get(entry, :output_tokens, Map.get(entry, :codex_output_tokens, 0)), 0)

  defp entry_total_tokens(entry) when is_map(entry),
    do: max(Map.get(entry, :total_tokens, Map.get(entry, :codex_total_tokens, 0)), 0)

  defp reviewer_uncached_input_tokens(entry) when is_map(entry) do
    case Map.get(entry, :reviewer_uncached_input_tokens) do
      value when is_integer(value) -> max(value, 0)
      _ -> max(Map.get(entry, :reviewer_input_tokens, 0) - Map.get(entry, :reviewer_cached_input_tokens, 0), 0)
    end
  end

  defp reviewer_input_tokens(entry) when is_map(entry) do
    if Map.has_key?(entry, :reviewer_uncached_input_tokens) do
      reviewer_uncached_input_tokens(entry) + reviewer_cached_input_tokens(entry) +
        reviewer_cache_creation_input_tokens(entry)
    else
      max(Map.get(entry, :reviewer_input_tokens, 0), 0)
    end
  end

  defp reviewer_cached_input_tokens(entry) when is_map(entry),
    do: max(Map.get(entry, :reviewer_cached_input_tokens, 0), 0)

  defp reviewer_cache_creation_input_tokens(entry) when is_map(entry),
    do: max(Map.get(entry, :reviewer_cache_creation_input_tokens, 0), 0)

  defp reviewer_output_tokens(entry) when is_map(entry),
    do: max(Map.get(entry, :reviewer_output_tokens, 0), 0)

  defp reviewer_total_tokens(entry) when is_map(entry),
    do: max(Map.get(entry, :reviewer_total_tokens, 0), 0)

  defp review_agent_enabled?(%{review_agent: %{enabled: true}}), do: true
  defp review_agent_enabled?(%{review_agent: %{enabled: false}}), do: false

  defp review_agent_enabled_for_repo(repo_key, issue \\ nil) do
    repo_key
    |> Config.settings_for_repo!()
    |> review_agent_enabled?()
  rescue
    exception in [ArgumentError, KeyError, MatchError, FunctionClauseError] ->
      log_review_agent_config_failed(repo_key, issue, exception)
      false
  end

  defp log_review_agent_config_failed(repo_key, %Issue{} = issue, exception) do
    Logger.error("review_agent_config_failed repo_key=#{log_value(repo_key)} #{issue_context(issue)} reason=#{config_exception_reason(exception)}")
  end

  defp log_review_agent_config_failed(repo_key, _issue, exception) do
    Logger.error("review_agent_config_failed repo_key=#{log_value(repo_key)} reason=#{config_exception_reason(exception)}")
  end

  defp config_exception_reason(exception) do
    "#{inspect(exception.__struct__)}: #{Exception.message(exception)}"
  end

  defp log_value(value) when is_binary(value), do: value
  defp log_value(value), do: inspect(value)

  defp verification_port(%{verification: %{port: port}}) when is_integer(port), do: port
  defp verification_port(_running_entry), do: nil

  defp new_run_id(issue_id) when is_binary(issue_id) do
    "#{issue_id}-#{System.system_time(:microsecond)}-#{System.unique_integer([:positive])}"
  end

  # A pull request's run id names its sandbox on its host, so it holds only a sandbox name's
  # characters: never the `pr:` identity's colons (`PrRun.issue_id/2`).
  defp new_pull_request_run_id(repo_key, number), do: new_run_id("pr-#{repo_key}-#{number}")

  defp attempt_count(attempt) when is_integer(attempt) and attempt > 0, do: attempt
  defp attempt_count(_attempt), do: 1

  defp terminal_status_for_reason(:timeout), do: "timeout"
  defp terminal_status_for_reason({:timeout, _reason}), do: "timeout"
  defp terminal_status_for_reason({:tool_failure_circuit_breaker, _payload}), do: "blocked"
  defp terminal_status_for_reason({:setup_block, _cause}), do: "blocked"
  defp terminal_status_for_reason({:host_held_pull_request_run, _held}), do: "held"
  defp terminal_status_for_reason(_reason), do: "failure"

  defp ignore_missing_run({:error, :run_not_found}), do: :ok
  defp ignore_missing_run(other), do: other

  defp log_run_store_error(:ok, _action), do: :ok

  defp log_run_store_error({:error, reason}, action) do
    Logger.warning("Failed to #{action}: #{inspect(reason)}")
    :ok
  end

  # Every move the orchestrator makes is recorded in the ticket's signals ledger and its event stream
  # (`TicketSignals.record/4`), best effort: a store failure must never change a transition, the
  # board or a label.
  defp record_signal(%Issue{id: issue_id} = issue, name, details) when is_binary(issue_id) do
    case issue_repo_key(issue) do
      repo_key when is_binary(repo_key) -> record_signal(repo_key, issue_id, name, details)
      _repo_key -> :ok
    end
  end

  defp record_signal(_issue, _name, _details), do: :ok

  defp record_signal(repo_key, issue_id, name, details), do: TicketSignals.record(repo_key, issue_id, name, details)

  @doc "Tells that a host has a place free it had not (a run or a GitHub job ended there): a dispatch cycle runs at once."
  @spec place_freed(GenServer.server()) :: :ok
  def place_freed(server \\ __MODULE__), do: GenServer.cast(server, :place_freed)

  @spec request_refresh() :: map() | :unavailable
  def request_refresh do
    request_refresh(__MODULE__)
  end

  @spec request_refresh(GenServer.server()) :: map() | :unavailable
  def request_refresh(server) do
    if server_available?(server) do
      GenServer.call(server, :request_refresh)
    else
      :unavailable
    end
  end

  @doc """
  Asks for a cycle on `repo_key` at once, after a move Symphony or the Director made there: the repo
  is due now, ahead of its stagger, and the next tick polls it, reads the tickets by id and
  dispatches. When the poll for a move made there less than two seconds earlier has already
  started, the repo is due again two seconds after that move instead, since that poll may have read
  Linear before this one. A cast, so a move recorded inside the orchestrator's own process never
  waits on it; `repo_key` nil asks for a poll of whatever is due.
  """
  @spec request_refresh(String.t() | nil, due: :now) :: :ok
  def request_refresh(repo_key, due: :now), do: request_refresh(__MODULE__, repo_key, due: :now)

  @spec request_refresh(GenServer.server(), String.t() | nil, due: :now) :: :ok
  def request_refresh(server, repo_key, due: :now), do: GenServer.cast(server, {:request_refresh, repo_key, :now})

  @doc """
  Tells the orchestrator that the stored queue order changed (`SymphonyElixir.RunStore.move_in_queue/2`):
  in this call it walks its last candidates again in the new order and publishes the snapshot, so
  every read of the order (`GET /api/v1/dispatch/order`, `GET /api/v1/home`) shows the move once the
  call returns, and it runs a dispatch cycle at once, so a ticket moved to the front of a free slot
  starts without waiting for a poll. `:unavailable` when no orchestrator runs.
  """
  @spec queue_changed(GenServer.server()) :: :ok | :unavailable
  def queue_changed(server \\ __MODULE__) do
    if server_available?(server), do: GenServer.call(server, :queue_changed), else: :unavailable
  end

  @doc """
  Tells the orchestrator that the slot count in `symphony.yml` changed: in this call it reads the
  config again (the new `execution.max_concurrent_agents`), walks its last candidates and publishes the
  snapshot with the new count, and runs a dispatch cycle at once, so a raised count fills the new
  slots without waiting for a poll. A lowered count stops nothing: the tickets that hold slots keep
  them, and a freed slot is not given again while the slots used reach the count
  (`SymphonyElixir.Dispatch.Slots`). Answers the slots as the reads now show them
  (`SymphonyElixir.Dispatch.Slots.read/3`); `:unavailable` when no orchestrator runs.
  """
  @spec slots_changed(GenServer.server()) :: {:ok, map()} | :unavailable
  def slots_changed(server \\ __MODULE__) do
    if server_available?(server), do: GenServer.call(server, :slots_changed), else: :unavailable
  end

  @doc """
  Tells the orchestrator that a provider's reserve in `symphony.yml` changed
  (`SymphonyElixir.ProviderReserves`): in this call it reads the reserves again and decides each
  changed provider's holds at once (`reserves_changed/2`, as a config reload does), so a state read
  made after the answer shows the new reserve. Answers the reserves now in force, by provider;
  `:unavailable` when no orchestrator runs.
  """
  @spec reserves_changed(GenServer.server()) :: {:ok, %{optional(String.t()) => float()}} | :unavailable
  def reserves_changed(server \\ __MODULE__) do
    if server_available?(server), do: GenServer.call(server, :reserves_changed), else: :unavailable
  end

  @spec pause_dispatch(String.t() | nil) :: {:ok, map()} | :unavailable | {:error, term()}
  def pause_dispatch(reason) do
    pause_dispatch(__MODULE__, reason)
  end

  @spec pause_dispatch(GenServer.server(), String.t() | nil) :: {:ok, map()} | :unavailable | {:error, term()}
  def pause_dispatch(server, reason) do
    if server_available?(server) do
      GenServer.call(server, {:pause_dispatch, reason})
    else
      :unavailable
    end
  end

  @spec resume_dispatch() :: {:ok, map()} | :unavailable | {:error, term()}
  def resume_dispatch do
    resume_dispatch(__MODULE__)
  end

  @spec resume_dispatch(GenServer.server()) :: {:ok, map()} | :unavailable | {:error, term()}
  def resume_dispatch(server) do
    if server_available?(server) do
      GenServer.call(server, :resume_dispatch)
    else
      :unavailable
    end
  end

  @doc """
  Lifts one reason of Symphony's pause and leaves the others: `{:build, version}` the update's
  pause for `version` (the menu bar app's, once that update installed, was rolled back or failed to
  launch), `:person` the Director's. Whoever set a reason lifts that reason, so a pause someone else
  set keeps dispatch paused. A reason the pause doesn't hold changes nothing; either way the answer
  is Symphony's pause as it now stands.
  """
  @spec resume_dispatch(GenServer.server(), {:build, String.t()} | :person) :: {:ok, map()} | :unavailable | {:error, term()}
  def resume_dispatch(server, reason) do
    if server_available?(server) do
      GenServer.call(server, {:resume_dispatch, reason})
    else
      :unavailable
    end
  end

  @doc """
  The menu bar app has the update to `version` downloaded and verified (`SymphonyElixir.UpdateWindow`):
  Symphony keeps dispatching and pauses on the update's `:build` reason itself at the moment it
  picks, which the app waits for to swap. A newer version replaces the one ready. Returns the update
  as the state payload's `update_window` gives it.
  """
  @spec update_ready(GenServer.server(), String.t()) :: {:ok, map()} | :unavailable | {:error, term()}
  def update_ready(server, version) when is_binary(version) do
    if server_available?(server), do: GenServer.call(server, {:update_ready, version}), else: :unavailable
  end

  @doc """
  Checks the usage-limit hold waiting on `condition` (`UsageLimit.condition/1`, for example
  `usage_limit:anthropic:all`) now rather than at its `resume_at`, because a person says the limit
  is back: a paused hold starts its canary at once, as it would at `resume_at`. A canary the
  provider allows clears the hold and every held run dispatches; a refused one pauses the hold
  again on the provider's latest reset. A person's word is a trigger, never a bypass.

  Returns Symphony's pause with the hold as it now stands (`usage_limit`, nil once it cleared:
  nothing was held, so nothing needed a canary). A hold already checking answers as it stands.
  `{:error, {:usage_limit_not_found, condition}}` when no hold waits on `condition`.

  A headroom hold (the provider at its reserve, `phase: :headroom`) was never a refusal, so nothing
  is tried: the person's word lifts it at once, the runs it held dispatch, and the answer carries
  `lifted_by: "person"`. The hold is not placed again on that window until the window resets, the
  provider's reserve changes, or the provider refuses a run.
  """
  @spec try_usage_limit_now(String.t()) :: {:ok, map()} | :unavailable | {:error, term()}
  def try_usage_limit_now(condition), do: try_usage_limit_now(__MODULE__, condition)

  @doc """
  A Claude token was just stored in Symphony (`SymphonyElixir.Infrastructure.put_claude_token/1`):
  every run signs in with it, so the Anthropic holds on a sign-in failure end at once, with their
  pause reason and question, and the runs they held dispatch. No probe run is waited for.
  """
  @spec claude_signed_in(GenServer.server()) :: :ok
  def claude_signed_in(server \\ __MODULE__) do
    if server_available?(server), do: GenServer.cast(server, :claude_signed_in)
    :ok
  end

  @spec try_usage_limit_now(GenServer.server(), String.t()) :: {:ok, map()} | :unavailable | {:error, term()}
  def try_usage_limit_now(server, condition) when is_binary(condition) do
    if server_available?(server), do: GenServer.call(server, {:try_usage_limit_now, condition}), else: :unavailable
  end

  @doc """
  Pauses dispatch for one configured repository on the Director's `reason`
  (`SymphonyElixir.Pauses.repository_reason/1`): its candidates are skipped, its running tickets
  finish their run and are not dispatched again. Returns the repository's pause as the state
  payload gives it; `{:error, :repository_not_found}` for a repository Symphony isn't configured
  with.
  """
  @spec pause_repository(String.t(), String.t() | nil) :: {:ok, map()} | :unavailable | {:error, term()}
  def pause_repository(repo_key, reason), do: pause_repository(__MODULE__, repo_key, reason)

  @spec pause_repository(GenServer.server(), String.t(), String.t() | nil) :: {:ok, map()} | :unavailable | {:error, term()}
  def pause_repository(server, repo_key, reason) do
    if server_available?(server), do: GenServer.call(server, {:pause_repository, repo_key, reason}), else: :unavailable
  end

  @doc "Clears the Director's pause of a repository, and dispatch for it starts again on the next tick."
  @spec resume_repository(String.t()) :: {:ok, map()} | :unavailable | {:error, term()}
  def resume_repository(repo_key), do: resume_repository(__MODULE__, repo_key)

  @spec resume_repository(GenServer.server(), String.t()) :: {:ok, map()} | :unavailable | {:error, term()}
  def resume_repository(server, repo_key) do
    if server_available?(server), do: GenServer.call(server, {:resume_repository, repo_key}), else: :unavailable
  end

  @doc """
  Pauses new runs on one provider (`SymphonyElixir.Harnesses.all_providers/0`) on the Director's
  reason (`SymphonyElixir.Pauses.provider_reason/1`): a new run takes its first fallback on another
  provider, one that has none waits, and a run that works goes on. Returns the provider and its
  pause; `{:error, {:provider_not_found, provider}}` for a provider no harness reaches.
  """
  @spec pause_provider(String.t()) :: {:ok, map()} | :unavailable | {:error, term()}
  def pause_provider(provider), do: pause_provider(__MODULE__, provider)

  @spec pause_provider(GenServer.server(), String.t()) :: {:ok, map()} | :unavailable | {:error, term()}
  def pause_provider(server, provider) do
    if server_available?(server), do: GenServer.call(server, {:pause_provider, provider}), else: :unavailable
  end

  @doc "Clears the Director's pause of a provider, and sends the runs that waited on it on at once."
  @spec resume_provider(String.t()) :: {:ok, map()} | :unavailable | {:error, term()}
  def resume_provider(provider), do: resume_provider(__MODULE__, provider)

  @spec resume_provider(GenServer.server(), String.t()) :: {:ok, map()} | :unavailable | {:error, term()}
  def resume_provider(server, provider) do
    if server_available?(server), do: GenServer.call(server, {:resume_provider, provider}), else: :unavailable
  end

  @spec pause_status() :: map() | :unavailable
  def pause_status do
    pause_status(__MODULE__)
  end

  @spec pause_status(GenServer.server()) :: map() | :unavailable
  def pause_status(server) do
    if server_available?(server) do
      GenServer.call(server, :pause_status)
    else
      :unavailable
    end
  end

  @doc """
  Holds the provider's runs for a usage-limit `info` hit outside an agent run, as if a run of
  `identifier` had hit it. Returns the hold.
  """
  @spec hold_for_usage_limit(GenServer.server(), map(), String.t() | nil) :: {:ok, UsageLimit.entry()} | :unavailable
  def hold_for_usage_limit(server, info, identifier) when is_map(info) do
    if server_available?(server) do
      GenServer.call(server, {:hold_for_usage_limit, info, identifier})
    else
      :unavailable
    end
  end

  @doc """
  Says that the groomed ticket `issue_id` is owed a Conductor turn outside any dispatch (a person's
  message, or a new ask of its parent): the orchestrator starts it, or keeps it until the turn in
  flight on the ticket ends. `:unavailable` when no orchestrator runs.
  """
  @spec conductor_owed(String.t()) :: :ok | :unavailable
  def conductor_owed(issue_id), do: conductor_owed(__MODULE__, issue_id)

  @spec conductor_owed(GenServer.server(), String.t()) :: :ok | :unavailable
  def conductor_owed(server, issue_id) when is_binary(issue_id) do
    if server_available?(server), do: GenServer.cast(server, {:conductor_owed, issue_id}), else: :unavailable
  end

  @doc """
  Records a usage limit a run outside the orchestrator's own ran into (a Conductor turn): the
  provider the turn was on is held as a run's limit holds it, so the next turn on it waits for the
  reset or takes a fallback. `identifier` is the ticket's. `:unavailable` when no orchestrator runs.
  """
  @spec usage_limit_seen(map(), String.t() | nil) :: :ok | :unavailable
  def usage_limit_seen(info, identifier), do: usage_limit_seen(__MODULE__, info, identifier)

  @spec usage_limit_seen(GenServer.server(), map(), String.t() | nil) :: :ok | :unavailable
  def usage_limit_seen(server, info, identifier) when is_map(info) do
    if server_available?(server), do: GenServer.cast(server, {:usage_limit_seen, info, identifier}), else: :unavailable
  end

  @spec stop_running(String.t()) :: {:ok, map()} | :unavailable | {:error, term()}
  def stop_running(issue_id_or_identifier) do
    stop_running(__MODULE__, issue_id_or_identifier)
  end

  @doc """
  Stops the live run of the Conductor's own ticket for the Conductor: no person stopped it, so nothing waits for
  their Unblock. The ticket goes on in its place in the queue at the next cycle, unless something else holds it (the
  question a watch turn asks with its stop).
  """
  @spec stop_for_conductor(String.t()) :: {:ok, map()} | :unavailable | {:error, term()}
  def stop_for_conductor(issue_id_or_identifier), do: stop_running(__MODULE__, issue_id_or_identifier, by: :conductor)

  @doc """
  Stops the ticket's live run, as an operator stop (the ticket is paused until a person unblocks it; one the
  Conductor makes, `by: :conductor`, pauses nothing: `stop_for_conductor/1`, nor does one of a person's move
  of the ticket to another phase, `by: :move`),
  and answers `stopped: false` when no run works on it. With `free_slot: true` it is a person's Stop
  (`POST /api/v1/control/stop`): the ticket's slot is free in this call (`slot` in the answer), a
  ticket that holds a slot with no live run is stopped and paused the same way, a stopped
  sub-ticket goes to the head of its epic and the epic to the head of the queue, and the open
  streams get a queue notice at once. Without it (a Conductor stop, a Director move's stop) the slot
  is judged at the next cycle (`SymphonyElixir.Dispatch.Slots.releases?/2`).
  """
  def stop_running(server, issue_id_or_identifier, opts \\ [])

  @spec stop_running(GenServer.server(), String.t(), keyword()) :: {:ok, map()} | :unavailable | {:error, term()}
  def stop_running(server, issue_id_or_identifier, opts) when is_binary(issue_id_or_identifier) and is_list(opts) do
    if server_available?(server) do
      GenServer.call(server, {:stop_running, issue_id_or_identifier, opts})
    else
      :unavailable
    end
  end

  def stop_running(_server, _issue_id_or_identifier, _opts), do: {:error, :invalid_issue_id}

  @spec dispatch_pr(String.t(), keyword()) :: {:ok, map()} | :unavailable | {:error, term()}
  def dispatch_pr(target, opts \\ []) do
    dispatch_pr(__MODULE__, target, opts)
  end

  @spec dispatch_pr(GenServer.server(), String.t(), keyword()) :: {:ok, map()} | :unavailable | {:error, term()}
  def dispatch_pr(server, target, opts) when is_binary(target) and is_list(opts) do
    if server_available?(server) do
      GenServer.call(server, {:dispatch_pr, target, opts})
    else
      :unavailable
    end
  end

  def dispatch_pr(_server, _target, _opts), do: {:error, :invalid_pr_target}

  @doc """
  Starts the ticket's run for its current phase at once (`POST /api/v1/control/start`): a queue
  move, never one over the slot count (`SymphonyElixir.Dispatch.Slots`). The ticket goes to the head
  of its scope in the queue and takes a slot in this call: the one `opts[:slot]` names (a number
  from 1 to the slot count), else a free one, else the one taken most recently. A slot that is held
  is taken over: every run working through it stops (its pull request stays open), its holder gives
  it up and goes to the head of the queue, number 1, and is not paused, so it takes the next free
  slot. A ticket that holds a slot already, or runs through its ancestor's slot no other sub-ticket
  uses, starts in it and stays where it is in the queue; a sub-ticket whose ancestor's slot another
  sub-ticket works through swaps with it (the stopped one is the next to come). The answer adds the
  slot's number (`slot`) and, when one was taken over, its holder (`displaced_issue_identifier`), and
  the open streams get a queue notice (`order`, `slots`) at once. A ticket in `Todo` is claimed
  (`In Progress`) first. Refused, starting
  nothing, while Symphony is paused, while the ticket's repository is paused, while the ticket has an open Question, or while a run is already working on it — the
  error names which (`SymphonyElixir.StartNow`), and a ticket in Backlog is refused with "move it
  first". The run is the one the PR watcher decided: a ticket whose PR needs a CI Fix run (a
  conflict, a red head) is sent to CI Fix by the watcher first and gets that run, and a review or QA
  run never starts on a PR that conflicts with its base (`SymphonyElixir.StartNow.follow/2`). A named
  slot outside the slot count, or no slot to take (every one used by a pull request's run), is
  refused too, and so is a ticket in a slot another ticket's run works in (the refusal names that
  ticket and its run, and the ticket goes on by itself after it); a named slot whose number a
  sub-ticket on an extra slot holds gives a free number instead. A refused start changes no slot and
  no place in the queue. The Linear calls run
  in the caller, not in the orchestrator. The holds a person's start overrides
  (`SymphonyElixir.Pauses.overridden_by_start?/1`) are cleared before the run starts.
  """
  @spec start_issue(String.t(), String.t() | nil) :: {:ok, map()} | :unavailable | {:error, term()}
  def start_issue(identifier, note), do: start_issue(__MODULE__, identifier, note)

  def start_issue(server, identifier, note, opts \\ [])

  @spec start_issue(GenServer.server(), String.t(), String.t() | nil, keyword()) :: {:ok, map()} | :unavailable | {:error, term()}
  def start_issue(server, identifier, note, opts) when is_binary(identifier) and (is_binary(note) or is_nil(note)) and is_list(opts) do
    if server_available?(server) do
      with {:ok, %Issue{} = issue} <- fetch_issue_to_start(identifier),
           :ok <- refute_start(server, issue),
           {:ok, issue} <- StartNow.follow(issue, fetch: &fetch_issue_to_start/1),
           {:ok, issue} <- claim_for_start(issue) do
        :ok = clear_holds_overridden_by_start(issue)
        GenServer.call(server, start_message(issue, note, Keyword.get(opts, :slot)))
      end
    else
      :unavailable
    end
  end

  def start_issue(_server, _identifier, _note, _opts), do: {:error, :invalid_issue_id}

  # A person's start overrides the holds that kept the ticket from starting
  # (`SymphonyElixir.Pauses.overridden_by_start?/1`: a self-heal fix ticket's wait, a block report's
  # wait on another ticket, a reason the Director may release), so they are cleared through Pauses,
  # by the Director, each with its event, before the run starts: no hold is left standing over it. A
  # clear that fails is logged; the start goes on.
  defp clear_holds_overridden_by_start(%Issue{id: issue_id, repo_key: repo_key, identifier: identifier}) when is_binary(repo_key) do
    ticket = {:ticket, repo_key, issue_id}

    with {:error, reason} <- Pauses.clear_reasons(ticket, &Pauses.overridden_by_start?/1, by: Pauses.director()) do
      Logger.warning("Start now could not clear the holds of #{identifier}: #{inspect(reason)}")
    end

    :ok
  end

  defp clear_holds_overridden_by_start(_issue), do: :ok

  defp start_message(issue, note, nil), do: {:start_issue, issue, note}
  defp start_message(issue, note, slot), do: {:start_issue, issue, note, slot}

  @spec snapshot() :: map() | :timeout | :unavailable
  def snapshot, do: snapshot(__MODULE__, 15_000)

  @spec snapshot(GenServer.server(), timeout()) :: map() | :timeout | :unavailable
  def snapshot(server, timeout) do
    case snapshot_cache_entry(server) do
      {:ok, %{snapshot: snapshot}} ->
        snapshot

      :missing ->
        snapshot_via_call(server, timeout)
    end
  end

  @spec snapshot_cache_entry() ::
          {:ok, %{snapshot: map(), monotonic_ms: integer(), system_ms: integer()}} | :missing
  def snapshot_cache_entry, do: snapshot_cache_entry(__MODULE__)

  @spec snapshot_cache_entry(GenServer.server()) ::
          {:ok, %{snapshot: map(), monotonic_ms: integer(), system_ms: integer()}} | :missing
  def snapshot_cache_entry(server) do
    with {:ok, owner} <- snapshot_table_owner(),
         true <- snapshot_owner_matches?(server, owner),
         [{@snapshot_key, snapshot, monotonic_ms, system_ms}] <- :ets.lookup(@snapshot_table, @snapshot_key),
         true <- is_map(snapshot) and is_integer(monotonic_ms) and is_integer(system_ms) do
      {:ok, %{snapshot: snapshot, monotonic_ms: monotonic_ms, system_ms: system_ms}}
    else
      _ -> :missing
    end
  rescue
    ArgumentError -> :missing
  end

  @doc """
  How well the orchestrator keeps up, for `/api/v1/state`: its message queue, the age of the
  snapshot it last published, and how long that snapshot took to build, in total and for the parts
  that read other processes or the run store. A field is nil when it isn't known.
  """
  @spec diagnostics(GenServer.server()) :: %{
          message_queue_len: non_neg_integer() | nil,
          snapshot_age_ms: non_neg_integer() | nil,
          snapshot_build_ms: non_neg_integer() | nil,
          snapshot_parts_ms: %{optional(atom()) => non_neg_integer()}
        }
  def diagnostics(server \\ __MODULE__) do
    age_ms =
      case snapshot_cache_entry(server) do
        {:ok, %{system_ms: system_ms}} -> max(System.system_time(:millisecond) - system_ms, 0)
        :missing -> nil
      end

    {build_ms, parts_ms} = snapshot_timing(server)

    %{
      message_queue_len: message_queue_len(server),
      snapshot_age_ms: age_ms,
      snapshot_build_ms: build_ms,
      snapshot_parts_ms: parts_ms
    }
  end

  defp message_queue_len(server) do
    with pid when is_pid(pid) <- GenServer.whereis(server),
         {:message_queue_len, len} <- Process.info(pid, :message_queue_len) do
      len
    else
      _dead -> nil
    end
  end

  defp snapshot_timing(server) do
    with {:ok, owner} <- snapshot_table_owner(),
         true <- snapshot_owner_matches?(server, owner),
         [{@snapshot_timing_key, build_ms, parts_ms}] <- :ets.lookup(@snapshot_table, @snapshot_timing_key) do
      {build_ms, parts_ms}
    else
      _missing -> {nil, %{}}
    end
  end

  defp snapshot_via_call(server, timeout) do
    if server_available?(server) do
      try do
        GenServer.call(server, :snapshot, timeout)
      catch
        :exit, {:timeout, _} -> :timeout
        :exit, _ -> :unavailable
      end
    else
      :unavailable
    end
  end

  defp server_available?(server) when is_pid(server), do: Process.alive?(server)
  defp server_available?(server) when is_atom(server), do: is_pid(Process.whereis(server))
  defp server_available?(_server), do: false

  defp snapshot_table_owner do
    case :ets.info(@snapshot_table, :owner) do
      owner when is_pid(owner) -> {:ok, owner}
      _ -> :missing
    end
  rescue
    ArgumentError -> :missing
  end

  defp snapshot_owner_matches?(server, owner) when is_pid(server), do: server == owner
  defp snapshot_owner_matches?(server, owner) when is_atom(server), do: Process.whereis(server) == owner
  defp snapshot_owner_matches?(_server, _owner), do: false

  defp ensure_snapshot_table do
    case :ets.info(@snapshot_table, :owner) do
      :undefined ->
        :ets.new(@snapshot_table, [
          :named_table,
          :public,
          read_concurrency: true
        ])

        :ok

      owner when owner == self() ->
        :ok

      owner ->
        Logger.warning("snapshot table owned by another process",
          existing_owner: inspect(owner),
          self: inspect(self())
        )

        :ok
    end
  end

  defp publish_snapshot(%State{} = state) do
    with {:ok, owner} <- snapshot_table_owner(),
         true <- owner == self() do
      monotonic_ms = System.monotonic_time(:millisecond)
      system_ms = System.system_time(:millisecond)
      # One read of the config for the whole build: its parts ask for the settings of each repository
      # and ticket, and the build only reads.
      Config.pinned(fn ->
        {snapshot, parts_ms} = build_snapshot(state, DateTime.utc_now(), monotonic_ms)
        build_ms = System.monotonic_time(:millisecond) - monotonic_ms
        :ets.insert(@snapshot_table, [{@snapshot_key, snapshot, monotonic_ms, system_ms}, {@snapshot_timing_key, build_ms, parts_ms}])
        log_slow_snapshot_build(build_ms, parts_ms)
        SituationRecorder.snapshot_published(snapshot)
      end)
    else
      _ -> :ok
    end
  rescue
    ArgumentError -> :ok
  end

  defp schedule_snapshot_publish(delay_ms) when is_integer(delay_ms) and delay_ms > 0 do
    Process.send_after(self(), :publish_snapshot, delay_ms)
    :ok
  end

  defp schedule_snapshot_publish(_delay_ms), do: :ok

  defp snapshot_publish_interval_ms do
    Config.settings!().observability
    |> Map.get(:snapshot_publish_ms, @default_snapshot_publish_ms)
    |> case do
      interval_ms when is_integer(interval_ms) and interval_ms > 0 -> interval_ms
      _ -> @default_snapshot_publish_ms
    end
  end

  # The Director's Pause is a reason of Symphony's own pause: theirs, or the app's update to a
  # version (`Pauses.dispatch_reason/1`).
  defp handle_call_message({:pause_dispatch, reason}, _from, state) do
    already_paused? = operator_paused?(state)

    case Pauses.set(:symphony, Pauses.dispatch_reason(reason), set_by: @director_setter) do
      {:ok, _pause} ->
        pause = symphony_pause_status()

        if already_paused? do
          Logger.info("Operator pause requested while dispatch is already paused reason=#{inspect(pause.reason)} paused_at=#{inspect(pause.paused_at)}")
        else
          Logger.warning("Operator paused dispatch reason=#{inspect(pause.reason)} paused_at=#{inspect(pause.paused_at)}")
        end

        notify_dashboard()
        {:reply, {:ok, pause}, %{state | operator_pause_logged: true}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  # Resume clears the Director's reason and an update's: the app resumes once its update installed
  # or was postponed. A usage limit's reason stays with its hold, so a pause held only by reasons
  # Resume can't clear answers that nothing was lifted, with those reasons, rather than an ok that
  # changed nothing. Try Now (`try_usage_limit_now/2`) is what checks a usage limit early.
  defp handle_call_message(:resume_dispatch, _from, state) do
    case unliftable_pause(symphony_pause()) do
      nil -> resume_dispatch_reasons(%{state | update_window: UpdateWindow.lifted(state.update_window, state.clock.())}, &(&1.kind in [:person, :build]))
      pause -> {:reply, {:error, {:nothing_to_resume, Pauses.dispatch_status(pause).reasons}}, state}
    end
  end

  # Lifting an update's pause for its version calls that update off: the app does so on Cancel
  # Update, and once the update installed or failed.
  defp handle_call_message({:resume_dispatch, reason}, _from, state) do
    resume_dispatch_reasons(disarm_update(state, reason), &lifted_by?(&1, reason))
  end

  defp handle_call_message({:update_ready, version}, _from, state) do
    previous = state.update_window
    window = UpdateWindow.arm(previous, version, state.clock.())
    state = %{state | update_window: window}

    case retarget_update_pause(previous, window) do
      :ok ->
        if previous != window, do: Logger.info("Update ready version=#{window.version} phase=#{window.phase}")
        state = check_update_window(state)
        notify_dashboard()
        {:reply, {:ok, UpdateWindow.status(state.update_window)}, schedule_tick(state, 0)}

      {:error, reason} ->
        {:reply, {:error, reason}, %{state | update_window: previous}}
    end
  end

  defp handle_call_message({:try_usage_limit_now, condition}, _from, state) do
    case Enum.find(state.usage_limits, fn {_key, entry} -> UsageLimit.condition(entry) == condition end) do
      {key, %{phase: :paused} = entry} ->
        state = check_usage_limit_now(state, key, entry, &recorded_issues_by_ids/1)
        notify_dashboard()
        {:reply, {:ok, usage_limit_check_payload(state, key)}, state}

      {key, %{phase: :canary}} ->
        {:reply, {:ok, usage_limit_check_payload(state, key)}, state}

      {key, %{phase: :headroom} = entry} ->
        state = lift_usage_headroom(state, key, entry)
        notify_dashboard()
        {:reply, {:ok, state |> usage_limit_check_payload(key) |> Map.put(:lifted_by, "person")}, state}

      nil ->
        {:reply, {:error, {:usage_limit_not_found, condition}}, state}
    end
  end

  defp handle_call_message({:hold_for_usage_limit, info, identifier}, _from, state) do
    {state, entry} = put_usage_limit(state, info, identifier)
    notify_dashboard()
    {:reply, {:ok, entry}, state}
  end

  defp handle_call_message({:pause_repository, repo_key, reason}, _from, state) do
    with :ok <- configured_repository(repo_key),
         {:ok, pause} <- Pauses.set({:repository, repo_key}, Pauses.repository_reason(reason), set_by: @director_setter) do
      Logger.warning("Operator paused dispatch for repo_key=#{repo_key} reason=#{inspect(Pauses.repository_skip_reason(pause))}")
      notify_dashboard()
      {:reply, {:ok, repository_status(repo_key, pause)}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp handle_call_message({:resume_repository, repo_key}, _from, state) do
    with :ok <- configured_repository(repo_key),
         {:ok, pause} <- Pauses.clear_reasons({:repository, repo_key}, &(&1.kind == :person), by: @director_setter) do
      Logger.warning("Operator resumed dispatch for repo_key=#{repo_key}")
      notify_dashboard()
      {:reply, {:ok, repository_status(repo_key, pause)}, schedule_tick(state, 0)}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp handle_call_message({:pause_provider, provider}, _from, state) do
    with :ok <- known_provider(provider),
         {:ok, pause} <- Pauses.set({:provider, provider}, Pauses.provider_reason(provider), set_by: @director_setter) do
      Logger.warning("Operator paused new runs on provider=#{provider}")
      notify_dashboard()
      {:reply, {:ok, provider_status(provider, pause)}, %{state | paused_providers: MapSet.put(state.paused_providers, provider)}}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp handle_call_message({:resume_provider, provider}, _from, state) do
    with :ok <- known_provider(provider),
         {:ok, pause} <- Pauses.clear_reasons({:provider, provider}, &(&1.kind == :person), by: @director_setter) do
      Logger.warning("Operator resumed new runs on provider=#{provider}")
      notify_dashboard()
      paused_providers = if(pause, do: state.paused_providers, else: MapSet.delete(state.paused_providers, provider))
      state = release_provider_held_retries(%{state | paused_providers: paused_providers}, provider)
      {:reply, {:ok, provider_status(provider, pause)}, schedule_tick(state, 0)}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp handle_call_message(:pause_status, _from, state) do
    {:reply, symphony_pause_status(), state}
  end

  defp handle_call_message({:dispatch_pr, target, opts}, _from, state) do
    state = refresh_runtime_config(state)

    case do_dispatch_pr(state, target, opts) do
      {:ok, result, next_state} ->
        notify_dashboard()
        {:reply, {:ok, result}, next_state}

      {:error, reason, next_state} ->
        {:reply, {:error, reason}, next_state}
    end
  end

  # Start now (`start_issue/4`): the ticket takes a slot and its run for the current phase is
  # dispatched in this call. The orchestrator checks the same refusals the caller checked — a run
  # already working on the ticket only it knows — so a click that races a change still refuses.
  defp handle_call_message({:start_issue, %Issue{} = issue, note}, from, state),
    do: handle_call_message({:start_issue, issue, note, nil}, from, state)

  defp handle_call_message({:start_issue, %Issue{} = issue, note, slot}, _from, state) do
    unmet = DependsOn.start_refusal(issue.identifier, issue.id, BuildInfo.current(), state.update_hold_cache)
    checked = StartNow.check(start_facts(issue, Map.has_key?(state.running, issue.id), unmet))

    # The ticket's own repository, or its record's: never the primary one, which would run it in a
    # checkout of another repository (MOT-104, TP-1566).
    case {checked, issue_repo_key(issue) || RunStore.ticket_repo_key(issue.id)} do
      {{:error, reason}, _repo_key} ->
        {:reply, {:error, {:start_refused, reason}}, state}

      {:ok, nil} ->
        {:reply, {:error, {:start_refused, StartNow.no_repository_reason()}}, state}

      {:ok, repo_key} ->
        issue = freeze_issue_repo_key(issue, repo_key)

        case start_slot(state, issue, slot) do
          {:ok, plan, slot_state} -> start_reply(slot_state, issue, repo_key, note, plan)
          {:error, reason} -> {:reply, {:error, {:start_refused, reason}}, state}
        end
    end
  end

  defp handle_call_message({:stop_running, issue_id_or_identifier}, from, state),
    do: handle_call_message({:stop_running, issue_id_or_identifier, []}, from, state)

  defp handle_call_message({:stop_running, issue_id_or_identifier, opts}, _from, state) do
    free_slot? = Keyword.get(opts, :free_slot, false)

    case find_running_issue(state.running, issue_id_or_identifier) do
      {issue_id, running_entry} ->
        session_id = running_entry_session_id(running_entry)
        repo_key = running_repo_key(state, running_entry)
        by = Keyword.get(opts, :by, :person)
        Logger.warning("#{stopper(by)} stopping running agent issue_id=#{issue_id} issue_identifier=#{running_entry.identifier} session_id=#{session_id}")

        # The ticket didn't end, so its workspace stays as it is, uncommitted changes included: the
        # next run continues in it (`SymphonyElixir.WorkspaceRemoval`).
        state =
          terminate_running_issue(state, issue_id,
            status: "stopped",
            error: stopped_error(by),
            track_completed_run: true
          )

        state =
          if by == :person,
            do: mark_operator_stop(state, issue_id, running_entry, repo_key),
            else: request_cycle(state)

        {state, slot} =
          if free_slot?, do: free_stopped_slot(state, issue_id, running_entry.identifier), else: {state, %{}}

        notify_dashboard()

        {:reply,
         {:ok,
          Map.merge(
            %{
              stopped: true,
              issue_id: issue_id,
              issue_identifier: running_entry.identifier,
              repo_key: repo_key,
              session_id: session_id
            },
            slot
          )}, state}

      nil when free_slot? ->
        stop_slot_holder(state, issue_id_or_identifier)

      nil ->
        {:reply, {:ok, %{stopped: false, issue_id: issue_id_or_identifier}}, state}
    end
  end

  defp handle_call_message(:queue_changed, _from, state) do
    {:reply, :ok, state |> rewalk_dispatch_order() |> request_cycle()}
  end

  # The settings dispatch compares after a reload are taken here too, so the reload the write
  # announces (`Config.Cache.invalidate/1`) finds them unchanged and asks for no second cycle.
  defp handle_call_message(:slots_changed, _from, state) do
    state = rewalk_dispatch_order(%{refresh_runtime_config(state) | dispatch_settings: Settings.read()})
    {:reply, {:ok, dispatch_order_slots(state)}, request_cycle(state)}
  end

  # The reload the write announces (`Config.Cache.invalidate/1`) then finds the reserves unchanged
  # and decides nothing a second time.
  defp handle_call_message(:reserves_changed, _from, state) do
    state = reserves_changed(state, read_reserves())
    {:reply, {:ok, state.reserves}, state}
  end

  defp handle_call_message(:request_refresh, _from, state) do
    {coalesced, state} = request_poll(state)

    {:reply,
     %{
       queued: true,
       coalesced: coalesced,
       requested_at: DateTime.utc_now(),
       operations: ["poll", "reconcile"]
     }, state}
  end

  defp handle_call_message(:snapshot, _from, state) do
    state = refresh_runtime_config(state)
    {snapshot, _parts_ms} = build_snapshot(state, DateTime.utc_now(), System.monotonic_time(:millisecond))

    {:reply, snapshot, state}
  end

  # A person's Stop on a ticket that holds a slot with no live run (between its runs, or waiting):
  # it is paused as an operator stop, so it does not start again by itself, and its slot is free in
  # this call (`free_stopped_slot/3`). A ticket that holds no slot and has no run is not stopped.
  defp stop_slot_holder(%State{} = state, issue_id_or_identifier) do
    holder? = fn {issue_id, holder} -> issue_id_or_identifier in [issue_id, holder.identifier] end

    case Enum.find(state.slot_holders, holder?) do
      {issue_id, %{identifier: identifier} = holder} ->
        repo_key = Map.get(holder, :repo_key) || state.repo_key
        Logger.warning("Operator stopping slot holder with no live run issue_id=#{issue_id} issue_identifier=#{identifier}")
        {_coalesced, state} = state |> pause_operator_stop(issue_id, identifier, repo_key) |> request_poll()
        {state, slot} = free_stopped_slot(state, issue_id, identifier)
        notify_dashboard()

        payload = %{
          stopped: true,
          issue_id: issue_id,
          issue_identifier: identifier,
          repo_key: repo_key,
          session_id: nil
        }

        {:reply, {:ok, Map.merge(payload, slot)}, state}

      nil ->
        {:reply, {:ok, %{stopped: false, issue_id: issue_id_or_identifier}}, state}
    end
  end

  # A person's Stop frees the stopped ticket's slot in the call (`release_slot/3` asks for a cycle,
  # which gives it in the queue's order). A stopped sub-ticket goes back to the head of its epic, and
  # the epic, and any ancestor between, to the head of its scope: the top-level one becomes number 1.
  # A top-level ticket keeps its place. The open streams hear of the change at once. Answers the
  # freed slot's number (`slot`) when it held one.
  defp free_stopped_slot(%State{} = state, issue_id, identifier) do
    case Map.fetch(state.slot_holders, issue_id) do
      {:ok, holder} ->
        state = refresh_slot_parents(state, [])
        chain = Slots.ancestors(issue_id, state.slot_parents)
        state = state |> release_slot(issue_id, "a person stopped it") |> rewalk_dispatch_order()
        moved? = chain != [] and Enum.reduce([issue_id | chain], false, &(move_to_head(&1) or &2))
        notice = %{issue_id: issue_id, issue_identifier: identifier, by: "stop", slot: Map.get(holder, :slot)}
        if moved?, do: ObservabilityPubSub.broadcast_queue_change("order", notice)
        ObservabilityPubSub.broadcast_queue_change("slots", notice)
        {state, %{slot: Map.get(holder, :slot)}}

      :error ->
        {state, %{}}
    end
  end

  # The start's answer once its refusals are past: the slot it took (`slot`, and the ticket that
  # held it, `displaced_issue_identifier`, when it took one over) and the run it started, or the
  # failure that leaves the ticket a normal candidate for the next dispatch pass, holding its slot.
  # A start that changed a slot or the order tells the open streams at once.
  defp start_reply(state, issue, repo_key, note, plan) do
    {state, plan} = place_start(state, issue, repo_key, plan)
    state = rewalk_dispatch_order(state)
    displaced = Enum.map(plan.displaced, & &1.identifier)
    number = slot_number(state, issue.id)
    notice = %{issue_id: issue.id, issue_identifier: issue.identifier, by: "start", slot: number, displaced: displaced}
    if plan.moved?, do: ObservabilityPubSub.broadcast_queue_change("order", notice)
    if plan.taken? or displaced != [], do: ObservabilityPubSub.broadcast_queue_change("slots", notice)
    slot = if displaced == [], do: %{slot: number}, else: %{slot: number, displaced_issue_identifier: hd(displaced)}

    case start_run(state, issue, repo_key, note) do
      {:ok, run_id, next_state} ->
        {:reply,
         {:ok,
          Map.merge(
            %{
              started: true,
              issue_id: issue.id,
              issue_identifier: issue.identifier,
              repo_key: repo_key,
              run_id: run_id,
              session_id: nil
            },
            slot
          )}, next_state}

      {:error, reason, next_state} ->
        {:reply, {:error, {:start_failed, reason}}, next_state}
    end
  end

  # The slot a Start takes (`SymphonyElixir.Dispatch.Slots`), never one over the count: as the plan
  # `place_start/4` carries out. A ticket that holds a slot, or runs through its ancestor's slot no
  # other sub-ticket uses, starts in it (a named slot is ignored). A sub-ticket whose ancestor's slot
  # another sub-ticket works through swaps with it unless it names another slot. Any other takes the
  # named slot (taken over when held), else a free one, else the one taken most recently. A ticket whose
  # slot another ticket's run works in side by side (`find_side_by_side_run/2`) is refused, as the pass
  # would hold it: the answer names that ticket and its run.
  defp start_slot(%State{} = state, %Issue{id: issue_id} = issue, named) do
    state = refresh_slot_parents(state, [issue])
    occupied = occupied_slot_ids(state)
    via = Slots.through(issue_id, occupied, state.slot_parents)

    case shared_slot_refusal(state, issue, named, via) do
      nil -> choose_start_slot(state, issue_id, named, via, occupied)
      refusal -> {:error, refusal}
    end
  end

  defp choose_start_slot(%State{slot_parents: parents} = state, issue_id, named, via, occupied) do
    cond do
      holds_slot?(state, issue_id) ->
        {:ok, start_plan(slot_number(state, issue_id), [], false), state}

      is_integer(named) and (named < 1 or named > max_total(state)) ->
        {:error, "There is no slot #{named}: Symphony works #{max_total(state)} at once."}

      via ->
        start_through(state, issue_id, named, via, occupied, parents)

      true ->
        take_any_slot(state, issue_id, named, occupied, parents)
    end
  end

  # Why a Start waits for another ticket's run in the slot it would start in; nil when none works
  # there, or when it names another slot and holds none.
  defp shared_slot_refusal(%State{} = state, %Issue{id: issue_id, identifier: identifier}, named, via) do
    working_id = find_side_by_side_run(state, issue_id)

    if working_id && (holds_slot?(state, issue_id) or named in [nil, slot_number(state, via)]) do
      entry = Map.fetch!(state.running, working_id)
      run = "#{entry.run_profile.kind} run (#{Map.get(entry, :run_id)})"

      "#{identifier} waits for #{slot_identifier(state, working_id)}: its #{run} works in slot #{slot_number(state, working_id)}, " <>
        "which #{identifier} shares. #{identifier} goes on by itself, in its turn, once that run ends."
    end
  end

  # A sub-ticket whose ancestor holds a slot (`via`): it runs through it at no cost, swaps with the
  # sub-ticket working through it unless it names another slot, or else takes a slot of its own. A swap
  # gives it the number of the sub-ticket it stops, as another one may work in the ancestor's own.
  defp start_through(%State{} = state, issue_id, named, via, occupied, parents) do
    via_number = slot_number(state, Slots.owner(via, occupied, parents))
    victim = (is_nil(named) or named == via_number) && swap_victim(state, issue_id, via, occupied, parents)

    cond do
      slot_cost(state, issue_id) == 0 ->
        {:ok, start_plan(via_number, [], true), state}

      victim ->
        {:ok, start_plan(slot_number(state, victim), displaced(state, victim, occupied, parents), true, true), state}

      true ->
        take_any_slot(state, issue_id, named, occupied, parents)
    end
  end

  defp take_any_slot(%State{} = state, issue_id, named, occupied, parents) do
    owners = owners(state, issue_id, occupied, parents)
    free? = available_slots(state) > 0

    case takeover_victim(state, owners, named, free?) do
      nil when not free? ->
        {:error, "Every slot is taken by a run that can't be stopped for it; try again once one ends."}

      nil ->
        {:ok, start_plan(unshared_number(state, named, []), [], true), state}

      victim ->
        displaced = displaced(state, victim, occupied, parents)
        number = unshared_number(state, named, displaced) || slot_number(state, victim)
        {:ok, start_plan(number, displaced, true), state}
    end
  end

  # The slot number a Start names, when no ticket but the ones it displaces holds it; nil otherwise (a
  # sub-ticket on an extra slot has it), so two tickets never share a number they were not lent: the
  # Start then takes the lowest number no holder uses, or the one of the slot it takes over.
  defp unshared_number(%State{} = state, named, displaced) do
    kept = Map.drop(state.slot_holders, Enum.map(displaced, & &1.issue_id))
    if Enum.any?(kept, fn {_id, holder} -> Map.get(holder, :slot) == named end), do: nil, else: named
  end

  # The holder a Start takes the slot of: the named slot's holder, none while a slot is free, else
  # the one that took its slot most recently.
  defp takeover_victim(%State{} = state, owners, named, free?) do
    case named && Enum.find(owners, fn {id, _since} -> slot_number(state, id) == named end) do
      {id, _since} -> id
      _none when free? -> nil
      _none -> Slots.takeover(owners)
    end
  end

  defp start_plan(number, displaced, taken?, swap? \\ false),
    do: %{number: number, displaced: displaced, taken?: taken?, swap?: swap?, moved?: false}

  # The tickets whose own slot it is (`Slots.owner/3`) and that a Start may take over, with since when
  # they hold it: not the started ticket, and not a pull request's run, which holds no ticket's slot.
  defp owners(%State{} = state, issue_id, occupied, parents) do
    for id <- occupied,
        id != issue_id,
        Slots.owner(id, occupied, parents) == id,
        not pr_run_entry?(Map.get(state.running, id)) do
      {id, slot_since(state, id)}
    end
  end

  defp slot_since(%State{} = state, issue_id),
    do: Map.get(Map.get(state.slot_holders, issue_id, %{}), :since) || Map.get(Map.get(state.running, issue_id, %{}), :started_at)

  # The other sub-ticket a sub-ticket swaps with in its ancestor's slot: of the ones working through
  # `via`, the one that took it most recently.
  defp swap_victim(%State{} = state, issue_id, via, occupied, parents) do
    occupied
    |> Enum.filter(&(&1 != issue_id and Slots.through(&1, occupied, parents) == via))
    |> Enum.map(&{&1, slot_since(state, &1)})
    |> Slots.takeover()
  end

  # What taking over `victim`'s slot stops: it, every ticket working through it and every one working in
  # it side by side (`Slots.list_side_by_side_holders/3`), the victim last
  # (it goes to the head of the queue after them), each with its identifier and the ancestors it
  # runs through, which go to the head of their scope with it.
  defp displaced(%State{} = state, victim, occupied, parents) do
    side_by_side = Slots.list_side_by_side_holders(victim, state.slot_holders, parents)

    (Slots.working_through(victim, occupied, parents) ++ side_by_side)
    |> Enum.sort_by(&(&1 == victim))
    |> Enum.map(&%{issue_id: &1, identifier: slot_identifier(state, &1)})
  end

  defp slot_identifier(%State{} = state, issue_id),
    do: Map.get(Map.get(state.slot_holders, issue_id, %{}), :identifier) || Map.get(Map.get(state.running, issue_id, %{}), :identifier)

  # Carries out the start's plan before its run is dispatched: the started ticket goes to the head of
  # its scope, each displaced ticket's run stops (its pull request stays open, and it is not paused:
  # no person stopped it), its slot is free and it goes to the head of its scope, above the started
  # one; then the started ticket takes its slot, so the slots used never pass the count.
  defp place_start(%State{} = state, %Issue{} = issue, repo_key, plan) do
    # A swap leaves the started sub-ticket first and the one it stopped first to come after it.
    moved? = plan.taken? and not plan.swap? and move_to_head(issue.id)

    state =
      Enum.reduce(plan.displaced, state, fn %{issue_id: issue_id, identifier: identifier}, state ->
        Logger.info("Start takes the slot of issue_id=#{issue_id} issue_identifier=#{identifier} for #{issue_context(issue)}")

        state
        |> terminate_running_issue(issue_id,
          status: "stopped",
          error: "#{issue.identifier} took the run's slot.",
          track_completed_run: true
        )
        |> release_slot(issue_id, "#{issue.identifier} took its slot")
      end)

    moved? = Enum.reduce(plan.displaced, moved?, &(move_to_head(&1.issue_id) or &2))
    moved? = (plan.swap? and move_to_head(issue.id)) or moved?
    state = if plan.taken?, do: take_slot(state, issue, repo_key, plan.number, false), else: state
    {state, %{plan | moved?: moved?}}
  end

  # The ticket goes to the head of its scope in the stored queue (`RunStore.move_in_queue/2`); false
  # when it holds no place there (a ticket with no record) or the store refused the write.
  defp move_to_head(issue_id) do
    case RunStore.move_in_queue(issue_id, :top) do
      :ok ->
        true

      {:error, reason} ->
        Logger.info("Start could not move issue_id=#{issue_id} to the head of the queue: #{inspect(reason)}")
        false
    end
  end

  # The Start now dispatch itself, once its slot is taken (`place_start/4`), outside the dispatch
  # pass. A worker host is used when one has a slot, else the run starts locally, since a start
  # never waits for capacity. Its failures are the caller's answer, never a silently scheduled retry — only the
  # agent spawn's own failure schedules one, the answer says so, and the state it returns keeps that
  # retry.
  defp start_run(%State{} = state, %Issue{} = issue, repo_key, note) do
    worker_host = start_worker_host(state)
    run_id = new_run_id(issue.id)
    settings = Config.settings_for_repo!(repo_key)

    case Verification.allocate_for_dispatch(issue, run_id, worker_host, repo_key: repo_key, settings: settings) do
      {:ok, verification} ->
        next_state =
          spawn_allocated_agent_on_worker_host(state, issue, %{
            attempt: nil,
            recipient: self(),
            worker_host: worker_host,
            run_id: run_id,
            verification: verification,
            repo_key: repo_key,
            runner_opts: [],
            running_attrs: %{}
          })

        if Map.has_key?(next_state.running, issue.id) do
          record_run_started_by_person(repo_key, issue, run_id, note)
          notify_dashboard()
          {:ok, run_id, next_state}
        else
          # The spawn's failure scheduled the retry in `next_state` (its entry and timer), so the
          # answer keeps that state: replying with the old one would drop the retry it promises.
          {:error, "the agent did not start; it is scheduled to retry as a normal candidate", next_state}
        end

      {:error, reason} ->
        Logger.warning("Start now could not allocate a verification port for #{issue_context(issue)}: #{inspect(reason)}")
        {:error, "the agent could not start: its verification port could not be allocated", state}
    end
  end

  # A worker host with a free slot, else local: a start ignores the worker capacity (its dispatch
  # slot was taken before, `start_slot/3`).
  defp start_worker_host(%State{} = state) do
    case select_worker_host(state, nil) do
      :no_worker_capacity -> nil
      worker_host -> worker_host
    end
  end

  # The run a person started at once, one ledger event next to the machine's own `run.started`:
  # `run.started_by_person`, by the Director with their note. Best effort, as the run's events are.
  defp record_run_started_by_person(repo_key, %Issue{id: issue_id, state: issue_state}, run_id, note) do
    payload = %{by: "the Director", run_id: run_id, note: note}
    payload = if is_binary(note), do: payload, else: Map.delete(payload, :note)

    TicketSignals.record_event(repo_key, issue_id, "run.started_by_person", payload,
      phase: issue_state,
      run_id: run_id,
      actor: {:person, "the Director"}
    )
  end

  defp log_slow_snapshot_build(build_ms, parts_ms) do
    if build_ms >= slow_callback_ms() do
      parts = parts_ms |> Enum.sort() |> Enum.map_join(" ", fn {part, ms} -> "#{part}_ms=#{ms}" end)
      Logger.warning("Orchestrator snapshot build slow build_ms=#{build_ms} #{parts}")
    end

    :ok
  end

  # The parts that read other processes or the run store, timed for `diagnostics/1`.
  defp timed_part(fun) do
    started_ms = System.monotonic_time(:millisecond)
    result = fun.()
    {result, System.monotonic_time(:millisecond) - started_ms}
  end

  defp build_snapshot(%State{} = state, %DateTime{} = now, now_ms) when is_integer(now_ms) do
    pending_tool_report_after_ms = Config.settings!().watchdog.pending_tool_report_after_ms

    running =
      state.running
      |> Enum.map(fn {issue_id, metadata} ->
        %{
          issue_id: issue_id,
          run_id: Map.get(metadata, :run_id),
          repo_key: Map.get(metadata, :repo_key),
          run_kind: Map.get(metadata, :run_kind) || Map.get(metadata.issue, :run_kind),
          run_profile: Map.get(metadata, :run_profile),
          reviewer_run_profile: Map.get(metadata, :reviewer_run_profile),
          takes_host_place: Map.get(metadata, :takes_host_place, false),
          identifier: metadata.identifier,
          title: running_entry_title(metadata),
          state: metadata.issue.state,
          url: issue_url(metadata.issue),
          pull_request_url: running_entry_pr_url(metadata),
          worker_host: Map.get(metadata, :worker_host),
          workspace_path: Map.get(metadata, :workspace_path),
          session_id: Map.get(metadata, :session_id),
          transcript_path: Map.get(metadata, :transcript_path),
          codex_app_server_pid: Map.get(metadata, :codex_app_server_pid),
          input_tokens: entry_input_tokens(metadata),
          uncached_input_tokens: entry_uncached_input_tokens(metadata),
          cached_input_tokens: entry_cached_input_tokens(metadata),
          cache_creation_input_tokens: entry_cache_creation_input_tokens(metadata),
          output_tokens: entry_output_tokens(metadata),
          total_tokens: entry_total_tokens(metadata),
          codex_input_tokens: entry_input_tokens(metadata),
          codex_cached_input_tokens: entry_cached_input_tokens(metadata),
          codex_cache_creation_input_tokens: entry_cache_creation_input_tokens(metadata),
          codex_output_tokens: entry_output_tokens(metadata),
          codex_total_tokens: entry_total_tokens(metadata),
          reviewer_input_tokens: reviewer_input_tokens(metadata),
          reviewer_uncached_input_tokens: reviewer_uncached_input_tokens(metadata),
          reviewer_cached_input_tokens: reviewer_cached_input_tokens(metadata),
          reviewer_cache_creation_input_tokens: reviewer_cache_creation_input_tokens(metadata),
          reviewer_output_tokens: reviewer_output_tokens(metadata),
          reviewer_total_tokens: reviewer_total_tokens(metadata),
          review_agent_enabled: Map.get(metadata, :review_agent_enabled, false),
          turn_count: Map.get(metadata, :turn_count, 0),
          started_at: metadata.started_at,
          last_codex_timestamp: Map.get(metadata, :last_codex_timestamp),
          last_codex_message: Map.get(metadata, :last_codex_message),
          last_codex_event: Map.get(metadata, :last_codex_event),
          last_event_at: Map.get(metadata, :last_event_at) || Map.get(metadata, :last_codex_timestamp),
          transcript_buffer: transcript_buffer_list(metadata),
          transcript_buffer_size: Map.get(metadata, :transcript_buffer_size, 0),
          linear_wait_until: active_linear_wait_until(metadata, now),
          pending_tool: pending_tool(metadata, now, pending_tool_report_after_ms),
          step: snapshot_step(metadata),
          host_run: Map.get(metadata, :host_run),
          runtime_seconds: running_seconds(metadata.started_at, now),
          connected: Connected.build(metadata.issue, Map.get(metadata, :linked))
        }
      end)

    # A retry the pause, or a provider's, holds is listed under `dispatch_skipped` with the pause's
    # reason instead.
    retrying =
      state.retry_attempts
      |> Enum.reject(fn {_issue_id, retry} -> Map.get(retry, :held_by_pause) == true or Map.has_key?(retry, :held_by_provider) end)
      |> Enum.map(fn {issue_id, %{attempt: attempt, due_at_ms: due_at_ms} = retry} ->
        %{
          issue_id: issue_id,
          repo_key: Map.get(retry, :repo_key) || state.repo_key,
          attempt: attempt,
          due_in_ms: max(0, due_at_ms - now_ms),
          identifier: Map.get(retry, :identifier),
          title: Map.get(retry, :title),
          error: Map.get(retry, :error),
          worker_host: Map.get(retry, :worker_host),
          workspace_path: Map.get(retry, :workspace_path),
          reason: Map.get(retry, :reason),
          elapsed_ms: Map.get(retry, :elapsed_ms),
          delay_type: retry_delay_type(retry),
          sign_in: retry_sign_in_facts(state, retry)
        }
      end)

    watching =
      state.watching
      |> Enum.map(fn {issue_id, watching_entry} ->
        last_ran_at = Map.get(watching_entry, :last_ran_at)

        %{
          issue_id: issue_id,
          repo_key: Map.get(watching_entry, :repo_key) || state.repo_key,
          identifier: Map.get(watching_entry, :identifier),
          title: Map.get(watching_entry, :title),
          state: Map.get(watching_entry, :state),
          url: URLUtils.present_url(Map.get(watching_entry, :url)),
          pull_request_url: URLUtils.pull_request_url(watching_entry),
          last_ran_at: last_ran_at,
          seconds_since_last_run: seconds_since(last_ran_at, now),
          session_id: Map.get(watching_entry, :session_id),
          started_at: Map.get(watching_entry, :started_at),
          last_event_at: Map.get(watching_entry, :last_event_at),
          turn_count: Map.get(watching_entry, :turn_count, 0),
          tokens: Map.get(watching_entry, :tokens, %{}),
          transcript_path: Map.get(watching_entry, :transcript_path),
          transcript_buffer: Map.get(watching_entry, :transcript_buffer, []),
          transcript_buffer_size: Map.get(watching_entry, :transcript_buffer_size, 0),
          connected: Map.get(watching_entry, :connected)
        }
      end)

    waiting_for_ci =
      Enum.map(state.merging_ci_waits, fn {issue_id, wait} ->
        %{
          issue_id: issue_id,
          repo_key: wait.repo_key || state.repo_key,
          identifier: wait.identifier,
          title: wait.title,
          pull_request_url: wait.pull_request_url,
          commit_sha: wait.commit_sha,
          waiting_since: wait.since,
          seconds_waiting: seconds_since(wait.since, now)
        }
      end)

    conflicts =
      state.conflicts
      |> Map.values()
      |> Enum.map(fn %Issue{} = issue ->
        %{
          issue_id: issue.id,
          identifier: issue.identifier,
          title: issue.title,
          state: "Conflict",
          linear_state: issue.state,
          url: issue_url(issue),
          repo_keys: issue.conflict_repo_keys
        }
      end)

    quality_gate_cache = quality_gate_snapshot_cache(state)

    cached_skipped =
      quality_gate_cache
      |> QualityGate.skipped_from_cache()
      |> Enum.map(&snapshot_skipped_entry/1)

    error_skipped =
      state
      |> quality_gate_snapshot_skipped_errors()
      |> Map.values()
      |> Enum.map(&snapshot_skipped_entry/1)

    skipped = error_skipped ++ cached_skipped

    {auto_merge, auto_merge_ms} = timed_part(&PrWatch.auto_merge_statuses/0)
    {landing_waits, landing_waits_ms} = timed_part(&PrWatch.landing_waits/0)
    {run_history, run_history_ms} = timed_part(fn -> persisted_run_history(state.repo_key) end)

    awaiting_clarification =
      quality_gate_cache
      |> QualityGate.awaiting_clarification_from_cache()
      |> Enum.map(&snapshot_awaiting_clarification_entry/1)

    snapshot = %{
      running: running,
      watching: watching,
      waiting_for_ci: waiting_for_ci,
      conflicts: conflicts,
      retrying: retrying,
      awaiting_clarification: awaiting_clarification,
      skipped: skipped,
      run_history: run_history,
      codex_totals: state.codex_totals,
      rate_limits: Map.get(state, :rate_limits),
      usage_limits: UsageLimit.snapshot(state.usage_limits, state.usage_windows),
      pause: symphony_pause_status(),
      update_window: UpdateWindow.status(state.update_window),
      repositories: repositories_snapshot(),
      providers: providers_snapshot(state),
      workspace_lifecycle: workspace_lifecycle_snapshot(state),
      budget: budget_snapshot(state),
      dispatch_state: dispatch_state_snapshot(state),
      # The epic lanes and the finishing slots decide nothing (`SymphonyElixir.Dispatch.Slots`): their
      # keys stay, empty, for the clients that read them.
      epic_lanes: %{max_total: nil, lanes: [], queued_epics: [], shared: %{slots: nil, used: map_size(state.running)}},
      blocked: state.blocked || [],
      concurrency: concurrency_snapshot(state),
      finishing: %{slots: 0, used: 0, running: []},
      slots: dispatch_order_slots(state),
      auto_merge: auto_merge,
      landing_waits: landing_waits,
      slot_waiting: slot_waiting_snapshot(state.slot_waiting) ++ merging_ci_waiting_snapshot(state),
      dispatch_skipped: dispatch_skipped_snapshot(state.dispatch_skipped),
      conductor_turns: conductor_turns_snapshot(state.tracker_tasks),
      dispatch_order: state.dispatch_order,
      # What the update hold knows of the running build, so a reader judges a `:released`
      # dependency as the orchestrator's Start does (`SymphonyElixir.TicketMoves`).
      update_hold_cache: state.update_hold_cache,
      shipped_today: ShippedToday.today(state.shipped, now),
      claimed: state.claimed |> MapSet.to_list() |> Enum.sort(),
      pollers: poller_status_snapshot(),
      polling: %{
        checking?: state.poll_check_in_progress == true,
        next_poll_in_ms: next_poll_in_ms(state.next_poll_due_at_ms, now_ms),
        poll_interval_ms: state.poll_interval_ms,
        linear: linear_rate_limit_snapshot(state)
      }
    }

    {snapshot, %{run_history: run_history_ms, auto_merge: auto_merge_ms, landing_waits: landing_waits_ms}}
  end

  # `finishing_max` stays, 0, for the clients that read it: Merging takes no allowance of its own.
  defp concurrency_snapshot(%State{} = state), do: %{max_total: max_total(state), finishing_max: 0}

  defp slot_waiting_snapshot(slot_waiting) do
    slot_waiting
    |> Enum.map(fn {issue_id, entry} ->
      entry
      |> Map.take([:identifier, :title, :state, :reason, :attempt, :since, :connected])
      |> Map.merge(%{
        issue_id: issue_id,
        repo_key: Map.get(entry, :repo_key) || Map.get(entry, :issue_repo_key)
      })
    end)
    |> Enum.sort_by(& &1.since, DateTime)
  end

  # The Conductor turns under way outside any dispatch, which `running` never lists: a ticket read says that the
  # Conductor works on the ticket (`SymphonyElixir.Situation`).
  defp conductor_turns_snapshot(tracker_tasks) do
    for {_ref, %{kind: :tree_turn, issue_ids: [issue_id], started_at: started_at} = turn} <- tracker_tasks do
      %{issue_id: issue_id, junction: turn[:junction], started_at: started_at, continues: turn[:continues] == true}
    end
  end

  defp dispatch_skipped_snapshot(dispatch_skipped) do
    dispatch_skipped
    |> Enum.map(fn {issue_id, entry} -> Map.put(entry, :issue_id, issue_id) end)
    |> Enum.sort_by(&(&1.identifier || ""))
  end

  # Merging issues held for CI aren't waiting for a slot, but they show in the same list with why;
  # `ci_wait` tells them apart for a ticket read (`SymphonyElixir.Situation`).
  defp merging_ci_waiting_snapshot(%State{merging_ci_waits: merging_ci_waits} = state) do
    merging_ci_waits
    |> Enum.map(fn {issue_id, wait} ->
      %{
        issue_id: issue_id,
        repo_key: wait.repo_key || state.repo_key,
        identifier: wait.identifier,
        title: wait.title,
        state: "Merging",
        reason: "waiting for CI on #{wait.commit_sha}",
        ci_wait: true,
        attempt: nil,
        since: wait.since
      }
    end)
    |> Enum.sort_by(& &1.since, DateTime)
  end

  defp linear_rate_limit_snapshot(%State{} = state) do
    now_ms = RateLimit.now_ms()
    status = RateLimit.status(now_ms)

    %{
      rate_limited_for_ms: RateLimit.remaining_pause_ms(now_ms),
      paused_until_ms: status.paused_until_ms,
      window_resets_in_ms: status.window_reset_ms && max(status.window_reset_ms - now_ms, 0),
      poll_interval_multiplier: status.poll_interval_multiplier,
      requests_last_poll: state.linear_requests_last_poll,
      requests_remaining: status.requests_remaining,
      requests_limit: status.requests_limit,
      usage: Usage.snapshot(now_ms)
    }
  end

  # CiPoller.status/0 and PrReviewPoller.status/0 read from a shared ETS
  # table, so this snapshot never blocks on a busy or degraded poller.
  defp poller_status_snapshot do
    %{
      ci: CiPoller.status(),
      pr_review: PrReviewPoller.status()
    }
  end

  defp integrate_codex_update(running_entry, %{event: event, timestamp: timestamp} = update) do
    running_entry = start_usage_series(running_entry, update)
    token_delta = extract_token_delta(running_entry, update)
    uncached_input_tokens = entry_uncached_input_tokens(running_entry)
    cached_input_tokens = entry_cached_input_tokens(running_entry)
    cache_creation_input_tokens = entry_cache_creation_input_tokens(running_entry)
    output_tokens = entry_output_tokens(running_entry)
    total_tokens = entry_total_tokens(running_entry)
    codex_app_server_pid = Map.get(running_entry, :codex_app_server_pid)
    transcript_path = Map.get(running_entry, :transcript_path)
    pull_request_url = URLUtils.pull_request_url(update) || URLUtils.pull_request_url(running_entry)
    last_reported_uncached_input = last_reported_token(running_entry, :uncached_input)
    last_reported_cached_input = last_reported_token(running_entry, :cached_input)
    last_reported_cache_creation_input = last_reported_token(running_entry, :cache_creation_input)
    last_reported_output = last_reported_token(running_entry, :output)
    last_reported_total = last_reported_token(running_entry, :total)
    turn_count = Map.get(running_entry, :turn_count, 0)
    next_uncached_input_tokens = uncached_input_tokens + token_delta.uncached_input_tokens
    next_cached_input_tokens = cached_input_tokens + token_delta.cached_input_tokens
    next_cache_creation_input_tokens = cache_creation_input_tokens + token_delta.cache_creation_input_tokens
    next_input_tokens = next_uncached_input_tokens + next_cached_input_tokens + next_cache_creation_input_tokens
    next_output_tokens = output_tokens + token_delta.output_tokens
    next_total_tokens = total_tokens + token_delta.total_tokens
    next_last_reported_uncached_input = max(last_reported_uncached_input, token_delta.uncached_input_reported)
    next_last_reported_cached_input = max(last_reported_cached_input, token_delta.cached_input_reported)

    next_last_reported_cache_creation_input =
      max(last_reported_cache_creation_input, token_delta.cache_creation_input_reported)

    next_last_reported_output = max(last_reported_output, token_delta.output_reported)
    next_last_reported_total = max(last_reported_total, token_delta.total_reported)

    {transcript_buffer, transcript_buffer_size} =
      append_transcript_event(
        Map.get(running_entry, :transcript_buffer, :queue.new()),
        Map.get(running_entry, :transcript_buffer_size, 0),
        update,
        transcript_buffer_limit()
      )

    {
      Map.merge(running_entry, %{
        last_codex_timestamp: timestamp,
        last_codex_message: summarize_codex_update(update),
        session_id: session_id_for_update(Map.get(running_entry, :session_id), update),
        transcript_path: transcript_path_for_update(transcript_path, update),
        pull_request_url: pull_request_url,
        last_codex_event: event,
        last_event_at: timestamp,
        codex_app_server_pid: codex_app_server_pid_for_update(codex_app_server_pid, update),
        input_tokens: next_input_tokens,
        uncached_input_tokens: next_uncached_input_tokens,
        cached_input_tokens: next_cached_input_tokens,
        cache_creation_input_tokens: next_cache_creation_input_tokens,
        output_tokens: next_output_tokens,
        total_tokens: next_total_tokens,
        codex_input_tokens: next_input_tokens,
        codex_cached_input_tokens: next_cached_input_tokens,
        codex_cache_creation_input_tokens: next_cache_creation_input_tokens,
        codex_output_tokens: next_output_tokens,
        codex_total_tokens: next_total_tokens,
        last_reported_uncached_input_tokens: next_last_reported_uncached_input,
        last_reported_cached_input_tokens: next_last_reported_cached_input,
        last_reported_cache_creation_input_tokens: next_last_reported_cache_creation_input,
        last_reported_output_tokens: next_last_reported_output,
        last_reported_total_tokens: next_last_reported_total,
        codex_last_reported_input_tokens: next_last_reported_uncached_input,
        codex_last_reported_cached_input_tokens: next_last_reported_cached_input,
        codex_last_reported_cache_creation_input_tokens: next_last_reported_cache_creation_input,
        codex_last_reported_output_tokens: next_last_reported_output,
        codex_last_reported_total_tokens: next_last_reported_total,
        turn_count: turn_count_for_update(turn_count, Map.get(running_entry, :session_id), update),
        transcript_buffer: transcript_buffer,
        transcript_buffer_size: transcript_buffer_size
      }),
      token_delta
    }
  end

  # A turn's token counts start from zero, so the first update of a new count (`usage_series`, named
  # by the harness's turn) is added in full: the high-water marks it is measured against start over.
  # Updates that name no series (Codex's thread keeps one count) never reset them.
  defp start_usage_series(running_entry, %{usage_series: series}) when is_integer(series) do
    if Map.get(running_entry, :usage_series) == series do
      running_entry
    else
      running_entry
      |> Map.put(:usage_series, series)
      |> Map.merge(last_reported_fields(%{uncached_input_tokens: 0, cached_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: 0, total_tokens: 0}))
    end
  end

  defp start_usage_series(running_entry, _update), do: running_entry

  defp last_reported_fields(reported) do
    %{
      last_reported_uncached_input_tokens: reported.uncached_input_tokens,
      last_reported_cached_input_tokens: reported.cached_input_tokens,
      last_reported_cache_creation_input_tokens: reported.cache_creation_input_tokens,
      last_reported_output_tokens: reported.output_tokens,
      last_reported_total_tokens: reported.total_tokens,
      codex_last_reported_input_tokens: reported.uncached_input_tokens,
      codex_last_reported_cached_input_tokens: reported.cached_input_tokens,
      codex_last_reported_cache_creation_input_tokens: reported.cache_creation_input_tokens,
      codex_last_reported_output_tokens: reported.output_tokens,
      codex_last_reported_total_tokens: reported.total_tokens
    }
  end

  defp last_reported_token(running_entry, :uncached_input) do
    case Map.get(running_entry, :last_reported_uncached_input_tokens) do
      value when is_integer(value) ->
        value

      _ ->
        legacy_input = Map.get(running_entry, :codex_last_reported_input_tokens, 0)
        legacy_cached = Map.get(running_entry, :codex_last_reported_cached_input_tokens, 0)
        max(legacy_input - legacy_cached, 0)
    end
  end

  defp last_reported_token(running_entry, :cached_input) do
    Map.get(running_entry, :last_reported_cached_input_tokens, Map.get(running_entry, :codex_last_reported_cached_input_tokens, 0))
  end

  defp last_reported_token(running_entry, :cache_creation_input) do
    Map.get(
      running_entry,
      :last_reported_cache_creation_input_tokens,
      Map.get(running_entry, :codex_last_reported_cache_creation_input_tokens, 0)
    )
  end

  defp last_reported_token(running_entry, :output) do
    Map.get(running_entry, :last_reported_output_tokens, Map.get(running_entry, :codex_last_reported_output_tokens, 0))
  end

  defp last_reported_token(running_entry, :total) do
    Map.get(running_entry, :last_reported_total_tokens, Map.get(running_entry, :codex_last_reported_total_tokens, 0))
  end

  defp append_transcript_event(_queue, _size, _event, limit) when not is_integer(limit) or limit <= 0,
    do: {:queue.new(), 0}

  defp append_transcript_event(queue, _size, event, limit) do
    queue = if :queue.is_queue(queue), do: queue, else: :queue.new()

    size = :queue.len(queue)

    event
    |> :queue.in(queue)
    |> trim_transcript_buffer(size + 1, limit)
  end

  defp trim_transcript_buffer(queue, size, limit) when size > limit do
    {{:value, _event}, queue} = :queue.out(queue)
    trim_transcript_buffer(queue, size - 1, limit)
  end

  defp trim_transcript_buffer(queue, size, _limit), do: {queue, size}

  defp transcript_buffer_limit do
    Config.settings!().observability
    |> Map.get(:transcript_buffer_size, @default_transcript_buffer_size)
    |> case do
      limit when is_integer(limit) and limit >= 0 -> limit
      _ -> @default_transcript_buffer_size
    end
  end

  defp transcript_buffer_list(%{transcript_buffer: queue}) do
    cond do
      :queue.is_queue(queue) -> :queue.to_list(queue)
      is_list(queue) -> queue
      true -> []
    end
  end

  defp transcript_buffer_list(_metadata), do: []

  defp transcript_buffer_size(%{transcript_buffer: _buffer} = metadata),
    do: length(transcript_buffer_list(metadata))

  defp transcript_buffer_size(%{transcript_buffer_size: size}) when is_integer(size) and size >= 0,
    do: size

  defp transcript_buffer_size(metadata) when is_map(metadata), do: length(transcript_buffer_list(metadata))

  defp codex_app_server_pid_for_update(_existing, %{codex_app_server_pid: pid})
       when is_binary(pid),
       do: pid

  defp codex_app_server_pid_for_update(_existing, %{codex_app_server_pid: pid})
       when is_integer(pid),
       do: Integer.to_string(pid)

  defp codex_app_server_pid_for_update(_existing, %{codex_app_server_pid: pid}) when is_list(pid),
    do: to_string(pid)

  defp codex_app_server_pid_for_update(existing, _update), do: existing

  defp session_id_for_update(_existing, %{session_id: session_id}) when is_binary(session_id),
    do: session_id

  defp session_id_for_update(existing, _update), do: existing

  defp transcript_path_for_update(_existing, %{transcript_path: transcript_path})
       when is_binary(transcript_path),
       do: transcript_path

  defp transcript_path_for_update(existing, update) when is_map(update) do
    case Map.get(update, "transcript_path") || Map.get(update, :transcriptPath) || Map.get(update, "transcriptPath") do
      transcript_path when is_binary(transcript_path) -> transcript_path
      _ -> existing
    end
  end

  defp turn_count_for_update(existing_count, existing_session_id, %{
         event: :session_started,
         session_id: session_id
       })
       when is_integer(existing_count) and is_binary(session_id) do
    if session_id == existing_session_id do
      existing_count
    else
      existing_count + 1
    end
  end

  defp turn_count_for_update(existing_count, _existing_session_id, _update)
       when is_integer(existing_count),
       do: existing_count

  defp turn_count_for_update(_existing_count, _existing_session_id, _update), do: 0

  defp summarize_codex_update(update) do
    %{
      event: update[:event],
      message: update[:payload] || update[:raw],
      timestamp: update[:timestamp]
    }
  end

  defp schedule_tick(%State{} = state, delay_ms) when is_integer(delay_ms) and delay_ms >= 0 do
    if is_reference(state.tick_timer_ref) do
      Process.cancel_timer(state.tick_timer_ref)
    end

    tick_token = make_ref()
    timer_ref = Process.send_after(self(), {:tick, tick_token}, delay_ms)

    %{
      state
      | tick_timer_ref: timer_ref,
        tick_token: tick_token,
        next_poll_due_at_ms: System.monotonic_time(:millisecond) + delay_ms
    }
  end

  defp schedule_watchdog_tick(%State{} = state, delay_ms) when is_integer(delay_ms) and delay_ms >= 0 do
    if is_reference(state.watchdog_timer_ref) do
      Process.cancel_timer(state.watchdog_timer_ref)
    end

    watchdog_token = make_ref()
    timer_ref = Process.send_after(self(), {:watchdog_tick, watchdog_token}, delay_ms)

    %{
      state
      | watchdog_timer_ref: timer_ref,
        watchdog_token: watchdog_token
    }
  end

  defp watchdog_tick_interval_ms do
    Config.settings!().watchdog.tick_interval_ms
  end

  defp schedule_poll_cycle_start do
    :timer.send_after(@poll_transition_render_delay_ms, self(), :run_poll_cycle)
    :ok
  end

  defp next_poll_in_ms(nil, _now_ms), do: nil

  defp next_poll_in_ms(next_poll_due_at_ms, now_ms) when is_integer(next_poll_due_at_ms) do
    max(0, next_poll_due_at_ms - now_ms)
  end

  defp pop_running_entry(state, issue_id) do
    {Map.get(state.running, issue_id), %{state | running: Map.delete(state.running, issue_id)}}
  end

  defp remember_completed_run(%State{} = state, issue_id, running_entry) when is_binary(issue_id) do
    if watchable_linear_issue_id?(issue_id) do
      %{
        state
        | completed: MapSet.put(state.completed, issue_id),
          completed_run_metadata: Map.put(state.completed_run_metadata, issue_id, completed_run_metadata(running_entry))
      }
    else
      state
    end
  end

  defp remember_completed_run(state, _issue_id, _running_entry), do: state

  defp maybe_track_completed_run(state, issue_id, running_entry, remove_workspace, opts) do
    cond do
      Keyword.get(opts, :track_completed_run, false) ->
        remember_completed_run(state, issue_id, running_entry)

      remove_workspace != nil ->
        forget_completed_issue(state, issue_id)

      true ->
        state
    end
  end

  defp completed_run_metadata(running_entry) when is_map(running_entry) do
    issue = Map.get(running_entry, :issue)

    %{
      repo_key: Map.get(running_entry, :repo_key),
      run_id: Map.get(running_entry, :run_id),
      identifier: Map.get(running_entry, :identifier) || issue_identifier(issue),
      title: running_entry_title(running_entry),
      url: issue_url(issue),
      pull_request_url: running_entry_pr_url(running_entry),
      last_ran_at: DateTime.utc_now(),
      session_id: Map.get(running_entry, :session_id),
      started_at: Map.get(running_entry, :started_at),
      last_event_at: Map.get(running_entry, :last_event_at) || Map.get(running_entry, :last_codex_timestamp),
      turn_count: Map.get(running_entry, :turn_count, 0),
      tokens: run_tokens(running_entry),
      reviewer_tokens: reviewer_tokens(running_entry),
      review_agent_enabled: Map.get(running_entry, :review_agent_enabled, false),
      transcript_path: Map.get(running_entry, :transcript_path),
      transcript_buffer: transcript_buffer_list(running_entry),
      transcript_buffer_size: transcript_buffer_size(running_entry),
      worker_host: Map.get(running_entry, :worker_host),
      workspace_path: Map.get(running_entry, :workspace_path)
    }
    |> maybe_put_runtime_value(:linked, Map.get(running_entry, :linked))
  end

  defp put_watching_issue(%State{} = state, %Issue{id: issue_id} = issue) when is_binary(issue_id) do
    if watchable_linear_issue_id?(issue_id) do
      do_put_watching_issue(state, issue_id, issue)
    else
      state
    end
  end

  defp put_watching_issue(state, _issue), do: state

  defp do_put_watching_issue(%State{} = state, issue_id, %Issue{} = issue) do
    completed_metadata = Map.get(state.completed_run_metadata, issue_id, %{})
    existing = Map.get(state.watching, issue_id, %{})

    completed_metadata = Map.get(state.completed_run_metadata, issue_id, completed_metadata)
    # The parent and links the last run's enrichment read; each poll's issue carries neither.
    linked = watching_metadata(:linked, completed_metadata, existing)

    repo_key = watching_repo_key(state, issue, completed_metadata, existing)

    watching_entry = %{
      repo_key: repo_key,
      identifier: watching_identifier(issue, issue_id, completed_metadata, existing),
      title: watching_title(issue, completed_metadata, existing),
      state: issue.state,
      url: watching_url(issue, completed_metadata, existing),
      pull_request_url: watching_pull_request_url(issue, repo_key, completed_metadata, existing),
      last_ran_at: watching_last_ran_at(completed_metadata, existing),
      session_id: watching_metadata(:session_id, completed_metadata, existing),
      started_at: watching_metadata(:started_at, completed_metadata, existing),
      last_event_at: watching_metadata(:last_event_at, completed_metadata, existing),
      turn_count: watching_metadata(:turn_count, completed_metadata, existing, 0),
      tokens: watching_metadata(:tokens, completed_metadata, existing, %{}),
      reviewer_tokens: watching_metadata(:reviewer_tokens, completed_metadata, existing, %{}),
      review_agent_enabled: watching_metadata(:review_agent_enabled, completed_metadata, existing, false),
      transcript_path: watching_metadata(:transcript_path, completed_metadata, existing),
      transcript_buffer: watching_metadata(:transcript_buffer, completed_metadata, existing, []),
      transcript_buffer_size: watching_metadata(:transcript_buffer_size, completed_metadata, existing, 0),
      linked: linked
    }

    watching_entry = Map.put(watching_entry, :connected, Connected.build(issue, linked))
    %{state | watching: Map.put(state.watching, issue_id, watching_entry)}
  end

  defp watchable_linear_issue_id?("pr:" <> _rest), do: false
  defp watchable_linear_issue_id?(issue_id) when is_binary(issue_id), do: String.trim(issue_id) != ""
  defp watchable_linear_issue_id?(_issue_id), do: false

  defp watching_repo_key(%State{} = state, issue, completed_metadata, existing) do
    issue_repo_key(issue) ||
      repo_key_from(completed_metadata) ||
      repo_key_from(existing) ||
      state.repo_key
  end

  defp watching_identifier(%Issue{identifier: identifier}, issue_id, completed_metadata, existing) do
    identifier ||
      Map.get(completed_metadata, :identifier) ||
      Map.get(existing, :identifier) ||
      issue_id
  end

  defp watching_title(%Issue{title: title}, completed_metadata, existing) do
    title ||
      Map.get(completed_metadata, :title) ||
      Map.get(existing, :title)
  end

  defp watching_url(issue, completed_metadata, existing) do
    issue_url(issue) ||
      URLUtils.present_url(Map.get(completed_metadata, :url)) ||
      URLUtils.present_url(Map.get(existing, :url))
  end

  defp watching_pull_request_url(issue, repo_key, completed_metadata, existing) do
    ticket_pr_url(issue, repo_key) ||
      URLUtils.pull_request_url(completed_metadata) ||
      URLUtils.pull_request_url(existing)
  end

  defp watching_last_ran_at(completed_metadata, existing) do
    Map.get(completed_metadata, :last_ran_at) ||
      Map.get(existing, :last_ran_at) ||
      DateTime.utc_now()
  end

  defp watching_metadata(key, completed_metadata, existing, default \\ nil) do
    case Map.fetch(completed_metadata, key) do
      {:ok, value} -> value
      :error -> Map.get(existing, key, default)
    end
  end

  defp forget_completed_issue(%State{} = state, issue_id) when is_binary(issue_id) do
    %{
      state
      | completed: MapSet.delete(state.completed, issue_id),
        completed_run_metadata: Map.delete(state.completed_run_metadata, issue_id),
        watching: Map.delete(state.watching, issue_id)
    }
  end

  defp forget_completed_issue(state, _issue_id), do: state

  # The removal of a terminal ticket's workspace: the `before_remove` hook gets the `terminal`
  # reason and the state the ticket reached.
  defp terminal_workspace_context(%Issue{} = issue, repo_key) do
    %{
      id: issue.id,
      identifier: issue.identifier,
      repo_key: repo_key,
      labels: issue.labels || [],
      remove_reason: :terminal,
      state: issue.state
    }
  end

  defp issue_identifier(%Issue{identifier: identifier}), do: identifier
  defp issue_identifier(_issue), do: nil

  defp running_entry_title(entry) when is_map(entry) do
    case Map.get(entry, :issue) do
      %Issue{title: title} -> title
      _ -> Map.get(entry, :title)
    end
  end

  defp running_entry_title(_entry), do: nil

  defp issue_url(%Issue{url: url}), do: URLUtils.present_url(url)
  defp issue_url(_issue), do: nil

  defp record_session_completion_totals(state, running_entry) when is_map(running_entry) do
    runtime_seconds = running_seconds(running_entry.started_at, DateTime.utc_now())

    codex_totals =
      apply_token_delta(
        state.codex_totals,
        %{
          input_tokens: 0,
          uncached_input_tokens: 0,
          cached_input_tokens: 0,
          cache_creation_input_tokens: 0,
          output_tokens: 0,
          total_tokens: 0,
          seconds_running: runtime_seconds
        }
      )

    persist_codex_totals(codex_totals)
    %{state | codex_totals: codex_totals}
  end

  defp refresh_runtime_config(%State{} = state) do
    case Config.settings() do
      {:ok, config} ->
        state = reset_daily_budget_if_needed(state)

        %{
          state
          | poll_interval_ms: config.polling.interval_ms,
            max_concurrent_agents: config.execution.max_concurrent_agents
        }

      {:error, reason} ->
        Logger.error("Failed to refresh runtime config: #{inspect(reason)}")
        state
    end
  end

  defp reset_daily_budget_if_needed(%State{} = state) do
    today = Date.utc_today()

    case state.budget_day_started_on do
      ^today ->
        state

      nil ->
        reset_daily_tokens(state, today)

      previous_day ->
        Logger.info("Resetting daily token budget previous_day=#{Date.to_iso8601(previous_day)} previous_daily_used=#{state.budget_daily_used}")

        reset_daily_tokens(state, today)
    end
  end

  defp reset_daily_tokens(state, today) do
    %{
      state
      | budget_day_started_on: today,
        budget_daily_used: 0,
        provider_tokens_today: %{},
        budget_daily_paused_logged: false
    }
  end

  defp daily_budget_paused?(%State{} = state) do
    case Config.settings!().execution.max_tokens_per_day do
      limit when is_integer(limit) and limit > 0 -> state.budget_daily_used >= limit
      _ -> false
    end
  end

  defp operator_paused?(%State{}), do: Pauses.dispatch_reasons(symphony_pause()) != []

  # Usage-limit holds (`execution.usage_limit`) are kept apart from the Director's pause: each is its
  # own reason of Symphony's pause, and resuming one never sets or clears the other.
  defp put_usage_limit(%State{} = state, info, identifier) do
    key = UsageLimit.key(info)
    existing = Map.get(state.usage_limits, key)
    last_outage = Map.get(state.api_outages, key)

    entry =
      UsageLimit.put(existing, info,
        now: state.clock.(),
        config: Config.settings!().execution.usage_limit,
        windows: state.usage_windows,
        issue_identifier: identifier,
        last_outage: last_outage
      )

    {state, continued_outage} = settle_api_outage(state, key, last_outage, info, entry)
    newly_paused? = (is_nil(existing) or existing.phase == :headroom) and is_nil(continued_outage)
    if newly_paused?, do: emit_usage_limit_event(:usage_limit_paused, entry, issue_identifier: identifier)
    log_usage_limit_put(entry, existing || continued_outage, identifier, newly_paused?)

    state = state |> put_usage_limits(Map.put(state.usage_limits, key, entry)) |> end_lift_on_refusal(key, entry)
    ask_about_sign_in(entry, state.clock.())
    {arm_usage_limit_timer(state, key, entry), entry}
  end

  # The provider refused a run: a reserve hold a person lifted on its key is no longer lifted.
  defp end_lift_on_refusal(%State{} = state, key, entry) do
    refusal? = not UsageLimit.api_unreachable?(entry) and not UsageLimit.sign_in_failed?(entry)

    if refusal? and Map.has_key?(state.headroom_lifts, key),
      do: put_headroom_lifts(state, Map.delete(state.headroom_lifts, key)),
      else: state
  end

  # A hold on an agent that can't sign in asks a person once it has lasted
  # `execution.usage_limit.sign_in_ask_after_seconds` (`SignInHold`): one question on Symphony itself.
  defp ask_about_sign_in(entry, now) do
    case SignInHold.maybe_ask(entry, now, Config.settings!().execution.usage_limit) do
      :asked -> Logger.warning("Agents can't sign in provider=#{entry.provider} since=#{DateTime.to_iso8601(entry.since)}; asked a person")
      :not_due -> :ok
      {:error, reason} -> Logger.warning("Could not ask about the sign-in hold provider=#{entry.provider}: #{inspect(reason)}")
    end
  end

  defp log_usage_limit_put(entry, existing, identifier, newly_paused?) do
    cond do
      entry == existing ->
        :ok

      UsageLimit.api_unreachable?(entry) ->
        log_model_api_unreachable(entry, existing, identifier)

      match?(%{phase: :canary}, existing) ->
        Logger.warning(
          "Usage limit still active provider=#{entry.provider} scope=#{UsageLimit.scope_label(entry.scope)} " <>
            "next_resume_at=#{DateTime.to_iso8601(entry.resume_at)} issue_identifier=#{identifier}"
        )

      newly_paused? or existing.resume_at != entry.resume_at ->
        Logger.warning(
          "Usage limit pause provider=#{entry.provider} scope=#{UsageLimit.scope_label(entry.scope)} window=#{entry.window || "unknown"} " <>
            "resets_at=#{format_optional_datetime(entry.resets_at)} resume_at=#{DateTime.to_iso8601(entry.resume_at)} source=#{entry.source || "unknown"} issue_identifier=#{identifier}"
        )

      true ->
        :ok
    end
  end

  # A run that finds a released outage again continues it: no new pause event, and the outage is
  # no longer due to end. A usage limit from the API shows the API is back.
  defp settle_api_outage(%State{} = state, _key, nil, _info, _entry), do: {state, nil}

  defp settle_api_outage(%State{} = state, key, last_outage, info, entry) do
    cond do
      UsageLimit.api_unreachable?(entry) and entry.since == last_outage.since ->
        {%{state | api_outages: Map.delete(state.api_outages, key)}, last_outage}

      UsageLimit.api_unreachable?(info) ->
        {state, nil}

      true ->
        {finish_api_outage(state, key, last_outage), nil}
    end
  end

  # One line when the outage is found, then one per probe that still can't get through.
  defp log_model_api_unreachable(entry, existing, identifier) do
    cond do
      UsageLimit.sign_in_failed?(entry) -> log_sign_in_failed(entry, existing, identifier)
      UsageLimit.api_unreachable?(existing || %{}) -> log_api_still_unreachable(entry, identifier)
      true -> log_api_unreachable(entry, identifier)
    end
  end

  defp log_sign_in_failed(entry, existing, identifier) do
    words = if UsageLimit.api_unreachable?(existing || %{}), do: "Agents still can't sign in", else: "Agents can't sign in; holding dispatch"

    Logger.warning(
      "#{words} (#{entry.error}) provider=#{entry.provider} since=#{DateTime.to_iso8601(entry.since)} " <>
        "probe_at=#{DateTime.to_iso8601(entry.resume_at)} issue_identifier=#{identifier}"
    )
  end

  defp log_api_still_unreachable(entry, identifier) do
    Logger.warning(
      "Model API still unreachable (#{entry.error}) provider=#{entry.provider} " <>
        "next_probe_at=#{DateTime.to_iso8601(entry.resume_at)} issue_identifier=#{identifier}"
    )
  end

  defp log_api_unreachable(entry, identifier) do
    Logger.warning(
      "Model API unreachable (#{entry.error}); holding dispatch provider=#{entry.provider} " <>
        "probe_at=#{DateTime.to_iso8601(entry.resume_at)} issue_identifier=#{identifier}"
    )
  end

  # `execution.providers.anthropic.reserve`: a window at or above it puts the provider at its reserve,
  # holding new runs on it until the window resets. A pause or canary already in place is left as it
  # is. The windows a run reports are Anthropic's (Claude Code's rate-limit events): a reading at its
  # time, beside the reads `SymphonyElixir.ProviderUsage` makes.
  defp hold_for_usage_headroom(%State{} = state, running_entry, %{usage_windows: %{} = windows}) do
    hold_at_reserve(state, "anthropic", windows, running_entry.identifier, [])
  end

  defp hold_for_usage_headroom(%State{} = state, _running_entry, _update), do: state

  # `execution.providers.<provider>.reserve`, for `windows` read for `provider`.
  defp hold_at_reserve(%State{} = state, provider, windows, identifier, opts) do
    case Schema.Execution.reserve(Config.settings!().execution, provider) do
      threshold when is_number(threshold) ->
        state = drop_reset_headroom_lifts(state)

        windows
        |> UsageLimit.headroom_crossings(threshold, state.clock.(), [provider: provider] ++ opts)
        |> Enum.reject(&Map.has_key?(state.headroom_lifts, UsageLimit.key(&1)))
        |> Enum.reduce(state, &put_usage_headroom(&2, &1, threshold, identifier))

      nil ->
        state
    end
  end

  # A read of a provider's usage from the provider itself (`SymphonyElixir.ProviderUsage`): at boot,
  # for every provider it reads, when a run on it ends, and before a run on it starts
  # (`usage_read_gate/2`). Every read it makes, whoever asked, comes back here
  # (`handle_provider_usage_read/3`); the orchestrator never waits on one.
  defp read_provider_usage_at_boot(%State{} = state) do
    state = Enum.reduce(UsageReadings.last_windows(DateTime.utc_now()), state, &restore_usage_windows/2)

    case ProviderUsage.subscribe(state.provider_usage) do
      :ok -> Enum.each(ProviderUsage.providers(), &ask_provider_usage(state, &1))
      {:error, :not_running} -> Logger.warning("Provider usage reader not running; usage is read from runs only")
    end

    state
  end

  # What was last read before the restart shows until the next reading. It places no hold: those are kept themselves.
  defp restore_usage_windows({provider, windows}, %State{} = state) do
    ProviderUsage.remember(provider, windows, server: state.provider_usage)
    %{state | usage_windows: UsageLimit.remember_windows(state.usage_windows, windows, provider)}
  end

  defp read_provider_usage(%State{} = state, running_entry) do
    case Map.get(running_entry, :run_profile) do
      %{provider: provider} -> ask_provider_usage(state, provider)
      _no_profile -> :ok
    end

    state
  end

  # Every ask carries the subscription, so its answer comes back here even from a reader that
  # restarted, or was not running at boot, since the orchestrator last subscribed.
  defp ask_provider_usage(%State{} = state, provider) do
    ProviderUsage.request(provider, server: state.provider_usage, subscriber: self())
  end

  # The windows read are kept under the provider and hold it at its reserve as a run's do; a
  # used-up window counts too, since no run's limit event holds the provider for it. A failed read
  # keeps the last windows and holds nothing. Either way a run waiting for the read goes on: the
  # cycle it asks for starts it, or the hold the read placed keeps it.
  defp handle_provider_usage_read(%State{} = state, provider, result) do
    state =
      case result do
        {:ok, windows} ->
          state = %{state | usage_windows: UsageLimit.remember_windows(state.usage_windows, windows, provider)}
          hold_at_reserve(state, provider, windows, nil, statuses: ["allowed", "allowed_warning", "rejected"])

        {:error, reason} ->
          ProviderUsage.log_failure(provider, reason)
          state
      end

    waited? = match?({:pending, _ref}, Map.get(state.usage_reads, provider))
    state = %{state | usage_reads: Map.put(state.usage_reads, provider, :read)}
    if waited?, do: request_cycle(state), else: state
  end

  # A run about to start on a provider whose usage Symphony reads and that has a reserve waits for a
  # fresh read of it first, so a run past the reserve is held even right after a restart, before any
  # run reported usage. Both ways a run starts pass here: the dispatch walk
  # (`start_or_wait_for_usage_read/3`) and a retry that comes due (`retry_or_take_turn/4`), which
  # hands itself to the walk while the read runs. A ticket a reserve hold already holds never gets
  # here: the walk and the retry skip it on the hold first, so a hold asks for no read.
  # The provider when the run must wait, nil when it may start: no reserve, no
  # usage source, a run a reserve hold lets through (a landing run), or a read that answered, or
  # whose wait ran out (`usage_read_wait_over/3`), since the last dispatch walk.
  defp usage_read_gate(%State{} = state, %Issue{} = issue) do
    repo_key = dispatch_repo_key(state, issue)

    # A repo whose settings do not load leaves the start to the dispatch, which revalidates the ticket
    # first and reports the error there.
    case Config.settings_for_repo(repo_key) do
      {:ok, settings} ->
        usage_read_gate_for_profile(state, run_profile_for_issue(state, issue, false, settings, repo_key))

      {:error, _reason} ->
        nil
    end
  end

  defp usage_read_gate_for_profile(%State{} = state, %{provider: provider} = profile) do
    cond do
      provider not in ProviderUsage.providers() -> nil
      is_nil(Schema.Execution.reserve(Config.settings!().execution, provider)) -> nil
      to_string(Map.get(profile, :kind)) == "landing" -> nil
      Map.get(state.usage_reads, provider) == :read -> nil
      true -> provider
    end
  end

  # The ticket keeps its place and the slot it would take while the read runs.
  defp wait_for_usage_read(%State{} = state, %Issue{} = issue, waiting, provider) do
    state = ask_usage_read(state, provider)
    %{put_slot_waiting(state, issue, waiting, usage_read_reason(provider)) | usage_read_waits: [issue.id | state.usage_read_waits]}
  end

  # One read per provider at a time: a read already asked for is joined. The wait has an end of its
  # own, so an answer that never comes (a reader that restarted, or is not running) holds nothing.
  defp ask_usage_read(%State{} = state, provider) do
    case Map.get(state.usage_reads, provider) do
      {:pending, _ref} ->
        state

      _none ->
        ask_provider_usage(state, provider)
        ref = make_ref()
        Process.send_after(self(), {:usage_read_wait_over, provider, ref}, state.usage_read_wait_ms)
        %{state | usage_reads: Map.put(state.usage_reads, provider, {:pending, ref})}
    end
  end

  # The wait for a read ran out with no answer: it counts as a failed read, which holds nothing. One
  # dispatch walk uses it, and the next start asks for a read again. A wait whose read answered, or
  # an earlier wait's, is ignored.
  defp usage_read_wait_over(%State{} = state, provider, ref) do
    if Map.get(state.usage_reads, provider) == {:pending, ref} do
      Logger.warning("Provider usage read did not answer in time; starting runs without it provider=#{provider}")
      request_cycle(%{state | usage_reads: Map.put(state.usage_reads, provider, :read)})
    else
      state
    end
  end

  defp usage_read_reason(provider), do: "reading #{AgentProviders.display_name(provider)}'s usage before the run starts"

  # A read answered is used by one dispatch walk: the walk after it reads again.
  defp used_usage_reads(%State{} = state) do
    %{state | usage_reads: Map.reject(state.usage_reads, fn {_provider, read} -> read == :read end), usage_read_waits: []}
  end

  defp put_usage_headroom(%State{} = state, info, threshold, identifier) do
    key = UsageLimit.key(info)

    case Map.get(state.usage_limits, key) do
      %{phase: phase} when phase != :headroom ->
        state

      existing ->
        entry =
          UsageLimit.put_headroom(existing, info,
            now: state.clock.(),
            config: Config.settings!().execution.usage_limit,
            issue_identifier: identifier
          )

        if entry == existing, do: state, else: hold_new_runs_for_headroom(state, key, existing, entry, threshold)
    end
  end

  defp hold_new_runs_for_headroom(%State{} = state, key, existing, entry, threshold) do
    if is_nil(existing) do
      emit_usage_limit_event(:usage_limit_headroom, entry, issue_identifier: entry.issue_identifier)
    end

    Logger.warning(
      "Usage limit headroom hold provider=#{entry.provider} utilization=#{entry.utilization} reserve=#{threshold} " <>
        "scope=#{UsageLimit.scope_label(entry.scope)} window=#{entry.window} resets_at=#{DateTime.to_iso8601(entry.resets_at)} " <>
        "resume_at=#{DateTime.to_iso8601(entry.resume_at)} issue_identifier=#{entry.issue_identifier}"
    )

    state = put_usage_limits(state, Map.put(state.usage_limits, key, entry))
    arm_usage_limit_timer(state, key, entry)
  end

  # A headroom hold clears at `resume_at` without a canary: runs that went on under it already
  # showed the provider still serves requests.
  defp maybe_clear_usage_headroom(%State{} = state, key, entry) do
    if UsageLimit.remaining_ms(entry, state.clock.()) > 0 do
      arm_usage_limit_timer(state, key, entry)
    else
      clear_usage_limit(state, key, entry)
    end
  end

  # A person lifted a reserve hold: the provider never refused a run, so nothing is tried. The hold
  # clears as at its reset and the runs it held dispatch; the lift is remembered for the window.
  defp lift_usage_headroom(%State{} = state, key, entry) do
    Logger.warning(
      "Reserve hold lifted by a person condition=#{UsageLimit.condition(entry)} provider=#{entry.provider} " <>
        "reserve=#{Map.get(entry, :reserve)} window=#{entry.window} resets_at=#{format_optional_datetime(entry.resets_at)}"
    )

    lift = %{window: entry.window, resets_at: entry.resets_at, lifted_at: state.clock.()}

    state
    |> put_headroom_lifts(Map.put(state.headroom_lifts, key, lift))
    |> clear_usage_limit(key, entry)
  end

  # A lift stands until its window resets.
  defp drop_reset_headroom_lifts(%State{} = state) do
    now = state.clock.()
    kept = Map.filter(state.headroom_lifts, fn {_key, lift} -> lift_standing?(lift, now) end)
    if kept == state.headroom_lifts, do: state, else: put_headroom_lifts(state, kept)
  end

  defp lift_standing?(%{resets_at: %DateTime{} = resets_at}, now), do: DateTime.compare(resets_at, now) == :gt
  defp lift_standing?(_lift, _now), do: false

  defp drop_headroom_lifts(%State{} = state, provider) do
    kept = Map.reject(state.headroom_lifts, fn {{lift_provider, _scope}, _lift} -> lift_provider == provider end)
    if kept == state.headroom_lifts, do: state, else: put_headroom_lifts(state, kept)
  end

  defp put_headroom_lifts(%State{} = state, lifts) do
    lifts |> RunStore.put_headroom_lifts() |> log_run_store_error("persist lifted reserve holds")
    %{state | headroom_lifts: lifts}
  end

  defp persisted_headroom_lifts do
    case RunStore.get_headroom_lifts() do
      %{} = lifts ->
        lifts

      {:error, reason} ->
        Logger.warning("Failed to restore lifted reserve holds from run store: #{inspect(reason)}")
        %{}
    end
  end

  defp read_reserves do
    execution = Config.settings!().execution

    (execution.providers || %{})
    |> Map.keys()
    |> Enum.map(&{&1, Schema.Execution.reserve(execution, &1)})
    |> Enum.reject(fn {_provider, reserve} -> is_nil(reserve) end)
    |> Map.new()
  end

  # `execution.providers.<provider>.reserve` changed (raised, lowered or removed): each provider whose
  # reserve changed has its holds decided again with the usage last read, and a lift a person made
  # on it ends. Under the new reserve a reserve hold clears and the runs it held dispatch; still at or
  # above it, the hold stays and names the reserve now in force. A hold from the provider's refusal
  # is checked at once, as Try Now does; one already checking is left to its canary. A reserve
  # lowered below the usage last read places the hold.
  defp reserves_changed(%State{reserves: reserves} = state, reserves), do: state

  defp reserves_changed(%State{} = state, reserves) do
    changed =
      (Map.keys(state.reserves) ++ Map.keys(reserves))
      |> Enum.uniq()
      |> Enum.filter(&(Map.get(state.reserves, &1) != Map.get(reserves, &1)))
      |> Enum.sort()

    state = Enum.reduce(changed, %{state | reserves: reserves}, &decide_reserve_again/2)
    notify_dashboard()
    request_cycle(state)
  end

  defp decide_reserve_again(provider, %State{} = state) do
    reserve = Map.get(state.reserves, provider)
    Logger.info("Reserve changed provider=#{provider} reserve=#{inspect(reserve)}; deciding its holds again")
    state = drop_headroom_lifts(state, provider)

    state =
      state.usage_limits
      |> Enum.filter(fn {_key, entry} -> entry.provider == provider end)
      |> Enum.sort()
      |> Enum.reduce(state, fn {key, entry}, acc -> decide_hold_again(acc, key, entry, reserve) end)

    hold_at_reserve(state, provider, remembered_windows(state, provider), nil, [])
  end

  defp decide_hold_again(%State{} = state, key, %{phase: :headroom} = entry, reserve) do
    utilization = remembered_utilization(state, entry)

    if is_number(reserve) and is_number(utilization) and utilization >= reserve do
      entry = Map.merge(entry, %{reserve: reserve, utilization: utilization})
      Logger.warning("Reserve hold kept provider=#{entry.provider} utilization=#{utilization} reserve=#{reserve} window=#{entry.window}")
      put_usage_limits(state, Map.put(state.usage_limits, key, entry))
    else
      clear_usage_limit(state, key, entry)
    end
  end

  defp decide_hold_again(%State{} = state, key, %{phase: :paused} = entry, _reserve) do
    if UsageLimit.api_unreachable?(entry) or UsageLimit.sign_in_failed?(entry),
      do: state,
      else: check_usage_limit_now(state, key, entry, &recorded_issues_by_ids/1)
  end

  defp decide_hold_again(%State{} = state, _key, _canary, _reserve), do: state

  defp remembered_utilization(%State{} = state, entry) do
    case Map.get(state.usage_windows, {entry.provider, entry.window}) do
      %{utilization: utilization} when is_number(utilization) -> utilization
      _none -> Map.get(entry, :utilization)
    end
  end

  # The windows last read for `provider`, as a usage read reports them, for `hold_at_reserve/5`.
  defp remembered_windows(%State{} = state, provider) do
    for {{^provider, window}, %{resets_at: %DateTime{} = resets_at, utilization: utilization}} <- state.usage_windows,
        into: %{},
        do: {window, %{status: "allowed", utilization: utilization, resets_at: resets_at}}
  end

  defp put_usage_limits(%State{} = state, usage_limits) do
    usage_limits
    |> RunStore.put_usage_limits()
    |> log_run_store_error("persist usage limits")

    state = %{state | usage_limits: usage_limits}
    sync_usage_limit_reasons(state)
    state
  end

  # Each hold is a reason of Symphony's pause (`UsageLimit.sync_reasons/3`).
  defp sync_usage_limit_reasons(%State{} = state) do
    state.usage_limits
    |> UsageLimit.sync_reasons(state.clock.())
    |> log_run_store_error("write the usage limits' reasons on Symphony's pause")
  end

  # One event per hold transition: a new hold and its clearing. A refreshed hold, or a run
  # hitting a hold already in place, emits nothing.
  defp emit_usage_limit_event(event, entry, attrs \\ []) do
    reason =
      case event do
        :usage_limit_paused -> "#{UsageLimit.limit_label(entry)}; resumes at #{DateTime.to_iso8601(entry.resume_at)}"
        :usage_limit_headroom -> "#{UsageLimit.hold_label(entry)} (#{UsageLimit.limit_label(entry)} at #{round(entry.utilization * 100)}%) until #{DateTime.to_iso8601(entry.resume_at)}"
        :usage_limit_resumed -> UsageLimit.limit_label(entry)
      end

    Notifications.emit_event(
      event,
      Map.merge(Map.new(attrs), %{
        reason: reason,
        metadata: %{
          provider: entry.provider,
          scope: UsageLimit.scope_label(entry.scope),
          window: entry.window,
          since: entry.since,
          resets_at: entry.resets_at,
          resume_at: entry.resume_at,
          source: entry.source
        }
      })
    )
  end

  defp format_optional_datetime(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
  defp format_optional_datetime(nil), do: "unknown"

  defp usage_limit_error(%{phase: :headroom} = entry) do
    "provider at its reserve (provider=#{entry.provider} reserve=#{Map.get(entry, :reserve)} scope=#{UsageLimit.scope_label(entry.scope)}); " <>
      "resuming at #{DateTime.to_iso8601(entry.resume_at)}"
  end

  defp usage_limit_error(%{reason: "model_api_sign_in_failed"} = entry) do
    "the agent could not sign in to #{UsageLimit.provider_name(entry.provider)} (#{entry.error}); trying again at #{DateTime.to_iso8601(entry.resume_at)}"
  end

  defp usage_limit_error(%{reason: "model_api_unreachable"} = entry) do
    "model API unreachable (provider=#{entry.provider} error=#{entry.error}); probing again at #{DateTime.to_iso8601(entry.resume_at)}"
  end

  defp usage_limit_error(entry) do
    "usage limit reached (provider=#{entry.provider} scope=#{UsageLimit.scope_label(entry.scope)}); resuming at #{DateTime.to_iso8601(entry.resume_at)}"
  end

  # A usage limit a Conductor turn ran into, or a model API it could not reach (`usage_limit_seen/3`):
  # held as a run's is, with no run to hold with it.
  defp record_usage_limit_seen(%State{} = state, info, identifier) do
    {state, entry} = put_usage_limit(state, info, identifier)
    Logger.info("Usage limit seen outside a run provider=#{entry.provider} scope=#{UsageLimit.scope_label(entry.scope)} issue_identifier=#{identifier}")
    notify_dashboard()
    state
  end

  # A held retry whose every provider is held waits on the one line naming them all; one held on a
  # single provider keeps that hold's own error.
  defp usage_limit_wait_error(%State{} = state, %Issue{} = issue, entry) do
    case every_candidate_hold(state, issue) do
      [_, _ | _] = holds -> UsageLimit.all_held_line(holds, state.clock.(), [])
      _one_or_none -> usage_limit_error(entry)
    end
  end

  defp usage_limit_wait_error(_state, _issue, entry), do: usage_limit_error(entry)

  # What a ticket held by a usage limit reads: the hold's own label, or, when every provider of its
  # run's list is held, one line naming each of them and the earliest reset (TP-1617).
  defp usage_limit_hold_line(%State{} = state, %Issue{} = issue, hold) do
    case every_candidate_hold(state, issue) do
      [_, _ | _] = holds -> UsageLimit.all_held_line(holds, state.clock.(), [])
      _one_or_none -> UsageLimit.hold_label(hold)
    end
  end

  # The hold on each provider of the issue's run list (its run kind's own choice, then its
  # fallbacks), one per hold, when every one of them is held by a usage limit; [] when one is free
  # or only a Director's pause keeps it off.
  defp every_candidate_hold(%State{} = state, %Issue{} = issue) do
    repo_key = dispatch_repo_key(state, issue)
    candidates = AgentRunner.run_candidates(issue, Config.settings_for_repo!(repo_key), repo_key: repo_key)
    holds = Enum.map(candidates, &usage_limit_holding(state, issue, &1, false))

    if Enum.all?(holds), do: Enum.uniq_by(holds, &{&1.provider, &1.scope}), else: []
  end

  defp arm_usage_limit_timers(%State{} = state) do
    Enum.reduce(state.usage_limits, state, fn {key, entry}, acc -> arm_usage_limit_timer(acc, key, entry) end)
  end

  defp arm_usage_limit_timer(%State{} = state, key, entry) do
    case Map.get(state.usage_limit_timers, key) do
      timer_ref when is_reference(timer_ref) -> Process.cancel_timer(timer_ref)
      nil -> :ok
    end

    timer_ref = Process.send_after(self(), {:usage_limit_resume, key}, UsageLimit.remaining_ms(entry, state.clock.()))
    %{state | usage_limit_timers: Map.put(state.usage_limit_timers, key, timer_ref)}
  end

  # A timer that fires before `resume_at` (the hold was refreshed) is armed again.
  defp maybe_resume_usage_limit(%State{} = state, key, entry) do
    if UsageLimit.remaining_ms(entry, state.clock.()) > 0 do
      arm_usage_limit_timer(state, key, entry)
    else
      start_usage_limit_canary(state, key, entry, &recorded_issues_by_ids/1)
    end
  end

  # Try Now: a person says the limit is back, so the paused hold starts its canary now instead of
  # at `resume_at`. The hold moves to the canary phase with none picked yet, so it keeps every run
  # back while its held issues are read; its pending timer is dropped, as at `resume_at`.
  defp check_usage_limit_now(%State{} = state, key, entry, issue_fetcher) do
    case Map.get(state.usage_limit_timers, key) do
      timer_ref when is_reference(timer_ref) -> Process.cancel_timer(timer_ref)
      nil -> :ok
    end

    Logger.warning(
      "Usage limit check requested provider=#{entry.provider} scope=#{UsageLimit.scope_label(entry.scope)} " <>
        "resume_at=#{DateTime.to_iso8601(entry.resume_at)}; starting the canary now"
    )

    entry = UsageLimit.checking(entry)

    state
    |> put_usage_limits(Map.put(state.usage_limits, key, entry))
    |> start_usage_limit_canary(key, entry, issue_fetcher)
  end

  defp usage_limit_check_payload(%State{} = state, key) do
    usage_limit =
      case Map.fetch(state.usage_limits, key) do
        {:ok, entry} -> %{key => entry} |> UsageLimit.snapshot(state.usage_windows) |> hd()
        :error -> nil
      end

    Map.put(symphony_pause_status(), :usage_limit, usage_limit)
  end

  # At `resume_at` one held run goes out alone as the canary, first in dispatch order, while the
  # hold keeps every other run of the provider back. With nothing held the hold just clears. The
  # held issues are read from their records in a tracker task to order them; the hold stays as it is
  # until it answers.
  defp start_usage_limit_canary(%State{} = state, key, entry, issue_fetcher) do
    state = %{state | usage_limit_timers: Map.delete(state.usage_limit_timers, key)}
    held = held_usage_limit_retries(state, key)

    cond do
      held == [] -> end_usage_limit_without_canary(state, key, entry)
      usage_limit_canary_read_in_flight?(state, key) -> state
      true -> start_usage_limit_canary_read(state, key, held, issue_fetcher)
    end
  end

  defp start_usage_limit_canary_read(%State{} = state, key, held, issue_fetcher) do
    issue_ids = held |> Enum.map(fn {issue_id, _retry} -> issue_id end) |> Enum.sort()
    context = %{kind: :usage_limit_canary, key: key, issue_ids: issue_ids}
    start_tracker_task(state, context, fn -> issue_fetcher.(issue_ids) end)
  end

  defp end_usage_limit_without_canary(%State{} = state, key, entry) do
    if UsageLimit.api_unreachable?(entry),
      do: release_api_outage(state, key, entry),
      else: clear_usage_limit(state, key, entry)
  end

  defp usage_limit_canary_read_in_flight?(%State{tracker_tasks: tasks}, key) do
    Enum.any?(tasks, fn {_ref, context} -> context.kind == :usage_limit_canary and context.key == key end)
  end

  # The hold may have moved on while its issues were read: cleared, refreshed with time left (its
  # timer is armed again), or given a canary that is still alive. Only a hold still waiting for its
  # canary picks one, from the runs held now. A read that failed or died orders them by id, as the
  # tracker not returning them does.
  defp finish_usage_limit_canary_read(%State{} = state, %{key: key}, result) do
    with {:ok, entry} <- Map.fetch(state.usage_limits, key),
         true <- usage_limit_waiting_for_canary?(state, entry) do
      case held_usage_limit_retries(state, key) do
        [] -> end_usage_limit_without_canary(state, key, entry)
        held -> dispatch_usage_limit_canary(state, key, entry, held, result)
      end
    else
      _moved_on -> state
    end
  end

  defp usage_limit_waiting_for_canary?(%State{} = state, %{phase: :canary} = entry), do: not usage_limit_canary_alive?(state, entry.canary_issue_id)
  defp usage_limit_waiting_for_canary?(%State{} = state, %{phase: :paused} = entry), do: UsageLimit.remaining_ms(entry, state.clock.()) == 0
  defp usage_limit_waiting_for_canary?(%State{}, _entry), do: false

  defp dispatch_usage_limit_canary(%State{} = state, key, entry, held, result) do
    {issue_id, retry} = pick_usage_limit_canary(state, held, result)
    Logger.warning("Usage limit canary provider=#{entry.provider} scope=#{UsageLimit.scope_label(entry.scope)} issue_identifier=#{retry[:identifier]}")

    state
    |> put_usage_limits(Map.put(state.usage_limits, key, UsageLimit.canary(entry, issue_id)))
    |> release_usage_limit_retry(issue_id, retry)
    |> schedule_immediate_tick()
  end

  # A held retry that comes due while its hold's canary read is in flight stays held, so the pick
  # sees it; the pick releases it, or it waits the unknown-reset interval as under a canary.
  defp held_for_canary_read?(%State{} = state, issue_id, retry_token) do
    case Map.get(state.retry_attempts, issue_id) do
      %{retry_token: ^retry_token, usage_limit_key: key} when not is_nil(key) ->
        usage_limit_canary_read_in_flight?(state, key)

      _retry ->
        false
    end
  end

  defp keep_held_for_canary_read(%State{} = state, issue_id) do
    retry = Map.fetch!(state.retry_attempts, issue_id)
    delay_ms = unknown_reset_retry_ms()
    timer_ref = Process.send_after(self(), {:retry_issue, issue_id, retry.retry_token}, delay_ms)
    retry = Map.merge(retry, %{timer_ref: timer_ref, due_at_ms: System.monotonic_time(:millisecond) + delay_ms})
    %{state | retry_attempts: Map.put(state.retry_attempts, issue_id, retry)}
  end

  defp held_usage_limit_retries(%State{} = state, key) do
    Enum.filter(state.retry_attempts, fn {_issue_id, retry} -> Map.get(retry, :usage_limit_key) == key end)
  end

  # Issues the tracker no longer returns sort last, by id.
  defp pick_usage_limit_canary(%State{}, held, result) do
    held_by_id = Map.new(held)
    issue_ids = held_by_id |> Map.keys() |> Enum.sort()

    ordered_ids =
      case result do
        {:ok, issues} -> issues |> order_for_dispatch() |> Enum.map(& &1.id)
        {:error, _reason} -> []
      end

    issue_id = Enum.find(ordered_ids ++ issue_ids, &Map.has_key?(held_by_id, &1))
    {issue_id, Map.fetch!(held_by_id, issue_id)}
  end

  # Held retries go back to normal candidate selection with their attempt, as a retry waiting
  # for a slot does; the immediate tick dispatches them unless another gate still applies.
  defp clear_usage_limit(%State{} = state, key, entry) do
    Logger.warning("Usage limit resumed provider=#{entry.provider} scope=#{UsageLimit.scope_label(entry.scope)} paused_for_s=#{DateTime.diff(state.clock.(), entry.since)}")
    emit_usage_limit_event(:usage_limit_resumed, entry)
    withdraw_sign_in_question(entry)

    state =
      state
      |> put_usage_limits(Map.delete(state.usage_limits, key))
      |> Map.update!(:usage_limit_timers, &Map.delete(&1, key))

    state
    |> held_usage_limit_retries(key)
    |> Enum.reduce(state, fn {issue_id, retry}, acc -> release_usage_limit_retry(acc, issue_id, retry) end)
    |> schedule_immediate_tick()
  end

  defp end_claude_sign_in_holds(%State{} = state) do
    claude_sign_in? = fn {_key, entry} -> Map.get(entry, :provider) == "anthropic" and UsageLimit.sign_in_failed?(entry) end
    state = state.usage_limits |> Enum.filter(claude_sign_in?) |> Enum.reduce(state, fn {key, entry}, acc -> clear_usage_limit(acc, key, entry) end)
    state.api_outages |> Enum.filter(claude_sign_in?) |> Enum.reduce(state, fn {key, outage}, acc -> finish_api_outage(acc, key, outage) end)
  end

  # An unreachable-API hold with no run held on it (a hold taken outside an agent run) has no
  # canary: it is released so the next run probes the API, and remembered so a run that finds
  # the outage again continues it. The outage ends, with its resumed event, when no run has found
  # it again for `UsageLimit.outage_memory_seconds/1`.
  defp release_api_outage(%State{} = state, key, entry) do
    memory_seconds = UsageLimit.outage_memory_seconds(Config.settings!().execution.usage_limit)
    Logger.info("Model API hold released provider=#{entry.provider}; the next run probes the API")
    Process.send_after(self(), {:api_outage_over, key, entry.since}, memory_seconds * 1000)

    state
    |> put_usage_limits(Map.delete(state.usage_limits, key))
    |> Map.update!(:api_outages, &Map.put(&1, key, entry))
    |> schedule_immediate_tick()
  end

  defp finish_api_outage(%State{} = state, key, outage) do
    Logger.warning("Usage limit resumed provider=#{outage.provider} scope=#{UsageLimit.scope_label(outage.scope)} paused_for_s=#{DateTime.diff(outage.resume_at, outage.since)}")
    emit_usage_limit_event(:usage_limit_resumed, outage)
    withdraw_sign_in_question(outage)
    %{state | api_outages: Map.delete(state.api_outages, key)}
  end

  defp withdraw_sign_in_question(entry) do
    if UsageLimit.sign_in_failed?(entry), do: SignInHold.withdraw(entry)
  end

  defp schedule_immediate_tick(%State{} = state) do
    if poll_tick_coalesced?(state, System.monotonic_time(:millisecond)), do: state, else: schedule_tick(state, 0)
  end

  # The canary's first `rate_limit_event` came back allowed: only allowed events carry
  # `usage_windows`. A rejection ends the run instead (see finish_usage_limit_canary/2).
  defp clear_usage_limit_on_allowed_canary(%State{} = state, issue_id, %{usage_windows: %{} = windows}) when map_size(windows) > 0 do
    clear_usage_limit_canaries(state, issue_id)
  end

  defp clear_usage_limit_on_allowed_canary(%State{} = state, _issue_id, _update), do: state

  # A canary that hit the same limit was paused again by pause_for_usage_limit/5. Any other end
  # (success, a non-limit failure, another window's limit) clears the hold it was probing; the
  # run itself follows its normal path.
  defp finish_usage_limit_canary(%State{} = state, issue_id), do: clear_usage_limit_canaries(state, issue_id)

  defp clear_usage_limit_canaries(%State{} = state, issue_id) do
    state.usage_limits
    |> Enum.filter(fn {_key, entry} -> UsageLimit.canary?(entry, issue_id) end)
    |> Enum.reduce(state, fn {key, entry}, acc -> clear_usage_limit(acc, key, entry) end)
  end

  # A canary that left the active states before it ran is replaced by the next held run.
  defp recover_usage_limit_canaries(%State{} = state) do
    state.usage_limits
    |> Enum.filter(fn {_key, entry} -> entry.phase == :canary and not usage_limit_canary_alive?(state, entry.canary_issue_id) end)
    |> Enum.reduce(state, fn {key, entry}, acc ->
      Logger.info("Usage limit canary gone provider=#{entry.provider} scope=#{UsageLimit.scope_label(entry.scope)} issue_id=#{entry.canary_issue_id}; choosing another")
      start_usage_limit_canary(acc, key, entry, &recorded_issues_by_ids/1)
    end)
  end

  defp usage_limit_canary_alive?(%State{} = state, issue_id) do
    issue_claimed_or_running?(state, issue_id) or Map.has_key?(state.retry_attempts, issue_id) or
      Map.has_key?(state.slot_waiting, issue_id)
  end

  defp waiting_retry_held?(waiting, %Issue{} = issue, %State{} = state) do
    retry_attempt?(Map.get(waiting, :attempt)) and not is_nil(usage_limit_hold(state, issue))
  end

  # The retry takes its claim back, as a held retry keeps it, so no poll dispatches it afresh.
  defp hold_waiting_retry_for_usage_limit(%State{} = state, %Issue{} = issue, waiting) do
    metadata = Map.take(waiting, [:repo_key, :worker_host])

    %{state | claimed: MapSet.put(state.claimed, issue.id)}
    |> hold_retry_for_usage_limit(issue, waiting.attempt, metadata, usage_limit_hold(state, issue))
  end

  defp waiting_retry_provider_pause(waiting, %Issue{} = issue, %State{} = state) do
    if retry_attempt?(Map.get(waiting, :attempt)), do: provider_pause_hold(state, issue)
  end

  # The retry keeps its attempt and its claim (`hold_retry_for_provider_pause/5` takes it back), so
  # Resume sends it on and no poll dispatches it afresh.
  defp hold_waiting_retry_for_provider_pause(%State{} = state, %Issue{} = issue, waiting, provider) do
    hold_retry_for_provider_pause(state, issue, waiting.attempt, Map.take(waiting, [:repo_key, :worker_host]), provider)
  end

  defp release_usage_limit_retry(%State{} = state, issue_id, retry) do
    if is_reference(retry[:timer_ref]), do: Process.cancel_timer(retry.timer_ref)
    issue = %Issue{id: issue_id, identifier: retry[:identifier], title: retry[:title]}
    metadata = %{repo_key: retry[:repo_key], worker_host: retry[:worker_host]}

    state
    |> wait_for_slot(issue, retry.attempt, metadata, "usage limit resumed")
    |> Map.update!(:retry_attempts, &Map.delete(&1, issue_id))
  end

  defp usage_limit_held?(%Issue{} = issue, %State{} = state) do
    case usage_limit_hold(state, issue) do
      nil ->
        false

      entry ->
        Logger.debug("Skipping dispatch; usage limit holds provider=#{entry.provider} scope=#{UsageLimit.scope_label(entry.scope)} for #{issue_context(issue)}")
        true
    end
  end

  # The run's provider and model come from its run profile, resolved as at dispatch. A
  # continuation of a run that just ended is not held by a headroom hold.
  defp usage_limit_hold(state, issue, continuation? \\ false)

  defp usage_limit_hold(%State{usage_limits: usage_limits}, _issue, _continuation?) when map_size(usage_limits) == 0, do: nil

  defp usage_limit_hold(%State{} = state, %Issue{} = issue, continuation?) do
    usage_limit_holding(state, issue, run_profile_for_issue(state, issue, continuation?), continuation?)
  end

  # The paused provider the issue's next run waits on: its run profile, resolved as at dispatch, is
  # on a provider the Director paused, so none of its run kind's candidates can take it. A pause holds
  # every new run on the provider, as a reached usage limit does: a landing run and a continuation
  # too. Nil when none.
  defp provider_pause_hold(state, issue, continuation? \\ false)

  defp provider_pause_hold(%State{paused_providers: paused} = state, %Issue{} = issue, continuation?) do
    if MapSet.size(paused) > 0 do
      %{provider: provider} = run_profile_for_issue(state, issue, continuation?)
      if MapSet.member?(paused, provider), do: provider
    end
  end

  # The provider a skip for a paused provider names: the one a held retry waits on, else the one the
  # issue's next run would start on.
  defp paused_provider_of(%State{} = state, %Issue{} = issue), do: held_provider(state, issue.id) || provider_pause_hold(state, issue)

  defp usage_limit_holding(%State{usage_limits: usage_limits}, %Issue{} = issue, profile, continuation?) do
    UsageLimit.holding(usage_limits, Map.put(profile, :continuation, continuation?), issue.id)
  end

  # The run's provider and model, resolved as at dispatch: the run kind's own choice, or the
  # first of its fallbacks whose provider is not paused and no usage limit holds for this run.
  defp run_profile_for_issue(%State{} = state, %Issue{} = issue, continuation? \\ false) do
    repo_key = dispatch_repo_key(state, issue)
    run_profile_for_issue(state, issue, continuation?, Config.settings_for_repo!(repo_key), repo_key)
  end

  defp run_profile_for_issue(%State{} = state, %Issue{} = issue, continuation?, settings, repo_key) do
    # A continuation stays on its run kind's own choice: it never takes a fallback.
    available? = fn profile ->
      own_choice? = is_nil(profile.fallback)

      (own_choice? or not continuation?) and not MapSet.member?(state.paused_providers, profile.provider) and
        is_nil(usage_limit_holding(state, issue, profile, continuation?))
    end

    AgentRunner.run_profile(issue, settings, repo_key: repo_key, available?: available?)
  end

  # A run's reading is also the reader's latest for the provider, so a state asked for while a read
  # fails still shows it (`SymphonyElixir.ProviderUsage.remember/3`).
  defp remember_usage_windows(%State{} = state, %{usage_windows: %{} = windows}) do
    ProviderUsage.remember("anthropic", windows, server: state.provider_usage)
    %{state | usage_windows: UsageLimit.remember_windows(state.usage_windows, windows)}
  end

  defp remember_usage_windows(%State{} = state, _update), do: state

  defp usage_reading_run(nil), do: nil
  defp usage_reading_run(%{} = running_entry), do: UsageReadings.run(running_entry)

  defp persisted_usage_limits do
    case RunStore.get_usage_limits() do
      %{} = usage_limits ->
        usage_limits

      {:error, reason} ->
        Logger.warning("Failed to restore usage limits from run store: #{inspect(reason)}")
        %{}
    end
  end

  defp workspace_quota_status_from_config do
    min_free_bytes = Config.settings!().workspace.lifecycle.min_free_bytes

    if is_integer(min_free_bytes) and min_free_bytes > 0 do
      workspace_quota_status(min_free_bytes)
    else
      %{configured?: false, paused: false, reason: nil}
    end
  end

  defp apply_workspace_quota_result(%State{} = state, %{configured?: false} = quota) do
    %{
      state
      | workspace_lifecycle_quota: quota,
        workspace_quota_logged: false
    }
  end

  defp apply_workspace_quota_result(%State{} = state, %{paused: paused?} = quota) do
    logged? = if paused?, do: state.workspace_quota_logged, else: false
    %{state | workspace_lifecycle_quota: quota, workspace_quota_logged: logged?}
  end

  defp apply_workspace_quota_result(%State{} = state, quota) do
    Logger.warning("Ignoring invalid workspace quota result: #{inspect(quota)}")
    state
  end

  defp workspace_quota_status(min_free_bytes) do
    host_statuses =
      workspace_quota_hosts()
      |> Enum.map(&workspace_quota_host_status(&1, min_free_bytes))

    paused? = Enum.any?(host_statuses, &Map.get(&1, :paused))
    reason = host_statuses |> Enum.filter(&Map.get(&1, :paused)) |> Enum.map_join("; ", & &1.reason)
    free_values = host_statuses |> Enum.map(&Map.get(&1, :free_bytes)) |> Enum.filter(&is_integer/1)

    %{
      configured?: true,
      paused: paused?,
      reason: if(reason == "", do: nil, else: reason),
      free_bytes: Enum.min(free_values, fn -> nil end),
      min_free_bytes: min_free_bytes,
      checked_at: DateTime.utc_now(),
      hosts: host_statuses
    }
  end

  defp workspace_quota_hosts do
    case Config.settings!().worker.ssh_hosts do
      hosts when is_list(hosts) and hosts != [] -> hosts
      _ -> [nil]
    end
  end

  defp workspace_quota_host_status(worker_host, min_free_bytes) do
    host = quota_host_label(worker_host)

    case Workspace.free_bytes(worker_host) do
      {:ok, free_bytes} ->
        paused? = free_bytes < min_free_bytes

        %{
          worker_host: host,
          free_bytes: free_bytes,
          min_free_bytes: min_free_bytes,
          paused: paused?,
          reason:
            if(paused?,
              do: "The workspace disk on #{host} has less free space than the minimum Symphony needs."
            )
        }

      {:error, reason} ->
        Logger.debug("Workspace free-space check failed host=#{host} reason=#{inspect(reason)}")

        %{
          worker_host: host,
          free_bytes: nil,
          min_free_bytes: min_free_bytes,
          paused: true,
          reason: ErrorSentence.describe_failure("Symphony could not check the free space on #{host}.", reason)
        }
    end
  end

  defp quota_host_label(nil), do: "local"
  defp quota_host_label(worker_host), do: worker_host

  defp workspace_quota_paused?(%State{workspace_lifecycle_quota: %{paused: true}}), do: true
  defp workspace_quota_paused?(_state), do: false

  defp log_workspace_quota_pause(%State{workspace_quota_logged: true} = state), do: state

  defp log_workspace_quota_pause(%State{} = state) do
    Logger.warning("Workspace free-space threshold not met #{workspace_quota_error(state)}; pausing new dispatch")

    %{state | workspace_quota_logged: true}
  end

  defp workspace_quota_error(%State{workspace_lifecycle_quota: %{reason: reason}}) when is_binary(reason),
    do: reason

  defp workspace_quota_error(_state), do: "workspace free-space threshold not met"

  defp log_dispatch_pause(%State{operator_pause_logged: true} = state), do: state

  defp log_dispatch_pause(%State{} = state) do
    case Pauses.dispatch_reasons(symphony_pause()) do
      [] ->
        state

      reasons ->
        for reason <- reasons do
          Logger.warning("Dispatch pause active kind=#{reason.kind} reason=#{inspect(reason.text)} paused_at=#{inspect(reason.set_at)}; skipping dispatch")
        end

        %{state | operator_pause_logged: true}
    end
  end

  defp log_daily_budget_pause(%State{budget_daily_paused_logged: true} = state), do: state

  defp log_daily_budget_pause(%State{} = state) do
    case Config.settings!().execution.max_tokens_per_day do
      limit when is_integer(limit) and limit > 0 and state.budget_daily_used >= limit ->
        Logger.warning("Daily token budget exhausted daily_used=#{state.budget_daily_used} daily_limit=#{limit} day_started_on=#{Date.to_iso8601(state.budget_day_started_on)}; pausing new dispatch")
        %{state | budget_daily_paused_logged: true}

      _ ->
        state
    end
  end

  defp budget_snapshot(%State{} = state) do
    agent = Config.settings!().execution
    daily_limit = agent.max_tokens_per_day
    daily_used = max(state.budget_daily_used || 0, 0)

    %{
      per_issue_limit: agent.max_tokens_per_issue,
      daily_limit: daily_limit,
      daily_used: daily_used,
      daily_remaining: budget_remaining(daily_limit, daily_used),
      daily_paused: daily_budget_paused?(state)
    }
  end

  defp dispatch_state_snapshot(%State{} = state) do
    settings = Config.settings!()
    agent = settings.execution

    SymphonyElixir.DispatchState.compute(
      %{
        symphony_pause: symphony_pause(),
        budget_daily_used: state.budget_daily_used,
        budget_day_started_on: state.budget_day_started_on,
        tracker_health: state.tracker_health,
        usage_limits: UsageLimit.snapshot(state.usage_limits, state.usage_windows)
      },
      %{
        run_profiles: run_profiles_in_use(state, settings),
        daily_limit: agent.max_tokens_per_day,
        quality_gate: settings.quality_gate,
        learnings: settings.learnings,
        tracker_kind: settings.tracker.kind,
        tracker_api_key_present?: Secret.present?(settings.tracker.api_key)
      },
      System.get_env()
    )
  end

  # Every provider and model a run could resolve to, across run kinds and configured repos.
  # Only needed (and only resolved) while a usage-limit hold is in place.
  defp run_profiles_in_use(%State{usage_limits: usage_limits}, _settings) when map_size(usage_limits) == 0, do: []

  defp run_profiles_in_use(%State{}, settings) do
    for settings <- with_repo_settings(settings), kind <- RunKind.names(), uniq: true do
      settings |> Config.run(kind) |> Map.take([:provider, :model]) |> Map.put(:kind, kind)
    end
  end

  # Symphony's settings, then each configured repository's.
  defp with_repo_settings(settings) do
    repo_settings =
      for {:ok, repos} <- [Config.repos()], repo <- repos, {:ok, repo_settings} <- [Config.settings_for_repo(repo.name)], do: repo_settings

    [settings | repo_settings]
  end

  # Every provider and its state (`SymphonyElixir.Providers`): the pause read for each provider the
  # Director paused, so a Pause or a Resume shows in the next state, which each pushes at once.
  defp providers_snapshot(%State{} = state) do
    Providers.list(%{
      runs: Providers.configured_runs(with_repo_settings(Config.settings!())),
      pauses: Map.new(state.paused_providers, &{&1, provider_pause(&1)}),
      usage_limits: Map.values(state.usage_limits),
      usage_windows: state.usage_windows,
      working: for({_issue_id, %{run_profile: %{provider: provider}}} <- state.running, do: provider),
      tokens_today: state.provider_tokens_today,
      reserves: Providers.reserves(Config.settings!()),
      base_urls: Providers.base_urls(Config.settings!())
    })
  end

  # A provider's pause, nil when its record can't be read.
  defp provider_pause(provider) do
    case Pauses.get({:provider, provider}) do
      {:ok, pause} -> pause
      {:error, _unreadable} -> nil
    end
  end

  defp budget_remaining(limit, used) when is_integer(limit) and limit > 0 do
    max(limit - used, 0)
  end

  defp budget_remaining(_limit, _used), do: nil

  defp workspace_lifecycle_snapshot(%State{} = state) do
    quota = state.workspace_lifecycle_quota || %{configured?: false, paused: false, reason: nil}

    %{
      quota_configured: Map.get(quota, :configured?, false),
      quota_paused: Map.get(quota, :paused, false),
      quota_reason: Map.get(quota, :reason),
      free_bytes: Map.get(quota, :free_bytes),
      min_free_bytes: Map.get(quota, :min_free_bytes),
      checked_at: Map.get(quota, :checked_at),
      hosts: Map.get(quota, :hosts, [])
    }
  end

  defp retry_candidate_issue?(%Issue{} = issue, terminal_states) do
    candidate_issue?(issue, active_state_set(), terminal_states) and
      !issue_held?(issue, terminal_states) and
      !flow_gated?(issue)
  end

  # A retry or a continuation passes the same review-flow gate as the poll (`review_flow_reason/2`'s
  # reviewer and watcher parts): a Code Review or QA run starts only on the watcher's `dispatch`,
  # and with auto-merge on the PR and CI watcher lands a `Merging` issue without an agent, the
  # landing agent running only when its decision hands the PR to one
  # (`SymphonyElixir.PrWatch.dispatch_reason/2`). Without it, the continuation of a reviewer run
  # that approved reads the ticket again, now in QA, and starts QA on a head a fix is owed on.
  defp flow_gated?(%Issue{} = issue) do
    if code_review_reviewer_disabled?(issue) or watch_gate_reason(issue) != nil do
      Logger.debug("Skipping dispatch; the review flow holds #{issue_context(issue)} back on its PR")
      true
    else
      false
    end
  end

  # Why the PR and CI watcher's decision holds the issue's run back: a Code Review or QA run starts
  # on a conflict-free head whatever CI says (the decision `dispatch`), and a `Merging` landing agent only when
  # the decision hands the PR to one. Nil in every other phase.
  defp watch_gate_reason(%Issue{} = issue) do
    case issue_repo_key(issue) do
      repo_key when is_binary(repo_key) ->
        case Config.settings_for_repo(repo_key) do
          {:ok, settings} -> PrWatch.dispatch_reason(%{issue | repo_key: repo_key}, settings)
          {:error, _reason} -> nil
        end

      nil ->
        PrWatch.dispatch_reason(issue, Config.settings!())
    end
  end

  # The reviewer run starts only on the PR watcher's `dispatch`: a conflict-free head, whatever CI says.
  defp code_review_head_blocked?(%Issue{} = issue) do
    code_review_issue?(issue) and watch_gate_reason(issue) != nil
  end

  # A repo with the reviewer turned off cannot review anything. `ReviewAgent.evaluate/4` answers a
  # disabled reviewer with a fabricated approval, so dispatching the run would record a verdict no
  # reviewer made and move the ticket straight to `Merging`. The ticket is parked instead, with the
  # reason recorded once; turning `review_agent` on opens the gate.
  defp code_review_reviewer_disabled?(%Issue{} = issue) do
    code_review_issue?(issue) and not code_review_reviewer_enabled?(issue)
  end

  # A repo's reviewer setting, read the way every other review-flow decision reads it. A repo whose
  # config cannot be resolved has no reviewer to run, so it parks rather than risk a fabricated
  # approval.
  defp code_review_reviewer_enabled?(%Issue{} = issue) do
    case issue_repo_key(issue) do
      repo_key when is_binary(repo_key) -> review_agent_enabled_for_repo(repo_key, issue)
      _none -> false
    end
  end

  defp code_review_issue?(%Issue{state: state} = issue) when is_binary(state) do
    normalize_issue_state(state) == normalize_issue_state(code_review_state(issue))
  end

  defp code_review_issue?(_issue), do: false

  defp code_review_state(%Issue{} = issue) do
    case issue_repo_key(issue) do
      nil ->
        @code_review_state

      repo_key ->
        case Config.settings_for_repo(repo_key) do
          {:ok, settings} -> settings.tracker.code_review_state
          {:error, _reason} -> @code_review_state
        end
    end
  end

  defp ticket_ci_state(%Issue{id: issue_id}) when is_binary(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      %{} = record -> TicketState.current_ci_state(record)
      _none_or_error -> nil
    end
  end

  defp ticket_ci_state(_issue), do: nil

  # The QA run starts only on the PR watcher's `dispatch` too: CI runs beside it and gates the merge.
  defp qa_head_blocked?(%Issue{} = issue) do
    qa_issue?(issue) and watch_gate_reason(issue) != nil
  end

  defp qa_issue?(%Issue{state: state} = issue) when is_binary(state) do
    normalize_issue_state(state) == normalize_issue_state(qa_state(issue))
  end

  defp qa_issue?(_issue), do: false

  defp qa_state(%Issue{} = issue) do
    case issue_repo_key(issue) do
      nil ->
        @qa_state

      repo_key ->
        case Config.settings_for_repo(repo_key) do
          {:ok, settings} -> settings.tracker.qa_state
          {:error, _reason} -> @qa_state
        end
    end
  end

  # Records the no-dispatch event when a gate closed because a Code Review or QA
  # ticket is held back (by the watcher's decision, or a repo with no reviewer); a no-op for every
  # other blocked ticket.
  defp note_blocked_flow_head(%State{} = state, %Issue{} = issue) do
    cond do
      code_review_reviewer_disabled?(issue) -> note_code_review_reviewer_disabled(state, issue)
      code_review_head_blocked?(issue) -> note_held_run(state, issue, "the reviewer", "code_review_head_not_green")
      qa_head_blocked?(issue) -> note_held_run(state, issue, "QA", @qa_head_not_green_signal)
      true -> state
    end
  end

  # Parks a Code Review or QA ticket the PR watcher's decision holds back, logging the watcher's own
  # reason (the gate reads it, not the head's status: a green head can be held) and recording it once
  # per head and reason, so the ledger carries the no-dispatch event without repeating it on every
  # poll tick. The ticket stays exactly where it is: the state is returned unchanged, and the run is
  # dispatched once the watcher's decision lets it.
  defp note_held_run(%State{} = state, %Issue{} = issue, run, signal) do
    reason = watch_gate_reason(issue)

    with %{head_sha: head, status: status} <- ticket_ci_state(issue),
         false <- latest_held_signal?(issue, signal, head, reason) do
      record_signal(issue, signal, %{head: head, status: status, reason: reason})
    end

    Logger.info("Not dispatching #{run} for #{issue_context(issue)}: #{reason}")

    state
  end

  # Whether the newest signal on the ticket is `name` for the same head and reason.
  defp latest_held_signal?(%Issue{id: issue_id}, name, head, reason) do
    case RunStore.get_ticket_state(issue_id) do
      %{} = record ->
        match?([%{name: ^name, details: %{head: ^head, reason: ^reason}}], TicketState.recent_signals(record, 1))

      _none_or_error ->
        false
    end
  end

  # Parks a Code Review ticket whose repo has the reviewer off, recording why once so the ledger
  # carries the no-dispatch event without repeating it on every poll tick. The ticket stays exactly
  # where it is: the state is returned unchanged, and turning `review_agent` on opens the gate.
  defp note_code_review_reviewer_disabled(%State{} = state, %Issue{} = issue) do
    unless code_review_reviewer_disabled_recorded?(issue) do
      record_signal(issue, @code_review_reviewer_disabled_signal, %{})
    end

    Logger.warning("Not dispatching the reviewer for #{issue_context(issue)}: code_review.enabled is false for its repo")

    state
  end

  # The reason is a repo config, not a head, so one recording per ticket is enough; any signal of
  # this name in the ledger means it was already recorded.
  defp code_review_reviewer_disabled_recorded?(%Issue{id: issue_id} = issue) when is_binary(issue_id) do
    case issue_repo_key(issue) do
      repo_key when is_binary(repo_key) ->
        Enum.any?(Handoff.signals(repo_key, issue_id), &(&1.name == @code_review_reviewer_disabled_signal))

      _none ->
        false
    end
  end

  defp code_review_reviewer_disabled_recorded?(_issue), do: false

  defp repo_key_opt(repo_key) when is_binary(repo_key) and repo_key != "", do: [repo_key: repo_key]
  defp repo_key_opt(_repo_key), do: []

  # A `Merging` issue is approved; keep re-dispatching its landing agent instead of parking it.
  defp merging_state?(state_name) when is_binary(state_name) do
    normalize_issue_state(state_name) == @merging_state
  end

  defp merging_state?(_state_name), do: false

  # A ticket that holds a slot, or runs through its ancestor's, may run; any other needs a free one.
  # With more slots in use than the count, one whose slot another ticket's run works in side by side
  # (`Slots.list_side_by_side_holders/3`) waits for that run's end.
  defp dispatch_slots_available?(%Issue{id: issue_id}, %State{} = state) do
    (slot_cost(state, issue_id) == 0 or available_slots(state) > 0) and not slot_worked_side_by_side?(state, issue_id)
  end

  defp slot_worked_side_by_side?(%State{} = state, issue_id), do: not is_nil(find_side_by_side_run(state, issue_id))

  # The ticket whose run works, side by side, in the slot `issue_id` would work in (the one it holds,
  # else the one of the ticket it runs through), with more slots in use than the count; nil when none does.
  defp find_side_by_side_run(%State{} = state, issue_id) do
    parents = state.slot_parents || %{}
    occupied = occupied_slot_ids(state)
    holder_id = if issue_id in occupied, do: issue_id, else: Slots.through(issue_id, occupied, parents)

    if holder_id && slot_count_exceeded?(state) do
      holder_id
      |> Slots.list_side_by_side_holders(state.slot_holders, parents)
      |> Enum.find(&Map.has_key?(state.running, &1))
    end
  end

  defp put_running_entry(%State{} = state, issue_id, running_entry)
       when is_binary(issue_id) and is_map(running_entry) do
    %{state | running: Map.put(state.running, issue_id, running_entry)}
  end

  defp put_running_entry(state, _issue_id, _running_entry), do: state

  defp enforce_issue_budget(%State{} = state, issue_id) when is_binary(issue_id) do
    limit = Config.settings!().execution.max_tokens_per_issue
    running_entry = Map.get(state.running, issue_id)
    total_tokens = running_entry_total_tokens(running_entry)

    if is_integer(limit) and limit > 0 and total_tokens >= limit do
      log_issue_budget_exhausted(issue_id, running_entry, limit, total_tokens)

      emit_budget_exceeded(running_entry, %{
        reason: ErrorSentence.describe({:budget_exhausted, %{limit: limit}}),
        tokens: run_tokens(running_entry),
        metadata: %{source: "orchestrator", scope: "issue", limit: limit}
      })

      # The run's end goes on the ticket's history before the stop drops the task's DOWN, and what
      # it got done is read from its workspace before anything else touches it.
      record_dispatch_outcome(running_entry, {:budget_exhausted, %{limit: limit, tokens: run_tokens(running_entry)}})
      facts = running_budget_facts(state, running_entry, issue_id, limit, total_tokens)

      state
      |> terminate_running_issue(issue_id,
        status: "budget_exhausted",
        error: ErrorSentence.describe({:budget_exhausted, %{limit: limit}})
      )
      |> mark_budget_exhausted(issue_id)
      |> ask_spent_budget(running_repo_key(state, running_entry), issue_id, facts)
    else
      state
    end
  end

  defp enforce_issue_budget(state, _issue_id), do: state

  defp running_budget_facts(state, running_entry, issue_id, limit, total_tokens) do
    repo_key = running_repo_key(state, running_entry)
    workspace = Map.get(running_entry, :workspace_path)
    worker_host = Map.get(running_entry, :worker_host)
    budget_facts(Map.get(running_entry, :identifier) || issue_id, total_tokens, limit, branch_head(issue_id, repo_key), workspace, worker_host)
  end

  defp budget_facts(name, total_tokens, limit, pr_head, workspace, worker_host) do
    progress = WorkspaceHead.progress(workspace, worker_host) || %{}

    %{
      name: name,
      total_tokens: total_tokens,
      limit: limit,
      pushed: is_binary(pr_head),
      unpushed_commits: Map.get(progress, :unpushed_commits),
      changed_files: Map.get(progress, :changed_files)
    }
  end

  # A run that spent its budget pauses its ticket on a question (`SymphonyElixir.TokenBudget`): the
  # pause holds it from then on, so it leaves `budget_exhausted`, which holds only the tickets whose
  # question is not asked yet (the store refused it, or the start-up found the spent run). Each
  # dispatch pass asks theirs again (`ask_spent_budgets/2`).
  defp ask_spent_budget(%State{} = state, repo_key, issue_id, facts) do
    case TokenBudget.ask({:ticket, repo_key, issue_id}, facts) do
      {:ok, _question} ->
        %{state | budget_exhausted: MapSet.delete(state.budget_exhausted, issue_id)}

      {:error, reason} ->
        Logger.warning("Failed to ask what now for issue_id=#{issue_id} issue_identifier=#{facts.name}, whose run spent its token budget; it stays held: #{inspect(reason)}")
        state
    end
  end

  # The candidates whose run spent its budget before their question was asked get it now, with the
  # facts of their newest run, which is the one that spent it (`hydrate_budget_exhausted/1`).
  # Without a limit there is nothing to name, and the next start-up frees them.
  defp ask_spent_budgets(%State{budget_exhausted: spent} = state, issues) do
    case Config.settings!().execution.max_tokens_per_issue do
      limit when is_integer(limit) and limit > 0 ->
        for %Issue{id: issue_id} = issue <- issues, MapSet.member?(spent, issue_id), reduce: state do
          acc -> ask_spent_budget_of(acc, issue, limit)
        end

      _no_limit ->
        state
    end
  end

  defp ask_spent_budget_of(state, %Issue{id: issue_id} = issue, limit) do
    repo_key = dispatch_repo_key(state, issue)
    run = newest_run(repo_key, issue_id) || %{}
    total = with %{total_tokens: total} when is_integer(total) <- Map.get(run, :tokens), do: total
    facts = budget_facts(issue.identifier || issue_id, total, limit, branch_head(issue_id, repo_key), Map.get(run, :workspace_path), Map.get(run, :worker_host))
    ask_spent_budget(state, repo_key, issue_id, facts)
  end

  defp newest_run(repo_key, issue_id) do
    case RunStore.list_issue_runs(repo_key, issue_id) do
      [run | _older] -> run
      _none -> nil
    end
  end

  defp running_entry_total_tokens(running_entry) when is_map(running_entry) do
    entry_total_tokens(running_entry)
  end

  defp running_entry_total_tokens(_running_entry), do: 0

  # The run's totals, every kind of token it spent and its turns, never the last update's.
  defp log_issue_budget_exhausted(issue_id, running_entry, limit, total_tokens) do
    identifier = Map.get(running_entry, :identifier, issue_id)
    session_id = running_entry_session_id(running_entry)
    tokens = run_tokens(running_entry)

    Logger.warning(
      "Issue token budget exhausted: issue_id=#{issue_id} issue_identifier=#{identifier} session_id=#{session_id} " <>
        "run_input_tokens=#{tokens.input_tokens} run_uncached_input_tokens=#{tokens.uncached_input_tokens} " <>
        "run_cached_input_tokens=#{tokens.cached_input_tokens} run_cache_creation_input_tokens=#{tokens.cache_creation_input_tokens} " <>
        "run_output_tokens=#{tokens.output_tokens} turns=#{Map.get(running_entry, :turn_count, 0)} total_tokens=#{total_tokens} limit=#{limit}; " <>
        "stopping active agent without retry and asking what now"
    )
  end

  defp mark_budget_exhausted(%State{} = state, issue_id) when is_binary(issue_id) do
    %{state | budget_exhausted: MapSet.put(state.budget_exhausted, issue_id)}
  end

  defp apply_codex_token_delta(
         %{codex_totals: codex_totals} = state,
         %{uncached_input_tokens: input, output_tokens: output, total_tokens: total} = token_delta
       )
       when is_integer(input) and is_integer(output) and is_integer(total) do
    state = reset_daily_budget_if_needed(state)
    codex_totals = apply_token_delta(codex_totals, token_delta)
    persist_codex_totals(codex_totals)

    %{
      state
      | codex_totals: codex_totals,
        budget_daily_used: state.budget_daily_used + max(total, 0)
    }
    |> log_daily_budget_pause()
  end

  defp apply_codex_token_delta(state, _token_delta), do: state

  # The run's tokens count for the provider it started on, after `apply_codex_token_delta/2` began
  # the day.
  defp apply_provider_token_delta(%State{} = state, %{run_profile: %{provider: provider}}, %{total_tokens: total}) when is_integer(total),
    do: %{state | provider_tokens_today: add_provider_tokens(state.provider_tokens_today, provider, total)}

  defp apply_provider_token_delta(state, _running_entry, _token_delta), do: state

  defp apply_rate_limits(%State{} = state, update) when is_map(update) do
    case AgentTelemetry.extract_rate_limits(update) do
      %{} = rate_limits ->
        %{state | rate_limits: rate_limits}

      _ ->
        state
    end
  end

  defp apply_rate_limits(state, _update), do: state

  defp apply_token_delta(codex_totals, token_delta) do
    uncached_input_tokens = codex_totals_uncached_input_tokens(codex_totals) + token_delta.uncached_input_tokens
    cached_input_tokens = Map.get(codex_totals, :cached_input_tokens, 0) + token_delta.cached_input_tokens

    cache_creation_input_tokens =
      Map.get(codex_totals, :cache_creation_input_tokens, 0) + token_delta.cache_creation_input_tokens

    output_tokens = Map.get(codex_totals, :output_tokens, 0) + token_delta.output_tokens
    total_tokens = Map.get(codex_totals, :total_tokens, 0) + token_delta.total_tokens

    seconds_running =
      Map.get(codex_totals, :seconds_running, 0) + Map.get(token_delta, :seconds_running, 0)

    %{
      input_tokens: max(0, uncached_input_tokens + cached_input_tokens + cache_creation_input_tokens),
      uncached_input_tokens: max(0, uncached_input_tokens),
      cached_input_tokens: max(0, cached_input_tokens),
      cache_creation_input_tokens: max(0, cache_creation_input_tokens),
      output_tokens: max(0, output_tokens),
      total_tokens: max(0, total_tokens),
      seconds_running: max(0, seconds_running)
    }
  end

  defp codex_totals_uncached_input_tokens(codex_totals) when is_map(codex_totals) do
    case Map.get(codex_totals, :uncached_input_tokens) do
      value when is_integer(value) -> max(value, 0)
      _ -> max(Map.get(codex_totals, :input_tokens, 0) - Map.get(codex_totals, :cached_input_tokens, 0), 0)
    end
  end

  defp codex_totals_uncached_input_tokens(_codex_totals), do: 0

  defp extract_token_delta(running_entry, %{event: _, timestamp: _} = update) do
    running_entry = running_entry || %{}
    usage = AgentTelemetry.extract_token_usage(update)

    {
      compute_token_delta(
        running_entry,
        :uncached_input,
        usage,
        :last_reported_uncached_input_tokens
      ),
      compute_token_delta(
        running_entry,
        :cached_input,
        usage,
        :last_reported_cached_input_tokens
      ),
      compute_token_delta(
        running_entry,
        :cache_creation_input,
        usage,
        :last_reported_cache_creation_input_tokens
      ),
      compute_token_delta(
        running_entry,
        :output,
        usage,
        :last_reported_output_tokens
      ),
      compute_token_delta(
        running_entry,
        :total,
        usage,
        :last_reported_total_tokens
      )
    }
    |> Tuple.to_list()
    |> then(fn [uncached_input, cached_input, cache_creation_input, output, total] ->
      input_delta = uncached_input.delta + cached_input.delta + cache_creation_input.delta
      input_reported = uncached_input.reported + cached_input.reported + cache_creation_input.reported

      %{
        input_tokens: input_delta,
        uncached_input_tokens: uncached_input.delta,
        cached_input_tokens: cached_input.delta,
        cache_creation_input_tokens: cache_creation_input.delta,
        output_tokens: output.delta,
        total_tokens: total.delta,
        input_reported: input_reported,
        uncached_input_reported: uncached_input.reported,
        cached_input_reported: cached_input.reported,
        cache_creation_input_reported: cache_creation_input.reported,
        output_reported: output.reported,
        total_reported: total.reported
      }
    end)
  end

  defp compute_token_delta(running_entry, token_key, usage, reported_key) do
    next_total = AgentTelemetry.get_token_usage(usage, token_key)
    prev_reported = reported_token(running_entry, reported_key)

    delta =
      if is_integer(next_total) and next_total >= prev_reported do
        next_total - prev_reported
      else
        0
      end

    %{
      delta: max(delta, 0),
      reported: if(is_integer(next_total), do: next_total, else: prev_reported)
    }
  end

  defp reported_token(running_entry, :last_reported_uncached_input_tokens),
    do: last_reported_token(running_entry, :uncached_input)

  defp reported_token(running_entry, :last_reported_cached_input_tokens),
    do: last_reported_token(running_entry, :cached_input)

  defp reported_token(running_entry, :last_reported_cache_creation_input_tokens),
    do: last_reported_token(running_entry, :cache_creation_input)

  defp reported_token(running_entry, :last_reported_output_tokens),
    do: last_reported_token(running_entry, :output)

  defp reported_token(running_entry, :last_reported_total_tokens),
    do: last_reported_token(running_entry, :total)

  defp running_seconds(%DateTime{} = started_at, %DateTime{} = now) do
    max(0, DateTime.diff(now, started_at, :second))
  end

  defp running_seconds(_started_at, _now), do: 0

  # The dashboard shows a run as waiting for Linear until its latest wait ends.
  defp active_linear_wait_until(%{linear_wait_until: %DateTime{} = wait_until}, %DateTime{} = now) do
    if DateTime.after?(wait_until, now), do: wait_until
  end

  defp active_linear_wait_until(_running_entry, _now), do: nil

  defp seconds_since(%DateTime{} = timestamp, %DateTime{} = now) do
    max(0, DateTime.diff(now, timestamp, :second))
  end

  defp seconds_since(_timestamp, _now), do: nil
end
