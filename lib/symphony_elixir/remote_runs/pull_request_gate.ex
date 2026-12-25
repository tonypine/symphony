defmodule SymphonyElixir.RemoteRuns.PullRequestGate do
  @moduledoc """
  The dependency gate a remote run's pull request passes before it is opened
  (`SymphonyElixir.RemoteRuns.ForwardedTools`), as a local run's does (`SymphonyElixir.DependencyGate`).

  A remote run's work reaches Symphony as the branch it pushed through the git endpoint
  (`SymphonyElixir.RemoteRuns.GitEndpoint`), which lands it at `refs/heads/<branch>` in Symphony's
  managed clone of the repository (`SymphonyElixir.ManagedClone`). The gate reads that branch's head,
  checks it out on its own in a detached worktree of the clone, and audits it against the
  repository's base (`SymphonyElixir.DependencyAudit`); the worktree is removed after. A hold or a
  failed audit pauses the ticket on its question, as on the Mac (`DependencyGate.enforce_pr_create/3`).
  The head it read is the one the pull request's handoff is bound to.

  A branch that is not there yet refuses the pull request with nothing held, saying that Symphony
  pushes it at the run's handoff step (`SymphonyElixir.AgentTools.FailureAnswer`). So does one Symphony
  cannot read or check out (no clone of the repository), saying that instead.
  """

  require Logger

  alias SymphonyElixir.AgentTools.FailureAnswer
  alias SymphonyElixir.{DependencyGate, Workspace}

  @tool "github_create_pull_request"

  @doc """
  Gates the pull request of `issue` (`id`, `identifier`) from `branch` in the clone at `clone`:
  `{:ok, head}` with the head it audited, or `{:blocked, failure}` with the failure response the
  tool returns. `opts` go to `DependencyGate.build/4` (`settings`, `dependency_audit_module`, ...).
  """
  @spec check(map(), Path.t() | nil, String.t(), keyword()) :: {:ok, String.t()} | {:blocked, map()}
  def check(%{id: issue_id} = issue, clone, branch, opts) when is_binary(branch) do
    with {:ok, clone} <- cloned(clone),
         {:ok, head} <- pushed_head(clone, branch),
         {:ok, gated} <- in_checkout(clone, head, &enforce(issue, &1, opts)) do
      with :allow <- gated, do: {:ok, head}
    else
      {:error, reason} ->
        Logger.warning(
          "remote_runs.pull_request_refused issue_id=#{issue_id} issue_identifier=#{Map.get(issue, :identifier)} " <>
            "branch=#{branch} reason=#{inspect(reason)}"
        )

        {:blocked, refused(reason, branch)}
    end
  end

  # `--quiet` prints nothing and ends with status 1 for a branch that is not there.
  defp pushed_head(clone, branch) do
    case git(clone, ["rev-parse", "--verify", "--quiet", "refs/heads/#{branch}^{commit}"]) do
      {:error, {:git_failed, 1, ""}} -> {:error, :branch_not_pushed}
      answer -> answer
    end
  end

  defp enforce(issue, checkout, opts) do
    gate = DependencyGate.build(checkout, issue, Keyword.get(opts, :settings), opts)
    DependencyGate.enforce_pr_create(@tool, gate, "remote run")
  end

  defp cloned(clone) when is_binary(clone) do
    if File.dir?(Path.join(clone, ".git")), do: {:ok, clone}, else: {:error, :not_cloned}
  end

  defp cloned(_clone), do: {:error, :not_cloned}

  defp in_checkout(clone, head, fun) do
    checkout = Path.join(System.tmp_dir!(), "symphony-pull-request-gate-#{System.unique_integer([:positive])}")

    try do
      with {:ok, _output} <- git(clone, ["worktree", "add", "--detach", "--quiet", checkout, head]) do
        {:ok, fun.(checkout)}
      end
    after
      git(clone, ["worktree", "remove", "--force", checkout])
      File.rm_rf(checkout)
    end
  end

  defp git(clone, args) do
    case Workspace.safe_git("git", args, cd: clone, stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, status} -> {:error, {:git_failed, status, String.trim(output)}}
    end
  end

  defp refused(:branch_not_pushed, branch) do
    %{"code" => code, "message" => message} = FailureAnswer.answer({:branch_not_on_github, branch, :handoff_step})
    DependencyGate.failure_response(code, message, %{"branch" => branch})
  end

  defp refused(_unreadable, branch) do
    DependencyGate.failure_response(
      "run_branch_unavailable",
      "Symphony could not read the run's branch in its own clone of the repository, so no pull request was opened. Its log has the details; try again once.",
      %{"branch" => branch}
    )
  end
end
