defmodule SymphonyElixir.GitHubRunners.Runners do
  @moduledoc """
  The rows of the GitHub runners Symphony starts (`SymphonyElixir.Infrastructure.Runner`), and what moves each on.

  A runner's row is written before its VM hears of it, and holds a place of the VM from then until it `ended`. Only the VM's agent ends
  it, by saying that it is gone, or by not listing one that it had: a runner whose job GitHub says is over may still be there. Two things
  stand in for the agent: a start it said nothing of for two minutes, and a VM that has not reported for ten. Both count from when
  Symphony started listening at the latest: a VM could not report to a Symphony that was stopped or asleep.

  A waiting runner is stopped after ten minutes with no job, or at once when its repository and labels have more runners
  than jobs that wait for one.

  Whether a runner got a job its agent says too, from what GitHub's own program prints (`took_job_at`): GitHub's word of which job may
  come later, and then goes on the row, ended or not. A runner that had a job failed no start, whatever became of the job.

  A runner's registration is removed as it ends. One GitHub could not be asked about then is asked for again at each look, as its row
  keeps `github_runner_id` until it is gone.

  The third runner in a row that fails on a VM for the same reason before it got a job records
  `infrastructure.github_runners_failing` on the infrastructure stream, once until something else happens there: no person is asked.

  Each runner added or changed sends a notice (`infrastructure.github_runner_changed`) on the live channel once written, and keeps
  no event: an open Runs tab reads again. A write that changes nothing sends none, nor one that only moves `state_at` of a runner
  whose state stays, as each report of a starting one does.
  """

  require Logger

  @longest_wait_seconds 600
  @failing_counts_seconds 3600
  @same_failures_told 3
  # How long GitHub is asked which job a runner took, or whether its job is over, before only the usual reads are left.
  @settling_seconds 300

  alias SymphonyElixir.GitHubRunners.{Demand, Disks, JobFailures, Jobs, MemoryKill, Registration}
  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{CommandStream, Entity, GitHubJob, Host, Runner, Store}
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketEvents.Event

  @start_grace_seconds 120
  @silent_seconds 600
  @idle_seconds 600
  @kept_days 7
  @output_bytes 4_000

  @typedoc """
  What an agent says of one runner: whether its program is being made ready, runs, or ended, whether it took a job, whether it
  broke, why, the last it printed, and of one that ended the job's own disks and what the system killed of it for memory.
  """
  @type reported_runner :: %{
          id: String.t(),
          state: String.t(),
          took_job: boolean(),
          broke: boolean(),
          why: String.t() | nil,
          output: String.t() | nil,
          disks: [Disks.disk()],
          memory_kill: MemoryKill.t() | nil
        }

  @typedoc "A repository by its key and its name on GitHub: nil for one Symphony no longer has."
  @type repository :: %{key: String.t(), github: String.t() | nil}

  ## What an agent reports

  @doc "Whether a host can run GitHub jobs, as its agent says: `ready`, or its `problem` in words; nil from one that says neither."
  @spec read_readiness(term()) :: %{String.t() => term()} | nil
  def read_readiness(%{"ready" => true}), do: %{"ready" => true}

  def read_readiness(%{"problem" => problem} = said) when is_binary(problem) and problem != "" do
    # `full`: all it lacks is a free place, which Symphony counts itself (`SymphonyElixir.RemoteRuns.Places`).
    full = if said["full"] == true, do: %{"full" => true}, else: %{}
    Map.merge(%{"ready" => false, "problem" => String.slice(problem, 0, 300)}, full)
  end

  def read_readiness(_none), do: nil

  @doc """
  The runners a report lists; nil from an agent that says whether its host runs GitHub jobs (`readiness`) and could not read its
  runners; none from one that says neither, which runs none.
  """
  @spec read_report(term(), term()) :: [reported_runner()] | nil
  def read_report(listed, _readiness) when is_list(listed) do
    for %{"id" => id, "state" => state} = said <- listed, is_binary(id), state in ~w(starting running ended) do
      %{
        id: id,
        state: state,
        took_job: said["took_job"] == true,
        broke: said["broke"] == true,
        why: text(said["why"]),
        output: text(said["output"]),
        disks: Disks.read(said["disks"]),
        memory_kill: MemoryKill.read(said["memory_kill"])
      }
    end
  end

  def read_report(_none, %{}), do: nil
  def read_report(_none, _readiness), do: []

  defp text(value) when is_binary(value) and value != "", do: value |> String.slice(-@output_bytes, @output_bytes) |> then(&if(&1 == "", do: value, else: &1))
  defp text(_none), do: nil

  ## Rows

  @doc "The runners that have not ended, oldest first: each holds a place of its host."
  @spec list_unended() :: [Entity.record()]
  def list_unended, do: Enum.reject(list(), &(&1.state == "ended"))

  @doc "The runners that have not ended, oldest first, or why they could not be read: what places them holds while it can't."
  @spec fetch_unended() :: {:ok, [Entity.record()]} | {:error, term()}
  def fetch_unended do
    with {:ok, runners} <- fetch(), do: {:ok, Enum.reject(runners, &(&1.state == "ended"))}
  end

  @doc "Every runner kept, oldest first, or why they could not be read."
  @spec fetch() :: {:ok, [Entity.record()]} | {:error, term()}
  def fetch do
    with {:error, reason} = unread <- Store.read(fn -> {:ok, Store.all(Runner)} end) do
      Logger.warning("The GitHub runners could not be read reason=#{inspect(reason)}")
      unread
    end
  end

  @doc """
  Every runner kept, oldest first; none while they can't be read. Only for what does nothing with none: what would stop, start
  or drop something for want of a runner asks `fetch/0`.
  """
  @spec list() :: [Entity.record()]
  def list do
    case fetch() do
      {:ok, runners} -> runners
      {:error, _reason} -> []
    end
  end

  @doc """
  The repositories whose job VM each Mac of `host_ids` keeps, by the Mac's id: those of its runners that have not ended, else the one of its runner
  that ended last, while a macOS job of that repository's own code waits or runs. Its agent hears it in the answer to each
  report, and removes an idle job VM of any other repository. A Mac holds one job VM, so this is one repository at most.

  Why, when the runners or the jobs could not be read: a Mac told that it keeps none deletes its idle job VM, so nothing is told
  or placed by it then.
  """
  @spec fetch_kept_job_vms([String.t()]) :: {:ok, %{String.t() => [String.t()]}} | {:error, term()}
  def fetch_kept_job_vms(host_ids) do
    with {:ok, runners} <- fetch(), {:ok, jobs} <- Jobs.fetch() do
      {:ok, Map.new(host_ids, fn host_id -> {host_id, runners |> Enum.filter(&(&1.host_id == host_id)) |> list_kept_job_vms(jobs)} end)}
    end
  end

  defp list_kept_job_vms(on_mac, jobs) do
    case Enum.reject(on_mac, &(&1.state == "ended")) do
      [] -> on_mac |> Enum.max_by(& &1.state_at, fn -> nil end) |> list_kept_for_jobs(jobs)
      unended -> unended |> Enum.map(& &1.repository_id) |> Enum.uniq()
    end
  end

  defp list_kept_for_jobs(nil, _jobs), do: []

  defp list_kept_for_jobs(%{repository_id: repository_id, github: github}, jobs) do
    own? = &(&1.head_repository != nil and not Demand.runs_outside_code?(&1, %{repository_id => github}))
    going? = &(&1.repository_id == repository_id and &1.state in ["queued", "in_progress"] and Jobs.host_kind(&1.labels) == :macos)
    if Enum.any?(jobs, &(going?.(&1) and own?.(&1))), do: [repository_id], else: []
  end

  @doc "Starts a runner on `host_id` for a job of `repository` with `labels`: its row, then the command to the host."
  @spec start(String.t(), %{key: String.t(), github: String.t()}, [String.t()], DateTime.t()) :: :ok | {:error, term()}
  def start(host_id, repository, labels, now) do
    fields = %{
      host_id: host_id,
      repository_id: repository.key,
      github: repository.github,
      labels: labels,
      state: "starting",
      state_at: DateTime.to_iso8601(now),
      lost: false
    }

    runner = Entity.new(Runner, fields, now)

    with {:ok, _runner} <- Store.write_with_notices(fn -> insert(runner, now) end) do
      Logger.info("A GitHub runner started runner_id=#{runner.id} host_id=#{host_id} repository=#{runner.github} labels=#{Enum.join(labels, ",")}")
      send_start(runner)
    end
  end

  defp insert(runner, now), do: with(:ok <- Store.insert(Runner, runner), do: {:ok, runner, [build_changed_event(runner, now)]})

  defp send_start(runner) do
    %{host_id: host_id, id: runner_id, repository_id: repository_id} = runner
    command = %{type: "github_runner.start", host_id: host_id, runner_id: runner_id, repository: repository_id}
    # As they are now: the agent sizes the job by them, and may not have heard of a change yet.
    limits = Infrastructure.host_limits_for_agent(host_id)
    command = if limits, do: Map.put(command, :vm_limits, limits), else: command
    {:ok, _id} = CommandStream.send(host_id, command)
    :ok
  end

  # `untrusted: true` in `more` says the runner ran code that is not its repository's own: a Mac then gives its job VM
  # no new runner and deletes it once none of its runners is left (`stop_outside_job/3`). A VM's agent, which has no job
  # VM, stops the runner all the same.
  defp send_stop(host_id, runner_id, more \\ %{}) do
    {:ok, _id} = CommandStream.send(host_id, Map.merge(%{type: "github_runner.stop", host_id: host_id, runner_id: runner_id}, more))
    :ok
  end

  @doc """
  The configuration the program of `runner_id` starts with, for the agent of `host_id` alone, while the runner is starting. A second
  fetch removes the first registration and makes another: what the first answered may have been lost, and works once. Fetches of
  one runner go one at a time, so its row always names the registration GitHub keeps.
  """
  @spec configuration(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, :not_found | {:registration, String.t()} | {:github_runners_unreadable, term()}}
  def configuration(host_id, runner_id, opts \\ []) do
    :global.trans({{__MODULE__, runner_id}, self()}, fn -> configure(host_id, runner_id, opts) end, [node()], :infinity)
  end

  defp configure(host_id, runner_id, opts) do
    case Store.read(fn -> Store.get(Runner, runner_id) end) do
      %{host_id: ^host_id, state: "starting"} = runner -> register(runner, opts)
      {:error, reason} -> {:error, {:github_runners_unreadable, reason}}
      _ended_or_anothers -> {:error, :not_found}
    end
  end

  defp register(runner, opts) do
    with :ok <- Registration.delete(runner, opts),
         {:ok, %{github_runner_id: id, config: config}} <- Registration.create(%{runner | github_runner_id: nil}, opts) do
      registered(runner, id, config, opts)
    else
      :busy ->
        {:error, :not_found}

      {:error, reason} ->
        why = Registration.sentence(reason)
        Logger.warning("A GitHub runner could not be registered runner_id=#{runner.id} repository=#{runner.github} reason=#{why}")
        _written = write(runner.id, fn _runner -> %{last_error: "It could not be registered: #{why}"} end)
        {:error, {:registration, why}}
    end
  end

  # The runner may have ended while GitHub was asked: then nothing is to start with its configuration.
  defp registered(runner, id, config, opts) do
    case write(runner.id, &if(&1.state == "starting" and &1.github_runner_id == runner.github_runner_id, do: %{github_runner_id: id, last_error: nil})) do
      {:ok, _runner} ->
        {:ok, config}

      :unchanged ->
        _deleted = Registration.delete(%{runner | github_runner_id: id}, opts)
        {:error, :not_found}
    end
  end

  ## What moves a runner on

  @doc """
  After a report of `host_id` that listed `said`: a runner it says runs waits for its job, one it says ended or lists no more ended, and one
  that runs though Symphony ended it is stopped. While the rows can't be read nothing is moved or stopped: each runner listed would
  look like one Symphony ended, busy ones too.
  """
  @spec after_report(String.t(), [reported_runner()] | nil, DateTime.t()) :: :ok
  def after_report(_host_id, nil, _now), do: :ok

  def after_report(host_id, said, now) do
    case fetch_unended() do
      {:ok, unended} ->
        take_report(host_id, said, Enum.filter(unended, &(&1.host_id == host_id)), now)

      {:error, reason} ->
        Logger.warning("The runners a report listed were left as they are host_id=#{host_id} reason=#{inspect(reason)}")
    end

    :ok
  end

  defp take_report(host_id, said, held, now) do
    listed = Map.new(said, &{&1.id, &1})
    Enum.each(held, &(&1 |> note_job(listed[&1.id], now) |> take(listed[&1.id], now)))
    for {id, %{state: state}} when state != "ended" <- listed, id not in Enum.map(held, & &1.id), do: send_stop(host_id, id)
  end

  # Its agent may say it before GitHub does.
  defp note_job(runner, %{took_job: true}, now) when not is_map_key(runner, :took_job_at) or runner.took_job_at == nil do
    took_job_at = DateTime.to_iso8601(now)
    _written = write(runner.id, fn _runner -> %{took_job_at: took_job_at} end)
    Map.put(runner, :took_job_at, took_job_at)
  end

  defp note_job(runner, _said, _now), do: runner

  defp take(%{state: "starting"}, nil, _now), do: :ok
  defp take(runner, nil, now), do: finish(runner, %{lost: true, ended_why: "Its VM no longer runs it."}, now)

  # One that ended by itself says no why, and one Symphony stopped as it waited did not break. A disk the job filled is
  # said too, and what the system killed of it for memory.
  defp take(runner, %{state: "ended"} = said, now) do
    failed? = said.why != nil and (said.broke or runner.state == "starting")
    whys = Enum.reject([said.why, JobFailures.describe_shortage(said.disks, said.memory_kill)], &is_nil/1)
    ended_why = if whys != [], do: Enum.join(whys, " ")
    fields = %{lost: said.broke, ended_why: ended_why, output: said.output, disks: said.disks, memory_kill: said.memory_kill}
    if failed?, do: fail(runner, fields, now), else: finish(runner, fields, now)
  end

  defp take(%{state: "starting"} = runner, %{state: "running"}, now), do: move(runner, "waiting", %{}, now)
  # What it needs may take minutes to fetch: the grace counts from when the agent last said that it is at it.
  defp take(%{state: "starting"} = runner, %{state: "starting"}, now), do: move(runner, "starting", %{}, now)
  defp take(_runner, _as_it_was, _now), do: :ok

  @doc "The host's agent could not carry `runner_id`'s start out, and said why."
  @spec declined(String.t(), String.t(), DateTime.t()) :: :ok
  def declined(runner_id, why, now) do
    for runner <- list_unended(), runner.id == runner_id, do: fail(runner, %{lost: false, ended_why: why}, now)
    :ok
  end

  @doc """
  Looks at each runner that has not ended: which job it got, and whether it waited, or said nothing, for too long. Silence counts
  from `listening_since` at the earliest, when Symphony started listening to the hosts. While the rows can't be read nothing is
  looked at: a runner whose job could not be put on it would look like one too many.
  """
  @spec look(DateTime.t(), DateTime.t(), keyword()) :: :ok
  def look(now, listening_since, opts) do
    # Read once: a delivery between two reads would have a runner that just got its job look like one too many.
    all_jobs = Jobs.list()
    with :ok <- take_jobs(now, all_jobs), do: look_at_each(all_jobs, now, listening_since, opts)
    :ok
  end

  defp look_at_each(all_jobs, now, listening_since, opts) do
    jobs = by_runner(all_jobs)
    hosts = Map.new(Store.read(fn -> Store.all(Host) end), &{&1.id, &1})

    for runner <- list_unended() do
      check(runner, hosts[runner.host_id], jobs[runner.id], {now, listening_since}, opts)
    end

    stop_extra(all_jobs, opts)
    for %{state: "ended", github_runner_id: id} = runner when id != nil <- list(), do: unregister(runner, opts)
    :ok
  end

  defp by_runner(jobs), do: for(%{runner_name: name} = job when name != nil <- jobs, into: %{}, do: {name, job})

  @doc "Puts on each runner the one of `jobs` (every job kept) that GitHub says it got: one that runs is busy with it, and one that ended already had it. Why, when the runners could not be read."
  @spec take_jobs(DateTime.t(), [Entity.record()]) :: :ok | {:error, term()}
  def take_jobs(now, jobs) do
    jobs = by_runner(jobs)

    with {:ok, runners} <- fetch() do
      for %{github_job_id: nil, id: id} = runner <- runners, job = jobs[id], do: take_job(runner, job, now)
      :ok
    end
  end

  @doc """
  The runners that took a job, as their agent says, of which GitHub has yet to say something: which job it is, or, for one that ended,
  that the job is over. Until then that job looks queued, and what comes after it is not known. None longer than
  #{@settling_seconds} seconds after the agent said it. Why, when the runners or the jobs could not be read: no runner starts then, as it
  may be for one of those jobs.
  """
  @spec fetch_unsettled(DateTime.t()) :: {:ok, [Entity.record()]} | {:error, term()}
  def fetch_unsettled(now) do
    with {:ok, runners} <- fetch(), {:ok, jobs} <- Jobs.fetch() do
      jobs = by_runner(jobs)
      {:ok, Enum.filter(runners, &(settling?(&1, now) and unsettled?(&1, jobs[&1.id])))}
    end
  end

  defp settling?(%{took_job_at: took_job_at} = runner, now) when took_job_at != nil,
    do: since(if(runner.state == "ended", do: runner.state_at, else: took_job_at), now) < @settling_seconds

  defp settling?(_took_none, _now), do: false

  defp unsettled?(_runner, nil), do: true
  defp unsettled?(runner, job), do: runner.state == "ended" and job.state != "completed"

  # The waiting runners of a repository and labels that are more than the jobs that wait for one, as after a job was
  # cancelled before it got a runner, are stopped: the newest first.
  defp stop_extra(jobs, opts) do
    queued = jobs |> Enum.filter(&(&1.state == "queued")) |> Enum.frequencies_by(&{&1.repository_id, &1.labels})
    free = list_unended() |> Enum.filter(&(&1.state in ["starting", "waiting"])) |> Enum.group_by(&{&1.repository_id, &1.labels})

    for {group, runners} <- free,
        runner <- runners |> Enum.filter(&(&1.state == "waiting" and &1[:took_job_at] == nil)) |> Enum.reverse() |> Enum.take(max(length(runners) - Map.get(queued, group, 0), 0)),
        do: stop_idle(runner, opts)
  end

  defp take_job(%{state: "ended"} = runner, job, _now), do: write(runner.id, fn _runner -> %{github_job_id: job.github_job_id} end)
  defp take_job(runner, job, now), do: move(runner, "busy", %{github_job_id: job.github_job_id}, now)

  defp check(runner, host, job, {now, listening_since}, opts) do
    case host_gone(host, listening_since, now) do
      nil -> check(runner, job, {now, listening_since}, opts)
      why -> finish(runner, %{lost: true, ended_why: why}, now)
    end
  end

  # A VM that never reported, as one made again, is silent since Symphony listens.
  defp host_gone(nil, _listening_since, _now), do: "Its VM was removed."

  defp host_gone(host, listening_since, now),
    do: if(since(latest(host.last_reported_at, listening_since), now) > @silent_seconds, do: "#{host.name} stopped answering.")

  defp check(runner, job, {now, listening_since}, opts) do
    cond do
      runner.state == "starting" -> check_start(runner, listening_since, now)
      runner.state == "waiting" and runner[:took_job_at] == nil and since(runner.state_at, now) > @idle_seconds -> stop_idle(runner, opts)
      job != nil and job.state == "completed" and since(job.updated_at, now) > @idle_seconds -> send_stop(runner.host_id, runner.id)
      true -> :ok
    end
  end

  # The command is sent again until the grace is over: a restart of Symphony loses the ones not taken, and an agent that
  # knows the runner already does nothing.
  defp check_start(runner, listening_since, now) do
    if since(latest(runner.state_at, listening_since), now) > @start_grace_seconds,
      do: fail(runner, %{lost: false, ended_why: "Its VM did not start it."}, now),
      else: send_start(runner)
  end

  # Its registration goes first: GitHub keeps one that just got a job, and then it stays.
  defp stop_idle(runner, opts) do
    case delete_registration(runner, opts) do
      :ok -> send_stop(runner.host_id, runner.id)
      _busy_or_unanswered -> :ok
    end
  end

  @doc """
  Takes every runner of `repository` (its key and GitHub name) that has all of `labels` and no job yet away from GitHub, as a job
  whose code is not the repository's own (`why`) waits for one: GitHub would give it to any of them. Its registration goes, then a
  waiting one is stopped and a starting one ends. One GitHub has just given a job keeps it; one GitHub could not be asked about is
  asked again at the next look. While the rows can't be read, the registrations GitHub lists as free go
  (`SymphonyElixir.GitHubRunners.Registration.delete_free/3`), and their runners stop at a later look.
  """
  @spec withdraw_free_runners(repository(), [String.t()], String.t(), DateTime.t(), keyword()) :: :ok
  def withdraw_free_runners(%{key: repository_id} = repository, labels, why, now, opts) do
    case fetch_unended() do
      {:ok, unended} ->
        for %{repository_id: ^repository_id, state: state} = runner <- unended,
            state in ["starting", "waiting"],
            Jobs.fits?(labels, Jobs.runner_labels(runner.labels)),
            do: withdraw_registered(runner, why, now, opts)

      {:error, _reason} ->
        withdraw_listed(repository, labels, opts)
    end

    :ok
  end

  @doc """
  Stops the runner GitHub gave `job`, whose code is another repository's (`head_repository`), a fork's: its registration goes once
  GitHub lets it, and the job is marked so that it is not run again (`rerun` `outside_code`). The stop says the runner is
  `untrusted`: a Mac's agent then gives that job VM no new runner, stops its runners that took no job, and deletes it with the
  repository's cache disk, which that job could write to, once none of its runners is left. The stop is sent at each look until
  the runner ended.

  At the look that first finds the job, before that stop, the repository's runners on the same host that have no job yet are
  taken away from GitHub as `withdraw_free_runners/5` does, so that GitHub hands none of them a job in that job VM: one whose
  registration GitHub does not let go keeps it, and is the Mac's own agent's to stop. A job of the repository that already runs
  beside the fork's goes on to its end in that job VM.

  Nothing for a job no runner of Symphony's has, or whose runner had ended before Symphony read whose code it ran: that
  runner's job VM and cache disk stay in use. Such a job ran because a person approved it on GitHub: no runner starts for a
  repository whose outside contributors' workflows run without an approval (`SymphonyElixir.GitHubRunners.OutsideCode`).
  """
  @spec stop_outside_job(map(), DateTime.t(), keyword()) :: :ok
  def stop_outside_job(%{runner_name: name} = job, now, opts) do
    unended = list_unended()

    for %{id: ^name} = runner <- unended do
      if job.rerun != "outside_code" do
        withdraw_beside(runner, unended, "A runner beside it ran the code of #{job.head_repository}, not of this repository.", now, opts)
        mark_outside(job, runner, now)
      end

      # Sent at each look until its VM says it ended: a restart of Symphony loses a command not taken.
      _deleted_or_busy = delete_registration(runner, opts)
      send_stop(runner.host_id, runner.id, %{untrusted: true})
    end

    :ok
  end

  # Once, when the job is first found: a runner started after it waits for the Mac's next job VM, and stays.
  defp withdraw_beside(%{id: id, host_id: host_id, repository_id: repository_id}, unended, why, now, opts) do
    for %{host_id: ^host_id, repository_id: ^repository_id, state: state} = free <- unended, free.id != id, state in ["starting", "waiting"] do
      withdraw_registered(free, why, now, opts)
    end
  end

  defp mark_outside(job, runner, now) do
    Logger.warning("Stopped a GitHub runner that runs another repository's code runner_id=#{runner.id} github_job_id=#{job.github_job_id} head=#{job.head_repository}")
    {:ok, _job} = Store.write_with_notices(fn -> with({:ok, updated} <- Store.update(GitHubJob, job.id, %{rerun: "outside_code"}, now), do: {:ok, updated, Jobs.notices(job, updated, now)}) end)
  end

  defp withdraw_registered(runner, why, now, opts) do
    if delete_registration(runner, opts) == :ok, do: withdraw(runner, why, now)
  end

  # A repository Symphony no longer has is not asked about: GitHub's name of it is gone with it.
  defp withdraw_listed(%{key: key, github: nil}, _labels, _opts),
    do: Logger.warning("The free runners of a repository Symphony no longer has could not be withdrawn repository_id=#{key}")

  defp withdraw_listed(%{github: github}, labels, opts) do
    case Registration.delete_free(github, labels, opts) do
      {:ok, ids} -> Logger.info("Removed the registrations GitHub lists as free repository=#{github} github_runner_ids=#{inspect(ids)}")
      {:error, reason} -> Logger.warning("The registrations GitHub lists as free could not be removed repository=#{github} reason=#{Registration.sentence(reason)}")
    end
  end

  defp withdraw(%{state: "starting"} = runner, why, now) do
    :ok = finish(runner, %{lost: false, ended_why: why}, now)
    send_stop(runner.host_id, runner.id)
  end

  defp withdraw(runner, _why, _now) do
    _written = write(runner.id, fn _runner -> %{github_runner_id: nil} end)
    send_stop(runner.host_id, runner.id)
  end

  defp delete_registration(runner, opts) do
    case Registration.delete(runner, opts) do
      {:error, reason} = error ->
        why = Registration.sentence(reason)
        Logger.warning("A GitHub runner's registration could not be removed runner_id=#{runner.id} repository=#{runner.github} reason=#{why}")
        _written = write(runner.id, fn _runner -> %{last_error: "Its registration could not be removed: #{why}"} end)
        error

      # Rows from before the field have none.
      :ok when is_map_key(runner, :last_error) and is_binary(runner.last_error) ->
        _written = write(runner.id, fn _runner -> %{last_error: nil} end)
        :ok

      deleted_or_busy ->
        deleted_or_busy
    end
  end

  # One GitHub does not answer for is tried again at the next look.
  defp unregister(runner, opts) do
    with :ok <- delete_registration(runner, opts), {:ok, _runner} <- write(runner.id, fn _runner -> %{github_runner_id: nil} end), do: :ok
  end

  @doc "Forgets the runners that ended more than #{@kept_days} days before `now`."
  @spec forget_old(DateTime.t()) :: :ok
  def forget_old(now) do
    before = now |> DateTime.add(-@kept_days, :day) |> DateTime.to_iso8601()
    old = for %{state: "ended", state_at: at} = runner when at < before <- list(), do: runner
    if old != [], do: {:ok, _ids, _events} = Store.write(fn -> {:ok, Enum.map(old, &Store.delete(Runner, &1.id)), []} end)
    :ok
  end

  defp move(runner, state, fields, now) do
    _written = write_state(runner, state, fields, now)
    :ok
  end

  defp write_state(runner, state, fields, now),
    do: write(runner.id, &if(&1.state != "ended", do: Map.merge(fields, %{state: state, state_at: DateTime.to_iso8601(now)})))

  defp finish(runner, fields, now) do
    _written = write_end(runner, fields, now)
    :ok
  end

  defp write_end(runner, fields, now) do
    Logger.info(
      "A GitHub runner ended runner_id=#{runner.id} host_id=#{runner.host_id} repository=#{runner.github} lost=#{fields.lost} reason=#{fields.ended_why || "its job ended"}#{Disks.format_log_fields(fields[:disks])}"
    )

    write_state(runner, "ended", fields, now)
  end

  # A runner ended because its start or its program failed: with no job yet, it counts among the VM's failures.
  defp fail(runner, fields, now), do: if(had_job?(runner), do: finish(runner, fields, now), else: fail_without_job(runner, fields, now))

  defp had_job?(runner), do: runner.github_job_id != nil or runner[:took_job_at] != nil

  defp fail_without_job(runner, fields, now) do
    # The host's report and a look may both end it: the one that did tells.
    with {:ok, _ended} <- write_end(runner, Map.put(fields, :failed_without_job, true), now),
         do: {:ok, _same, _events} = Store.write(fn -> tell_same_failures(runner.id, now) end)

    :ok
  end

  # Told when the last ones reach the count, so once for as long as the VM's runners end that way.
  defp tell_same_failures(runner_id, now) do
    failed = Store.get(Runner, runner_id)
    same = count_same_failures(failed)
    events = if same == @same_failures_told, do: [build_failing_event(failed, same, now)], else: []
    {:ok, same, events}
  end

  defp count_same_failures(%{host_id: host_id} = failed) do
    Runner
    |> Store.where(:host_id, host_id)
    |> Enum.filter(&(&1.state == "ended"))
    |> Enum.sort_by(& &1.state_at, :desc)
    |> Enum.take_while(&(&1[:failed_without_job] == true and comparable_cause(&1) == comparable_cause(failed)))
    |> length()
  end

  # An error may name the runner or a container of it, which are others each time.
  defp comparable_cause(%{id: id, ended_why: why}), do: why |> String.replace(id, "") |> String.replace(~r/\b[0-9a-f]{12,}\b/, "")

  defp build_failing_event(runner, failures, now) do
    %{name: host_name} = Store.get(Host, runner.host_id) || %{name: runner.host_id}
    Logger.warning("GitHub runners keep failing on a VM for the same reason host_id=#{runner.host_id} failures=#{failures} reason=#{runner.ended_why}")
    payload = %{host_id: runner.host_id, name: host_name, repository_id: runner.repository_id, failures: failures, cause: String.slice(runner.ended_why, 0, 500)}
    {:ok, event} = TicketEvents.build_subject(:infrastructure, "infrastructure.github_runners_failing", payload, at: now)
    event
  end

  @doc """
  Why no runner starts now for `labels` of `repository_id`: the last ones ended without a job, one after the other, and the next waits a
  minute after the second, twice as long after each more, #{@longest_wait_seconds} seconds at most. While the runners can't be read none starts
  either: whether the last ones failed is not known. Nil when one may start.
  """
  @spec failing(String.t(), [String.t()], DateTime.t()) :: String.t() | nil
  def failing(repository_id, labels, now) do
    case fetch() do
      {:ok, runners} -> find_failure_wait(runners, repository_id, labels, now)
      {:error, _reason} -> "Symphony could not read its GitHub runners."
    end
  end

  defp find_failure_wait(runners, repository_id, labels, now) do
    failed =
      runners
      |> Enum.filter(&(&1.repository_id == repository_id and &1.labels == labels and &1.state == "ended"))
      |> Enum.sort_by(& &1.state_at, :desc)
      |> Enum.take_while(&(not had_job?(&1) and since(&1.state_at, now) < @failing_counts_seconds))

    case {failed, length(failed)} do
      {[last | _earlier], count} when count > 1 ->
        wait = min(60 * Integer.pow(2, count - 2), @longest_wait_seconds)
        if since(last.state_at, now) < wait, do: "The last runner got no job: #{last.ended_why || "it ended by itself."}"

      _none_or_one ->
        nil
    end
  end

  # Changes the row by what `change` answers of it as it is now; nil changes nothing.
  defp write(id, change) do
    now = DateTime.utc_now()

    result =
      Store.write_with_notices(fn ->
        with %{} = runner <- Store.get(Runner, id), %{} = fields <- change.(runner), {:ok, updated} <- Store.update(Runner, id, fields, now) do
          {:ok, {:ok, updated}, notices(runner, updated, now)}
        else
          _unchanged -> {:ok, :unchanged, []}
        end
      end)

    with {:ok, written} <- result, do: written
  end

  # A starting runner's `state_at` moves at each report, as its start grace counts from it. No page
  # shows it, so a move of it alone, with the same state, sends no notice.
  defp notices(runner, updated, now) do
    shown = fn row -> if row.state == runner.state, do: Map.delete(row, :state_at), else: row end
    if Store.changed?(shown.(runner), shown.(updated)), do: [build_changed_event(updated, now)], else: []
  end

  @doc "The notice that the row of `runner` was added or changed (`infrastructure.github_runner_changed`), kept on no stream."
  @spec build_changed_event(Entity.record(), DateTime.t()) :: Event.t()
  def build_changed_event(runner, now) do
    payload = %{runner_id: runner.id, host_id: runner.host_id, repository_id: runner.repository_id, state: runner.state}
    {:ok, event} = TicketEvents.build_subject(:infrastructure, "infrastructure.github_runner_changed", payload, at: now)
    event
  end

  # The later of an ISO 8601 time (or none) and `listening_since`.
  defp latest(nil, listening_since), do: DateTime.to_iso8601(listening_since)

  defp latest(at, listening_since) do
    {:ok, at_time, _offset} = DateTime.from_iso8601(at)
    if DateTime.after?(at_time, listening_since), do: at, else: DateTime.to_iso8601(listening_since)
  end

  defp since(at, now) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    DateTime.diff(now, at)
  end
end
