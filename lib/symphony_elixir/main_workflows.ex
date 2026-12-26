defmodule SymphonyElixir.MainWorkflows do
  @max_files 40
  @max_tests 10
  @max_title_tests 2

  @moduledoc """
  Every workflow's runs on `main` of a configured repo: a run that fails there, whatever started it
  (a merge, a schedule), is not a question for a person. Symphony files one Urgent fix ticket for
  it, and adds the next failure of the same workflow to that ticket while it is open.

  Two readers hand it the runs, both from GitHub's `workflow_run` delivery and with no polling of
  their own:

    * `delivered/2` takes a finished run on `main` of any workflow but `release`, of a configured
      repo, that a push, a schedule or a person started (a pull request's run is its own PR's
      business). A failed run (`failure`, `timed_out`) has the jobs of its failed attempt read
      (`SymphonyElixir.GitHub.PullRequest.attempt_jobs/4`: which job and step failed), then
      `failed/2` files or adds to the fix ticket; a run whose jobs ran no step had no
      machine and files nothing; a cancelled run files nothing. A job that failed for its runner
      (`SymphonyElixir.GitHubRunners.JobFailures`: the runner broke, or its disk was full), not for
      the repository's code, is left out, and so is a job that only sums it up, and a run where
      nothing else failed files nothing. `SymphonyElixir.GitHubRunners.Reruns` runs it again, and
      records an infrastructure event when that attempt fails for its runner too. A passed run
      calls `passed/2`.
    * `SymphonyElixir.ReleaseBuild` reads the `release` workflow, whose builds it also reruns and
      asks about, and calls `failed/2` when the step that failed is in its release gate's job
      (`SymphonyElixir.ReleaseBuild.gate_failure?/1`), and `passed/2` when a build is published.

  The ticket is filed under the configured repo whose GitHub repository sent the delivery (the
  run's `repo`), in that repo's Linear team and project, through Symphony's record
  (`SymphonyElixir.SelfHeal.Fixer`, `SymphonyElixir.TicketCreation.file/2`), in Todo and Urgent.
  When no configured repo is that repository, nothing is filed and a warning names it; the primary
  repo never stands in. The ticket carries what an agent needs to start without asking: the run and
  its attempt, the commit, its pull request and what it changed, the workflow, and for each job that
  caused the failure (`SymphonyElixir.GitHub.FailedJobs`: a job that only sums up the others'
  results is not one) its page and failed step, the tests its log names as failed with their
  `file:line`, assertion and code line, the totals, and the commands that run those tests again;
  for a step that names no failed test, its own log, or its last lines when it is long, and the first
  that reads like an error. It names the run, the attempt and each job by id, as `github_ci_log` takes
  them, and the kept fix holds them too (`t:fix/0`): a rerun that passes leaves the failure in the
  failed attempt's log alone. Then what done means.

  One fix ticket is open per repo and workflow at a time. While it is, the workflow's next failure
  adds its evidence to it instead of filing another, as a comment and on the ticket's own history
  (`SymphonyElixir.MainWorkflows.RunNote`), which writes a plan not yet finished again; a redelivery of the run and
  attempt already added adds nothing. The open tickets are kept in the run store under
  `{:main_workflow_fixes, repo_key}`, one per workflow, and one is forgotten once its record in
  Symphony (`SymphonyElixir.TicketRecord`) says it is terminal.

  A fix ticket holds nothing back: every other ticket is dispatched as usual. It goes ahead of its own
  repository's tickets instead:

    * it is filed right before the first of them in the dispatch queue (at its end when there is none),
      never ahead of another repository's work. A later failure that reuses it leaves it where it is,
      so the place the Director gave it stands;
    * it is created in Symphony's record, in Todo (`SymphonyElixir.TicketCreation.file/2`), and
      Linear holds only a copy, so nothing puts it in Backlog: it is dispatched without a person;
    * no update hold waits on it (`fix_ticket?/3`): `SymphonyElixir.UpdateHold` and
      `SymphonyElixir.InstructionsHold` leave it out, since the build they would wait for cannot
      publish until its own fix lands;
    * a run of its workflow on a later commit that passes while it is still open (the check passed
      with no fix merged) adds a comment to it saying so and what it still asks for: a check that
      fails at random is a defect in the check. The fix ticket is neither closed nor moved;
    * GitHub is asked to run the failed jobs of a run's first attempt again, once, as soon as the fix
      ticket has the failure. Nothing else runs a workflow on `main` before the next merge, and a pull
      request red on the same check waits for `main` to turn green (R23), so the two would wait on each
      other for good. A rerun GitHub refuses is logged and said on the ticket's history. The `release`
      workflow is `SymphonyElixir.ReleaseBuild`'s to rerun;
    * a rerun of the run that failed, on the same commit with no change, that passes shows the
      failure is flaky. The ticket stays open, since a flaky check is a defect to fix at its cause,
      but it is no longer red on `main`: it is retitled to name the flaky tests (`Flaky in CI: …`,
      `SymphonyElixir.SelfHeal.Fixer.retitle/3`), a comment says the rerun passed with its link,
      and it moves to the end of the queue, where a new ticket goes
      (`SymphonyElixir.DirectorQueue.move/3`, as `/control/queue/move` moves a ticket). The workflow's
      next failure adds to the same ticket, gives it back the failure's title and moves it ahead of
      its repository's tickets again;
    * the workflow is red from its failure until a later run passes or its fix ticket is terminal;
      `red_workflows/1` lists the red ones, each with its fix ticket, for the state payload. A pass
      delivered while a failure's evidence is still read counts all the same: the newest pass of each
      workflow is kept (`{:main_workflow_passes, repo_key}`), and a failure recorded after a pass of
      a later run, or of a later attempt of its own run, turns green at once.

  For the `release` workflow, a pass is also read from the builds `SymphonyElixir.ReleaseBuild`
  keeps (the failed commit's and the newest merge's) by `reconcile/3`, in case the delivery was
  missed. A pull request cannot prove a fix for a check its own workflow skips, so while the
  release gate's last run on `main` failed, the `macos-ci` check runs the gate's Mac checks on every pull
  request (`.github/workflows/macos-ci.yml`, the `changes` job).

  Every effect is injectable: `opts[:fixer]`, `opts[:move]`
  (`(identifier, target) -> {:ok, map} | {:error, term}`, a `t:SymphonyElixir.DirectorQueue.target/0`), `opts[:run_store]`, `opts[:store]` (the store the
  fix ticket's record is read from, `SymphonyElixir.RunStore`), `opts[:github]` with
  `opts[:gh_runner]`, `opts[:manifest]` (`(repo_key, sha) -> manifest | nil`, the repository's
  manifest, read for a failed XCUITest test's command), `opts[:repos]` (`{:ok, repos}`, default `SymphonyElixir.Config.repos/0`),
  `opts[:terminal_states]`, `opts[:runner_end_timeout_ms]` and `opts[:supervisor]` (where `delivered/2` runs its read).
  """

  require Logger

  alias SymphonyElixir.{BuildInfo, Config, DirectorQueue, FailingTests, ReleaseBuild, RepoManifest, RunStore}
  alias SymphonyElixir.Dispatch.Queue
  alias SymphonyElixir.GitHub.{CiLog, CiRefusal, FailedJobs, FailedTests, PullRequest, Repo}
  alias SymphonyElixir.GitHubRunners.JobFailures
  alias SymphonyElixir.MainWorkflows.RunNote
  alias SymphonyElixir.RemoteRuns.RepoClone
  alias SymphonyElixir.Repo.Status, as: RepoStatus
  alias SymphonyElixir.{TicketRecord, TicketState, ToolNames}

  @key :main_workflow_fixes
  # The newest pass seen of each workflow, per repo: a failure recorded after it is green at once.
  @passes_key :main_workflow_passes
  # What a kept pass holds: what its comment and later checks read, never a build's options.
  @pass_fields [:sha, :repo, :workflow, :path, :trigger, :url, :run_id, :number, :attempt]
  # Where the release gate kept its one fix ticket per repo before every workflow had its own.
  @gate_key :release_gate_fix
  @carry_over_marker "main_workflow_fixes_carry_over_v1"
  @component "main_workflow"
  @branch "main"
  # Linear's priority scale: 1 is Urgent.
  @urgent 1
  @failed_conclusions ["failure", "timed_out"]
  @pull_request_triggers ["pull_request", "pull_request_target"]

  @typedoc """
  A run of a workflow on `main`: its commit, repository (`owner/name`), workflow (its name, and its
  file's `path`), what started it (`trigger`), its page, id, number and attempt, and where it failed.
  """
  @type run :: map()

  @typedoc """
  The fix ticket kept per repo and workflow: its identifier, the commit, run, job (its name and
  `job_id`) and step that failed, the run's number and attempt, the tests that failed (`tests`), whether the workflow is red
  (no run passed since), and whether a rerun of the same commit passed (`flaky`).
  """
  @type fix :: %{
          required(:identifier) => String.t(),
          optional(:sha) => String.t(),
          optional(:job) => String.t() | nil,
          optional(:job_id) => String.t() | nil,
          optional(:step) => String.t() | nil,
          optional(:run_id) => String.t() | nil,
          optional(:number) => pos_integer() | nil,
          optional(:attempt) => pos_integer() | nil,
          optional(:tests) => [String.t()],
          optional(:red) => boolean(),
          optional(:flaky) => boolean()
        }

  @typedoc "Where a failed run failed: the job, and the step when GitHub names one."
  @type failure :: %{job: String.t() | nil, step: String.t() | nil}

  @doc """
  Where a run whose `jobs` (as `SymphonyElixir.GitHub.PullRequest.attempt_jobs/4`
  reads them) failed: the first job with a failed step, and that step; else the first failed job,
  with no step; else nil. The jobs that caused the failure come first
  (`SymphonyElixir.GitHub.FailedJobs.causes/1`): a job that only sums up the others' results is
  named only when no other job failed.
  """
  @spec failure([map()]) :: failure() | nil
  def failure(jobs) do
    causes = FailedJobs.causes(jobs)
    jobs = causes ++ (jobs -- causes)

    Enum.find_value(jobs, fn job ->
      case Enum.find(job.steps, &(&1.conclusion == "FAILURE")) do
        %{name: step} -> %{job: job.name, step: step}
        nil -> nil
      end
    end) || Enum.find_value(jobs, &if(&1.conclusion == "FAILURE", do: %{job: &1.name, step: nil}))
  end

  @doc """
  Acts on a `workflow_run` delivery (`event`, a `SymphonyElixir.GitHub.Webhook` CI event) for a run
  on `main` of a configured repo, of any workflow but `release` (`SymphonyElixir.ReleaseBuild`'s),
  not started by a pull request, as the moduledoc says: a failed run has its jobs read and goes to
  `failed/2`, a passed one to `passed/2`, under `opts[:supervisor]` (default Symphony's task
  supervisor). `:ignored` for any other delivery, a cancelled run among them.
  """
  @spec delivered(map() | term(), keyword()) :: :started | :ignored
  def delivered(%{event: "workflow_run", action: "completed", head_branch: @branch} = event, opts) do
    with %{workflow: workflow, head_sha: sha, repo: repo, run_id: id} when is_binary(sha) and is_binary(id) <- event,
         true <- is_binary(workflow) and workflow != ReleaseBuild.workflow(),
         false <- Map.get(event, :trigger) in @pull_request_triggers,
         outcome when outcome in [:failed, :passed] <- outcome(Map.get(event, :conclusion)),
         repo_key when is_binary(repo_key) <- repo_key(repo, opts) do
      start(opts, fn -> act(outcome, run(event), opts) end)
    else
      _not_watched -> :ignored
    end
  end

  def delivered(_event, _opts), do: :ignored

  defp act(:failed, run, opts) do
    with {outcome, identifier} when outcome in [:filed, :attached] <- read_failure(run, opts),
         do: rerun_first_attempt(run, identifier, opts)
  end

  defp act(:passed, run, opts), do: passed(run, opts)

  # Only a first attempt: one that fails again is no flake, and waits for the fix.
  defp rerun_first_attempt(%{attempt: 1} = run, identifier, opts) do
    case PullRequest.rerun_failed(run.run_id, [repo: run.repo] ++ gh_runner(opts)) do
      :ok ->
        Logger.info("#{what(run)} failed on #{run.sha}: its failed jobs run again once (#{identifier})")

      {:error, reason} ->
        why = CiRefusal.sentence(reason)
        Logger.warning("GitHub did not run the failed jobs of #{what(run)} on #{run.sha} again (#{identifier}): #{why}")
        note(identifier, run, :rerun_refused, "Symphony asked GitHub to run the failed jobs of #{run_link(run) || "the run"} again, and it did not. #{why}", opts)
    end
  end

  defp rerun_first_attempt(_later_attempt, _identifier, _opts), do: :ok

  defp outcome(conclusion) when is_binary(conclusion) do
    conclusion = String.downcase(conclusion)

    cond do
      conclusion in @failed_conclusions -> :failed
      conclusion == "success" -> :passed
      true -> nil
    end
  end

  defp outcome(_conclusion), do: nil

  defp run(event) do
    %{
      sha: String.downcase(event.head_sha),
      repo: event.repo,
      workflow: event.workflow,
      path: Map.get(event, :workflow_path),
      trigger: Map.get(event, :trigger),
      url: Map.get(event, :url),
      run_id: event.run_id,
      number: Map.get(event, :run_number),
      attempt: Map.get(event, :run_attempt)
    }
  end

  defp start(opts, fun) do
    supervisor = Keyword.get(opts, :supervisor, SymphonyElixir.TaskSupervisor)
    {:ok, _pid} = Task.Supervisor.start_child(supervisor, fun)
    :started
  end

  # Which job and step of the failed attempt failed. A run whose jobs ran no step was cancelled for
  # lack of a machine (GitHub may end it as `failure`): nothing broke. A read that fails files the
  # ticket with the run alone, so a red `main` is never dropped. A job that failed for its runner is
  # Symphony's to run again: the ticket is filed for the other failed jobs alone.
  defp read_failure(run, opts) do
    case attempt_jobs(run, opts) do
      {:ok, jobs} ->
        if Enum.any?(jobs, &(&1.steps != [])) do
          file_for_own_failures(run, note_runner_failures(jobs, opts), opts)
        else
          Logger.info("The #{run.workflow} run #{run.run_id} on #{@branch} of #{run.repo} ran no step (no machine took it); filed no fix ticket")
          :ignored
        end

      {:error, reason} ->
        Logger.warning("Could not read which step of the #{run.workflow} run #{run.run_id} failed: #{inspect(reason)}")
        failed(Map.put(run, :failure, nil), opts)
    end
  end

  defp note_runner_failures(jobs, opts) do
    runner_ids = for %{conclusion: "FAILURE", runner_name: name} when is_binary(name) <- jobs, do: name
    timeout_ms = Keyword.get(opts, :runner_end_timeout_ms, JobFailures.runner_end_timeout_ms())
    JobFailures.put_reasons(jobs, JobFailures.await(runner_ids, timeout_ms))
  end

  defp file_for_own_failures(run, jobs, opts) do
    case for(%{runner_failure: reason} = job <- jobs, do: "#{job.name}: #{reason}") do
      [] -> failed(Map.merge(run, %{failure: failure(jobs), jobs: jobs}), opts)
      reasons -> file_for_other_jobs(run, jobs, reasons, opts)
    end
  end

  defp file_for_other_jobs(run, jobs, reasons, opts) do
    own = FailedJobs.reject_runner_failures(run.repo, jobs, gh_runner(opts))
    Logger.warning("Jobs of the #{run.workflow} run #{run.run_id} on #{@branch} of #{run.repo} failed for their runner, which is no failure of the repository's: #{Enum.join(reasons, " ")}")

    case failure(own) do
      nil -> :ignored
      failure -> failed(Map.merge(run, %{failure: failure, jobs: own}), opts)
    end
  end

  @doc """
  Files the fix ticket for the failed `run` of its workflow under the configured repo of the run's
  repository, or adds the failure to the one already open: `{:filed, identifier}` or
  `{:attached, identifier}`. `{:error, {:unknown_repo, repo}}`, with nothing filed, when no
  configured repo is the run's repository.
  """
  @spec failed(run(), keyword()) :: {:filed | :attached, String.t()} | {:error, term()}
  def failed(%{sha: sha, workflow: workflow} = run, opts) when is_binary(sha) and is_binary(workflow) do
    case repo_key(Map.get(run, :repo), opts) do
      nil ->
        Logger.warning("#{what(run)} failed on #{sha}, but no configured repo is its repository #{inspect(Map.get(run, :repo))}; filed no fix ticket")

        {:error, {:unknown_repo, Map.get(run, :repo)}}

      repo_key ->
        file_or_attach(repo_key, open_ticket(repo_key, workflow, opts), run, opts)
    end
  end

  def failed(_run, _opts), do: {:error, :invalid_build}

  defp file_or_attach(repo_key, nil, run, opts), do: file(repo_key, run, opts)

  # A redelivery of the run and attempt the ticket already carries adds nothing.
  defp file_or_attach(repo_key, %{identifier: identifier} = fix, run, opts) do
    if same_run?(fix, run), do: {:attached, identifier}, else: attach(repo_key, fix, run, opts)
  end

  # A flaky fix ticket that fails again is red again: it takes back the failure's title (its record
  # no longer says `flaky`, `red/3`).
  defp unflake(identifier, run, opts) do
    with {:error, reason} <- fixer(opts).retitle(identifier, title(run), opts),
         do: Logger.warning("Could not give the fix ticket #{identifier} back its failure title: #{inspect(reason)}")
  end

  defp same_run?(fix, run) do
    is_binary(Map.get(run, :run_id)) and Map.get(fix, :run_id) == run.run_id and Map.get(fix, :attempt) == Map.get(run, :attempt)
  end

  @doc """
  Whether `identifier` is one of `repo_key`'s fix tickets for a workflow on `main`, open or not: no
  update hold waits on it. Reads only the run store. `opts`: `:run_store`.
  """
  @spec fix_ticket?(String.t() | nil, String.t() | nil, keyword()) :: boolean()
  def fix_ticket?(repo_key, identifier, opts \\ []) do
    is_binary(repo_key) and is_binary(identifier) and
      Enum.any?(fixes(repo_key, opts), &match?({_workflow, %{identifier: ^identifier}}, &1))
  end

  @doc """
  A run of a workflow on `main` passed (for `release`, a build was published): a red workflow turns
  green when the run is not older than the one that failed (`later?/2`): a later run, or a later
  attempt of the run that failed (a rerun). When the fix ticket is still open, its fix did not merge
  before this run. A pass on a later commit adds a comment saying the workflow passed again and
  what the ticket still asks for. A pass on the commit that failed, with no change, shows a flaky
  check: the ticket is retitled to name the flaky tests, a comment says the rerun passed with its
  link, and it moves to the end of the queue, as the moduledoc says. `:green` when the workflow
  turned green, `:ok` otherwise. `opts`: those of `failed/2`.
  """
  @spec passed(run(), keyword()) :: :green | :ok
  def passed(%{sha: sha, workflow: workflow} = run, opts) when is_binary(sha) and is_binary(workflow) do
    case repo_key(Map.get(run, :repo), opts) do
      repo_key when is_binary(repo_key) ->
        turned = locked(repo_key, workflow, fn -> see_pass_and_turn(repo_key, run, opts) end)
        tell_green(turned, repo_key, run, opts)

      nil ->
        :ok
    end
  end

  def passed(_run, _opts), do: :ok

  defp see_pass_and_turn(repo_key, %{workflow: workflow} = run, opts) do
    see_pass(repo_key, run, opts)

    with %{red: true} = fix <- fix(repo_key, workflow, opts),
         true <- later?(run, fix),
         do: turn_green(repo_key, run, fix, opts),
         else: (_not_red_or_older -> nil)
  end

  # Records the workflow green after its fix ticket's failure: flaky when `run` passed on the commit
  # that failed, with no change. What it says is told after (`tell_green/4`), outside any lock.
  defp turn_green(repo_key, %{sha: sha, workflow: workflow}, fix, opts) do
    if Map.get(fix, :sha) == sha do
      FailingTests.flaked(repo_key, Enum.map(Map.get(fix, :tests, []), &%{name: &1}), %{on: :base, head_sha: sha}, test_opts(opts))
      remember(repo_key, workflow, Map.merge(fix, %{red: false, flaky: true}), opts)
      {:flaky, fix}
    else
      remember(repo_key, workflow, %{fix | red: false}, opts)
      {:passed, fix}
    end
  end

  defp tell_green({:flaky, %{identifier: identifier} = fix}, repo_key, run, opts) do
    Logger.warning("#{what(run)} passed when rerun on #{run.sha} with no change in #{repo_key}: flaky")
    tell_flaky(identifier, run, fix, opts)
    :green
  end

  defp tell_green({:passed, %{identifier: identifier} = fix}, repo_key, run, opts) do
    Logger.warning("#{what(run)} passed again on #{run.sha} in #{repo_key}")
    tell_passed(identifier, run, fix, opts)
    :green
  end

  defp tell_green(nil, _repo_key, _run, _opts), do: :ok

  # A failure's evidence is read before its fix ticket is filed or added to, which takes a while: a
  # pass delivered meanwhile finds no red fix to turn green. So every pass is kept, the newest per
  # workflow, and a failure recorded red after a pass that is proven later (`caught_up?/2`) turns
  # green at once, as if the pass came after it. The recording and the pass's check hold the same
  # lock, so exactly one of them sees the other.
  defp see_pass(repo_key, %{workflow: workflow} = run, opts) do
    keep = fn passes ->
      passes = passes || %{}
      if caught_up?(Map.get(passes, workflow), run), do: passes, else: Map.put(passes, workflow, Map.take(run, @pass_fields))
    end

    with {:error, reason} <- store(opts).update_github_updates(passes_key(repo_key), keep),
         do: Logger.warning("Could not record the pass of #{workflow} on #{@branch} in #{repo_key}: #{inspect(reason)}")
  end

  # Records `fix`, the workflow's failure, red; and turns it green at once when a pass seen before
  # it is later. Returns what `tell_green/4` tells and the pass that turned it, or nil.
  defp record_red(repo_key, %{workflow: workflow}, fix, opts) do
    locked(repo_key, workflow, fn ->
      remember(repo_key, workflow, fix, opts)

      with %{^workflow => pass} <- store(opts).get_github_updates(passes_key(repo_key)),
           true <- caught_up?(pass, fix),
           do: {turn_green(repo_key, pass, fix, opts), pass},
           else: (_no_later_pass -> nil)
    end)
  end

  defp tell_caught_up(nil, _repo_key, _opts), do: :ok
  defp tell_caught_up({turned, pass}, repo_key, opts), do: tell_green(turned, repo_key, pass, opts)

  # Whether `pass` is proven later than `failure`: a later attempt of the same commit's run, or a
  # later run. Unlike `later?/2`, nothing unknown counts, since a pass kept from long ago must never
  # turn a new failure green.
  defp caught_up?(%{sha: sha, attempt: attempt}, %{sha: sha, attempt: failed}) when is_integer(attempt) and is_integer(failed), do: attempt > failed
  defp caught_up?(%{sha: sha}, %{sha: sha}), do: false
  defp caught_up?(%{number: number}, %{number: failed}) when is_integer(number) and is_integer(failed), do: number > failed
  defp caught_up?(_pass, _failure), do: false

  defp locked(repo_key, workflow, fun), do: :global.trans({{__MODULE__, repo_key, workflow}, self()}, fun)

  # A pass of the commit that failed is a rerun when its attempt is later than the failed one's (or
  # either is unknown); an older run says nothing about the workflow now. A run whose number is
  # unknown is taken as later: it was found after the failure.
  defp later?(%{sha: sha} = run, %{sha: sha} = fix), do: later_attempt?(Map.get(run, :attempt), Map.get(fix, :attempt))
  defp later?(%{number: number}, %{number: failed}) when is_integer(number) and is_integer(failed), do: number > failed
  defp later?(_run, _fix), do: true

  defp later_attempt?(attempt, failed) when is_integer(attempt) and is_integer(failed), do: attempt > failed
  defp later_attempt?(_attempt, _failed), do: true

  defp tell_passed(identifier, run, fix, opts) do
    with true <- open?(identifier, opts),
         note(identifier, run, :passed, passed_comment(run, fix), opts),
         {:error, reason} <- fixer(opts).attach(identifier, passed_comment(run, fix), opts) do
      Logger.warning("Could not tell #{identifier} that #{String.downcase(what(run))} passed again: #{inspect(reason)}")
    end

    :ok
  end

  # The open fix ticket of a flaky failure: the rerun's comment, a title naming the flaky tests, and
  # the end of the queue, where a new ticket goes. Each step that fails is logged; the others go on.
  defp tell_flaky(identifier, run, fix, opts) do
    if open?(identifier, opts) do
      note(identifier, run, :passed, flaky_comment(run, fix), opts)

      with {:error, reason} <- fixer(opts).attach(identifier, flaky_comment(run, fix), opts),
           do: Logger.warning("Could not tell #{identifier} that #{String.downcase(what(run))} is flaky: #{inspect(reason)}")

      with {:error, reason} <- fixer(opts).retitle(identifier, flaky_title(run, fix), opts),
           do: Logger.warning("Could not retitle the flaky fix ticket #{identifier}: #{inspect(reason)}")

      move(identifier, :end, opts)
    end

    :ok
  end

  defp open?(identifier, opts) do
    case read(identifier, opts) do
      {:ok, %{state: state}} -> not terminal?(state, opts)
      _unreadable -> false
    end
  end

  @doc """
  Brings `repo_key`'s red workflows in line with their fix tickets on a poll of the repo's `issues`
  (its active tickets). For `release`, a build `SymphonyElixir.ReleaseBuild` keeps as published, of
  the commit that failed or of the newest merge to `main`, that is not older than the failure turns
  it green as `passed/2` does, in case its delivery was missed. Otherwise a fix ticket among
  `issues` is open, and one not among them is read from its record: a terminal one turns its
  workflow green (its fix merged, or a person closed it; a later failure files a new one). A read
  that fails changes nothing. `opts`: those of `failed/2`.
  """
  @spec reconcile([map()], String.t() | nil, keyword()) :: :ok
  def reconcile(issues, repo_key, opts \\ []) do
    if is_list(issues) and is_binary(repo_key) do
      for {workflow, %{red: true} = fix} <- fixes(repo_key, opts),
          do: reconcile_red(issues, repo_key, workflow, fix, opts)
    end

    :ok
  end

  defp reconcile_red(issues, repo_key, workflow, fix, opts) do
    case passed_build(repo_key, workflow, fix, opts) do
      nil ->
        reconcile_ticket(issues, repo_key, workflow, fix, opts)

      build ->
        build = Map.put(build, :workflow, workflow)
        turned = still(repo_key, workflow, fix, opts, fn -> turn_green(repo_key, build, fix, opts) end)
        tell_green(turned, repo_key, build, opts)
    end
  end

  # Runs `write` under the workflow's lock only while its fix is still `fix`, the one read before the
  # lock: a failure recorded meanwhile is never overwritten by the older fix. nil otherwise.
  defp still(repo_key, workflow, fix, opts, write) do
    locked(repo_key, workflow, fn -> if fix(repo_key, workflow, opts) == fix, do: write.() end)
  end

  # The published build, kept by `ReleaseBuild`, that passed the release gate since it failed: a
  # rerun of the failed commit's run, or the newest merge's build. Stored state only, no GitHub read.
  # Another workflow's passes come only from its deliveries.
  defp passed_build(repo_key, workflow, fix, opts) do
    if workflow == ReleaseBuild.workflow() do
      failed_commit = if is_binary(Map.get(fix, :sha)), do: ReleaseBuild.get(fix.sha, opts)

      Enum.find([failed_commit, ReleaseBuild.latest(opts)], fn build ->
        match?(%{state: :built}, build) and repo_key(Map.get(build, :repo), opts) == repo_key and later?(build, fix)
      end)
    end
  end

  defp reconcile_ticket(issues, repo_key, workflow, %{identifier: identifier} = fix, opts) do
    with false <- Enum.any?(issues, &match?(%{identifier: ^identifier}, &1)),
         {:ok, %{state: state}} <- read(identifier, opts),
         true <- terminal?(state, opts),
         :ok <- still(repo_key, workflow, fix, opts, fn -> turn_terminal(repo_key, workflow, fix, opts) end) do
      Logger.warning("The fix ticket #{identifier} of #{workflow} on #{@branch} is #{state}; #{workflow} is no longer red in #{repo_key}")
    end
  end

  defp turn_terminal(repo_key, workflow, fix, opts), do: remember(repo_key, workflow, %{fix | red: false}, opts)

  @doc """
  Once: the release gate's fix ticket a repo kept under the store's older key
  (`{:release_gate_fix, repo_key}`) becomes the `release` workflow's entry under
  `{:main_workflow_fixes, repo_key}`, red or not as it was, so a fix ticket open at the upgrade keeps
  its update-hold exemption and the gate's next failure adds to it. A repo whose `release` entry
  exists already keeps it. The older key is removed. Run at startup; a marker keeps it from running
  again, set only once the configured repos were read. Returns how many tickets carried over.
  `opts`: `:run_store`, `:repos`.
  """
  @spec carry_over(keyword()) :: non_neg_integer()
  def carry_over(opts \\ []) do
    with nil <- RunStore.get_marker(@carry_over_marker),
         {:ok, repos} <- Keyword.get_lazy(opts, :repos, &Config.repos/0) do
      carried = Enum.count(for(%{name: repo_key} when is_binary(repo_key) <- repos, do: carry_over_repo(repo_key, opts)), & &1)
      _ = RunStore.put_marker(@carry_over_marker, DateTime.utc_now())
      Logger.info("Carried #{carried} release gate fix ticket(s) over to the release workflow's entry")
      carried
    else
      _done_unreadable_or_no_repos -> 0
    end
  end

  defp carry_over_repo(repo_key, opts) do
    case store(opts).get_github_updates({@gate_key, repo_key}) do
      %{identifier: identifier} = fix when is_binary(identifier) ->
        workflow = ReleaseBuild.workflow()
        :ok = store(opts).update_github_updates(key(repo_key), &Map.put_new(&1 || %{}, workflow, fix))
        :ok = store(opts).delete_github_updates({@gate_key, repo_key})
        true

      _none ->
        false
    end
  end

  @doc """
  A row for each workflow red on `main` of a configured repo, for the state payload's
  `red_workflows`: its `repo_key`, `workflow`, the commit (`sha`), `job` and `step` that failed, and
  its `fix_ticket`. A row leaves once the workflow is green. Reads only the run store. `opts`:
  `:run_store`, `:repos`.
  """
  @spec red_workflows(keyword()) :: [map()]
  def red_workflows(opts \\ []) do
    case Keyword.get_lazy(opts, :repos, &Config.repos/0) do
      {:ok, repos} ->
        for %{name: repo_key} when is_binary(repo_key) <- repos,
            {workflow, %{red: true} = fix} <- fixes(repo_key, opts) do
          %{
            repo_key: repo_key,
            workflow: workflow,
            sha: Map.get(fix, :sha),
            job: Map.get(fix, :job),
            step: Map.get(fix, :step),
            fix_ticket: fix.identifier
          }
        end

      _no_repos ->
        []
    end
  end

  # The repo's fix tickets, one per workflow, sorted by workflow.
  defp fixes(repo_key, opts) do
    case store(opts).get_github_updates(key(repo_key)) do
      %{} = fixes -> fixes |> Enum.filter(&fix_entry?/1) |> Enum.sort()
      _none -> []
    end
  end

  defp fix_entry?({workflow, %{identifier: identifier}}), do: is_binary(workflow) and is_binary(identifier)
  defp fix_entry?(_entry), do: false

  defp fix(repo_key, workflow, opts) do
    case List.keyfind(fixes(repo_key, opts), workflow, 0) do
      {^workflow, fix} -> fix
      nil -> nil
    end
  end

  # The configured repo whose GitHub repository is `repo` (`owner/name`, from the delivery's
  # `repository.full_name`), or nil.
  defp repo_key(repo, opts) when is_binary(repo) do
    with {:ok, repos} <- Keyword.get_lazy(opts, :repos, &Config.repos/0),
         %{name: name} <- Enum.find(repos, &Repo.same?(RepoStatus.github_repo(&1), repo)) do
      name
    else
      _none -> nil
    end
  end

  defp repo_key(_repo, _opts), do: nil

  defp file(scope, run, opts) do
    evidence = evidence(scope, run, opts)
    description = description(run, evidence)
    attrs = %{scope: scope, repo_key: scope, component: @component, title: title(run), description: description}
    attrs = Map.put(attrs, :place, place_ahead(scope, nil, opts))

    case fixer(opts).create(attrs, Keyword.put(opts, :priority, @urgent)) do
      {:ok, %{identifier: identifier}} when is_binary(identifier) ->
        note_filed(scope, evidence, identifier, opts)
        caught_up = record_red(scope, run, red(identifier, run, evidence), opts)
        Logger.warning("#{what(run)} failed on #{run.sha} (#{place(run)}); filed #{identifier} to fix it, ahead of its repository's tickets")
        tell_caught_up(caught_up, scope, opts)
        {:filed, identifier}

      {:error, reason} ->
        Logger.warning("Could not file the fix ticket for #{String.downcase(what(run))} that failed on #{run.sha}: #{inspect(reason)}")
        {:error, reason}

      other ->
        Logger.warning("Could not file the fix ticket for #{String.downcase(what(run))} that failed on #{run.sha}: #{inspect(other)}")
        {:error, :fix_ticket_not_filed}
    end
  end

  # The fix ticket owns the tests that failed (`SymphonyElixir.FailingTests`): a CI Fix run for one is told of it.
  defp note_filed(repo_key, evidence, identifier, opts), do: FailingTests.filed(repo_key, evidence.failed_tests, identifier, test_opts(opts))

  defp test_opts(opts), do: Keyword.take(opts, [:run_store, :terminal_states])

  # What a run did, on the fix ticket's own history; nothing when its record cannot be read.
  defp note(identifier, run, outcome, text, opts) do
    with {:ok, issue} <- read(identifier, opts), do: RunNote.record(issue, run, outcome, text)
  end

  defp attach(scope, %{identifier: identifier} = fix, run, opts) do
    evidence = evidence(scope, run, opts)
    note(identifier, run, :failed, failed_again(run, evidence), opts)

    case fixer(opts).attach(identifier, comment(run, evidence), opts) do
      :ok ->
        note_filed(scope, evidence, identifier, opts)
        caught_up = record_red(scope, run, red(identifier, run, evidence), opts)
        Logger.warning("#{what(run)} failed again on #{run.sha} (#{place(run)}); added it to #{identifier}")

        if Map.get(fix, :flaky) do
          unflake(identifier, run, opts)
          move(identifier, place_ahead(scope, identifier, opts), opts)
        end

        tell_caught_up(caught_up, scope, opts)
        {:attached, identifier}

      {:error, reason} ->
        Logger.warning("Could not add #{String.downcase(what(run))} that failed on #{run.sha} to #{identifier}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # Right before the first queued ticket of `repo_key` but the fix ticket itself, among the ones that are no
  # ticket's sub-tickets; at the end of the queue when there is none, or the records can't be read.
  defp place_ahead(repo_key, fix_identifier, opts) do
    records = with {:error, _unread} <- Keyword.get(opts, :run_store, RunStore).list_all_ticket_states(), do: []

    records
    |> Enum.map(&TicketState.normalize/1)
    |> Enum.filter(&(&1.repo_key == repo_key and is_binary(&1.sort_key) and Queue.scope(&1) == nil and &1.issue_identifier != fix_identifier))
    |> Enum.min_by(& &1.sort_key, fn -> nil end)
    |> case do
      nil -> :end
      first -> {:before, first.issue_id}
    end
  end

  # A flaky fix ticket goes to the end of the queue, and one that is red again ahead of its repository's
  # tickets, as the Director's move puts it there.
  defp move(identifier, target, opts) do
    case Keyword.get(opts, :move, &DirectorQueue.move(&1, &2, [])).(identifier, target) do
      {:ok, _moved} -> :ok
      {:error, reason} -> Logger.warning("Could not move the fix ticket #{identifier} in the queue (#{inspect(target)}): #{inspect(reason)}")
    end
  end

  # The fix ticket still open by its record, or nil: a terminal one, one with no record (Linear removed
  # it, or it was never observed), and one that cannot be read now are all forgotten or left out, so a
  # new failure files a new ticket rather than writing on a closed one.
  defp open_ticket(repo_key, workflow, opts) do
    with %{identifier: identifier} = fix <- fix(repo_key, workflow, opts),
         {:ok, %{state: state}} <- read(identifier, opts),
         false <- terminal?(state, opts) do
      fix
    else
      _none_terminal_or_unreadable -> nil
    end
  end

  defp red(identifier, run, evidence) do
    %{
      identifier: identifier,
      sha: run.sha,
      job: job(run),
      job_id: Map.get(evidence_of_run(run, evidence.jobs) || List.first(evidence.jobs) || %{}, :job_id),
      step: step(run),
      run_id: integer_or_string(Map.get(run, :run_id)),
      number: integer(Map.get(run, :number)),
      attempt: integer(Map.get(run, :attempt)),
      tests: test_names(evidence),
      red: true
    }
  end

  defp test_names(evidence), do: Enum.map(evidence.failed_tests, & &1.name)

  defp integer(value) when is_integer(value), do: value
  defp integer(_value), do: nil

  defp integer_or_string(value) when is_binary(value), do: value
  defp integer_or_string(_value), do: nil

  defp remember(repo_key, workflow, fix, opts) do
    case store(opts).update_github_updates(key(repo_key), &Map.put(&1 || %{}, workflow, fix)) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("Could not record the fix ticket #{fix.identifier} of #{workflow}: #{inspect(reason)}")
    end

    :ok
  end

  defp key(repo_key), do: {@key, repo_key}
  defp passes_key(repo_key), do: {@passes_key, repo_key}

  defp terminal?(state, opts) when is_binary(state) do
    normalized = normalize(state)
    opts |> Keyword.get_lazy(:terminal_states, fn -> Config.settings!().tracker.terminal_states end) |> Enum.any?(&(normalize(&1) == normalized))
  end

  defp terminal?(_state, _opts), do: true

  defp normalize(state), do: state |> String.trim() |> String.downcase()

  # What GitHub says about the failure beyond the job and the step: each job that caused it, with
  # its failed tests or the end of its failed step's own log (`FailedJobs`), and the commit's
  # subject, files and pull request. The ticket is filed with what is known, and says which jobs or log
  # GitHub did not give and why (`unlisted`, a job's `unread`), and the
  # failed jobs it does not quote (`left_out`); a commit GitHub did not give is not in it.
  defp evidence(repo_key, run, opts) do
    repo_key |> failed_jobs(run, opts) |> Map.put(:commit, commit(run, opts))
  end

  defp failed_jobs(repo_key, %{repo: repo} = run, opts) do
    read_opts = [manifest: fn -> manifest(repo_key, run.sha, opts) end] ++ gh_runner(opts)

    case Map.get(run, :jobs) || attempt_jobs(run, opts) do
      jobs when is_list(jobs) -> quoted_jobs(repo, jobs, read_opts)
      {:ok, jobs} -> quoted_jobs(repo, jobs, read_opts)
      {:error, :no_run} -> %{jobs: [], left_out: [], unlisted: nil, failed_tests: []}
      {:error, reason} -> %{jobs: [], left_out: [], unlisted: CiRefusal.sentence(reason), failed_tests: []}
    end
  end

  defp quoted_jobs(repo, jobs, read_opts) do
    evidence = FailedJobs.read(repo, jobs, read_opts)
    %{jobs: evidence, left_out: FailedJobs.left_out(jobs, evidence), unlisted: nil, failed_tests: failed_tests(repo, evidence, Keyword.take(read_opts, [:gh_runner]))}
  end

  # The tests that failed, by the names a pull request's own failure gives them (`SymphonyElixir.GitHub.FailedTests`).
  defp failed_tests(repo, evidence, opts) do
    {:ok, parts} = CiLog.parse_repo(repo)
    for job <- evidence, test <- job_tests(job, parts, opts), uniq: true, do: Map.put(test, :job, job.job)
  end

  defp job_tests(%{tests: [_ | _] = tests}, _repo, _opts), do: FailedTests.names(tests)
  defp job_tests(job, repo, opts), do: job |> CiLog.read_annotations(repo, opts) |> FailedTests.list("")

  # The repository's manifest at the commit that failed, else at its base branch, from Symphony's
  # clone of it; nil when neither can be read. Read only for a failed XCUITest test.
  defp manifest(repo_key, sha, opts) do
    Keyword.get(opts, :manifest, &read_manifest/2).(repo_key, sha)
  end

  defp manifest_at(clone, commit) do
    case RepoManifest.read(clone, commit) do
      {:ok, manifest} -> manifest
      {:error, _reason} -> nil
    end
  end

  defp read_manifest(repo_key, sha) do
    case RepoClone.path(repo_key) do
      {:ok, clone} ->
        Enum.find_value([sha, "origin/" <> Config.base_branch(repo_key)], &manifest_at(clone, &1))

      {:error, _no_clone} ->
        nil
    end
  end

  defp attempt_jobs(%{repo: repo, run_id: run_id} = run, opts) when is_binary(repo) and is_binary(run_id),
    do: PullRequest.attempt_jobs(repo, run_id, integer(Map.get(run, :attempt)), gh_runner(opts))

  defp attempt_jobs(_run, _opts), do: {:error, :no_run}

  defp commit(%{sha: sha, repo: repo}, opts) do
    args = ["api", "repos/#{repo}/commits/#{sha}", "--jq", "{message: .commit.message, url: .html_url, files: [.files[].filename]}"]

    with {:ok, output} <- PullRequest.run_gh(args, gh_runner(opts)),
         {:ok, %{"message" => message} = commit} when is_binary(message) <- Jason.decode(output) do
      %{
        subject: message |> String.split("\n", parts: 2) |> List.first() |> String.trim(),
        url: commit["url"],
        files: for(file <- List.wrap(commit["files"]), is_binary(file), do: file),
        pull_request: pull_request(repo, sha, opts)
      }
    else
      _unreadable -> nil
    end
  end

  # The pull request the commit came from, as GitHub links them, or nil.
  defp pull_request(repo, sha, opts) do
    args = ["api", "repos/#{repo}/commits/#{sha}/pulls", "--jq", "[.[] | {number, url: .html_url}]"]

    with {:ok, output} <- PullRequest.run_gh(args, gh_runner(opts)),
         {:ok, [%{"number" => number, "url" => url} | _rest]} when is_integer(number) <- Jason.decode(output) do
      %{number: number, url: url}
    else
      _none -> nil
    end
  end

  # -- The words -----------------------------------------------------------------------------------

  defp release?(%{workflow: workflow}), do: workflow == ReleaseBuild.workflow()

  defp what(run), do: if(release?(run), do: "The release gate", else: "The workflow #{run.workflow}")

  defp title(run) do
    if release?(run),
      do: "Release gate failed on main: #{place(run)} (#{build_name(run)} not published)",
      else: "#{run.workflow} failed on main: #{place(run)}"
  end

  defp description(run, evidence) do
    Enum.join(
      [
        intro(run),
        "## What failed\n\n" <> what_failed(run, evidence),
        tests_section(evidence.jobs),
        reproduce_section(evidence.jobs),
        log_sections(evidence.jobs),
        files_section(evidence.commit),
        goal(run),
        "## Acceptance\n\n" <> acceptance(run),
        "## Where to look\n\n" <> where_to_look(run)
      ]
      |> Enum.reject(&is_nil/1),
      "\n\n"
    )
  end

  defp intro(run) do
    if release?(run) do
      "Symphony filed this from GitHub's `workflow_run` delivery. The release gate failed on `main`, so the " <>
        "#{build_name(run)} was not published and the app stays on its current version until a merge passes the gate."
    else
      "Symphony filed this from GitHub's `workflow_run` delivery. The workflow `#{run.workflow}` failed on `main`#{trigger_words(run)}. " <>
        "This ticket goes ahead of this repository's other tickets; the ones that work keep running."
    end
  end

  defp trigger_words(%{trigger: "push"}), do: ", on a merge"
  defp trigger_words(%{trigger: "schedule"}), do: ", in a scheduled run (the commit is `main`'s head when it ran, not necessarily the cause)"
  defp trigger_words(%{trigger: trigger}) when is_binary(trigger), do: ", in a run started by `#{trigger}`"
  defp trigger_words(_run), do: ""

  defp goal(run) do
    if release?(run),
      do: "## Goal\n\nWhat made the release gate fail is fixed, so it no longer stops a release.",
      else: "## Goal\n\nWhat made the workflow `#{run.workflow}` fail is fixed."
  end

  @never_loosened "* The fix repairs what broke, or the check when the check is wrong for a reason the pull request states. The step is " <>
                    "never skipped, loosened or removed to get it green. A check that fails at random is a defect in the check: fix it there."

  # Only what the work itself makes true. Whether CI passes, on the pull request or on `main`, is
  # Symphony's to watch, and a ticket that asked for it would plan for what no run of it can prove.
  defp acceptance(run), do: "* What made #{run |> step_words() |> String.replace_prefix("The ", "the ")} fail is fixed at its cause.\n" <> @never_loosened

  # The macOS end-to-end test failed, in a release or run by hand.
  defp macos_e2e?(run), do: ReleaseBuild.macos_e2e_failure?(run) or run.workflow == "macos-e2e"

  defp where_to_look(run) do
    cond do
      macos_e2e?(run) -> macos_e2e_to_look_at()
      release?(run) -> gate_to_look_at()
      true -> "* The workflow is #{workflow_file(run)}. The failed step's `run:` line is the command that reproduces it.\n" <> not_this_commit()
    end
  end

  defp macos_e2e_to_look_at do
    "* The test is `.github/workflows/macos-e2e.yml` and `scripts/ci/macos-e2e.sh`. Its run keeps the logs of Symphony, the host agent and " <>
      "the run in the artifact `macos-e2e-logs`.\n" <>
      "* It installs a host agent as root on a Mac, so it cannot run inside an agent's sandbox, and it runs only in a release and by hand: no pull request shows it.\n" <>
      not_this_commit()
  end

  defp gate_to_look_at do
    "* The gate's steps are the job `#{ReleaseBuild.gate_job()}` in `.github/workflows/release-checks.yml`. The failed step's `run:` line is the command that reproduces it.\n" <>
      "* A step that drives the app's window cannot run inside an agent's sandbox. Run everything else before pushing. While the gate is red on `main`, every pull request's `macos-ci` check runs the whole gate.\n" <>
      not_this_commit()
  end

  defp workflow_file(%{path: path}) when is_binary(path), do: "`#{path}`"
  defp workflow_file(run), do: "the file under `.github/workflows/` whose `name:` is `#{run.workflow}`"

  defp not_this_commit,
    do: "* When the commit above did not cause it (the failure is in something it did not touch), say so in the pull request, with the evidence."

  defp comment(run, evidence), do: [failed_again(run, evidence), log_sections(evidence.jobs)] |> Enum.reject(&is_nil/1) |> Enum.join("\n\n")

  defp failed_again(run, evidence) do
    first =
      if release?(run),
        do: "The release gate failed again on `main`, on a later merge. The #{build_name(run)} was not published either.",
        else: "The workflow `#{run.workflow}` failed again on `main`."

    Enum.join([first, what_failed(run, evidence), tests_section(evidence.jobs)] |> Enum.reject(&is_nil/1), "\n\n")
  end

  defp passed_comment(run, fix) do
    failed_on = if is_binary(Map.get(fix, :sha)), do: " on `#{short(fix.sha)}`", else: ""

    passed_where =
      if release?(run),
        do: "The release gate passed again on `main` with the #{build_name(run)} (commit `#{short(run.sha)}`)",
        else: "The workflow `#{run.workflow}` passed again on `main` (commit `#{short(run.sha)}`)"

    Enum.join(
      [
        "#{passed_where}, and this ticket's fix is not merged. #{failed_words(run, fix)} failed#{failed_on} and passed here with no change made for it.",
        "This ticket still asks for the fix. A check that fails at random is a defect in the check: find why it fails only " <>
          "some of the time and fix it at that cause, so it passes on every run. If it really was fixed by another " <>
          "merge, say which in the pull request, with the evidence."
      ],
      "\n\n"
    )
  end

  defp flaky_comment(run, fix) do
    what = if release?(run), do: "The release gate", else: "The workflow `#{run.workflow}`"
    rerun = run_link(run) || "the same run"
    flaky = flaky_words(run, fix)

    Enum.join(
      [
        "#{what} passed when the run that failed was run again on the same commit `#{short(run.sha)}`, with no change made for it: " <>
          "#{rerun}. #{flaky} failed and then passed: it is flaky.#{failed_log_call(fix)}",
        "This ticket stays open: a check that fails at random is a defect in the check. Find why it fails only some of the time and " <>
          "fix it at that cause, so it passes on every run; never skip, loosen or retry it to hide it. Its title now names what is " <>
          "flaky, and it moved to the end of the queue, where a new ticket goes. If it fails again, the failure is added here and " <>
          "the ticket goes ahead of this repository's other tickets again."
      ],
      "\n\n"
    )
  end

  defp failed_log_call(%{job_id: id, attempt: attempt}) when is_binary(id) and is_integer(attempt),
    do: " Why it failed is in the log of attempt #{attempt}, not the rerun's: read it with #{ci_log_tool()}, `job_id` #{id}."

  defp failed_log_call(_fix), do: ""

  defp flaky_title(run, fix) do
    case fix |> Map.get(:tests, []) |> List.wrap() |> Enum.map(&FailedJobs.test_name/1) do
      [] -> "Flaky in CI: #{flaky_place(run, fix)}"
      names -> "Flaky in CI: " <> Enum.join(Enum.take(names, @max_title_tests), "; ") <> more_words(length(names) - @max_title_tests)
    end
  end

  defp flaky_place(run, fix) do
    where = if release?(run), do: "the release gate", else: run.workflow

    case {Map.get(fix, :step), Map.get(fix, :job) || default_job(run)} do
      {step, _job} when is_binary(step) -> "#{step} (#{where})"
      {nil, job} when is_binary(job) -> "the job “#{job}” (#{where})"
      {nil, nil} -> where
    end
  end

  defp flaky_words(run, fix) do
    case Map.get(fix, :tests, []) do
      [_ | _] = tests -> Enum.map_join(tests, ", ", &"`#{&1}`")
      _none -> failed_words(run, fix)
    end
  end

  defp more_words(more) when more > 0, do: " and #{more} more"
  defp more_words(_more), do: ""

  # The step, job or run a kept fix ticket names as failed.
  defp failed_words(run, fix) do
    case {Map.get(fix, :step), Map.get(fix, :job) || default_job(run)} do
      {step, _job} when is_binary(step) -> "The step “#{step}”"
      {nil, job} when is_binary(job) -> "The job “#{job}”"
      {nil, nil} -> "The run"
    end
  end

  defp what_failed(run, evidence) do
    jobs = evidence.jobs
    first = evidence_of_run(run, jobs)

    [
      "* Run: #{run_link(run) || "not known"}",
      "* Commit: `#{short(run.sha)}`#{commit_words(evidence.commit)}",
      if(not release?(run), do: "* Workflow: `#{run.workflow}`"),
      "* #{job_place(run)}#{log_link(first)}",
      Enum.map_join(jobs -- [first], "\n", &"* Also failed: #{evidence_place(&1)}#{log_link(&1)}"),
      left_out(evidence),
      first_error(jobs),
      log_calls(run, jobs),
      if(evidence.unlisted, do: "* GitHub did not give the run's jobs, so the failed step and its log are not here. #{evidence.unlisted}"),
      Enum.map_join(for(%{unread: why} = job when is_binary(why) <- jobs, do: job), "\n", &unread_log/1)
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.join("\n")
  end

  defp left_out(%{left_out: []}), do: nil

  defp left_out(%{jobs: jobs, left_out: left_out}) do
    named = Enum.map_join(left_out, ", ", &"job “#{&1.name}” (`job_id` #{&1.id})")

    "* #{length(jobs) + length(left_out)} jobs failed in all. This ticket quotes #{length(jobs)} of them, not #{named}. " <>
      "#{ci_log_tool()} reads each by its `job_id`."
  end

  # The evidence of the job the run's failure names.
  defp evidence_of_run(run, jobs), do: Enum.find(jobs, &(&1.job == job(run)))

  # A ticket's text is stored once, for people and for a run of any harness, and is given to an agent as
  # it is: it names the tool for no harness.
  defp ci_log_tool, do: "Symphony's `#{ToolNames.call_name(nil, "github_ci_log")}` tool"

  # How a run reads the same logs whole: a job id is the failed attempt's own, whatever ran after it.
  defp log_calls(run, jobs) do
    case for(%{job_id: id, unread: nil} = job when is_binary(id) <- jobs, do: "`job_id` #{id} (#{evidence_place(job)})") do
      [] -> nil
      calls -> "* Read the whole log with #{ci_log_tool()}: #{Enum.join(calls, ", ")}. #{attempt_words(run)}"
    end
  end

  # A log GitHub did not give is named with why, so a failure is never missing from the ticket without a word.
  defp unread_log(job) do
    "* The log of #{evidence_place(job)} could not be read, so what it says is not here " <>
      "(#{ci_log_tool()} tries again with `job_id` #{job.job_id}). #{job.unread}"
  end

  defp attempt_words(%{run_id: run_id, attempt: attempt}) when is_integer(attempt), do: "The failure is attempt #{attempt} of run #{run_id}."
  defp attempt_words(%{run_id: run_id}), do: "The failure is in run #{run_id}."

  # The first error line of the first job whose log names no failed test.
  defp first_error(jobs) do
    case Enum.find_value(jobs, &(&1.tests == [] && &1.error)) do
      error when is_binary(error) -> "* First error: `#{String.replace(error, "`", "'")}`"
      _none -> nil
    end
  end

  defp run_link(%{url: url, attempt: attempt}) when is_binary(url) and is_integer(attempt), do: "#{url} ([attempt #{attempt}](#{url}/attempts/#{attempt}))"
  defp run_link(%{url: url}) when is_binary(url), do: url
  defp run_link(_run), do: nil

  defp log_link(%{step_url: url}) when is_binary(url), do: " ([log](#{url}))"
  defp log_link(_evidence), do: ""

  defp evidence_place(%{job: job, step: %{name: step}}) when is_binary(step), do: "job “#{job}”, step “#{step}”"
  defp evidence_place(%{job: job}), do: "job “#{job}”"

  defp commit_words(%{subject: subject} = commit), do: " #{subject}#{commit_link(commit)}#{pull_request_words(commit)}"
  defp commit_words(nil), do: ""

  defp commit_link(%{url: url}) when is_binary(url), do: " ([commit](#{url}))"
  defp commit_link(_commit), do: ""

  defp pull_request_words(%{pull_request: %{number: number, url: url}}), do: ", from pull request [##{number}](#{url})"
  defp pull_request_words(_commit), do: ""

  defp tests_section(jobs) do
    case for(%{tests: [_ | _]} = job <- jobs, do: job_tests_part(job)) do
      [] -> nil
      parts -> "## The failed tests\n\n" <> Enum.join(parts, "\n\n")
    end
  end

  defp job_tests_part(job) do
    shown = Enum.take(job.tests, @max_tests)

    tests =
      Enum.map_join(shown, "\n\n", fn test ->
        at = if is_binary(test.location), do: " at `#{test.location}`", else: ""
        lines = if test.lines == [], do: "", else: "\n\n" <> fenced(test.lines, "  ")
        "* `#{String.replace(test.test, "`", "'")}`#{at}#{lines}"
      end)

    "Job#{job |> evidence_place() |> String.trim_leading("job")}#{log_link(job)}#{totals(job.counts)}.#{unplaced(job)}\n\n" <>
      tests <> if(length(job.tests) > @max_tests, do: "\n* and #{length(job.tests) - @max_tests} more", else: "")
  end

  defp totals(%{passed: passed, failed: failed, skipped: skipped}) do
    ": #{passed + failed + skipped} tests, #{failed} failed" <> if(skipped > 0, do: ", #{skipped} skipped", else: "")
  end

  defp totals(_counts), do: ""

  defp unplaced(%{isolated: false}), do: " GitHub's log did not place the failed step's lines, so these are read from the job's lines up to its first error."
  defp unplaced(_job), do: ""

  defp reproduce_section(jobs) do
    commands = for %{reproduce: commands} <- jobs, command <- commands, uniq: true, do: command
    notes = for %{unreproducible: notes} <- jobs, note <- notes, uniq: true, do: "* #{note}"

    case {commands, notes} do
      {[], []} ->
        nil

      _some ->
        [
          "## Reproduce locally",
          commands != [] && "Each failed test alone. One that passes at once may fail only some of the time: run it again a few times.",
          commands != [] && fenced(commands, "", "sh"),
          notes != [] && Enum.join(notes, "\n")
        ]
        |> Enum.filter(&is_binary/1)
        |> Enum.join("\n\n")
    end
  end

  defp log_sections(jobs) do
    case for(%{tests: [], excerpt: excerpt} = job when is_binary(excerpt) and excerpt != "" <- jobs, do: job) do
      [] -> nil
      [job] -> "## The failed step's log\n\n" <> excerpt_block(job)
      shown -> Enum.map_join(shown, "\n\n", &"## The failed step's log: #{evidence_place(&1)}\n\n#{excerpt_block(&1)}")
    end
  end

  defp excerpt_block(job) do
    lines = String.split(job.excerpt, "\n")
    unplaced = if job.isolated, do: nil, else: String.trim_leading(unplaced(job))
    cut = if job.total_lines, do: "The last #{length(lines)} of its #{job.total_lines} lines."

    [unplaced, cut, fenced(lines, "")] |> Enum.reject(&is_nil/1) |> Enum.join("\n\n")
  end

  defp fenced(lines, indent, language \\ "text") do
    body = Enum.map_join(lines, "\n", &(indent <> String.replace(&1, "```", "'''")))
    "#{indent}```#{language}\n#{body}\n#{indent}```"
  end

  defp short(sha), do: String.slice(sha, 0, 8)

  defp files_section(%{files: [_file | _rest] = files}) do
    shown = Enum.take(files, @max_files)
    more = length(files) - length(shown)

    "## What the commit changed\n\n" <>
      Enum.map_join(shown, "\n", &"* `#{&1}`") <> if(more > 0, do: "\n* and #{more} more", else: "")
  end

  defp files_section(_commit), do: nil

  defp step(%{failure: %{step: step}}) when is_binary(step), do: step
  defp step(_run), do: nil

  defp job(%{failure: %{job: job}}) when is_binary(job), do: job
  defp job(run), do: default_job(run)

  # The release gate's job is known even when GitHub does not say it; another workflow's is not.
  defp default_job(run), do: if(release?(run), do: ReleaseBuild.gate_job())

  defp place(run) do
    case {step(run), job(run)} do
      {step, _job} when is_binary(step) -> step
      {nil, job} when is_binary(job) -> "the job “#{job}”"
      {nil, nil} -> "a job GitHub does not name"
    end
  end

  defp job_place(run) do
    case {job(run), step(run)} do
      {nil, _step} -> "GitHub does not say which job"
      {job, nil} -> "Job “#{job}”, GitHub does not say which step"
      {job, step} -> "Job “#{job}”, step “#{step}”"
    end
  end

  defp step_words(run) do
    case {step(run), job(run)} do
      {step, _job} when is_binary(step) -> "The step “#{step}”"
      {nil, job} when is_binary(job) -> "The job `#{job}`"
      {nil, nil} -> "The workflow `#{run.workflow}`"
    end
  end

  defp build_name(%{number: number}) when is_integer(number), do: "v#{BuildInfo.release_version(number)} build"
  defp build_name(_run), do: "release build"

  defp gh_runner(opts), do: Keyword.take(opts, [:gh_runner])

  defp fixer(opts), do: Keyword.get(opts, :fixer, SymphonyElixir.SelfHeal.Fixer)
  defp read(identifier, opts), do: TicketRecord.fetch(identifier, Keyword.take(opts, [:store]))
  defp store(opts), do: Keyword.get(opts, :run_store, RunStore)
end
