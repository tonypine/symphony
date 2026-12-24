defmodule SymphonyElixir.RemoteRuns.RunnerLoss do
  @moduledoc """
  Ends as lost a remote run whose runner is gone, from what its host reports: the run cannot report
  again, so nothing else would end it.

  A host's agent reports the runs it holds (`runs`: each run whose `run.start` it is carrying out,
  `starting`, then each sandbox's latest started run and whether its runner is gone, past the
  start's grace), and each report goes through `after_host_report/3`. A run the host lists as
  starting (its sandbox being made, its image pulled) is the host's, however long that takes, and is
  never lost: after Symphony's restart lost the command stream, the host's report says the run is
  on its way, so it is neither ended nor started a second time. A
  run Symphony keeps a spec for (`SymphonyElixir.RunStore.list_run_specs/0`: its `run.finished` is
  not applied yet) on that host is ended lost (`SymphonyElixir.RemoteRuns.Report.lost/2`, which
  records its `run.finished` and has `SymphonyElixir.RemoteRuns.FinishedRun` decide what comes
  after it) when:

    * the host reports its runner gone: a runner that ended without delivering its end, a sandbox
      the host's restart stopped, a runner killed in its sandbox. A host that saw the runner's
      process end reports it at once, with how it ended (`runner_end`: its exit status and the end
      of what it printed), and the loss's reason says so: "The runner of run … ended (exit status
      1) without reporting the run's end. Its last output: …";
    * the host does not list it, its `run.start` no longer waits in the host's command stream
      (`SymphonyElixir.Infrastructure.CommandStream.pending?/4`) and it was dispatched longer than
      the start's grace before the report (`@start_grace_seconds`): the host has no such run, as
      after its state was lost, or after Symphony's restart lost a `run.start` the agent never
      took.

  A `run.start` the host's agent declines (`start_declined/4`: a spec it cannot read, a secret it
  could not fetch, an image it could not pull, another runner still up in the ticket's sandbox, no place left) ends
  its run lost with the agent's reason, so its ticket goes on rather than wait on a start that never
  comes. A start declined for good is marked so (`start_refused`): its ticket is held while the host
  refuses runs, not retried (`SymphonyElixir.RemoteRuns.HostRun`).

  A host that stops reporting says nothing of its runs, so its silence is the state that ends them:
  `after_silence/2`, at each of the orchestrator's polls, ends lost every run on a host silent
  longer than `@silent_run_seconds` (ten minutes: past `SymphonyElixir.RemoteRuns.Placement`'s
  three, and past a host VM's restart and boot, so a VM its machine restarts or recreates is
  recovered, and its runs ended, by `SymphonyElixir.Infrastructure.HostVm` first). Silence is
  measured from Symphony's own start at the latest: a host could not report while Symphony was
  down. Nor could it while Symphony did not answer at its own public address, the one its hosts report
  to (the house's internet was out, the tunnel was down): before a silence ends a run Symphony asks
  for itself there (`SymphonyElixir.Infrastructure.Address.answers_from_outside/0`), and when it does
  not answer the run goes on, its runner keeping its reports for when it can deliver them, and
  silence counts anew from that moment. Each such run is also sent `run.stop`, which its host hears first when it comes back, so a
  runner that outlived the silence frees its ticket's sandbox before the ticket's next run starts. A stop the host cannot hear (`stop_unheard/2`, from `SymphonyElixir.RemoteRuns.Dispatcher.stop/1`
  on a host silent past Placement's window) ends its run `stopped` at once, or, while a batch of the
  run's reports is being applied, as soon as it is through, never holding up its caller (the
  orchestrator). If the host comes back,
  the runner's token is revoked: its next report is refused and it stops.

  A run whose reports Symphony keeps refusing (it could not store them,
  `SymphonyElixir.RemoteRuns.RefusedReports`) cannot report its end either: `after_silence/2` ends it
  lost once they have been refused for as long, so its ticket goes on.

  A host whose agent says nothing of its runs (an agent before the report carried them, or a host
  with no sandbox driver) ends none. A loss that could not be recorded is tried again at the host's
  next report, as the run's spec still lives.

  The ticket's next run is dispatched once its spec is gone (`SymphonyElixir.Dispatch.HostRunHold`)
  and goes on from where the lost run stopped: at a step it paused on a question answered since,
  with that answer (`SymphonyElixir.RemoteRuns.RunSpec.resume/3`), else as the ticket's past says.

  Symphony's startup is a trigger: `start_reconcile/0` runs the same check once, from each host's
  last stored report and when it came (`last_report`, `last_reported_at`), so a run whose runner was
  gone before Symphony stopped does not wait for the host's next report. A host's silence while
  Symphony was down says nothing: it could not report.
  """

  require Logger

  alias SymphonyElixir.{Infrastructure, RunStore, TicketEvents}
  alias SymphonyElixir.Infrastructure.{Address, CommandStream, VmLimits}
  alias SymphonyElixir.RemoteRuns.{Control, Placement, Places, RefusedReports, Report}

  # How long a run may be on its way to its host (its run.start taken, its runner started) before a
  # host that does not list it has no such run: the agent's own grace for a runner to bind its
  # socket (RunnerStartGrace) is two minutes.
  @start_grace_seconds 120
  # How long a host may be silent before its runs are lost (see the moduledoc).
  @silent_run_seconds 600
  # The longest reason a run.finished keeps (its `error`), with room to spare.
  @reason_max 1_900
  # When Symphony last found it did not answer at its own address: no host could report before it.
  @unanswered_key {__MODULE__, :unanswered_at}

  @typedoc "A run a host reports, as `SymphonyElixir.Infrastructure.report_host/2` reads it."
  @type reported_run :: %{required(String.t()) => String.t() | boolean()}

  @doc """
  Ends as lost each run on `host` (an `SymphonyElixir.Infrastructure` host, its `id` and `name`)
  that its report at `reported_at` says is gone or does not list (see the moduledoc). `runs` nil
  says nothing.
  """
  @spec after_host_report(map(), [reported_run()] | nil, DateTime.t()) :: :ok
  def after_host_report(_host, nil, _reported_at), do: :ok

  def after_host_report(%{id: host_id} = host, runs, %DateTime{} = reported_at) when is_list(runs) do
    for %{host_id: ^host_id, run_id: run_id} = spec <- List.wrap(RunStore.list_run_specs()), is_binary(run_id) do
      with {reason, loss_opts} <- loss(spec, Enum.find(runs, &(&1["run_id"] == run_id)), host, reported_at),
           do: end_lost(run_id, host_id, reason, loss_opts)
    end

    :ok
  end

  @doc """
  Ends run `run_id` lost because `host_id`'s agent declined its `run.start`, saying `why`
  (`SymphonyElixir.RemoteRuns.Control.decline/4`). `permanence` is the decline's: one declined for
  good (`{:permanent, agent_started_at}`) ends its run marked `start_refused`; one declined by a `:full` host ends
  marked `host_full`. A full host that does not list the ticket's sandbox made none for the run, which is recorded
  (`run.removed`), so the ticket is placed afresh. One that lists it keeps it, with the ticket's work: nothing is
  recorded, the ticket stays placed there, and its next run waits for a place on that host or goes on elsewhere from
  its saved work (`SymphonyElixir.RemoteRuns.Placement`). A run that is not on that host, or ended already, is left
  alone.
  """
  @spec start_declined(String.t(), String.t(), String.t(), Control.permanence()) :: :ok
  def start_declined(host_id, run_id, why, :full) when is_binary(host_id) and is_binary(run_id) and is_binary(why) do
    with %{host_id: ^host_id, ticket: %{repo_key: repo_key, issue_id: issue_id}} <- RunStore.get_run_spec(run_id) do
      if not holds_sandbox?(host_id, Places.ticket_sandbox(repo_key, issue_id)),
        do: {:ok, _event} = TicketEvents.record(repo_key, issue_id, "run.removed", %{run_id: run_id, host_id: host_id}, run_id: run_id)

      _ended_or_not = end_lost(run_id, host_id, "Host #{name_of(host_id)} did not start run #{run_id}: #{why}", ended_because: "host_full")
    end

    :ok
  end

  def start_declined(host_id, run_id, why, permanence) when is_binary(host_id) and is_binary(run_id) and is_binary(why) do
    case RunStore.get_run_spec(run_id) do
      %{host_id: ^host_id} ->
        reason = String.slice("Host #{name_of(host_id)} did not start run #{run_id}: #{why}", 0, @reason_max)
        start_refused = match?({:permanent, _agent_started_at}, permanence)
        _ended_or_not = end_lost(run_id, host_id, reason, start_refused: start_refused, ended_because: "start_declined")
        :ok

      _other ->
        :ok
    end
  end

  @doc """
  Ends run `run_id` on host `host_id` lost because its runner, started there, never reached Symphony
  (`SymphonyElixir.RemoteRuns.HostRun`): its loss reads "Start the runner failed: `why`", as a start
  its host declined in that step does, and the runner is sent `run.stop`, so its sandbox ends as any
  lost run's does. A run that is not on that host, or ended already, is left alone.
  """
  @spec runner_unreached(String.t() | nil, String.t(), String.t(), keyword()) :: :ok
  def runner_unreached(host_id, run_id, why, opts \\ []) when is_binary(run_id) and is_binary(why) do
    case RunStore.get_run_spec(run_id) do
      %{host_id: ^host_id} when is_binary(host_id) ->
        if end_lost(run_id, host_id, "Start the runner failed: #{why}", ended_because: "runner_unreached") == :ended,
          do: stop_when_heard(host_id, run_id, Keyword.get(opts, :command_stream, CommandStream))

        :ok

      _other ->
        :ok
    end
  end

  @doc """
  Ends lost every run on a host silent longer than `@silent_run_seconds` at `now`, and every run
  whose reports Symphony has refused for as long (see the moduledoc). Options: `since`, the
  earliest time silence counts from (Symphony's start by default, or the last time it did not answer
  at its own address when that is later); `answers_from_outside`, what asks it there;
  `command_stream`, the server
  each ended run's `run.stop` is queued on (`SymphonyElixir.Infrastructure.CommandStream`).
  """
  @spec after_silence(DateTime.t(), keyword()) :: :ok
  def after_silence(%DateTime{} = now, opts \\ []) do
    case RunStore.list_run_specs() do
      specs when is_list(specs) ->
        specs = for %{host_id: host_id, run_id: run_id} <- specs, is_binary(run_id), do: {run_id, host_id}
        since = Enum.max([Keyword.get_lazy(opts, :since, &started_at/0), :persistent_term.get(@unanswered_key, DateTime.from_unix!(0))], DateTime)
        unheard = unheard_runs(specs, since, now)

        if unheard == [] or hosts_can_reach_symphony?(now, opts),
          do: end_unheard_runs(unheard, Keyword.get(opts, :command_stream, CommandStream))

        after_refusals(Map.new(specs), now)

      # Symphony cannot tell which runs live: the next poll checks.
      {:error, reason} ->
        Logger.warning("The runs of silent hosts were not checked: their specs cannot be read reason=#{inspect(reason)}")
    end
  end

  # Each run on a host silent past the window, with how long it has been.
  defp unheard_runs(specs, since, now) do
    hosts = Map.new(hosts(), &{&1.id, &1})

    for {run_id, host_id} <- specs,
        %{} = host <- [hosts[host_id]],
        seconds = silent_seconds(host, since, now),
        seconds > @silent_run_seconds,
        do: {run_id, host, seconds}
  end

  # A silence is the hosts' only while Symphony answers where they report to.
  defp hosts_can_reach_symphony?(now, opts) do
    case Keyword.get(opts, :answers_from_outside, &Address.answers_from_outside/0).() do
      :ok ->
        true

      {:error, why} ->
        :persistent_term.put(@unanswered_key, now)
        Logger.warning("Hosts are silent and Symphony does not answer at its own address: their runs go on, and silence counts from now reason=#{why}")
        false
    end
  end

  defp end_unheard_runs(unheard, command_stream) do
    for {run_id, %{id: host_id} = host, seconds} <- unheard do
      reason = "Host #{host_name(host)} has not reported for #{div(seconds, 60)} minutes: its sandboxes and runners are out of reach."
      # A run not ended is checked again at the next poll: one stop is sent, once it ends.
      if end_lost(run_id, host_id, reason, ended_because: "host_silent") == :ended,
        do: stop_when_heard(host_id, run_id, command_stream)
    end
  end

  # A run whose reports Symphony keeps refusing cannot report its end: it ends lost. A refusal of a
  # run that has ended is forgotten.
  defp after_refusals(specs, now) do
    for {run_id, refused_since} <- RefusedReports.all() do
      seconds = DateTime.diff(now, refused_since)

      case specs do
        %{^run_id => host_id} when seconds > @silent_run_seconds ->
          end_lost(run_id, host_id, "Symphony could not store the reports of run #{run_id} for #{div(seconds, 60)} minutes: the run cannot report its end.", ended_because: "reports_refused")

        %{^run_id => _host_id} ->
          :ok

        _ended ->
          RefusedReports.taken(run_id)
      end
    end

    :ok
  end

  @doc """
  Runs `after_silence/2` now, with `opts`, then records the hosts silent past Placement's window
  (`SymphonyElixir.Infrastructure.record_silent_hosts/1`), in a task of
  `SymphonyElixir.TaskSupervisor`, so the poll does not wait on it. A task supervisor that is not up (Symphony stopping) skips this poll's check:
  the next poll runs it.
  """
  @spec start_silence_check(keyword()) :: :ok
  def start_silence_check(opts \\ []) do
    check = fn ->
      now = DateTime.utc_now()
      :ok = after_silence(now, opts)
      with {:error, reason} <- Infrastructure.record_silent_hosts(now), do: Logger.warning("Silent hosts were not recorded at this poll reason=#{inspect(reason)}")
    end

    {:ok, _task} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, check)
    :ok
  catch
    :exit, reason ->
      Logger.warning("The runs of silent hosts were not checked at this poll reason=#{inspect(reason)}")
      :ok
  end

  @doc """
  Ends run `run_id` on `host_id` `stopped` when the host has been silent past Placement's window, so
  a stop it cannot hear still ends the run (see the moduledoc); `:heard` when the host reports, and
  its runner's own `run.finished` ends the run. Options: `now` and `since`, as `after_silence/2`.
  """
  @spec stop_unheard(String.t(), String.t(), keyword()) :: :ended | :heard
  def stop_unheard(host_id, run_id, opts \\ []) when is_binary(host_id) and is_binary(run_id) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    since = Keyword.get_lazy(opts, :since, &started_at/0)

    case Enum.find(hosts(), &(&1.id == host_id)) do
      %{} = host ->
        if silent_seconds(host, since, now) > Placement.silent_after_seconds() do
          end_stopped(run_id, host)
        else
          :heard
        end

      nil ->
        :heard
    end
  end

  # The stop runs inside the orchestrator: it never waits on a batch of the run's reports being
  # applied. While one holds the run's lock, the run is ended in a task once the batch is through.
  defp end_stopped(run_id, host) do
    error = "Stopped while host #{host_name(host)} was silent: its runner could not be told."

    case Report.ended(run_id, "stopped", error, wait_for_lock: false, ended_because: "host_silent") do
      {:error, :busy} -> end_stopped_after_batch(run_id, host, error)
      ended -> log_unended(ended, run_id, host)
    end

    :ended
  end

  defp end_stopped_after_batch(run_id, host, error) do
    end_run = fn -> run_id |> Report.ended("stopped", error, ended_because: "host_silent") |> log_unended(run_id, host) end
    {:ok, _task} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, end_run)
    :ok
  end

  defp log_unended({:ok, _applied}, _run_id, _host), do: :ok
  defp log_unended({:error, error}, run_id, host), do: Logger.warning("Run #{run_id} on silent host #{host.id} was not ended as stopped: #{inspect(error)}")

  # Whether the host's last report lists `sandbox`. While the hosts can't be read it may: the ticket stays placed there.
  defp holds_sandbox?(host_id, sandbox) do
    case Infrastructure.list_hosts() do
      hosts when is_list(hosts) -> Enum.any?(hosts, &(&1.id == host_id and sandbox in (get_in(&1, [:last_report, "capacity", "sandboxes"]) || [])))
      {:error, _unread} -> true
    end
  end

  # Every host; none when they cannot be read, so nothing is judged from them.
  defp hosts do
    case Infrastructure.list_hosts() do
      hosts when is_list(hosts) ->
        hosts

      {:error, reason} ->
        Logger.warning("Symphony could not read the hosts reason=#{inspect(reason)}")
        []
    end
  end

  # How long `host` has been silent at `now`, counted from `since` at the earliest.
  defp silent_seconds(host, since, now) do
    reported_at =
      with iso when is_binary(iso) <- Map.get(host, :last_reported_at) || Map.get(host, :enrolled_at),
           {:ok, at, _offset} <- DateTime.from_iso8601(iso) do
        at
      else
        _never -> since
      end

    DateTime.diff(now, Enum.max([reported_at, since], DateTime))
  end

  # When this node started: no host could report before it.
  defp started_at do
    started_ms = System.convert_time_unit(:erlang.system_info(:start_time), :native, :millisecond)
    up_ms = System.monotonic_time(:millisecond) - started_ms
    DateTime.add(DateTime.utc_now(), -up_ms, :millisecond)
  end

  @doc """
  Runs `after_host_report/3` once for every host, from its last stored report, in a task of
  `SymphonyElixir.TaskSupervisor` (started before the orchestrator, which calls this at its
  start), so startup does not wait on it.
  """
  @spec start_reconcile() :: :ok
  def start_reconcile do
    {:ok, _task} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, &reconcile/0)
    :ok
  end

  @doc "`after_host_report/3` for every host, from its last stored report (see the moduledoc)."
  @spec reconcile() :: :ok
  def reconcile do
    for %{last_report: %{"runs" => runs}, last_reported_at: reported_at} = host <- List.wrap(Infrastructure.list_hosts()),
        is_list(runs),
        {:ok, reported_at, _offset} <- [DateTime.from_iso8601(to_string(reported_at))] do
      after_host_report(host, runs, reported_at)
    end

    :ok
  end

  # A run's loss: its reason, kept whole as the run's error, and the `Report.lost/3` options that say
  # it in fields (why it was lost, how its runner ended). A runner its host saw end says how: its
  # exit status and the end of what it printed are the loss's reason, the output cut from its start
  # so the reason fits a run's error.
  defp loss(spec, %{"runner_gone" => true, "runner_end" => %{"status" => status} = runner_end}, host, _reported_at) do
    ended = "The runner of run #{spec.run_id} on host #{host_name(host)} ended (#{status}) without reporting the run's end."
    opts = [ended_because: "runner_ended", runner_status: String.slice(to_string(status), 0, 100)]

    case String.trim(Map.get(runner_end, "output") || "") do
      "" ->
        {ended <> " It printed nothing.", opts}

      output ->
        said = ended <> " Its last output:\n"
        room = @reason_max - String.length(said)
        {said <> String.slice(output, -room, room), opts}
    end
  end

  defp loss(spec, %{"runner_gone" => true, "out_of_memory_mb" => megabytes}, host, _reported_at) do
    gone = "The runner of run #{spec.run_id} on host #{host_name(host)} is gone, and the system killed a process of its sandbox"
    {gone <> ", which had used all of its #{VmLimits.gigabytes(megabytes)} GB of memory.", [ended_because: "out_of_memory"]}
  end

  defp loss(spec, %{"runner_gone" => true}, host, _reported_at),
    do: {"The runner of run #{spec.run_id} on host #{host_name(host)} is gone: its sandbox runs no runner, so the run cannot report again.", [ended_because: "runner_gone"]}

  defp loss(_spec, %{}, _host, _reported_at), do: nil

  defp loss(spec, nil, host, reported_at) do
    if not CommandStream.pending?(host.id, spec.run_id, "run.start") and dispatched_before?(spec, DateTime.add(reported_at, -@start_grace_seconds)),
      do: {"Host #{host_name(host)} has no run #{spec.run_id}: its sandbox and runner are gone.", [ended_because: "run_missing"]}
  end

  # Whether the run's `run.dispatched` was recorded before `bound`; a dispatch the ledger cannot
  # show is not.
  defp dispatched_before?(%{ticket: %{issue_id: issue_id}, run_id: run_id}, bound) do
    case TicketEvents.query(issue_id, types: ["run.dispatched"], run_id: run_id, limit: :all) do
      [_ | _] = events -> Enum.any?(events, &(DateTime.compare(&1.at, bound) == :lt))
      _none -> false
    end
  end

  defp dispatched_before?(_spec, _bound), do: false

  # A runner out of reach may still live (a network partition), holding its ticket's sandbox: the
  # host's agent hears the stop before the ticket's next run.start, which would be declined while it
  # does, as its stream sends commands in order. A stop not queued is logged, never raised, so the
  # poll's silence check goes on to its other runs and hosts.
  defp stop_when_heard(host_id, run_id, command_stream) do
    {:ok, _command_id} = CommandStream.send(host_id, %{type: "run.stop", run_id: run_id}, command_stream)
    :ok
  catch
    :exit, reason -> Logger.warning("Lost run #{run_id} on host #{host_id} was not sent run.stop: #{inspect(reason)}")
  end

  defp end_lost(run_id, host_id, reason, opts) do
    Logger.warning("Run #{run_id} on host #{host_id} is lost: #{reason}")

    case Report.lost(run_id, reason, opts) do
      {:ok, _applied} ->
        :ended

      {:error, error} ->
        Logger.warning("Lost run #{run_id} on host #{host_id} was not ended as lost; the host's next report tries again: #{inspect(error)}")
        :not_ended
    end
  end

  defp name_of(host_id), do: Enum.find_value(hosts(), host_id, &(&1.id == host_id && host_name(&1)))

  defp host_name(host), do: Map.get(host, :name) || host.id
end
