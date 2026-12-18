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
  may block on git (`path/2`'s `clone_if_missing`): the orchestrator's poll task, a run's dispatch,
  a QA pass's task and a runner's git request, never the dispatch gate, which runs in the
  orchestrator. An attempt waits a bounded time for the clone's lock (`@lock_retries`) while
  another clone or fetch of it holds it, and fails if it stays held. Until the clone is there the
  gate says Symphony is cloning it, or why the last attempt failed
  (`SymphonyElixir.RemoteRuns.CloneFailures`). A person's checkout is theirs to make.
  """

  require Logger

  alias SymphonyElixir.{Config, ManagedClone, PathSafety, Workspace}
  alias SymphonyElixir.Config.SystemSchema
  alias SymphonyElixir.RemoteRuns.CloneFailures
  alias SymphonyElixir.Repo.Fetcher

  @typedoc "Why `repo_key` has no clone to read: none named, or one named that is not there."
  @type missing :: :no_clone | {:clone_missing, Path.t(), String.t()}

  @cloning_reason "Symphony is cloning it"
  # How many times an attempt tries again for the clone's lock (`ManagedClone.sync/4`): with
  # `:global.trans/4`'s waits between tries, under ten seconds in all.
  @lock_retries 5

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
          clone_if_missing_recording_failure(repo_key, github, clone)

        _read_only ->
          check_cloned(repo_key, repo, clone)
      end
    else
      _none -> {:error, :no_clone}
    end
  end

  # Makes Symphony's own clone when it is missing, and records why the attempt failed for the
  # dispatch gate to say (`check_cloned/3`), erased once the clone is there.
  defp clone_if_missing_recording_failure(repo_key, github, clone) do
    result =
      if ManagedClone.cloned?(clone),
        do: :ok,
        else: ManagedClone.sync(repo_key, github, clone, fetch: false, lock_retries: @lock_retries)

    case result do
      :ok ->
        :ok = CloneFailures.erase(repo_key)
        {:ok, clone}

      {:error, {:managed_clone_failed, _repo_key, {_step, reason}}} ->
        why = ManagedClone.describe_reason(reason)
        :ok = CloneFailures.record(repo_key, clone, why)
        {:error, {:clone_missing, clone, why}}
    end
  end

  defp check_cloned(repo_key, %SystemSchema.Repo{workspace: %{github: github}}, clone) when is_binary(github) do
    if ManagedClone.cloned?(clone),
      do: {:ok, clone},
      else: {:error, {:clone_missing, clone, CloneFailures.get_reason(repo_key, clone) || @cloning_reason}}
  end

  defp check_cloned(_repo_key, _repo, clone) do
    if File.exists?(Path.join(clone, ".git")), do: {:ok, clone}, else: {:error, {:clone_missing, clone, "it is not a git checkout"}}
  end

  @doc """
  Fetches `base_branch` of `clone`'s origin into its remote-tracking ref
  (`refs/remotes/origin/<base_branch>`), the base commit a run on a host starts from and the dispatch
  gate reads, under the clone's fetch lock (`SymphonyElixir.Repo.Fetcher`): a run's dispatch, as a
  run on this Mac starts from its base as origin has it now, and a push to the base branch
  (`SymphonyElixir.RemoteRuns.BasePush`). A fetch that fails leaves the base as the clone last
  fetched it.
  """
  @spec fetch_base(Path.t(), String.t()) :: :ok
  def fetch_base(clone, base_branch) when is_binary(clone) and is_binary(base_branch) do
    _fetched = fetch_newest(clone, base_branch)
    :ok
  end

  @doc """
  `fetch_base/2` for a caller that says whether it read the newest commit: `{:error, unread}` with why, as git
  said it (`error`, `git_error/1`), and when the clone last fetched a commit of the branch (`fetched_at`, nil when it has no record).
  """
  @spec fetch_newest(Path.t(), String.t()) :: :ok | {:error, %{error: String.t(), fetched_at: String.t() | nil}}
  def fetch_newest(clone, base_branch) when is_binary(clone) and is_binary(base_branch) do
    refspec = "+refs/heads/#{base_branch}:refs/remotes/origin/#{base_branch}"

    case Fetcher.fetch(clone, fn -> Workspace.safe_git(["-C", clone, "fetch", "--quiet", "origin", refspec]) end) do
      {_output, 0} -> :ok
      {output, _status} -> {:error, %{error: git_error(output), fetched_at: fetched_at(clone, base_branch)}}
    end
  end

  @doc """
  Why a git command failed, from all it printed: the first line git or ssh ends on, since advice may follow it, else
  the last one. A credential in a remote's URL is left out.
  """
  @spec git_error(String.t()) :: String.t()
  def git_error(output) when is_binary(output) do
    lines = String.split(output, "\n", trim: true)
    line = Enum.find(lines, List.last(lines), &String.starts_with?(&1, ["fatal:", "ssh:"])) || "git gave no reason"
    line |> String.replace(~r{//[^/\s]+@}, "//") |> String.replace_prefix("fatal: ", "") |> String.trim_trailing(".")
  end

  defp fetched_at(clone, base_branch) do
    reflog = ["-C", clone, "log", "-g", "-1", "--format=%gd", "--date=iso-strict", "refs/remotes/origin/#{base_branch}", "--"]
    {entry, _status} = Workspace.safe_git(reflog)

    case Regex.run(~r/@\{(\d{4}-.+)\}/, entry) do
      [_entry, at] -> at
      nil -> nil
    end
  end

  @doc """
  Whether `repo_key`'s clone is Symphony's own (`workspace.source`), which Symphony may rewrite
  as it likes; a person's checkout (`workspace.repo`) is not.
  """
  @spec managed?(String.t()) :: boolean()
  def managed?(repo_key) when is_binary(repo_key), do: match?({:ok, %SystemSchema.Repo{workspace: %{github: github}}} when is_binary(github), Config.repo(repo_key))

  @doc """
  Frees `ref` (`refs/heads/<branch>`) of `clone` for Symphony to move: a worktree of the clone with
  it checked out (the Mac's Code Review or landing workspace of the ticket) makes git refuse to move
  it, or would leave that worktree's files behind its branch. Such a workspace only reads the head,
  so it is detached at the same commit, its files untouched. Only Symphony's own workspaces (under
  the workspace root) are detached: a person's worktree of their own checkout (`workspace.repo`)
  keeps its branch, and is answered as `{:checked_out, worktrees}` so the caller leaves the branch
  alone.
  """
  @spec detach_workspaces(Path.t(), String.t()) :: :ok | {:checked_out, [Path.t()]}
  def detach_workspaces(clone, ref) when is_binary(clone) and is_binary(ref) do
    {listing, _status} = Workspace.safe_git(["worktree", "list", "--porcelain"], cd: clone, stderr_to_stdout: true)
    roots = workspace_roots()

    {symphony, persons} =
      listing
      |> String.split("\n\n", trim: true)
      |> Enum.filter(&String.contains?(&1 <> "\n", "\nbranch #{ref}\n"))
      |> Enum.map(fn entry -> entry |> String.split("\n") |> hd() |> String.replace_prefix("worktree ", "") end)
      |> Enum.split_with(fn worktree -> Enum.any?(roots, &String.starts_with?(worktree, &1 <> "/")) end)

    Enum.each(symphony, &Workspace.safe_git(["switch", "--detach", "--quiet"], cd: &1, stderr_to_stdout: true))
    if persons == [], do: :ok, else: {:checked_out, persons}
  end

  @doc """
  Moves `clone`'s `branch` to GitHub's when GitHub's is ahead of it, or the clone has none: origin's
  branch is fetched first. A branch the clone holds ahead of or apart from GitHub's stays, as does one
  a person's own worktree has checked out (`detach_workspaces/2`) or one GitHub does not hold. Before a
  ticket's run starts, and at each fetch of its runner (`SymphonyElixir.RemoteRuns.GitEndpoint`), since
  GitHub's Update branch or a person may move the branch while the run works.
  """
  @spec catch_up_branch(Path.t(), String.t()) :: :ok
  def catch_up_branch(clone, branch) when is_binary(clone) and is_binary(branch) do
    tracking = "refs/remotes/origin/#{branch}"
    fetch = fn -> Workspace.safe_git(["-C", clone, "fetch", "--quiet", "origin", "+refs/heads/#{branch}:#{tracking}"]) end

    with {_fetched, 0} <- Fetcher.fetch(clone, fetch),
         github_head when is_binary(github_head) <- commit_of(clone, tracking),
         local_head = commit_of(clone, "refs/heads/#{branch}"),
         true <- behind?(clone, local_head, github_head),
         :ok <- detach_workspaces(clone, "refs/heads/#{branch}") do
      {_output, 0} = Workspace.safe_git(["-C", clone, "update-ref", "refs/heads/#{branch}", github_head])
      Logger.info("remote_runs.ticket_branch_caught_up branch=#{branch} from=#{local_head || "none"} to=#{github_head}")
    end

    :ok
  end

  defp behind?(_clone, head, head), do: false
  defp behind?(_clone, nil, _github_head), do: true

  defp behind?(clone, local_head, github_head),
    do: match?({_output, 0}, Workspace.safe_git(["-C", clone, "merge-base", "--is-ancestor", local_head, github_head]))

  defp commit_of(clone, ref) do
    case Workspace.safe_git(["-C", clone, "rev-parse", "--verify", "--quiet", "#{ref}^{commit}"]) do
      {sha, 0} -> String.trim(sha)
      _none -> nil
    end
  end

  # The workspace root as written and with its links resolved: git names worktrees by their real path.
  defp workspace_roots do
    root = Path.expand(Config.settings!().workspace.root)
    # A root whose links cannot be read (`{:error, _}`) is matched as written only.
    [root, root |> PathSafety.canonicalize() |> elem(1)] |> Enum.filter(&is_binary/1) |> Enum.uniq()
  end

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
