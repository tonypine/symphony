defmodule SymphonyElixir.PrWatch.Ingest do
  @moduledoc """
  Feeds GitHub's webhook deliveries (`SymphonyElixir.GitHub.Webhook.parse/3`) to the PR and CI
  watcher: each running `SymphonyElixir.PrWatch.Repo` takes the ones about its repository.

  A delivery becomes a fact patch on the records it names (`patch/2`), marked `source: :webhook`,
  and the watcher reads those PRs 3 seconds later, once the burst of deliveries a CI run sends has
  settled (the confirm read). A PR that closed by merging (`merged?/1`) is read at once, so R2
  closes its ticket out as soon as Symphony learns of the merge. Only that read decides and acts, as the timed poll does, so a
  delivery changes how soon the watcher acts, never what it does. A patch never says a head is
  green: one passing check doesn't make the head green, only a full read of its rollup does.

  A job's message says all there is to say of its check, so the pull request's list of checks
  (`SymphonyElixir.PrWatch.Snapshot`) follows it at once. The confirm read follows it only where it may
  change more than that row (`confirms?/2`): on a head the record doesn't read as running, as when a
  person runs a failed job again, and for a check the list doesn't have yet.

  | Delivery | Records it names | Patch |
  | --- | --- | --- |
  | `check_suite`, `check_run`, `workflow_run` completed | the PR it lists, or its head | a failure on the record's head: `ci: :red`; else none |
  | `pull_request` `opened` on a ticket's branch (`auto/<identifier>`) | none | the PR goes on that ticket's record at once, through the PR tool's own path (`SymphonyElixir.TicketPullRequest.record_created/4`), under the ticket's repository resolved as the tools resolve it and only when the PR was opened in that repository's GitHub repository from a branch of that repository (never a fork's), whether or not a watcher runs |
  | `pull_request` `synchronize` | the PR | the new head, `ci: :pending`, `mergeable: :unknown` |
  | `pull_request` `reopened` | the PR | `pr: :open`, its head |
  | `pull_request` `closed` | the PR | `pr: :merged` or `pr: :closed`; a merge also moves its base, as a push |
  | `push` to a branch | every open PR on that base | `mergeable: :unknown`, each read 1 second apart; a read that finds it behind updates it (upkeep U1) |
  | `release` `published` | none | the app repository's newest release (`SymphonyElixir.PrWatch.Release`) |
  | `workflow_run` completed on a watched commit, or a `release` run on `main` of Symphony's own repository | none | its release build is checked at once, held ticket or not (`SymphonyElixir.ReleaseBuild.delivered/2`) |
  | `workflow_run` completed on `main` of a configured repo, any other workflow, not a pull request's | none | a failed run files its workflow's fix ticket, or adds to the open one; a passed run turns its workflow green (`SymphonyElixir.MainWorkflows.delivered/2`) |
  | `push` to a configured repository's base branch, or a PR merged into it | none | Symphony's clone of the repository fetches the base, its `WORKFLOW.md` is read from it, and the repository gets a dispatch cycle at once, so a ticket held for its manifest or a workflow that did not render moves (`SymphonyElixir.RemoteRuns.BasePush`), whether or not a watcher runs |
  | `workflow_run`, `check_suite` completed | none | a ticket paused waiting for CI on that commit is lifted at once and dispatched (`SymphonyElixir.CiWait.finished/2`), and whether its images are published is asked again (`SymphonyElixir.Infrastructure.PublishedImages`) |
  | `workflow_run` requested, in progress or completed on the base branch of a repository that has an environment | none | the build of that version (`SymphonyElixir.Infrastructure.VersionBuilds`), whether or not a watcher runs |
  | `workflow_job` queued, started or ended | its head | its check in the pull request's list |
  | `workflow_job` of a job that asks for one of Symphony's runners | none | kept, and the runners that are missing start (`SymphonyElixir.GitHubRunners.delivered/2`), whether or not a watcher runs |
  | `ping` | none | none: every watched PR is read now, and the versions of each repository that has an environment, catching up on what the relay missed |

  Each delivery also counts for its repository's health (`SymphonyElixir.PrWatch.Health`), and a
  delivery whose signature failed counts as a signature failure.
  """

  require Logger

  alias SymphonyElixir.AgentTools.TicketRepo
  alias SymphonyElixir.CiWait
  alias SymphonyElixir.GitHub.Repo, as: GitHubRepo
  alias SymphonyElixir.GitHub.Webhook
  alias SymphonyElixir.{GitHubRunners, MainWorkflows, ReleaseBuild, RunStore, TicketPullRequest}
  alias SymphonyElixir.Infrastructure.{PublishedImages, VersionBuilds}
  alias SymphonyElixir.PrWatch.{Health, Release, Repo, Snapshot}
  alias SymphonyElixir.RemoteRuns.{BasePush, FinishedRun}

  @registry SymphonyElixir.Repo.Registry
  @failure_conclusions ["FAILURE", "ERROR", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE"]

  @doc """
  Hands a verified delivery, and the repository URL its payload names, to every running watcher.
  `:unavailable` when no watcher runs, except for a release, which is recorded either way.
  `opts`: `:watchers` (the servers, else every registered watcher) and those of
  `SymphonyElixir.PrWatch.Release.record_published/2`.
  """
  @spec deliver(Webhook.delivery(), String.t() | nil, keyword()) :: :ok | :unavailable
  def deliver(delivery, repo_url, opts \\ []) do
    released? = match?({:release, _release}, delivery)
    if released?, do: Release.record_published(elem(delivery, 1), opts)
    release_build(delivery, opts)
    main_workflow(delivery, opts)
    # Before the images are asked for again: an answer older than the build's end is no answer.
    built? = VersionBuilds.delivered(delivery) == :ok
    ci_finished(delivery)
    head_reported(delivery)
    opened? = opened(delivery) == :ok
    base_fetched? = delivery |> base_moved(repo_url) |> BasePush.delivered(opts) != []

    job? = GitHubRunners.delivered(delivery, Keyword.get(opts, :github_runners, GitHubRunners)) == :ok

    case watchers(opts) do
      [] -> if released? or opened? or base_fetched? or job? or built?, do: :ok, else: :unavailable
      watchers -> Enum.each(watchers, &Repo.ingest(&1, delivery, repo_url))
    end
  end

  # A pull request opened on a ticket's branch is that ticket's PR from the moment GitHub says so:
  # recorded as the PR tool records it, so a PR the tool already recorded is not recorded twice.
  # The ticket is the one Symphony's records name by the branch's identifier whose repository,
  # resolved as the tools resolve it (`SymphonyElixir.AgentTools.TicketRepo`), is the GitHub
  # repository the PR was opened in. The head branch must live in that repository too
  # (`head_repo`, the delivery's `pull_request.head.repo.full_name`): a fork's PR is delivered to
  # the base repository with the base repository's URL, so only its head repository tells it apart,
  # and a deleted fork names none. A fork's PR, a ticket whose repository does not resolve, a PR
  # opened in another repository, and any other branch record nothing.
  defp opened({:ci, %{event: "pull_request", action: "opened", head_branch: "auto/" <> id = branch, pr_urls: [pr_url | _]} = event}) do
    github_repository = GitHubRepo.gh_repo_from_url(repository_of(pr_url))
    head_repo = Map.get(event, :head_repo)

    with true <- own_head?(branch, head_repo, github_repository),
         %{repo_key: repo_key, issue_id: issue_id} <- ticket_of(id, github_repository) do
      TicketPullRequest.record_created(repo_key, issue_id, pr_url, branch)
    else
      _other -> :ignored
    end
  end

  defp opened(_delivery), do: :ignored

  defp own_head?(branch, head_repo, github_repository) do
    if GitHubRepo.same?(head_repo, github_repository) do
      true
    else
      Logger.warning("Pull request opened on #{branch} in #{inspect(github_repository)} from head repository #{inspect(head_repo)}: not the ticket's own branch; nothing recorded")
      false
    end
  end

  defp ticket_of(identifier, github_repository) do
    case records_named(identifier) do
      [] ->
        nil

      records ->
        with nil <- Enum.find_value(records, &repo_ticket(&1.issue_id, github_repository)) do
          Logger.warning("Pull request opened on auto/#{identifier} in #{inspect(github_repository)}: no ticket #{identifier} of that repository; nothing recorded")
          nil
        end
    end
  end

  defp repo_ticket(issue_id, github_repository) do
    with {:ok, %{"key" => repo_key, "github_repository" => ticket_repository}} <- TicketRepo.attributes(%{issue_id: issue_id}),
         true <- GitHubRepo.same?(ticket_repository, github_repository) do
      %{repo_key: repo_key, issue_id: issue_id}
    else
      _other -> nil
    end
  end

  # A store that cannot be read names no ticket.
  defp records_named(identifier) do
    records = with({:error, _reason} <- RunStore.list_all_ticket_states(), do: [])
    Enum.filter(records, &(Map.get(&1, :issue_identifier) == identifier and is_binary(Map.get(&1, :issue_id))))
  end

  # A finished workflow run on a watched commit, or a release run on main, checks that commit's
  # release build at once (`SymphonyElixir.ReleaseBuild`), whether or not a watcher runs.
  defp release_build({:ci, %{event: "workflow_run", head_sha: sha} = event}, opts) when is_binary(sha), do: ReleaseBuild.delivered(event, opts)
  defp release_build(_delivery, _opts), do: :ignored

  # A finished run on `main` of any other workflow: its fix ticket (`SymphonyElixir.MainWorkflows`).
  defp main_workflow({:ci, %{event: "workflow_run"} = event}, opts), do: MainWorkflows.delivered(event, opts)
  defp main_workflow(_delivery, _opts), do: :ignored

  # A finished workflow run or check suite on a commit lifts the CI wait of every ticket paused on
  # that commit (`SymphonyElixir.CiWait`): the completion is the trigger, whether or not a watcher runs.
  # It may also have published that commit's images, which a page of versions waits for.
  defp ci_finished({:ci, %{event: event, action: "completed", head_sha: sha}}) when event in ["workflow_run", "check_suite"] and is_binary(sha) do
    :ok = PublishedImages.ci_finished(sha)
    CiWait.finished(sha)
  end

  defp ci_finished(_delivery), do: []

  # A check run that completed on a head, or a head pushed to a PR, is what a remote run's end may
  # wait on (`SymphonyElixir.RemoteRuns.FinishedRun`): runs waiting on that head or that PR are
  # decided again.
  defp head_reported({:ci, %{event: event, action: action} = ci})
       when (event in ["workflow_run", "check_suite"] and action == "completed") or (event == "pull_request" and action == "synchronize"),
       do: FinishedRun.start_redecide_reported(%{head: ci.head_sha, pr_urls: ci.pr_urls})

  defp head_reported(_delivery), do: :ok

  @doc "Counts a delivery that failed its signature check against the repository its payload names."
  @spec reject(atom(), String.t() | nil, keyword()) :: :ok | :unavailable
  def reject(reason, repo_url, opts \\ []) do
    case watchers(opts) do
      [] -> :unavailable
      watchers -> Enum.each(watchers, &Repo.reject(&1, reason, repo_url))
    end
  end

  defp watchers(opts) do
    case Keyword.fetch(opts, :watchers) do
      {:ok, watchers} -> Enum.filter(watchers, &GenServer.whereis/1)
      :error -> registered()
    end
  end

  defp registered do
    if Process.whereis(@registry), do: Registry.select(@registry, [{{{:pr_watch, :_}, :"$1", :_}, [], [:"$1"]}]), else: []
  end

  @doc """
  Whether a delivery names the watcher's record of a PR: its URL, or for a check its head, or for a
  push the base it is on (any base while the record hasn't read it).
  """
  @spec names?(Webhook.delivery(), map()) :: boolean()
  def names?({:ci, event}, watch) do
    Enum.any?(event.pr_urls, &same_url?(&1, watch.pr_url)) or
      (event.event != "pull_request" and is_binary(event.head_sha) and event.head_sha == watch.head_sha)
  end

  def names?({:push, %{repo_url: repo_url, ref: ref}}, watch) do
    within?(watch.pr_url, repo_url) and Map.get(watch, :base_ref) in [nil, ref] and watch.facts.pr in [:open, :draft]
  end

  def names?({:job, %{head_sha: head, check: %{}}}, watch), do: is_binary(head) and head == watch.head_sha

  def names?(_delivery, _watch), do: false

  @doc """
  Whether the watcher reads the PR of a record a delivery names once more, `watch` as it was before the
  delivery: always, but for the message of a job whose check the record already lists on a head that
  runs.
  """
  @spec confirms?(Webhook.delivery(), map()) :: boolean()
  def confirms?({:job, %{head_sha: head, check: check}}, %{facts: %{ci: :pending}, pull_request: %{head_sha: head} = pull_request}),
    do: not Snapshot.lists?(pull_request, check)

  def confirms?(_delivery, _watch), do: true

  @doc """
  The record a delivery that names it leaves, per the table in the moduledoc, or the record as it
  was when the delivery carries no fact of its own. `watch` carries the ticket's `pull_request`, the
  list of checks a job's message changes.
  """
  @spec patch(Webhook.delivery(), map()) :: map()
  def patch({:ci, %{event: "pull_request", action: "synchronize", head_sha: head}}, watch) when is_binary(head) and head != watch.head_sha do
    %{watch | head_sha: head, facts: %{watch.facts | ci: :pending, mergeable: :unknown}}
  end

  def patch({:ci, %{event: "pull_request", action: "reopened", head_sha: head}}, watch) do
    %{watch | head_sha: head || watch.head_sha, facts: %{watch.facts | pr: :open}}
  end

  def patch({:ci, %{event: "pull_request", action: "closed", merged: merged}}, watch) do
    %{watch | facts: %{watch.facts | pr: if(merged, do: :merged, else: :closed)}}
  end

  def patch({:ci, %{action: "completed", head_sha: head, conclusion: conclusion}}, %{head_sha: head} = watch) when is_binary(head) do
    if failure?(conclusion), do: %{watch | facts: %{watch.facts | ci: :red}}, else: watch
  end

  def patch({:job, %{head_sha: head, check: check}}, %{pull_request: %{head_sha: head} = pull_request} = watch) do
    %{watch | pull_request: Snapshot.put_check(pull_request, check)}
  end

  def patch({:push, _push}, watch), do: %{watch | facts: %{watch.facts | mergeable: :unknown}}

  def patch(_delivery, watch), do: watch

  defp failure?(conclusion) when is_binary(conclusion), do: String.upcase(conclusion) in @failure_conclusions
  defp failure?(_conclusion), do: false

  @doc "Whether a delivery says a PR closed by merging, which the watcher reads at once."
  @spec merged?(Webhook.delivery()) :: boolean()
  def merged?({:ci, %{event: "pull_request", action: "closed", merged: true}}), do: true
  def merged?(_delivery), do: false

  @doc """
  The push a delivery stands for, when it moved a base branch: a push, or a PR that closed by
  merging (its base), so a hook that leaves `push` out still re-checks the PRs behind it.
  """
  @spec base_moved(Webhook.delivery(), String.t() | nil) :: Webhook.push() | nil
  def base_moved({:push, push}, _repo_url), do: push

  def base_moved({:ci, %{merged: true, base_ref: base, pr_urls: [pr_url | _rest]}}, repo_url) when is_binary(base) do
    %{repo_url: repo_url || repository_of(pr_url), ref: base, head_sha: nil}
  end

  def base_moved(_delivery, _repo_url), do: nil

  @doc "The repository URL (`https://github.com/owner/name`) of a PR URL, or nil."
  @spec repository_of(String.t() | nil) :: String.t() | nil
  def repository_of(pr_url) when is_binary(pr_url) do
    case Regex.run(~r{\A(https?://[^/]+/[^/]+/[^/]+)/pull/\d+}, String.trim(pr_url)) do
      [_url, repo_url] -> repo_url
      nil -> nil
    end
  end

  def repository_of(_pr_url), do: nil

  @doc "Whether `url` is `repo_url` or a page of it."
  @spec within?(String.t() | nil, String.t() | nil) :: boolean()
  def within?(url, repo_url) when is_binary(url) and is_binary(repo_url) do
    url = normalize_url(url)
    repo_url = normalize_url(repo_url)
    url == repo_url or String.starts_with?(url, repo_url <> "/")
  end

  def within?(_url, _repo_url), do: false

  defp same_url?(left, right) when is_binary(left) and is_binary(right), do: normalize_url(left) == normalize_url(right)
  defp same_url?(_left, _right), do: false

  defp normalize_url(url), do: url |> String.trim() |> String.trim_trailing("/") |> String.downcase()

  @doc """
  GitHub's updates as the dashboard shows them, summed over the watched repositories: whether
  webhooks are on, the last delivery, how many came and failed their signature (24 hours), and how
  many CI results came through deliveries and how many by polling;
  with each repository's health (`SymphonyElixir.PrWatch.Health.status/3`) and the app
  repository's newest release. `opts`: `:repo_keys`, `:settings`, `:run_store`, `:now`.
  """
  @spec status(keyword()) :: map()
  def status(opts \\ []) do
    webhooks = Keyword.get_lazy(opts, :settings, &Webhook.settings/0)
    now = Keyword.get(opts, :now, &DateTime.utc_now/0).()
    store = Keyword.get(opts, :run_store, SymphonyElixir.RunStore)
    repos = for repo_key <- Keyword.get_lazy(opts, :repo_keys, &repo_keys/0), into: %{}, do: {repo_key, Health.status(Health.load(store, repo_key), webhooks, now)}
    statuses = Map.values(repos)

    %{
      enabled: webhooks.enabled,
      last_event_at: statuses |> Enum.map(& &1.last_delivery_at) |> Enum.reject(&is_nil/1) |> Enum.max(DateTime, fn -> nil end),
      events_received: sum(statuses, :deliveries),
      rejected: sum(statuses, :signature_failures_24h),
      results_via_webhook: sum(statuses, :results_via_webhook),
      results_via_poll: sum(statuses, :results_via_poll),
      repos: repos,
      app_release: Release.latest(run_store: store)
    }
  end

  defp sum(statuses, key), do: statuses |> Enum.map(&Map.fetch!(&1, key)) |> Enum.sum()

  # A configuration that can't be read has no repository to show.
  defp repo_keys, do: for({:ok, repos} <- [SymphonyElixir.Config.repos()], %{name: name} <- repos, is_binary(name) and name != "", do: name)
end
