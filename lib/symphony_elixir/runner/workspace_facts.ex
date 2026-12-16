defmodule SymphonyElixir.Runner.WorkspaceFacts do
  @moduledoc """
  The runner's last step of every run, whatever its outcome: it leaves the sandbox's clone as the
  outcome asks, then reads the facts Symphony decides from after the run
  (`SymphonyElixir.RemoteRuns.FinishedRun`). They travel in `run.finished` as its `workspace`.

    * `failed` - the run did not finish its work: its uncommitted changes are committed
      (`WIP: parked by Symphony`) and the branch is pushed through Symphony's git endpoint, so the
      work is never only in the sandbox. A push the endpoint refuses leaves the commit in the sandbox,
      and the facts say so (`unpushed_commits`).
    * `stopped` - a person stopped it: the changes are committed in the sandbox only, and the next
      run of the ticket continues from them.
    * `passed` - the walk pushed what it handed off. What it left uncommitted after the handoff is
      committed and pushed as a failed run's is, so no work stays only in the sandbox.

  The facts: `start_head` (the head the walk started from), `head`, `pushed_head` (the branch's head
  on Symphony's remote, as the clone last saw it), `clean`, `unpushed_commits` and `took_base` (the
  head moved past `start_head` only by taking the base branch in). A fact the clone can't give is
  left out; `clean`, `unpushed_commits` and `took_base` are always there.

  A QA pass writes its evidence in the same clone (`qa-evidence/`), and a later run of the ticket
  finds it there. It is Symphony's, never the ticket's work: every run has the clone's git ignore it
  before its first step (`ignore_evidence/1`), so no commit takes it and no fact counts it, and a QA
  run starts with it cleared (`clear_evidence/1`).
  """

  require Logger

  alias SymphonyElixir.Runner.Git
  alias SymphonyElixir.WorkspaceHead

  @typedoc "The sandbox's clone: its folder, its branch, the base branch and the run token reader."
  @type clone :: %{workspace: Path.t(), branch: String.t() | nil, base_branch: String.t(), run_token: Git.run_token()}

  @typedoc "What `leave/3` answers; the keys `run.finished` takes as its `workspace`."
  @type facts :: %{
          optional(:start_head) => String.t(),
          optional(:head) => String.t(),
          optional(:pushed_head) => String.t(),
          clean: boolean(),
          unpushed_commits: non_neg_integer(),
          took_base: boolean()
        }

  @ignored_evidence "/qa-evidence/"

  @doc "Has git ignore the QA evidence in `workspace`'s clone (its `info/exclude`, which no commit carries)."
  @spec ignore_evidence(Path.t()) :: :ok
  def ignore_evidence(workspace) do
    with {:ok, path} <- Git.run(["rev-parse", "--git-path", "info/exclude"], workspace, nil),
         exclude = path |> String.trim() |> Path.expand(workspace),
         listed = lines(exclude),
         false <- @ignored_evidence in listed,
         :ok <- File.mkdir_p(Path.dirname(exclude)),
         :ok <- File.write(exclude, Enum.map_join(listed ++ [@ignored_evidence], &(&1 <> "\n"))) do
      :ok
    else
      true -> :ok
      {:error, reason} -> Logger.warning("QA evidence in #{workspace} is not ignored by git, so a commit can take it: #{inspect(reason)}")
    end
  end

  @doc """
  Clears the QA evidence an earlier pass left in `workspace`'s clone, which is not the next pass's:
  all but files the repository tracks there, whose removal the next coding run would commit. A pass
  that goes on after a restart puts its own back after this (`SymphonyElixir.QaAgent.Steps`).
  """
  @spec clear_evidence(Path.t()) :: :ok
  def clear_evidence(workspace) do
    with {:error, reason} <- Git.run(["clean", "-ffdxq", "--", "qa-evidence"], workspace, nil) do
      Logger.warning("The evidence an earlier QA pass left in #{workspace} could not be cleared: #{inspect(reason)}")
    end

    :ok
  end

  defp lines(path) do
    case File.read(path) do
      {:ok, content} -> String.split(content, "\n", trim: true)
      {:error, _none} -> []
    end
  end

  @doc "Leaves `clone` as a run that ended with `outcome` should, and answers its facts."
  @spec leave(clone(), String.t(), String.t() | nil) :: facts()
  def leave(clone, outcome, start_head) do
    save(clone, outcome)
    read(clone, start_head)
  end

  defp save(clone, outcome) when outcome in ["failed", "passed"] do
    _committed = WorkspaceHead.commit_worktree(clone.workspace, nil)
    if is_binary(clone.branch) and unpushed_commits(clone) > 0, do: push(clone)
    :ok
  end

  defp save(clone, "stopped") do
    _committed = WorkspaceHead.commit_worktree(clone.workspace, nil)
    :ok
  end

  # A refused push is a fact the facts carry (`unpushed_commits`), not an error of the run's end.
  defp push(clone) do
    _pushed_or_refused = Git.push_branch(clone.workspace, clone.branch, clone.run_token)
    :ok
  end

  defp read(clone, start_head) do
    head = WorkspaceHead.read(clone.workspace, nil)

    %{
      start_head: start_head,
      head: head,
      pushed_head: pushed_head(clone),
      clean: clean?(clone),
      unpushed_commits: unpushed_commits(clone),
      took_base: is_binary(head) and WorkspaceHead.took_base_only?(clone.workspace, nil, start_head, "origin/#{clone.base_branch}")
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp pushed_head(%{branch: branch} = clone) when is_binary(branch) do
    case git(clone, ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{branch}"]) do
      {:ok, sha} -> String.trim(sha)
      {:error, _none} -> nil
    end
  end

  defp pushed_head(_clone), do: nil

  # A clone whose changes can't be read is not clean: Symphony then never takes the run for one
  # that changed nothing.
  defp clean?(clone), do: match?(%{changed_files: 0}, WorkspaceHead.progress(clone.workspace, nil))

  defp unpushed_commits(clone) do
    case WorkspaceHead.progress(clone.workspace, nil) do
      %{unpushed_commits: count} -> count
      nil -> 0
    end
  end

  defp git(clone, args) do
    if File.dir?(clone.workspace), do: Git.run(args, clone.workspace, nil), else: {:error, :no_clone}
  end
end
