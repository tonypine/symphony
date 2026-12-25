defmodule SymphonyElixir.PrWatch.RunnerFailures do
  @moduledoc """
  The checks of a pull request's head that failed for Symphony's own runner, not for the code
  (`SymphonyElixir.GitHubRunners.JobFailures`): the PR and CI watcher never counts one as a failed check, so it
  neither reruns it (R22) nor sends it to CI Fix (R21).

  `settle/4` marks them (`runner_failure` on the check):

    * one Symphony has GitHub run again (`SymphonyElixir.GitHubRunners.Reruns`), and one whose VM has not said yet how its
      runner ended, reads as a check that waits: its rerun is still to report. So does one GitHub was asked to run again and
      dropped from the head's checks until the new attempt is queued;
    * one Symphony does not run again stays failed, marked. So does another failed check of its workflow run that only sums it
      up, as a gate that needs it: the log of each job of the run says it, read as for a run on `main`
      (`SymphonyElixir.GitHub.FailedJobs.reject_runner_failures/3`).

  Any other check is left as it was, and judged as any failure.
  """

  require Logger

  alias SymphonyElixir.GitHub.{FailedJobs, PullRequest}
  alias SymphonyElixir.GitHubRunners.{JobFailures, Jobs}
  alias SymphonyElixir.PrDecision.Facts

  @typedoc "The `runner_failure` of a check: the failure of its job, or `:sums_up` for one that only sums such a failure up."
  @type mark :: JobFailures.failure() | :sums_up

  @doc """
  `checks` of the head `head_sha` of `repo` (`owner/name`, or `host/owner/name`), as the moduledoc says. `opts`: `:now` (when
  the read is made), and those of `gh`.
  """
  @spec settle([PullRequest.ci_check()], String.t(), String.t() | nil, keyword()) :: [PullRequest.ci_check()]
  def settle(checks, repo, head_sha, opts) do
    case Jobs.fetch() do
      {:ok, jobs} ->
        ended_at = for check <- checks, failed_job?(check), into: %{}, do: {check.job_id, check.completed_at}
        failures = JobFailures.find_by_job(jobs, ended_at, now(opts))

        checks
        |> Enum.map(&mark(&1, failures[&1.job_id]))
        |> mark_sums(repo, opts)
        |> Kernel.++(list_dropped(jobs, checks, head_sha, now(opts)))

      {:error, _reason} ->
        checks
    end
  end

  defp now(opts), do: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

  # A cancelled or timed out job is not one Symphony runs again (`SymphonyElixir.GitHubRunners.Reruns`).
  defp failed_job?(check), do: is_integer(check.job_id) and check.conclusion == "FAILURE"

  defp mark(check, nil), do: check

  defp mark(check, %{no_rerun: nil} = failure),
    do: Map.merge(check, %{status: "QUEUED", conclusion: nil, completed_at: nil, runner_failure: failure})

  defp mark(check, failure), do: Map.put(check, :runner_failure, failure)

  # The failed checks of a run that only sum up a job Symphony does not run again.
  defp mark_sums(checks, repo, opts) do
    run_ids = for %{runner_failure: %{no_rerun: why}} = check <- checks, is_binary(why), uniq: true, do: check.run_id
    unmarked_failure? = &(not is_map_key(&1, :runner_failure) and PullRequest.check_result(&1) == :failed)
    may_sum? = &(&1.run_id in run_ids and unmarked_failure?.(&1))
    own = checks |> Enum.filter(may_sum?) |> Enum.map(& &1.run_id) |> Enum.uniq() |> Map.new(&{&1, read_own_failures(&1, repo, opts)})
    Enum.map(checks, &if(may_sum?.(&1) and &1.name not in own[&1.run_id], do: Map.put(&1, :runner_failure, :sums_up), else: &1))
  end

  # The names of the run's jobs that failed for the code. While they can't be read none is known to,
  # and the next read asks again.
  defp read_own_failures(run_id, repo, opts) do
    case PullRequest.attempt_jobs(repo, run_id, nil, opts) do
      {:ok, jobs} ->
        reasons = jobs |> Map.new(&{&1.runner_name, nil}) |> JobFailures.find(now(opts))
        for job <- FailedJobs.reject_runner_failures(repo, JobFailures.put_reasons(jobs, reasons), opts), do: job.name

      {:error, reason} ->
        Logger.warning("PR watch could not read which jobs of a run failed for their runner repository=#{repo} run_id=#{run_id} reason=#{inspect(reason)}")
        []
    end
  end

  # GitHub lists no check of a job it was asked to run again until the new attempt is queued: its head
  # is not green meanwhile.
  defp list_dropped(jobs, checks, head_sha, now) do
    names = Enum.map(checks, & &1.name)

    for %{rerun: "asked", head_sha: ^head_sha, name: name} = job when is_binary(name) <- jobs, name not in names do
      %{
        name: name,
        status: "QUEUED",
        conclusion: nil,
        details_url: job.url,
        workflow_name: job.workflow,
        run_id: Integer.to_string(job.run_id),
        run_attempt: nil,
        job_id: nil,
        started_at: nil,
        completed_at: nil,
        runner_failure: %{reason: find_reason(job, now), no_rerun: nil}
      }
    end
  end

  # Its runner's row may be gone since GitHub was asked.
  defp find_reason(job, now), do: Map.get(JobFailures.find(%{job.runner_name => nil}, now), job.runner_name, "The job's runner failed.")

  @doc """
  What the watcher's facts say of the runner failures among `checks` (`t:SymphonyElixir.PrDecision.Facts.runner_failure/0`):
  those Symphony runs again (`:awaited`), or those it does not (`:not_rerun`); nil for none.
  """
  @spec describe([PullRequest.ci_check()], :awaited | :not_rerun) :: Facts.runner_failure() | nil
  def describe(checks, kind) do
    failures = for %{runner_failure: %{} = failure, name: name} <- checks, do: {name, failure}

    case Enum.filter(failures, fn {_name, %{no_rerun: why}} -> is_nil(why) == (kind == :awaited) end) do
      [] ->
        nil

      failed ->
        # Of several, the one whose runner's end is known tells the most.
        {_name, failure} = Enum.find(failed, hd(failed), fn {_name, %{reason: reason}} -> is_binary(reason) end)
        %{checks: failed |> Enum.map(&elem(&1, 0)) |> Enum.uniq(), reason: if(is_binary(failure.reason), do: failure.reason), no_rerun: failure.no_rerun}
    end
  end
end
