defmodule SymphonyElixir.GitHubRunners do
  @moduledoc """
  Runs the jobs of GitHub workflows on Symphony's VMs: a job that asks for `symphony-linux` or `symphony-macos`
  (`SymphonyElixir.GitHubRunners.Jobs`) gets one of GitHub's own runners, started for it on a VM with room and gone after one
  job.

  This process looks at the jobs and the runners when Symphony starts, when GitHub says something of a job (`delivered/2`), when a
  host reports (`after_report/3`), and by a timer. Each look keeps the rows true
  (`SymphonyElixir.GitHubRunners.Runners.look/3`), reads whose code new jobs run, starts the runners that are missing
  (`SymphonyElixir.GitHubRunners.Demand`), the releases' first, and has the jobs of broken VMs run again
  (`SymphonyElixir.GitHubRunners.Reruns`). GitHub itself is asked for its jobs at the first look and every five minutes, since a delivery may be lost,
  and at once for a repository whose runner took or ended a job that GitHub's deliveries say nothing of
  (`SymphonyElixir.GitHubRunners.Runners.fetch_unsettled/1`): what waits next starts in the same look.

  Nothing of GitHub is asked while no VM takes GitHub jobs (`SymphonyElixir.Infrastructure.VmLimits`). Pauses of Symphony's queue
  hold tickets, not GitHub's jobs. No runner starts for a repository whose outside contributors' workflows run
  without an approval (`SymphonyElixir.GitHubRunners.OutsideCode`), and while a job whose code is not known to be the
  repository's own is queued, the runners that have all its labels and no job yet are taken away from GitHub. A look that
  can't read the runners starts none, and leaves why each job waits as it was.

  A job or runner row that changes sends a notice on the live channel (`SymphonyElixir.GitHubRunners.Jobs`,
  `SymphonyElixir.GitHubRunners.Runners`), and so does a queued job whose wait a look changed (`waits/1`): an open Runs
  tab reads again at once.

  A Mac's places are shared with the tickets' runs, in the queue's order (`SymphonyElixir.RemoteRuns.MacQueue`): each look
  keeps which jobs wait for one (`waiting_for_mac/1`), and the orchestrator says which tickets do (`tickets_wait_for_mac/2`).
  A job that waits no more, or a runner that ended, has the tickets decided again at once.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.GitHub.Repo, as: GitHubRepo
  alias SymphonyElixir.GitHub.WebhookSetup
  alias SymphonyElixir.GitHubRunners.{Api, Demand, Jobs, OutsideCode, Reruns, Runners}
  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.CommandStream
  alias SymphonyElixir.Orchestrator
  alias SymphonyElixir.RemoteRuns.{MacQueue, Placement}
  alias SymphonyElixir.TicketEvents

  @busy_interval_ms 15_000
  @idle_interval_ms 60_000
  @refresh_interval_ms 300_000
  # How long GitHub is not asked again about a runner whose job it said nothing new of.
  @settle_interval_ms 10_000
  # Longer than this between two looks, Symphony was not listening: it was asleep.
  @away_seconds 180

  @doc """
  Starts the process; `opts` takes its `:name`, `:gh_runner`, `:repositories` (a function), `:refresh_interval_ms` and
  `:listening_since`, when Symphony started listening to the hosts (now).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    # Idle, it lets go of what it read: a read of the store is copied into its memory, and stays there.
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__), hibernate_after: 1_000)
  end

  @doc "Has the process look now."
  @spec wake(GenServer.server()) :: :ok
  def wake(server \\ __MODULE__), do: GenServer.cast(server, :wake)

  @doc "Takes a delivery of GitHub's: a job of a configured repository is kept, and the process looks. `:ignored` for any other."
  def delivered(delivery, server \\ __MODULE__, repositories \\ nil)

  @spec delivered(SymphonyElixir.GitHub.Webhook.delivery(), GenServer.server(), [%{key: String.t(), github: String.t() | nil}] | nil) :: :ok | :ignored
  def delivered({:job, %{repo: repo, job: %{} = job}}, server, repositories) do
    with %{key: key} <- Enum.find(repositories || WebhookSetup.repositories(), &GitHubRepo.same?(&1.github, repo)),
         :ok <- Jobs.record(job, key) do
      wake(server)
    else
      nil ->
        :ignored

      {:error, reason} ->
        Logger.error("A GitHub job could not be kept github_job_id=#{job.github_job_id} repository=#{repo} reason=#{inspect(reason)}")
        :ignored
    end
  end

  def delivered(_other, _server, _repositories), do: :ignored

  @doc "Takes what `host_id`'s report said of its runners (`SymphonyElixir.GitHubRunners.Runners.after_report/3`)."
  @spec after_report(String.t(), [Runners.reported_runner()] | nil, GenServer.server()) :: :ok
  def after_report(host_id, said, server \\ __MODULE__) do
    :ok = Runners.after_report(host_id, said, DateTime.utc_now())
    wake(server)
  end

  @doc "The jobs that wait for nothing but a Mac's place, by repository, as the last look found them."
  @spec waiting_for_mac(atom()) :: [MacQueue.waiting_job()]
  def waiting_for_mac(table \\ __MODULE__) do
    case :ets.whereis(table) != :undefined and :ets.lookup(table, :waiting_for_mac) do
      [{:waiting_for_mac, jobs}] -> jobs
      _no_look_yet -> []
    end
  end

  @doc "Takes the tickets that wait for a Mac's place, as a dispatch pass left them; the process looks when they changed."
  @spec tickets_wait_for_mac([MacQueue.waiting_ticket()], GenServer.server()) :: :ok
  def tickets_wait_for_mac(tickets, server \\ __MODULE__), do: GenServer.cast(server, {:tickets_wait_for_mac, Enum.sort(tickets)})

  @doc """
  Why each queued job has no runner yet, by the job's id. Jobs of one repository with the same labels share the runners on
  their way, as GitHub picks which job each runs: none of them is in it once there is a runner for each, and while one is
  missing all of them are.
  """
  @spec waits(GenServer.server()) :: %{String.t() => String.t()}
  def waits(server \\ __MODULE__), do: if(GenServer.whereis(server), do: GenServer.call(server, :waits, 60_000), else: %{})

  @doc """
  What a page says of GitHub's jobs of the repository `key`: the labels that ask for a runner here, one for each system with a VM
  that takes GitHub jobs, and why it gets none (`SymphonyElixir.GitHubRunners.OutsideCode.approval/2`), nil when it does or that was not
  read yet. Nil when no VM takes GitHub jobs, or with no `github` repository.
  """
  def offer(key, github, table \\ __MODULE__)

  @spec offer(String.t(), String.t() | nil, atom()) :: %{labels: [String.t()], refused: String.t() | nil} | nil
  def offer(_key, nil, _table), do: nil

  def offer(key, _github, table) do
    case Placement.github_job_kinds(Infrastructure.list_hosts()) do
      [] -> nil
      kinds -> %{labels: Enum.map(kinds, &Jobs.label/1), refused: refusal_of(key, table)}
    end
  end

  # Read from a table, as the process may be asking GitHub for a while.
  defp refusal_of(key, table) do
    case :ets.whereis(table) != :undefined and :ets.lookup(table, key) do
      [{^key, why}] -> why
      _not_read -> nil
    end
  end

  @impl true
  def init(opts) do
    state = %{
      refusals: :ets.new(Keyword.get(opts, :name, __MODULE__), [:named_table, read_concurrency: true]),
      gh_opts: Keyword.take(opts, [:gh_runner, :build]),
      repositories: Keyword.get(opts, :repositories, &WebhookSetup.repositories/0),
      refresh_interval_ms: Keyword.get(opts, :refresh_interval_ms, @refresh_interval_ms),
      refreshed_at: nil,
      settle_asked: %{},
      listening_since: Keyword.get_lazy(opts, :listening_since, &DateTime.utc_now/0),
      looked_at: nil,
      waits: %{},
      # What each of `waits` comes down to, whatever number in it moves: a job's reason is logged once per change of it.
      causes: %{},
      kept: %{},
      waiting_tickets: [],
      runners: [],
      timer: nil
    }

    {:ok, state, {:continue, :look}}
  end

  @impl true
  def handle_continue(:look, state), do: {:noreply, look(state)}

  @impl true
  def handle_cast(:wake, state), do: {:noreply, look(state)}
  def handle_cast({:tickets_wait_for_mac, tickets}, %{waiting_tickets: tickets} = state), do: {:noreply, state}
  def handle_cast({:tickets_wait_for_mac, tickets}, state), do: {:noreply, look(%{state | waiting_tickets: tickets})}

  @impl true
  def handle_info(:look, state), do: {:noreply, look(state)}

  @impl true
  def handle_call(:waits, _from, state), do: {:reply, state.waits, state}

  defp look(state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{waits: waits, causes: causes} = state
    jobs_waiting = waiting_for_mac(table(state))
    state = state |> looked() |> tell_kept_job_vms()
    notify_waits(waits, state.waits)
    log_waits(causes, state)
    # Against the runners the last look left: a report ends one between two looks (`after_report/3`).
    runners = list_unended_ids(state)
    freed = (jobs_waiting -- waiting_for_mac(table(state))) ++ (state.runners -- runners)
    if freed != [], do: Orchestrator.place_freed()
    busy? = runners != [] or Jobs.list("queued") != [] or Runners.fetch_unsettled(DateTime.utc_now()) != {:ok, []}
    interval_ms = if busy?, do: @busy_interval_ms, else: @idle_interval_ms
    %{state | runners: runners, timer: Process.send_after(self(), :look, interval_ms)}
  end

  # While they can't be read they are those of the last look: counted as none, each would look ended and its place free.
  defp list_unended_ids(state) do
    case Runners.fetch_unended() do
      {:ok, unended} -> Enum.map(unended, & &1.id)
      {:error, _reason} -> state.runners
    end
  end

  defp table(state), do: :ets.info(state.refusals, :name)

  defp looked(state) do
    now = DateTime.utc_now()
    state = track_listening(state, now)
    :ok = Runners.look(now, state.listening_since, state.gh_opts)

    if Enum.any?(Infrastructure.list_hosts(), &Placement.takes_github_jobs?/1) do
      repositories = Enum.filter(state.repositories.(), & &1.github)
      {settled, state} = state |> refresh(repositories, now) |> settle(repositories, now)
      :ok = Reruns.look(repositories, state.gh_opts)
      start_missing(state, repositories, settled, now)
    else
      :ets.insert(state.refusals, {:waiting_for_mac, []})
      %{state | waits: %{}, causes: %{}}
    end
  rescue
    # A defect stops no later look.
    exception ->
      Logger.error("GitHub's runners could not be looked at reason=#{Exception.format(:error, exception, __STACKTRACE__)}")
      state
  end

  # Each Mac that runs job VMs is told which repository's it keeps the moment that changes, as a look follows whatever
  # changes it (GitHub's word of a job, a report of a runner): an idle job VM whose repository has no job left goes at
  # once, at no report's time. The answer to each report says it too (`Runners.fetch_kept_job_vms/1`), for a Mac whose
  # stream was down. While the rows can't be read none is told anything: a Mac told that it keeps none deletes its
  # job VM.
  defp tell_kept_job_vms(state) do
    with hosts when is_list(hosts) <- Infrastructure.list_hosts(),
         macs = for(%{kind: "machine"} = host <- hosts, Placement.takes_github_jobs?(host), do: host.id),
         {:ok, kept} <- Runners.fetch_kept_job_vms(macs) do
      for {mac_id, repositories} <- kept, state.kept[mac_id] != repositories do
        {:ok, _id} = CommandStream.send(mac_id, %{type: "job_vm.keep", host_id: mac_id, repositories: repositories})
      end

      %{state | kept: kept}
    else
      {:error, _reason} -> state
    end
  end

  # The Runs tab shows why each queued job waits: a job whose wait changed is told.
  defp notify_waits(waits, waits), do: :ok

  defp notify_waits(before, waits) do
    changed = for id <- Map.keys(Map.merge(before, waits)), before[id] != waits[id], do: id
    now = DateTime.utc_now()
    with {:ok, jobs} <- Jobs.fetch(), do: for(job <- jobs, job.id in changed, do: TicketEvents.notify(Jobs.build_changed_event(job, now)))
    :ok
  end

  defp log_waits(causes, %{causes: causes}), do: :ok

  defp log_waits(before, %{causes: causes, waits: waits}) do
    with {:ok, jobs} <- Jobs.fetch() do
      for job <- jobs, cause = causes[job.id], cause != before[job.id] do
        Logger.info("A GitHub job waits for a runner github_job_id=#{job.github_job_id} job=#{inspect(job.name)} repository=#{job.repository_id} reason=#{inspect(waits[job.id])}")
      end
    end

    :ok
  end

  # A Mac that slept heard no report meanwhile: it listens again from now.
  defp track_listening(%{looked_at: %DateTime{} = looked_at} = state, now) do
    if DateTime.diff(now, looked_at) > @away_seconds,
      do: %{state | listening_since: now, looked_at: now},
      else: %{state | looked_at: now}
  end

  defp track_listening(state, now), do: %{state | looked_at: now}

  defp refresh(state, repositories, now) do
    monotonic = System.monotonic_time(:millisecond)

    if state.refreshed_at == nil or monotonic - state.refreshed_at >= state.refresh_interval_ms or Enum.any?(repositories, &(not :ets.member(state.refusals, &1.key))) do
      for repository <- repositories, do: repository |> Jobs.refresh(now, state.gh_opts) |> log_unread(repository, "jobs")
      :ok = Jobs.forget_old(now)
      :ok = Runners.forget_old(now)
      :ets.insert(state.refusals, Enum.map(repositories, &{&1.key, refusal(&1, state)}))
      %{state | refreshed_at: monotonic}
    else
      state
    end
  end

  # Asks GitHub for the jobs of the repositories whose runners took or ended one it has not said: the next may start
  # once a job is over, and one that looks queued would get another runner: none starts at this
  # look when the rows could not be read for it.
  defp settle(state, repositories, now) do
    case Runners.fetch_unsettled(now) do
      {:ok, unsettled} -> settle_each(state, unsettled, repositories, now)
      {:error, _reason} = unread -> {unread, state}
    end
  end

  defp settle_each(state, unsettled, repositories, now) do
    monotonic = System.monotonic_time(:millisecond)
    asked_lately? = &(is_map_key(state.settle_asked, &1) and monotonic - state.settle_asked[&1] < @settle_interval_ms)
    due = Enum.reject(unsettled, &asked_lately?.({&1.id, &1.state}))
    keys = Enum.map(due, & &1.repository_id)
    for repository <- repositories, repository.key in keys, do: repository |> Jobs.refresh(now, state.gh_opts) |> log_unread(repository, "jobs")
    settled = if due == [], do: :ok, else: Runners.take_jobs(now, Jobs.list())
    asked = Map.merge(state.settle_asked, Map.new(due, &{{&1.id, &1.state}, monotonic}))
    {settled, %{state | settle_asked: Map.take(asked, Enum.map(unsettled, &{&1.id, &1.state}))}}
  end

  defp refusal(repository, state) do
    case OutsideCode.approval(repository.github, state.gh_opts) do
      :ok -> nil
      {:error, why} -> why
    end
  end

  defp log_unread(:ok, _repository, _what), do: :ok
  defp log_unread({:error, reason}, repository, what), do: Logger.warning("GitHub's #{what} could not be read repository=#{repository.github} reason=#{Api.sentence(reason)}")

  defp start_missing(state, repositories, settled, now) do
    for repository <- repositories, do: repository |> Jobs.read_heads(state.gh_opts) |> log_unread(repository, "workflow runs")
    jobs = Jobs.list("queued")
    githubs = Map.new(repositories, &{&1.key, &1.github})
    by_key = Map.new(repositories, &{&1.key, &1})
    # A job that asks for no runner of Symphony's waits for none here, though it holds the runners it fits.
    held = for job <- jobs, Jobs.host_kind(job.labels), why = Demand.find_hold_reason(job, jobs, githubs), into: %{}, do: {job.id, why}

    for job <- Jobs.list("in_progress"), Demand.runs_outside_code?(job, githubs), do: Runners.stop_outside_job(job, now, state.gh_opts)

    for {repository_id, labels, why} <- Demand.find_outside_groups(jobs, githubs) do
      repository = %{key: repository_id, github: githubs[repository_id]}
      Runners.withdraw_free_runners(repository, labels, why, now, state.gh_opts)
    end

    with :ok <- settled, {:ok, unended} <- Runners.fetch_unended() do
      place_missing(state, Demand.missing(jobs, unended, githubs), jobs, held, by_key, now)
    else
      # Counted as none, each queued job would get a second runner: the next look starts what is missing.
      {:error, _reason} -> %{state | waits: Map.merge(state.waits, held), causes: Map.merge(state.causes, held)}
    end
  end

  defp place_missing(state, missing, jobs, held, by_key, now) do
    unstarted =
      for missing <- in_queue_order(missing, jobs),
          do: {missing, start(missing, by_key[missing.repository_id], state, now)}

    # GitHub gives a runner to any job of the group, not to the one that waited longest: while one is missing, which job
    # goes without is not known, so each says why.
    waiting =
      for {missing, {count, why}} <- unstarted,
          count > 0,
          group = Enum.filter(jobs, &(&1.repository_id == missing.repository_id and &1.labels == missing.labels)),
          job <- group,
          do: {job.id, describe_on_the_way(length(group) - count, length(group)) <> get_sentence(why), get_cause(why)}

    waiting_for_mac =
      for {missing, {_count, {:waits_for_mac, _why}}} <- unstarted, do: Map.take(missing, [:repository_id, :place])

    :ets.insert(state.refusals, {:waiting_for_mac, waiting_for_mac})

    waits = for {id, why, _cause} <- waiting, into: %{}, do: {id, why}
    causes = for {id, _why, cause} <- waiting, into: %{}, do: {id, cause}
    %{state | waits: Map.merge(waits, held), causes: Map.merge(causes, held)}
  end

  defp get_sentence({:waits_for_mac, why}), do: why
  defp get_sentence({:no_room, why, _causes}), do: why
  defp get_sentence(why), do: why

  defp get_cause({:no_room, _why, causes}), do: causes
  defp get_cause(why), do: why

  defp describe_on_the_way(0, _jobs), do: ""

  defp describe_on_the_way(runners, jobs) do
    on_the_way = if runners == 1, do: "1 runner is", else: "#{runners} runners are"
    "#{on_the_way} on the way for #{jobs} jobs like this one, and GitHub picks the job. No other starts: "
  end

  # The groups of jobs a Mac runs by where the first of each stands in the dispatch queue, as they share the Macs'
  # places with the tickets; the rest stay as they came, with the place of none.
  defp in_queue_order(missing, jobs) do
    queue = MacQueue.read()
    {macs, others} = Enum.split_with(missing, &(Jobs.host_kind(&1.labels) == :macos))

    placed =
      for group <- macs do
        branches = for job <- jobs, job.repository_id == group.repository_id, job.labels == group.labels, do: job.head_branch
        place = branches |> Enum.map(&MacQueue.get_place_of_branch(&1, queue)) |> Enum.min()
        Map.merge(group, %{place: place, queue: queue})
      end

    Enum.sort_by(placed, & &1.place) ++ others
  end

  # Starts the runners of `missing` until one can't: how many did not start, and why (nil when all did).
  defp start(missing, repository, state, now) do
    case :ets.lookup(state.refusals, missing.repository_id) do
      [{_key, nil}] -> Enum.find_value(missing.count..1//-1, {0, nil}, &start_or_count(&1, missing, repository, state, now))
      [{_key, refusal}] -> {missing.count, refusal}
    end
  end

  defp start_or_count(left, missing, repository, state, now) do
    if why = start_one(missing, repository, state, now), do: {left, why}
  end

  defp start_one(missing, repository, state, now) do
    case Runners.failing(repository.key, missing.labels, now) do
      nil -> place_one(missing, repository, state, now)
      why -> why
    end
  end

  # Picked and written down while no ticket is placed and no VM stopped (`Placement.exclusively/1`): a stop sees the
  # runner, and a ticket and a job never take one VM's last place both.
  defp place_one(missing, repository, state, now), do: Placement.exclusively(fn -> place_and_start(missing, repository, state, now) end)

  defp place_and_start(missing, repository, state, now) do
    ticket_before = if missing[:place], do: MacQueue.find_ticket_before(state.waiting_tickets, missing.place, missing.queue)
    wanted = [now: now, architecture: Jobs.find_architecture(missing.labels), repository_id: missing.repository_id, ticket_before: ticket_before]

    case missing.labels |> Jobs.host_kind() |> Placement.place_github_job(wanted) do
      {:ok, host_id} -> start_on(host_id, missing, repository, now)
      {:error, why} -> why
      {:no_room, _why, _causes} = full -> full
      {:waits_for_mac, _why} = waits -> waits
    end
  end

  defp start_on(host_id, missing, repository, now) do
    case Runners.start(host_id, repository, missing.labels, now) do
      :ok ->
        nil

      {:error, reason} ->
        Logger.error("A GitHub runner could not be written down host_id=#{host_id} repository=#{repository.github} reason=#{inspect(reason)}")
        "Symphony could not write its runner down."
    end
  end
end
