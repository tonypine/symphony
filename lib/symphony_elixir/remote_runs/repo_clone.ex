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
  (`SymphonyElixir.Dispatch.HostHold`) until its settings name one. A clone named but not on this
  Mac is missing (`{:clone_missing, folder, why}`), and its runs wait until it is there. Symphony
  makes its own clone (`ManagedClone.sync/4`, as a run on this Mac makes it) only where a caller
  may block on git (`path/2`'s `clone_if_missing`): the orchestrator's poll task, a run's dispatch
  and a runner's git request, never the dispatch gate, which runs in the orchestrator. Until the
  clone is there the gate says Symphony is cloning it, or why the last attempt failed. A person's
  checkout is theirs to make.
  """

  alias SymphonyElixir.{Config, ManagedClone, Workspace}
  alias SymphonyElixir.Config.SystemSchema

  @typedoc "Why `repo_key` has no clone to read: none named, or one named that is not there."
  @type missing :: :no_clone | {:clone_missing, Path.t(), String.t()}

  @cloning_reason "Symphony is cloning it"

  @doc """
  The folder of `repo_key`'s clone (see the moduledoc): `:no_clone` when its settings name none,
  `{:clone_missing, folder, why}` when the one they name is not a git checkout on this Mac. With
  `clone_if_missing: true` Symphony's own clone is made first when it is missing, which may block
  on the network; without it (the default) nothing but the folder is read.
  """
  @spec path(String.t(), keyword()) :: {:ok, Path.t()} | {:error, missing()}
  def path(repo_key, opts \\ []) when is_binary(repo_key) do
    with {:ok, system} <- Config.system(),
         {:ok, repo} <- Config.repo(repo_key),
         clone when is_binary(clone) <- checkout(repo, system) do
      clone = Path.expand(clone)

      case {repo, Keyword.get(opts, :clone_if_missing, false)} do
        {%SystemSchema.Repo{workspace: %{github: github}}, true} when is_binary(github) ->
          clone_if_missing(repo_key, github, clone)

        _read_only ->
          check_cloned(repo, clone)
      end
    else
      _none -> {:error, :no_clone}
    end
  end

  # Makes Symphony's own clone when it is missing, and keeps why the last attempt failed for the
  # dispatch gate to say (`check_cloned/2`) until one succeeds.
  defp clone_if_missing(repo_key, github, clone) do
    if ManagedClone.cloned?(clone) do
      {:ok, clone}
    else
      case ManagedClone.sync(repo_key, github, clone, fetch: false) do
        :ok ->
          _erased = :persistent_term.erase(clone_failure_key(clone))
          {:ok, clone}

        {:error, {:managed_clone_failed, _repo_key, {_step, reason}}} ->
          why = ManagedClone.describe_reason(reason)
          :persistent_term.put(clone_failure_key(clone), why)
          {:error, {:clone_missing, clone, why}}
      end
    end
  end

  defp check_cloned(%SystemSchema.Repo{workspace: %{github: github}}, clone) when is_binary(github) do
    if ManagedClone.cloned?(clone),
      do: {:ok, clone},
      else: {:error, {:clone_missing, clone, :persistent_term.get(clone_failure_key(clone), @cloning_reason)}}
  end

  defp check_cloned(_repo, clone) do
    if File.exists?(Path.join(clone, ".git")), do: {:ok, clone}, else: {:error, {:clone_missing, clone, "it is not a git checkout"}}
  end

  defp clone_failure_key(clone), do: {__MODULE__, :clone_failure, clone}

  @doc """
  The URL a push from `repo_key`'s clone goes to: the GitHub repository `workspace.source` names, as
  Symphony cloned it (`ManagedClone.clone_url/1`), else the clone's own `origin` remote.
  `path/2`'s error when the repository has no clone, `{:no_origin, output}` when its clone has no
  `origin`. It reads the clone and makes none: a caller that may make it calls `path/2` first.
  """
  @spec origin_url(String.t()) :: {:ok, String.t()} | {:error, missing() | {:no_origin, String.t()}}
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
