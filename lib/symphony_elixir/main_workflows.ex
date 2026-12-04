defmodule SymphonyElixir.MainWorkflows do
  @log_lines 60
  @max_files 40

  @moduledoc """
  Every workflow's runs on `main` of a configured repo: a run that fails there, whatever started it
  (a merge, a schedule), is not a question for a person. Symphony files one Urgent fix ticket for
  it, and adds the next failure of the same workflow to that ticket while it is open.

  Two readers hand it the runs, both from GitHub's `workflow_run` delivery and with no polling of
  their own:

    * `delivered/2` takes a finished run on `main` of any workflow but `release`, of a configured
      repo, that a push, a schedule or a person started (a pull request's run is its own PR's
      business). A failed run (`failure`, `timed_out`) has its jobs read (which job and step
      failed), then `failed/2` files or adds to the fix ticket; a run whose jobs ran no step had no
      machine and files nothing; a cancelled run files nothing. A passed run calls `passed/2`.
    * `SymphonyElixir.ReleaseBuild` reads the `release` workflow, whose builds it also reruns and
      asks about, and calls `failed/2` when the step that failed is in its release gate's job
      (`SymphonyElixir.ReleaseBuild.gate_failure?/1`), and `passed/2` when a build is published.

  The ticket is filed under the configured repo whose GitHub repository sent the delivery (the
  run's `repo`), in that repo's Linear team and project, through Symphony's record
  (`SymphonyElixir.SelfHeal.Fixer`, `SymphonyElixir.TicketCreation.file/2`), in Todo and Urgent.
  When no configured repo is that repository, nothing is filed and a warning names it; the primary
  repo never stands in. The ticket carries what an agent needs to start without asking: the commit
  and what it changed, the workflow, job and step that failed, the first error line and the end of
  the step's log, and what done means.

  One fix ticket is open per repo and workflow at a time. While it is, the workflow's next failure
  adds its evidence to it as a comment instead of filing another; a redelivery of the run and
  attempt already added adds nothing. The open tickets are kept in the run store under
  `{:main_workflow_fixes, repo_key}`, one per workflow, and one is forgotten once its record in
  Symphony (`SymphonyElixir.TicketRecord`) says it is terminal.

  A fix ticket holds nothing back: every other ticket is dispatched as usual. It goes first instead:

    * it is filed at the top of the dispatch queue (`place: :top`), and moved back there when a
      later failure reuses it (`SymphonyElixir.DirectorQueue.move/3`, as `/control/queue/move`
      moves a ticket; a move to where it already is changes nothing);
    * it is created in Symphony's record, in Todo (`SymphonyElixir.TicketCreation.file/2`), and
      Linear holds only a copy, so nothing puts it in Backlog: it is dispatched without a person;
    * no update hold waits on it (`fix_ticket?/3`): `SymphonyElixir.UpdateHold` and
      `SymphonyElixir.InstructionsHold` leave it out, since the build they would wait for cannot
      publish until its own fix lands;
    * a run of its workflow that passes while it is still open (the check passed with no fix
      merged) adds a comment to it saying so and what it still asks for: a check that fails at
      random is a defect in the check. The fix ticket is neither closed nor moved;
    * the workflow is red from its failure until a later run passes or its fix ticket is terminal;
      `red_workflows/1` lists the red ones, each with its fix ticket, for the state payload.

  For the `release` workflow, a pass is also read from the builds `SymphonyElixir.ReleaseBuild`
  keeps (the failed commit's and the newest merge's) by `reconcile/3`, in case the delivery was
  missed. A pull request cannot prove a fix for a check its own workflow skips, so while the
  release gate's last run on `main` failed, the `macos-ci` check runs the whole gate on every pull
  request (`.github/workflows/macos-ci.yml`, the `changes` job).

  Every effect is injectable: `opts[:fixer]`, `opts[:to_top]`
  (`identifier -> {:ok, map} | {:error, term}`), `opts[:run_store]`, `opts[:store]` (the store the
  fix ticket's record is read from, `SymphonyElixir.RunStore`), `opts[:github]` with
  `opts[:gh_runner]`, `opts[:repos]` (`{:ok, repos}`, default `SymphonyElixir.Config.repos/0`),
  `opts[:terminal_states]` and `opts[:supervisor]` (where `delivered/2` runs its read).
  """

  require Logger

  alias SymphonyElixir.{BuildInfo, Config, DirectorQueue, ReleaseBuild, RunStore, TicketRecord}
  alias SymphonyElixir.GitHub.{FailedLog, PullRequest, Repo}
  alias SymphonyElixir.Repo.Status, as: RepoStatus

  @key :main_workflow_fixes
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
  The fix ticket kept per repo and workflow: its identifier, the commit, run, job and step that
  failed, the run's number and attempt, and whether the workflow is red (no run passed since).
  """
  @type fix :: %{
          required(:identifier) => String.t(),
          optional(:sha) => String.t(),
          optional(:job) => String.t() | nil,
          optional(:step) => String.t() | nil,
          optional(:run_id) => String.t() | nil,
          optional(:number) => pos_integer() | nil,
          optional(:attempt) => pos_integer() | nil,
          optional(:red) => boolean()
        }

  @typedoc "Where a failed run failed: the job, and the step when GitHub names one."
  @type failure :: %{job: String.t() | nil, step: String.t() | nil}

  @doc """
  Where a run whose `jobs` (as `SymphonyElixir.GitHub.PullRequest.run_steps/2` reads them) failed:
  the first job with a failed step, and that step; else the first failed job, with no step; else nil.
  """
  @spec failure([map()]) :: failure() | nil
  def failure(jobs) do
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

  defp act(:failed, run, opts), do: read_failure(run, opts)
  defp act(:passed, run, opts), do: passed(run, opts)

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

  # Which job and step failed. A run whose jobs ran no step was cancelled for lack of a machine
  # (GitHub may end it as `failure`): nothing broke. A read that fails files the ticket with the run
  # alone, so a red `main` is never dropped.
  defp read_failure(run, opts) do
    case github(opts).run_steps(run.run_id, gh_opts(run, opts)) do
      {:ok, jobs} ->
        if Enum.any?(jobs, &(&1.steps != [])) do
          failed(Map.put(run, :failure, failure(jobs)), opts)
        else
          Logger.info("The #{run.workflow} run #{run.run_id} on #{@branch} of #{run.repo} ran no step (no machine took it); filed no fix ticket")
          :ignored
        end

      {:error, reason} ->
        Logger.warning("Could not read which step of the #{run.workflow} run #{run.run_id} failed: #{inspect(reason)}")
        failed(Map.put(run, :failure, nil), opts)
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
    if same_run?(fix, run), do: {:attached, identifier}, else: attach(repo_key, identifier, run, opts)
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
  before this run: a comment on it says the workflow passed again and what the ticket still asks
  for. `:green` when the workflow turned green, `:ok` otherwise. `opts`: those of `failed/2`.
  """
  @spec passed(run(), keyword()) :: :green | :ok
  def passed(%{sha: sha, workflow: workflow} = run, opts) when is_binary(sha) and is_binary(workflow) do
    with repo_key when is_binary(repo_key) <- repo_key(Map.get(run, :repo), opts),
         %{red: true} = fix <- fix(repo_key, workflow, opts),
         true <- later?(run, fix) do
      green(repo_key, run, fix, opts)
    else
      _not_red_or_older -> :ok
    end
  end

  def passed(_run, _opts), do: :ok

  defp green(repo_key, %{sha: sha, workflow: workflow} = run, %{identifier: identifier} = fix, opts) do
    remember(repo_key, workflow, %{fix | red: false}, opts)
    Logger.warning("#{what(run)} passed again on #{sha} in #{repo_key}")
    tell_passed(identifier, run, fix, opts)
    :green
  end

  # A pass of the commit that failed is a rerun when its attempt is later than the failed one's (or
  # either is unknown); an older run says nothing about the workflow now. A run whose number is
  # unknown is taken as later: it was found after the failure.
  defp later?(%{sha: sha} = run, %{sha: sha} = fix), do: later_attempt?(Map.get(run, :attempt), Map.get(fix, :attempt))
  defp later?(%{number: number}, %{number: failed}) when is_integer(number) and is_integer(failed), do: number > failed
  defp later?(_run, _fix), do: true

  defp later_attempt?(attempt, failed) when is_integer(attempt) and is_integer(failed), do: attempt > failed
  defp later_attempt?(_attempt, _failed), do: true

  defp tell_passed(identifier, run, fix, opts) do
    with {:ok, %{state: state}} <- read(identifier, opts),
         false <- terminal?(state, opts),
         {:error, reason} <- fixer(opts).attach(identifier, passed_comment(run, fix), opts) do
      Logger.warning("Could not tell #{identifier} that #{String.downcase(what(run))} passed again: #{inspect(reason)}")
    end

    :ok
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
      nil -> reconcile_ticket(issues, repo_key, workflow, fix, opts)
      build -> green(repo_key, Map.put(build, :workflow, workflow), fix, opts)
    end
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
         true <- terminal?(state, opts) do
      remember(repo_key, workflow, %{fix | red: false}, opts)
      Logger.warning("The fix ticket #{identifier} of #{workflow} on #{@branch} is #{state}; #{workflow} is no longer red in #{repo_key}")
    end
  end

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
    evidence = evidence(run, opts)
    description = description(run, evidence)
    attrs = %{scope: scope, repo_key: scope, component: @component, title: title(run), description: description}
    attrs = Map.put(attrs, :place, :top)

    case fixer(opts).create(attrs, Keyword.put(opts, :priority, @urgent)) do
      {:ok, %{identifier: identifier}} when is_binary(identifier) ->
        remember(scope, run.workflow, red(identifier, run), opts)
        Logger.warning("#{what(run)} failed on #{run.sha} (#{place(run)}); filed #{identifier} to fix it, first in the queue")
        {:filed, identifier}

      {:error, reason} ->
        Logger.warning("Could not file the fix ticket for #{String.downcase(what(run))} that failed on #{run.sha}: #{inspect(reason)}")
        {:error, reason}

      other ->
        Logger.warning("Could not file the fix ticket for #{String.downcase(what(run))} that failed on #{run.sha}: #{inspect(other)}")
        {:error, :fix_ticket_not_filed}
    end
  end

  defp attach(scope, identifier, run, opts) do
    case fixer(opts).attach(identifier, comment(run, evidence(run, opts)), opts) do
      :ok ->
        remember(scope, run.workflow, red(identifier, run), opts)
        Logger.warning("#{what(run)} failed again on #{run.sha} (#{place(run)}); added it to #{identifier}")
        to_top(identifier, opts)
        {:attached, identifier}

      {:error, reason} ->
        Logger.warning("Could not add #{String.downcase(what(run))} that failed on #{run.sha} to #{identifier}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  # The reused fix ticket goes back to the top of the queue, as the Director's move puts it there.
  defp to_top(identifier, opts) do
    case Keyword.get(opts, :to_top, &DirectorQueue.move(&1, :top, [])).(identifier) do
      {:ok, _moved} -> :ok
      {:error, reason} -> Logger.warning("Could not move the fix ticket #{identifier} to the top of the queue: #{inspect(reason)}")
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

  defp red(identifier, run) do
    %{
      identifier: identifier,
      sha: run.sha,
      job: job(run),
      step: step(run),
      run_id: integer_or_string(Map.get(run, :run_id)),
      number: integer(Map.get(run, :number)),
      attempt: integer(Map.get(run, :attempt)),
      red: true
    }
  end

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

  defp terminal?(state, opts) when is_binary(state) do
    normalized = normalize(state)
    opts |> Keyword.get_lazy(:terminal_states, fn -> Config.settings!().tracker.terminal_states end) |> Enum.any?(&(normalize(&1) == normalized))
  end

  defp terminal?(_state, _opts), do: true

  defp normalize(state), do: state |> String.trim() |> String.downcase()

  # What GitHub says about the failure beyond the job and the step: the end of the failed step's
  # own log with its first error line (or, when its lines cannot be told apart from the job's, a
  # line saying so and no error line), and the commit's subject and files. Each is left out when it
  # cannot be read: the ticket is filed with what is known.
  defp evidence(run, opts) do
    %{log: log(run, opts), commit: commit(run, opts)}
  end

  defp log(%{run_id: run_id} = run, opts) when is_binary(run_id) do
    case FailedLog.read([run_id], @log_lines, [isolate_steps: true] ++ gh_opts(run, opts)) do
      {:ok, %{excerpt: excerpt, error: error}} -> %{excerpt: excerpt, error: error}
      {:error, _reason} -> nil
    end
  end

  defp log(_run, _opts), do: nil

  defp commit(%{sha: sha, repo: repo}, opts) do
    args = ["api", "repos/#{repo}/commits/#{sha}", "--jq", "{message: .commit.message, url: .html_url, files: [.files[].filename]}"]

    with {:ok, output} <- github(opts).run_gh(args, Keyword.take(opts, [:gh_runner])),
         {:ok, %{"message" => message} = commit} when is_binary(message) <- Jason.decode(output) do
      %{
        subject: message |> String.split("\n", parts: 2) |> List.first() |> String.trim(),
        url: commit["url"],
        files: for(file <- List.wrap(commit["files"]), is_binary(file), do: file)
      }
    else
      _unreadable -> nil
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
        log_section(evidence.log),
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
        "This ticket is first in the queue; other tickets keep running."
    end
  end

  defp trigger_words(%{trigger: "push"}), do: ", on a merge"
  defp trigger_words(%{trigger: "schedule"}), do: ", in a scheduled run (the commit is `main`'s head when it ran, not necessarily the cause)"
  defp trigger_words(%{trigger: trigger}) when is_binary(trigger), do: ", in a run started by `#{trigger}`"
  defp trigger_words(_run), do: ""

  defp goal(run) do
    if release?(run),
      do: "## Goal\n\nThe release gate passes on `main` again and a release is published.",
      else: "## Goal\n\nThe workflow `#{run.workflow}` passes on `main` again."
  end

  @never_loosened "* The fix repairs what broke, or the check when the check is wrong for a reason the pull request states. The step is " <>
                    "never skipped, loosened or removed to get it green. A check that fails at random is a defect in the check: fix it there."

  defp acceptance(run) do
    if release?(run) do
      "* #{step_words(run)} passes on this ticket's pull request. While the gate is red on `main`, every pull request's " <>
        "`macos-ci` check runs the whole gate, so the pull request proves the fix before the merge.\n" <>
        "* After the merge, the `release` run on `main` is green through the job `#{ReleaseBuild.gate_job()}` and publishes a build.\n" <>
        @never_loosened
    else
      "* #{step_words(run)} passes on this ticket's pull request when `#{run.workflow}` runs on pull requests; when it does not, " <>
        "the pull request shows the step's command passing on the branch, with its output.\n" <>
        "* After the merge, the next `#{run.workflow}` run on `main` passes.\n" <>
        @never_loosened
    end
  end

  defp where_to_look(run) do
    if release?(run) do
      "* The gate's steps are the job `#{ReleaseBuild.gate_job()}` in `.github/workflows/release.yml`. The failed step's `run:` line is the command that reproduces it.\n" <>
        "* A step that drives the app's window cannot run inside an agent's sandbox. Run everything else before pushing, and read that step's result on the pull request's `macos-ci` check.\n" <>
        not_this_commit()
    else
      "* The workflow is #{workflow_file(run)}. The failed step's `run:` line is the command that reproduces it.\n" <> not_this_commit()
    end
  end

  defp workflow_file(%{path: path}) when is_binary(path), do: "`#{path}`"
  defp workflow_file(run), do: "the file under `.github/workflows/` whose `name:` is `#{run.workflow}`"

  defp not_this_commit,
    do: "* When the commit above did not cause it (the failure is in something it did not touch), say so in the pull request, with the evidence."

  defp comment(run, evidence) do
    first =
      if release?(run),
        do: "The release gate failed again on `main`, on a later merge. The #{build_name(run)} was not published either.",
        else: "The workflow `#{run.workflow}` failed again on `main`. This ticket is back at the top of the queue."

    Enum.join([first, what_failed(run, evidence), log_section(evidence.log)] |> Enum.reject(&is_nil/1), "\n\n")
  end

  defp passed_comment(run, fix) do
    failed_on = if is_binary(Map.get(fix, :sha)), do: " on `#{String.slice(fix.sha, 0, 8)}`", else: ""
    passed_how = if Map.get(fix, :sha) == run.sha, do: "passed when the same run was run again", else: "passed here"

    step =
      case {Map.get(fix, :step), Map.get(fix, :job) || default_job(run)} do
        {step, _job} when is_binary(step) -> "The step “#{step}”"
        {nil, job} when is_binary(job) -> "The job “#{job}”"
        {nil, nil} -> "The run"
      end

    passed_where =
      if release?(run),
        do: "The release gate passed again on `main` with the #{build_name(run)} (commit `#{String.slice(run.sha, 0, 8)}`)",
        else: "The workflow `#{run.workflow}` passed again on `main` (commit `#{String.slice(run.sha, 0, 8)}`)"

    Enum.join(
      [
        "#{passed_where}, and this ticket's fix is not merged. #{step} failed#{failed_on} and #{passed_how} with no change made for it.",
        "This ticket still asks for the fix. A check that fails at random is a defect in the check: find why it fails only " <>
          "some of the time and fix it at that cause, so it passes on every run. If it really was fixed by another " <>
          "merge, say which in the pull request, with the evidence."
      ],
      "\n\n"
    )
  end

  defp what_failed(run, evidence) do
    [
      "* Run: #{Map.get(run, :url) || "not known"}#{attempt_words(run)}",
      "* Commit: `#{String.slice(run.sha, 0, 8)}`#{commit_words(evidence.commit)}",
      if(not release?(run), do: "* Workflow: `#{run.workflow}`"),
      "* #{job_place(run)}",
      evidence.log && evidence.log.error not in [nil, ""] && "* First error: `#{String.replace(evidence.log.error, "`", "'")}`"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n")
  end

  defp attempt_words(%{attempt: attempt}) when is_integer(attempt) and attempt > 1, do: " (attempt #{attempt})"
  defp attempt_words(_run), do: ""

  defp commit_words(%{subject: subject, url: url}) when is_binary(url), do: " #{subject} ([commit](#{url}))"
  defp commit_words(%{subject: subject}), do: " #{subject}"
  defp commit_words(nil), do: ""

  # `gh run view --log-failed` starts every line with the job, the step and a timestamp.
  @line_prefix ~r/^[^\t\n]*\t[^\t\n]*\t\x{FEFF}?\S+Z ?/mu

  defp log_section(%{excerpt: excerpt}) when is_binary(excerpt) and excerpt != "" do
    lines = excerpt |> String.replace(@line_prefix, "") |> String.replace("```", "'''") |> String.trim_trailing()
    "## The end of the failed step's log\n\n```text\n#{lines}\n```"
  end

  defp log_section(_log), do: nil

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

  defp gh_opts(%{repo: repo}, opts), do: [repo: repo] ++ Keyword.take(opts, [:github, :gh_runner])

  defp github(opts), do: Keyword.get(opts, :github, PullRequest)
  defp fixer(opts), do: Keyword.get(opts, :fixer, SymphonyElixir.SelfHeal.Fixer)
  defp read(identifier, opts), do: TicketRecord.fetch(identifier, Keyword.take(opts, [:store]))
  defp store(opts), do: Keyword.get(opts, :run_store, RunStore)
end
