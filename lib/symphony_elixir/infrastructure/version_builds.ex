defmodule SymphonyElixir.Infrastructure.VersionBuilds do
  @moduledoc """
  How GitHub's workflow runs on each version of a repository that has an environment go
  (`SymphonyElixir.Infrastructure.WorkflowRun`), kept as GitHub says it, so the list of versions reads it at once and a version
  whose images are missing says why.

  GitHub's `workflow_run` deliveries are the trigger: a run that is asked for, starts, starts again or ends is kept the moment it is
  delivered (`delivered/1`), and what made a failed one fail is then read once. What no delivery said is asked for in the background,
  one commit at a time, and never makes a look wait (`ask/3`): the runs of a commit nobody asked about yet, and, a minute after GitHub last said
  something of it, a run that still goes on and a new commit with no run. When Symphony starts, and when GitHub connects its hook
  again, the versions that wait for their images are asked about anew, for what was not delivered meanwhile.

  Runs of a pull request, on a schedule or that GitHub starts itself build no version, and are not kept; nor are those off the
  repository's base branch. A run goes only forward: a delivery that comes late changes nothing.

  `rerun/3` has GitHub run what failed on a version again: a person asked for it.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.{Config, Infrastructure, TicketEvents}
  alias SymphonyElixir.GitHub.{FailedJobs, PullRequest, Webhook, WebhookSetup}
  alias SymphonyElixir.GitHub.Repo, as: GitHubRepo
  alias SymphonyElixir.GitHubRunners.{Api, Reruns}
  alias SymphonyElixir.Infrastructure.{Entity, PublishedImages, RepositoryVersions, Store}
  alias SymphonyElixir.Infrastructure.{Versions, VersionStatus, WorkflowRun}

  @other_triggers ~w(pull_request pull_request_target schedule dynamic)
  @recent_seconds 60
  @old_seconds 24 * 60 * 60
  # How long a GitHub that did not answer for a repository is left alone.
  @refused_seconds 60
  @of_an_attempt ~w(conclusion failed_checks failed_check_url started_at finished_at end_heard_at rerun_refusal)a

  @typedoc "A version whose images are missing."
  @type unpublished :: %{commit: String.t(), committed_at: String.t()}

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  # What is kept

  @doc "The workflow runs kept of the versions of `repository_id`, by commit."
  @spec by_commit(String.t()) :: %{String.t() => [Entity.record()]}
  def by_commit(repository_id), do: Store.read(fn -> WorkflowRun |> Store.where(:repository_id, repository_id) |> Enum.group_by(& &1.commit) end)

  @doc """
  Has GitHub asked, in the background, about those of the versions `unpublished` that are due, or all of them `again?`.
  Answers why GitHub gave no answer for the repository when it was asked last, nil when it did.
  """
  @spec ask(String.t(), [unpublished()], boolean()) :: String.t() | nil
  def ask(repository_id, unpublished, again? \\ false) do
    now = DateTime.utc_now()

    due =
      Store.read(fn ->
        runs = WorkflowRun |> Store.where(:repository_id, repository_id) |> Enum.group_by(& &1.commit)

        for %{commit: commit} = version <- unpublished,
            read_at <- [RepositoryVersions.runs_read_at(repository_id, commit)],
            again? or due?(version, runs[commit] || [], read_at, now),
            do: commit
      end)

    GenServer.call(__MODULE__, {:ask, repository_id, due})
  end

  defp due?(_version, _runs, nil, _now), do: true

  defp due?(%{committed_at: committed_at}, [], read_at, now) do
    wait = if seconds_since(committed_at, now) < @old_seconds, do: @recent_seconds, else: @old_seconds
    seconds_since(read_at, now) >= wait
  end

  defp due?(_version, runs, _read_at, now), do: Enum.any?(runs, &(unsettled?(&1) and seconds_since(&1.checked_at, now) >= @recent_seconds))

  # What more GitHub will say of it: its end, or what made it fail.
  defp unsettled?(run), do: run.state == "running" or unexplained?(run)
  defp unexplained?(run), do: VersionStatus.ending(run) == "failed" and run.failed_checks == nil

  defp seconds_since(at, now) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    DateTime.diff(now, at)
  end

  # GitHub's deliveries

  @doc "Takes a delivery of GitHub's: a workflow run on a version of a repository with an environment is kept. `:ignored` for any other."
  @spec delivered(Webhook.delivery()) :: :ok | :ignored
  def delivered({kind, %{event: "workflow_run", head_sha: "" <> commit, run_id: "" <> run_id} = event}) when kind in [:ci, :workflow_run] do
    said = %{
      run_id: run_id,
      run_attempt: event.run_attempt || 1,
      workflow: event.workflow,
      workflow_path: file(event.workflow_path),
      url: event.url,
      state: if(kind == :ci, do: "completed", else: "running"),
      conclusion: if(kind == :ci, do: event.conclusion),
      started_at: iso8601(event.started_at),
      finished_at: iso8601(event.completed_at)
    }

    with true <- builds?(event.trigger),
         %{key: repository_id} <- Enum.find(deployed_repositories(), &GitHubRepo.same?(&1.github, event.repo)),
         true <- event.head_branch == Config.base_branch(repository_id) do
      # A failed run is asked about at once: its delivery does not say which job failed.
      repository_id |> keep(commit, [said]) |> explain_later(repository_id, commit)
    else
      _none_of_a_version -> :ignored
    end
  end

  def delivered(:ping) do
    look_in_background(:all, true)
    :ignored
  end

  def delivered(_other), do: :ignored

  defp explain_later(kept, repository_id, commit) do
    if Enum.any?(kept || [], &unexplained?/1), do: GenServer.cast(__MODULE__, {:ask, repository_id, [commit]})
    :ok
  end

  defp builds?(trigger), do: trigger not in @other_triggers
  # GitHub may add the ref it read the file at: `.github/workflows/ci.yml@main`.
  defp file(path), do: path && path |> String.split("@") |> hd()
  defp iso8601(at), do: at && DateTime.to_iso8601(at)

  # The repositories with an environment that are on GitHub.
  defp deployed_repositories do
    deployed = Store.read(fn -> Infrastructure.Environment |> Store.all() |> MapSet.new(& &1.repository_id) end)
    if Enum.empty?(deployed), do: [], else: Enum.filter(repositories(), &(&1.key in deployed and &1.github != nil))
  end

  defp github(repository_id), do: Enum.find_value(repositories(), &(&1.key == repository_id && &1.github))

  defp repositories, do: Keyword.get(settings(), :repositories, &WebhookSetup.repositories/0).()
  defp gh_opts, do: Keyword.take(settings(), [:gh_runner])
  # The app's configuration, which only a test sets.
  defp settings, do: Application.get_env(:symphony_elixir, :version_builds, [])

  # Looks of Symphony's own

  @doc """
  Reads the versions of the environments of `repository_id`, or of `:all`, as a page of them does, so that the page finds what they
  say read, then tells the open one; `again?` has what is not published asked about anew.
  """
  @spec look(String.t() | :all, boolean()) :: :ok
  def look(repository_id, again? \\ false) do
    with [_one | _more] = views <- Infrastructure.environments(repository_id) do
      for %{environment: %{id: id, repository_id: repository_id}} <- views,
          {:ok, view} <- [Infrastructure.environment(id)] do
        Versions.list(repository_id, view.deploys, view.revision, again?: again?)
        repository_id
      end
      |> Enum.uniq()
      |> Enum.each(&TicketEvents.notify(changed_event(&1)))
    end

    :ok
  end

  defp look_in_background(repository_id, again?) do
    {:ok, _pid} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn -> look(repository_id, again?) end)
    :ok
  end

  # The one who asks

  @impl true
  def init(_opts), do: {:ok, %{waiting: [], asking: nil, refused: %{}}, {:continue, :look}}

  @impl true
  def handle_continue(:look, state) do
    look_in_background(:all, true)
    {:noreply, state}
  end

  @impl true
  def handle_call({:ask, repository_id, due}, _from, state) do
    refused = state.refused[repository_id]
    left_alone? = refused != nil and System.monotonic_time(:second) < refused.until
    {:reply, refused && refused.why, if(left_alone?, do: state, else: ask_more(state, repository_id, due))}
  end

  @impl true
  def handle_cast({:ask, repository_id, commits}, state), do: {:noreply, ask_more(state, repository_id, commits)}

  @impl true
  def handle_info({reference, answer}, %{asking: %{task: %{ref: reference}, repository_id: repository_id}} = state) do
    Process.demonitor(reference, [:flush])
    {:noreply, next(state, repository_id, answer)}
  end

  def handle_info({:DOWN, reference, :process, _pid, reason}, %{asking: %{task: %{ref: reference}, repository_id: repository_id}} = state) do
    Logger.error("GitHub could not be asked about a version's builds repository=#{repository_id} reason=#{inspect(reason)}")
    {:noreply, next(state, repository_id, {:error, "GitHub could not be asked."})}
  end

  defp ask_more(state, repository_id, commits), do: carry_on(%{state | waiting: Enum.uniq(state.waiting ++ Enum.map(commits, &{repository_id, &1}))})

  defp carry_on(%{asking: nil, waiting: [{repository_id, commit} | waiting]} = state) do
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> read(repository_id, commit) end)
    %{state | asking: %{task: task, repository_id: repository_id}, waiting: waiting}
  end

  defp carry_on(state), do: state

  # One refusal stands for all the versions of the repository.
  defp next(state, repository_id, {:error, why}) do
    if state.refused[repository_id][:why] != why, do: TicketEvents.notify(changed_event(repository_id))
    refused = Map.put(state.refused, repository_id, %{why: why, until: System.monotonic_time(:second) + @refused_seconds})
    carry_on(%{state | asking: nil, refused: refused, waiting: Enum.reject(state.waiting, &(elem(&1, 0) == repository_id))})
  end

  defp next(state, repository_id, :ok), do: carry_on(%{state | asking: nil, refused: Map.delete(state.refused, repository_id)})

  @doc "Asks GitHub which workflows ran on `commit` and how they went, and keeps it; else why it gave no answer, in a sentence."
  @spec read(String.t(), String.t()) :: :ok | {:error, String.t()}
  def read(repository_id, commit) do
    with "" <> github <- github(repository_id) || {:error, "#{repository_id} is not on GitHub."},
         {:ok, %{"workflow_runs" => listed}} when is_list(listed) <- Api.call(github, "actions/runs?head_sha=#{commit}&per_page=100", [], gh_opts()) do
      base = Config.base_branch(repository_id)
      runs = for %{"id" => _id, "head_branch" => ^base} = run <- listed, builds?(run["event"]), do: listed(run)
      keep(repository_id, commit, runs, true)
      # Those a delivery said before GitHub lists them too.
      for run <- by_commit(repository_id)[commit] || [], unexplained?(run), do: explain(run, github)
      :ok
    else
      {:error, "" <> why} -> {:error, why}
      {:error, reason} -> {:error, sentence(reason)}
      {:ok, _other} -> {:error, sentence(:unreadable_answer)}
    end
  end

  defp listed(run) do
    completed? = run["status"] == "completed"

    %{
      run_id: to_string(run["id"]),
      run_attempt: run["run_attempt"] || 1,
      workflow: run["name"],
      workflow_path: file(run["path"]),
      url: run["html_url"],
      state: if(completed?, do: "completed", else: "running"),
      conclusion: run["conclusion"],
      started_at: run["run_started_at"],
      finished_at: if(completed?, do: run["updated_at"])
    }
  end

  # Which jobs made the run fail. When GitHub does not say, a later look asks again.
  defp explain(run, github) do
    case PullRequest.attempt_jobs(github, run.run_id, run.run_attempt, gh_opts()) do
      {:ok, jobs} ->
        causes = FailedJobs.causes(jobs)
        checks = %{failed_checks: Enum.map(causes, & &1.name), failed_check_url: List.first(Enum.map(causes, & &1.url))}
        put(run, checks)

      {:error, reason} ->
        Logger.warning("The jobs of a failed workflow run could not be read run_id=#{run.run_id} repository=#{github} reason=#{Api.sentence(reason)}")
        :ok
    end
  end

  # Writes what was read of `run`, unless a later attempt began meanwhile.
  defp put(run, changes) do
    now = DateTime.utc_now()

    {:ok, :kept} =
      Store.write_with_notices(fn ->
        if match?(%{run_attempt: attempt} when attempt == run.run_attempt, Store.get(WorkflowRun, run.id)) do
          {:ok, _run} = Store.update(WorkflowRun, run.id, changes, now)
          {:ok, :kept, [changed_event(run.repository_id)]}
        else
          {:ok, :kept, []}
        end
      end)

    :ok
  end

  # Keeps what GitHub says of the runs on `commit`, all of them when it was `asked?`; answers them as they are kept.
  defp keep(repository_id, commit, said, asked? \\ false) do
    now = DateTime.utc_now()

    {:ok, {kept, ended?}} =
      Store.write_with_notices(fn ->
        first? = asked? and RepositoryVersions.runs_read_at(repository_id, commit) == nil
        if asked?, do: RepositoryVersions.put_runs_read(repository_id, commit, now)
        moves = Enum.map(said, &keep_run(repository_id, commit, &1, now))
        changed? = first? or Enum.any?(moves, fn {before, run} -> before == nil or seen(before) != seen(run) end)
        ended? = Enum.any?(moves, fn {before, run} -> run.end_heard_at != nil and run.end_heard_at != before[:end_heard_at] end)
        {:ok, {Enum.map(moves, &elem(&1, 1)), ended?}, if(changed?, do: [changed_event(repository_id)], else: [])}
      end)

    # A run Symphony only now learns ended may have published the images. A delivery's end is told by `PrWatch.Ingest`.
    if asked? and ended?, do: PublishedImages.ci_finished(commit)
    kept
  end

  defp seen(run), do: Map.drop(run, [:checked_at, :updated_at])

  defp keep_run(repository_id, commit, said, now) do
    id = "#{WorkflowRun.prefix()}_#{repository_id}_#{said.run_id}"
    stamp = DateTime.to_iso8601(now)
    said = if said.state == "completed", do: Map.put(said, :end_heard_at, stamp), else: said
    said = Map.put(said, :checked_at, stamp)

    case Store.get(WorkflowRun, id) do
      nil ->
        run = Entity.new(WorkflowRun, Map.merge(said, %{id: id, repository_id: repository_id, commit: commit}), now)
        :ok = Store.insert(WorkflowRun, run)
        {nil, run}

      kept ->
        {:ok, run} = Store.update(WorkflowRun, id, forward(kept, said), now)
        {kept, run}
    end
  end

  # What `said` changes of `kept`: nothing when it is of before, and all that was an earlier attempt's when it is of a
  # later one.
  defp forward(kept, said) do
    cond do
      said.run_attempt > kept.run_attempt -> Map.merge(Map.new(@of_an_attempt, &{&1, nil}), said)
      said.run_attempt < kept.run_attempt or (kept.state == "completed" and said.state == "running") -> %{}
      kept.state == "completed" -> Map.take(said, [:checked_at])
      true -> said
    end
  end

  defp changed_event(repository_id) do
    {:ok, event} = TicketEvents.build_subject(:infrastructure, "infrastructure.versions_changed", %{repository_id: repository_id}, [])
    event
  end

  # Run again

  @doc """
  Has GitHub run the failed workflow runs of the version `commit` again, or the cancelled ones when none failed, of the workflow its
  manifest names when it names one (`VersionStatus.builders/2`): `by` asked for it. The version is being built from then on. A refusal is kept on the run, in GitHub's words, until it runs again.
  """
  @spec rerun(String.t(), String.t(), String.t() | nil) ::
          :ok | {:error, {:nothing_to_rerun | :rerun_refused, String.t()}}
  def rerun(repository_id, commit, by) do
    if by_commit(repository_id)[commit] == nil, do: read(repository_id, commit)
    workflow = RepositoryVersions.workflow(repository_id, commit)
    runs = VersionStatus.builders(by_commit(repository_id)[commit] || [], workflow)

    case VersionStatus.runs_to_rerun(runs) do
      [] -> if Enum.any?(runs, &(&1.state == "running")), do: :ok, else: {:error, {:nothing_to_rerun, "No workflow run of #{String.slice(commit, 0, 7)} failed: there is nothing to run again."}}
      failed -> failed |> Enum.map(&rerun_one(&1, github(repository_id), by)) |> judged()
    end
  end

  defp judged(answers) do
    if Enum.any?(answers, &(&1 == nil)), do: :ok, else: {:error, {:rerun_refused, answers |> Enum.uniq() |> Enum.join(" ")}}
  end

  # Answers why it does not run again, nil when it does.
  defp rerun_one(run, github, by) do
    refusal =
      case github && Reruns.rerun_failed_jobs(github, run.run_id, gh_opts()) do
        nil -> "#{run.repository_id} is not on GitHub."
        # Someone had it run again already: it goes on as after a rerun of Symphony's.
        accepted when accepted in [:ok, :running] -> nil
        {:refused, words} -> "GitHub refused: #{bare(words)}"
        {:unanswered, words} -> "GitHub did not answer: #{bare(words)}"
      end

    now = DateTime.utc_now()
    at = DateTime.to_iso8601(now)
    again = %{run_attempt: run.run_attempt + 1, state: "running", checked_at: at, started_at: at}
    payload = %{repository_id: run.repository_id, commit: run.commit, workflow: run.workflow, by: by, refusal: refusal}
    {:ok, event} = TicketEvents.build_subject(:infrastructure, "infrastructure.version_rerun", Map.reject(payload, &match?({_field, nil}, &1)), at: now)

    {:ok, _run, _events} =
      Store.write(fn ->
        # GitHub may have said that it runs before its answer came.
        kept = Store.get(WorkflowRun, run.id)
        changes = if refusal, do: %{rerun_refusal: refusal}, else: forward(kept, again)
        with {:ok, updated} <- Store.update(WorkflowRun, run.id, changes, now), do: {:ok, updated, [event]}
      end)

    refusal
  end

  # GitHub's words, without the name of the tool that brought them.
  defp bare(words), do: words |> String.replace_prefix("gh: ", "") |> String.trim_trailing(".") |> Kernel.<>(".")

  defp sentence({:gh_failed, _args, _status, output}), do: "GitHub answered: #{output |> String.split("\n", trim: true) |> List.last("nothing") |> String.slice(0, 300) |> bare()}"
  defp sentence(reason), do: Api.sentence(reason)
end
