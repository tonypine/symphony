defmodule SymphonyElixir.GitHubRunners.OutsideCode do
  @moduledoc """
  Keeps a stranger's code off the VMs. A public repository takes pull requests from anyone's fork, and their workflows
  ask for the same runners as the repository's own.

  Two things hold it. GitHub must wait for an approval before it runs the workflows of an outside contributor
  (`approval/2`), so that none of their jobs is ever queued by itself; a repository where it does not gets no runner. And a
  job whose code is another repository's gets none either, with every other job whose runner would have all its labels while it
  waits (`SymphonyElixir.GitHubRunners.Demand`): GitHub gives a runner any job whose labels are all among its own, so one started
  for another could get it, even one asking for fewer, such as `self-hosted` alone.
  The runners with all its labels that wait already are taken away from GitHub at the same look
  (`SymphonyElixir.GitHubRunners.Runners.withdraw_free_runners/5`), as are those of a job whose code is not read yet. GitHub may
  give the job to one in the moment before Symphony hears of it: the approval is what keeps that from happening.
  """

  alias SymphonyElixir.GitHubRunners.Api

  @doc "Whether GitHub asks for an approval before it runs the workflows of any outside contributor of `github`: `:ok`, or why it gets no runner."
  @spec approval(String.t(), keyword()) :: :ok | {:error, String.t()}
  def approval(github, opts) do
    with {:ok, %{"private" => private?}} <- Api.call(github, "", [], opts),
         {:ok, %{} = policy} <- Api.call(github, policy_path(private?), [], opts) do
      if asked?(private?, policy), do: :ok, else: {:error, sentence(private?)}
    else
      {:ok, _unread} -> {:error, "GitHub did not say whether outside contributors need an approval."}
      {:error, reason} -> {:error, Api.sentence(reason)}
    end
  end

  defp policy_path(true), do: "actions/permissions/fork-pr-workflows-private-repos"
  defp policy_path(false), do: "actions/permissions/fork-pr-contributor-approval"

  defp asked?(false, policy), do: policy["approval_policy"] == "all_external_contributors"
  defp asked?(true, policy), do: policy["run_workflows_from_fork_pull_requests"] == false or policy["require_approval_for_fork_pr_workflows"] == true

  defp sentence(false), do: ~s(Set "Require approval for all external contributors" in the repository's Actions settings on GitHub.)
  defp sentence(true), do: ~s(Set "Require approval for fork pull request workflows" in the repository's Actions settings on GitHub.)
end
