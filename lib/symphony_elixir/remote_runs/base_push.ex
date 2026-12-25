defmodule SymphonyElixir.RemoteRuns.BasePush do
  @moduledoc """
  A push to a configured repository's base branch, as a GitHub webhook delivers it
  (`SymphonyElixir.PrWatch.Ingest`): Symphony fetches the base into that repository's clone
  (`SymphonyElixir.RemoteRuns.RepoClone.fetch_base/2`, under the clone's fetch lock), reads the
  repository's `WORKFLOW.md` from the base it fetched into its snapshot
  (`SymphonyElixir.WorkflowSource.refresh/2`) and asks the orchestrator for a cycle on the repository
  at once (`SymphonyElixir.Orchestrator.request_refresh/2`).

  The workflow is otherwise read from the base only at startup and at a run's dispatch, so without
  this a `WORKFLOW.md` merged into the base (a fix to a prompt that did not render, say) would wait
  for a dispatch that it alone can unblock. The workflow's checkout is fetched too when it is not
  the clone (a `workflow` path in another checkout of the person's), and read without a clone for a
  repository that names none. A `WORKFLOW.md` on the base that does not load keeps the last good one
  and its error is recorded (`SymphonyElixir.WorkflowSource.ref_error/1`). The architecture map is
  read from the same ref each time it is asked for, so the fetch alone brings it up to date.

  The dispatch gate of a run on a host reads the base commit and its manifest in the clone and never
  fetches, since it runs in the orchestrator (`SymphonyElixir.Dispatch.HostHold`); the clone is
  otherwise fetched only by a run's dispatch, which a hold prevents. So a ticket held because its
  repository had no `.symphony/manifest.yml` (`:no_manifest`) moves the moment the push that adds it
  is delivered, not at a later fetch. The fetch runs in a task of its own, off the webhook request.

  The versions of a repository that has an environment are then read, as its page lists them
  (`SymphonyElixir.Infrastructure.VersionBuilds.look/2`).

  A push to another branch, a repository no configuration names, and one whose clone is not on this
  Mac (the poll makes it) fetch nothing; a repository whose workflow reads Symphony's own clone
  then keeps its snapshot too.
  """

  require Logger

  alias SymphonyElixir.{Config, Orchestrator, WorkflowSource}
  alias SymphonyElixir.Config.SystemSchema
  alias SymphonyElixir.GitHub.Repo, as: GitHubRepo
  alias SymphonyElixir.GitHub.Webhook
  alias SymphonyElixir.Infrastructure.VersionBuilds
  alias SymphonyElixir.RemoteRuns.RepoClone
  alias SymphonyElixir.Repo.Status, as: RepoStatus

  @doc """
  Fetches the base of every configured repository `push` moved, each in a task, reads its workflow
  from that base, then asks for a cycle on it; answers those repositories' keys. `opts`: `:repos`
  (default `Config.repos/0`), `:supervisor` (default `SymphonyElixir.TaskSupervisor`) and
  `:refresh`, called with a repository's key once its base or its workflow is fetched (default
  `Orchestrator.request_refresh(repo_key, due: :now)`).
  """
  @spec delivered(Webhook.push() | nil, keyword()) :: [String.t()]
  def delivered(push, opts) do
    case push do
      %{repo_url: repo_url, ref: branch} when is_binary(repo_url) and is_binary(branch) ->
        repo_url |> GitHubRepo.gh_repo_from_url() |> pushed_repos(branch, opts) |> Enum.map(&start_fetch(&1, opts))

      _no_push ->
        []
    end
  end

  defp pushed_repos(nil, _branch, _opts), do: []

  defp pushed_repos(github_repository, branch, opts) do
    case Keyword.get_lazy(opts, :repos, &Config.repos/0) do
      {:ok, repos} ->
        for repo <- repos, GitHubRepo.same?(RepoStatus.github_repo(repo), github_repository), Config.base_branch(repo.name) == branch, do: repo

      {:error, _reason} ->
        []
    end
  end

  defp start_fetch(%SystemSchema.Repo{name: repo_key} = repo, opts) do
    supervisor = Keyword.get(opts, :supervisor, SymphonyElixir.TaskSupervisor)
    {:ok, _pid} = Task.Supervisor.start_child(supervisor, fn -> fetch(repo, opts) end)
    repo_key
  end

  defp fetch(%SystemSchema.Repo{name: repo_key} = repo, opts) do
    clone = fetch_clone(repo_key)
    # The workflow's checkout is fetched here only when it is not the clone just fetched.
    workflow = WorkflowSource.refresh(repo, fetch: true, fetched_repo: clone)

    if clone || workflow == :ok do
      Logger.info("Fetched the base of repo=#{repo_key} after a push to it; dispatching it now")
      Keyword.get(opts, :refresh, &Orchestrator.request_refresh(&1, due: :now)).(repo_key)
    end

    # The page of an environment has the new version, read, the next time it is opened, and at once while it is open.
    if clone, do: VersionBuilds.look(repo_key)
    :ok
  end

  defp fetch_clone(repo_key) do
    case RepoClone.path(repo_key) do
      {:ok, clone} ->
        :ok = RepoClone.fetch_base(clone, Config.base_branch(repo_key))
        clone

      {:error, _missing} ->
        nil
    end
  end
end
