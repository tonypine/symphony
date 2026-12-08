defmodule SymphonyElixir.RemoteRuns.RepoClone do
  @moduledoc """
  Symphony's clone of a repository on this Mac, which a run on a host starts from: Symphony reads
  the run's manifest and base commit in it (`SymphonyElixir.RemoteRuns.Dispatcher`), serves it to
  the run's runner and pushes what the runner pushes from it to its origin
  (`SymphonyElixir.RemoteRuns.GitEndpoint`), and runs a forwarded tool's `gh` in it
  (`SymphonyElixir.RemoteRuns.ForwardedTools`). It is the checkout a run on this Mac would make its
  worktree from, whichever way `symphony.yml` names it:

    * `workspace.source`: the clone Symphony makes and fetches itself
      (`SymphonyElixir.ManagedClone`), whose origin is the GitHub repository it names;
    * the repository's `workspace.repo`, else `workspaces.repo`: a checkout of the person's own,
      whose origin is its `origin` remote.

  A repository that names none has no clone (`:no_clone`), and its runs on hosts wait
  (`SymphonyElixir.Dispatch.HostHold`) until its settings name one.
  """

  alias SymphonyElixir.{Config, ManagedClone, Workspace}
  alias SymphonyElixir.Config.SystemSchema

  @doc "The folder of `repo_key`'s clone (see the moduledoc); `:no_clone` when its settings name none."
  @spec path(String.t()) :: {:ok, Path.t()} | {:error, :no_clone}
  def path(repo_key) when is_binary(repo_key) do
    with {:ok, system} <- Config.system(),
         {:ok, repo} <- Config.repo(repo_key),
         clone when is_binary(clone) <- checkout(repo, system) do
      {:ok, Path.expand(clone)}
    else
      _none -> {:error, :no_clone}
    end
  end

  @doc """
  The URL a push from `repo_key`'s clone goes to: the GitHub repository `workspace.source` names, as
  Symphony cloned it (`ManagedClone.clone_url/1`), else the clone's own `origin` remote.
  `:no_clone` when the repository has no clone, `{:no_origin, output}` when its clone has no `origin`.
  """
  @spec origin_url(String.t()) :: {:ok, String.t()} | {:error, :no_clone | {:no_origin, String.t()}}
  def origin_url(repo_key) when is_binary(repo_key) do
    with {:ok, clone} <- path(repo_key) do
      case Config.repo(repo_key) do
        {:ok, %SystemSchema.Repo{workspace: %{github: github}}} when is_binary(github) ->
          {:ok, ManagedClone.clone_url(github)}

        _checkout ->
          remote_origin(clone)
      end
    end
  end

  defp remote_origin(clone) do
    case Workspace.safe_git(["-C", clone, "remote", "get-url", "origin"]) do
      {url, 0} -> {:ok, String.trim(url)}
      {output, _status} -> {:error, {:no_origin, String.trim(output)}}
    end
  end

  # A `workspace.source` repository's `workspace.repo` names its managed clone (`SystemSchema`), so
  # the first present of these is the clone in every case.
  defp checkout(%SystemSchema.Repo{} = repo, %SystemSchema{} = system) do
    Enum.find([repo_workspace_repo(repo), system.workspace.repo], &present?/1)
  end

  defp repo_workspace_repo(%SystemSchema.Repo{workspace: %{repo: repo}}), do: repo
  defp repo_workspace_repo(_repo), do: nil

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
