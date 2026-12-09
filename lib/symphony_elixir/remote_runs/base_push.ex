defmodule SymphonyElixir.RemoteRuns.BasePush do
  @moduledoc """
  A push to a configured repository's base branch, as a GitHub webhook delivers it
  (`SymphonyElixir.PrWatch.Ingest`): Symphony fetches the base into that repository's clone
  (`SymphonyElixir.RemoteRuns.RepoClone.fetch_base/2`, under the clone's fetch lock) and asks the
  orchestrator for a cycle on the repository at once (`SymphonyElixir.Orchestrator.request_refresh/2`).

  The dispatch gate of a run on a host reads the base commit and its manifest in the clone and never
  fetches, since it runs in the orchestrator (`SymphonyElixir.Dispatch.HostHold`); the clone is
  otherwise fetched only by a run's dispatch, which a hold prevents. So a ticket held because its
  repository had no `.symphony/manifest.yml` (`:no_manifest`) moves the moment the push that adds it
  is delivered, not at a later fetch. The fetch runs in a task of its own, off the webhook request.

  A push to another branch, a repository no configuration names, and one whose clone is not on this
  Mac (the poll makes it) fetch nothing.
  """

  require Logger

  alias SymphonyElixir.{Config, Orchestrator}
  alias SymphonyElixir.GitHub.Repo, as: GitHubRepo
  alias SymphonyElixir.GitHub.Webhook
  alias SymphonyElixir.RemoteRuns.RepoClone
  alias SymphonyElixir.Repo.Status, as: RepoStatus

  @doc """
  Fetches the base of every configured repository `push` moved, each in a task, then asks for a
  cycle on it; answers those repositories' keys. `opts`: `:repos` (default `Config.repos/0`),
  `:supervisor` (default `SymphonyElixir.TaskSupervisor`) and `:refresh`, called with a repository's
  key once its base is fetched (default `Orchestrator.request_refresh(repo_key, due: :now)`).
  """
  @spec delivered(Webhook.push() | nil, keyword()) :: [String.t()]
  def delivered(push, opts \\ []) do
    case push do
      %{repo_url: repo_url, ref: branch} when is_binary(repo_url) and is_binary(branch) ->
        repo_url |> GitHubRepo.gh_repo_from_url() |> repo_keys(branch, opts) |> Enum.map(&start_fetch(&1, opts))

      _no_push ->
        []
    end
  end

  defp repo_keys(nil, _branch, _opts), do: []

  defp repo_keys(github_repository, branch, opts) do
    case Keyword.get_lazy(opts, :repos, &Config.repos/0) do
      {:ok, repos} ->
        for repo <- repos, GitHubRepo.same?(RepoStatus.github_repo(repo), github_repository), Config.base_branch(repo.name) == branch, do: repo.name

      {:error, _reason} ->
        []
    end
  end

  defp start_fetch(repo_key, opts) do
    supervisor = Keyword.get(opts, :supervisor, SymphonyElixir.TaskSupervisor)
    {:ok, _pid} = Task.Supervisor.start_child(supervisor, fn -> fetch(repo_key, opts) end)
    repo_key
  end

  defp fetch(repo_key, opts) do
    case RepoClone.path(repo_key) do
      {:ok, clone} ->
        :ok = RepoClone.fetch_base(clone, Config.base_branch(repo_key))
        Logger.info("Fetched the base of repo=#{repo_key} after a push to it; dispatching it now")
        Keyword.get(opts, :refresh, &Orchestrator.request_refresh(&1, due: :now)).(repo_key)

      {:error, _missing} ->
        :ok
    end
  end
end
