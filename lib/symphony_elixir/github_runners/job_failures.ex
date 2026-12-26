defmodule SymphonyElixir.GitHubRunners.JobFailures do
  @moduledoc """
  Whether a failed GitHub job failed for Symphony's own runner, not for the repository's code: its runner broke, or its VM did
  (`lost` on the runner's row, `SymphonyElixir.Infrastructure.Runner`), or the job filled a disk of its runner's
  (`SymphonyElixir.GitHubRunners.Disks`), or its VM's system killed a process of it for memory
  (`SymphonyElixir.GitHubRunners.MemoryKill`). `describe/1` answers it from the runner's row, never from a job's log, and everything
  that acts on a failed job asks it:

    * `SymphonyElixir.GitHubRunners.Reruns` has GitHub run the job again, once;
    * `SymphonyElixir.MainWorkflows` and `SymphonyElixir.ReleaseBuild` leave it out of a fix ticket;
    * `SymphonyElixir.PrWatch.RunnerFailures` keeps it from counting as a failed check of a pull request.

  GitHub may say that a job failed just before the VM says how its runner ended. A runner that has not ended is waited for,
  two minutes at most from the job's end; after that the failure is read as the code's. `await/2` blocks for it;
  `find/2` and `find_by_job/3` do not: they say `:not_ended`, for the caller to ask again.
  """

  require Logger

  alias SymphonyElixir.GitHubRunners.{Disks, MemoryKill, Runners}
  alias SymphonyElixir.Infrastructure.Entity
  alias SymphonyElixirWeb.ObservabilityPubSub

  # How long the end of a failed job's runner is waited for: its VM says it as the runner ends, about
  # when GitHub says that the job did.
  @runner_end_timeout_ms 120_000
  # What `SymphonyElixir.GitHubRunners.Reruns` keeps on a job it does not run again.
  @no_rerun %{
    "failed_again" => "it had been run again already",
    "left" => "a person decides when it runs again",
    "unreadable" => "GitHub could not show the workflow run"
  }

  @typedoc "Why the job failed, in sentences, or `:not_ended` while its VM has not said how its runner ended."
  @type reason :: String.t() | :not_ended

  @typedoc "A job's failure for its runner: why, and why Symphony does not run it again, nil when it does."
  @type failure :: %{reason: reason(), no_rerun: String.t() | nil}

  @doc "How long the end of a failed job's runner is waited for, from the job's end."
  @spec runner_end_timeout_ms() :: pos_integer()
  def runner_end_timeout_ms, do: @runner_end_timeout_ms

  @doc "Why the failed job of `runner` (its row) failed for the runner, in sentences; nil when it did not."
  @spec describe(Entity.record()) :: String.t() | nil
  def describe(%{lost: true} = runner), do: Enum.join(["The job's runner broke." | List.wrap(runner[:ended_why])], " ")
  def describe(runner), do: describe_shortage(runner[:disks], runner[:memory_kill])

  @doc "What a job was short of on its VM, by its `disks` and `memory_kill`, in sentences: a full disk, memory; nil for nothing."
  @spec describe_shortage([Disks.disk()] | nil, MemoryKill.t() | nil) :: String.t() | nil
  def describe_shortage(disks, memory_kill) do
    case Enum.reject([Disks.describe_full(disks), MemoryKill.describe(memory_kill)], &is_nil/1) do
      [] -> nil
      sentences -> Enum.join(sentences, " ")
    end
  end

  @doc """
  Why the failed job of each runner of `ended_at` (when its job ended, by the runner's id) failed for it, by the runner's id. A
  runner whose job did not fail for it, or that is none of Symphony's, has none; nor has one that has not ended
  `runner_end_timeout_ms/0` after its job.
  """
  @spec find(%{String.t() => DateTime.t() | nil}, DateTime.t()) :: %{String.t() => reason()}
  def find(ended_at, _now) when ended_at == %{}, do: %{}

  def find(ended_at, now) do
    for runner <- Runners.list(), is_map_key(ended_at, runner.id), reason = find_reason(runner, ended_at[runner.id], now), into: %{}, do: {runner.id, reason}
  end

  defp find_reason(%{state: "ended"} = runner, _job_ended_at, _now), do: describe(runner)
  defp find_reason(_runner, nil, _now), do: nil
  defp find_reason(_runner, job_ended_at, now), do: if(DateTime.diff(now, job_ended_at, :millisecond) < @runner_end_timeout_ms, do: :not_ended)

  @doc "As `find/2`, by GitHub's id of each failed job of `ended_at`, with whether Symphony runs it again, as its row among `jobs` says."
  @spec find_by_job([Entity.record()], %{pos_integer() => DateTime.t() | nil}, DateTime.t()) :: %{pos_integer() => failure()}
  def find_by_job(jobs, ended_at, now) do
    jobs = for %{runner_name: name} = job when is_binary(name) <- jobs, is_map_key(ended_at, job.github_job_id), do: job
    reasons = find(Map.new(jobs, &{&1.runner_name, ended_at[&1.github_job_id]}), now)

    for job <- jobs, reason = reasons[job.runner_name], into: %{} do
      {job.github_job_id, %{reason: reason, no_rerun: find_no_rerun(job, reason)}}
    end
  end

  # Whether it failed for its runner at all is not known yet.
  defp find_no_rerun(_job, :not_ended), do: nil

  defp find_no_rerun(job, _reason) do
    refusal = job[:rerun_refusal]

    cond do
      refusal -> "GitHub refused: #{String.trim_trailing(refusal, ".")}"
      job[:rerun] in ["asked", "wanted"] -> nil
      job[:rerun] == "left" -> @no_rerun["left"]
      (job.run_attempt || 1) > 1 -> @no_rerun["failed_again"]
      true -> @no_rerun[job[:rerun]]
    end
  end

  @doc "Whether a person chose not to have Symphony run the job of `failure` again (`SymphonyElixir.GitHubRunners.Reruns.leave/1`)."
  @spec left?(failure()) :: boolean()
  def left?(failure), do: failure.no_rerun == @no_rerun["left"]

  @doc """
  Why the job of each runner of `runner_ids` failed for it, by the runner's id: as `find/2`, but a runner that has not ended is
  waited for, by the notice of its change, `timeout_ms` at most.
  """
  @spec await([String.t()], non_neg_integer()) :: %{String.t() => String.t()}
  def await([], _timeout_ms), do: %{}

  def await(runner_ids, timeout_ms) do
    # Before the first read: an end written between the two is then heard.
    :ok = ObservabilityPubSub.subscribe_ticket_events()
    runners = await_ended(runner_ids, System.monotonic_time(:millisecond) + timeout_ms)
    :ok = ObservabilityPubSub.unsubscribe_ticket_events()
    for %{state: "ended"} = runner <- runners, reason = describe(runner), into: %{}, do: {runner.id, reason}
  end

  @spec await_ended([String.t()], integer()) :: [Entity.record()]
  defp await_ended(runner_ids, until_ms) do
    runners = Enum.filter(Runners.list(), &(&1.id in runner_ids))

    case Enum.reject(runners, &(&1.state == "ended")) do
      [] -> runners
      unended -> await_change(runners, unended, runner_ids, until_ms)
    end
  end

  defp await_change(runners, unended, runner_ids, until_ms) do
    receive do
      {:ticket_event, %{type: "infrastructure.github_runner_changed"}} -> await_ended(runner_ids, until_ms)
    after
      max(until_ms - System.monotonic_time(:millisecond), 0) ->
        Logger.warning("GitHub runners whose job failed did not end, so whether it failed for them is not known runner_ids=#{Enum.map_join(unended, ",", & &1.id)}")
        runners
    end
  end

  @doc "`jobs` of a workflow run (`SymphonyElixir.GitHub.PullRequest.attempt_jobs/4`), each failed one of a runner of `reasons` with its reason (`runner_failure`)."
  @spec put_reasons([map()], %{String.t() => String.t()}) :: [map()]
  def put_reasons(jobs, reasons) do
    Enum.map(jobs, fn job ->
      reason = job.conclusion == "FAILURE" && reasons[job.runner_name]
      if reason, do: Map.put(job, :runner_failure, reason), else: job
    end)
  end
end
