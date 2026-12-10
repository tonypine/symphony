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

  A branch Symphony cannot read or check out (not pushed yet, no clone of the repository) refuses
  the pull request with nothing held: the run pushes, then asks again.
  """

  require Logger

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
         {:ok, head} <- git(clone, ["rev-parse", "--verify", "--quiet", "refs/heads/#{branch}^{commit}"]),
         {:ok, gated} <- in_checkout(clone, head, &enforce(issue, &1, opts)) do
      with :allow <- gated, do: {:ok, head}
    else
      {:error, reason} ->
        Logger.warning(
          "remote_runs.pull_request_refused issue_id=#{issue_id} issue_identifier=#{Map.get(issue, :identifier)} " <>
            "branch=#{branch} reason=#{inspect(reason)}"
        )

        {:blocked, unreadable(branch)}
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

  defp unreadable(branch) do
    DependencyGate.failure_response(
      "run_branch_unavailable",
      "Pull request creation is refused because Symphony could not read the run's branch. Push it, then open the pull request again.",
      %{"branch" => branch}
    )
  end
end
