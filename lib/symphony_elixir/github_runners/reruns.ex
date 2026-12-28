defmodule SymphonyElixir.GitHubRunners.Reruns do
  @moduledoc """
  A job whose runner broke, or whose VM did, or that filled a disk of its runner's (`SymphonyElixir.GitHubRunners.Disks`), runs
  again: once, when GitHub has called it failed and its workflow run is over, since GitHub reruns no job before. Several of one
  workflow run, as when a VM went down with them, are run again by one request: a rerun starts a new attempt of the run, and GitHub
  reruns no job of an earlier one. So a job whose run has a later attempt is not run again either. The disk it filled
  went with its runner, so it starts on an empty one. A job that had been run again already is left failed, and
  `infrastructure.github_job_not_rerun` says so on the infrastructure stream, with why it failed. The same event says that GitHub
  refused to run a job again, once while GitHub says the same, with its HTTP status and its words; the next look asks again.

  A person who is asked about the check of a pull request (rule R19c, `SymphonyElixir.PrDecision`) has it run again with
  `request/1`, whatever its attempt: the next look reruns it as any other. `leave/1` is their other answer: no look does.

  A job whose workflow Symphony has not read yet is neither rerun nor asked about: it may be a release's. A release's job is never rerun by itself,
  as it may have published something before it broke: Symphony asks a person
  (`SymphonyElixir.Questions`, step `github_job:<row id>`). The release of Symphony's own repository is asked about by
  `SymphonyElixir.ReleaseBuild`, as any failure of it is.

  Its workflow run is read again at each look. When GitHub answers 404 for it, or it could not be read three times (counted on
  the job, so a restart goes on from them), the job is not run again and no person is asked:
  `infrastructure.github_job_not_rerun` says so on the infrastructure stream, with the cause.
  """

  require Logger

  alias SymphonyElixir.{BuildInfo, GitHubRunners, Questions, TicketEvents}
  alias SymphonyElixir.GitHub.Repo, as: GitHubRepo
  alias SymphonyElixir.GitHubRunners.{Api, Demand, JobFailures, Jobs, Runners}
  alias SymphonyElixir.HumanActions.PlainWords
  alias SymphonyElixir.Infrastructure.{GitHubJob, Store}

  @asker %{kind: :rule, name: "github_runners"}
  @most_workflow_read_failures 3

  @doc "Reruns, or asks about, each job of `repositories` (key and GitHub name) that had a broken runner or a full disk."
  @spec look([%{key: String.t(), github: String.t()}], keyword()) :: :ok
  def look(repositories, opts) do
    # Why the job of each failed for it, by the runner's id, which is its name on GitHub.
    reasons = for runner <- Runners.list(), reason = JobFailures.describe(runner), into: %{}, do: {runner.id, reason}
    githubs = Map.new(repositories, &{&1.key, &1.github})

    for {%{workflow_path: nil, rerun: rerun} = job, github} when rerun != "wanted" <- list_failed_jobs(reasons, githubs) do
      read_workflow(job, github, opts)
    end

    # A job whose workflow is not read yet may be a release's: it waits for the next look.
    # What a person asked for waits for nothing.
    due =
      for {job, github} <- list_failed_jobs(reasons, githubs),
          job.workflow_path != nil or job.rerun == "wanted",
          decide(job, reasons[job.runner_name], github, opts) == :rerun,
          do: {job, github}

    going_on = for %{state: state} = job <- Jobs.list(), state != "completed", into: MapSet.new(), do: run(job)

    due_by_run = Enum.group_by(due, fn {job, _github} -> run(job) end)

    for {run, [{_job, github} | _others] = broken} <- due_by_run, run not in going_on do
      broken |> Enum.map(&elem(&1, 0)) |> rerun(github, opts)
    end

    :ok
  end

  defp run(job), do: {job.repository_id, job.run_id}

  @doc "Has the next look rerun the jobs `github_job_ids`, which GitHub knows by these ids: a person asked for it."
  @spec request([pos_integer()]) :: :ok
  def request(github_job_ids) do
    mark_all(github_job_ids, "wanted")
    GitHubRunners.wake()
  end

  @doc "Leaves the jobs `github_job_ids` failed: a person chose it, so no look reruns them."
  @spec leave([pos_integer()]) :: :ok
  def leave(github_job_ids), do: mark_all(github_job_ids, "left")

  defp mark_all(github_job_ids, rerun) do
    for job <- Jobs.list("completed"), job.github_job_id in github_job_ids, do: mark(job, rerun)
    :ok
  end

  # The jobs a person asked for, and those of a run's last attempt that failed for a runner of `reasons` and were not
  # rerun yet, each with its repository's GitHub name.
  defp list_failed_jobs(reasons, githubs) do
    jobs = Jobs.list()
    last_attempts = jobs |> Enum.group_by(&run/1, &attempt/1) |> Map.new(fn {run, attempts} -> {run, Enum.max(attempts)} end)

    for %{state: "completed", conclusion: "failure", runner_name: name, rerun: rerun} = job <- jobs,
        rerun == "wanted" or (rerun in [nil, "question"] and is_map_key(reasons, name) and attempt(job) == last_attempts[run(job)]),
        github = githubs[job.repository_id],
        do: {job, github}
  end

  defp attempt(job), do: job.run_attempt || 1

  # `:rerun` when the job is to be run again now; else what keeps it from it is said, or asked of a person.
  defp decide(job, reason, github, opts) do
    cond do
      job.rerun == "wanted" -> :rerun
      attempt(job) > 1 -> tell_failed_again(job, reason, github)
      not Demand.release?(job) -> :rerun
      own?(github, opts) -> :ok
      true -> ask(job, reason, github)
    end
  end

  # Two runners failed it, or an empty disk was too small for it: a third attempt would likely end the same way.
  defp tell_failed_again(job, reason, github) do
    Logger.warning("A GitHub job run again already failed for its runner github_job_id=#{job.github_job_id} repository=#{github} run_attempt=#{job.run_attempt} reason=#{reason}")
    update(job, %{rerun: "failed_again"}, [build_not_rerun_event(job, %{cause: reason, run_attempt: job.run_attempt})])
  end

  # Its queued delivery, which has it read, may have been lost.
  defp read_workflow(job, github, opts) do
    case Jobs.read_runs(github, [job], opts) do
      :ok -> :ok
      {:error, reason} -> count_read_failure(job, github, reason)
    end
  end

  # A run GitHub no longer has is never read: the job is given up at once, else after a few failed looks.
  defp count_read_failure(job, github, reason) do
    failures = (job[:workflow_read_failures] || 0) + 1
    fields = "github_job_id=#{job.github_job_id} repository=#{github} reason=#{Api.sentence(reason)}"

    if Api.status(reason) == 404 or failures >= @most_workflow_read_failures do
      give_up(job, failures, cause(reason))
      Logger.warning("A GitHub job whose runner broke is not run again: its workflow run could not be read #{fields}")
    else
      update(job, %{workflow_read_failures: failures}, [])
      Logger.warning("The workflow of a job whose runner broke could not be read #{fields}")
    end
  end

  defp give_up(job, failures, cause) do
    update(job, %{rerun: "unreadable", workflow_read_failures: failures}, [build_not_rerun_event(job, %{cause: cause})])
  end

  defp build_not_rerun_event(job, why) do
    payload = %{github_job_id: job.github_job_id, repository_id: job.repository_id, name: job.name} |> Map.merge(why) |> Map.reject(&match?({_key, nil}, &1))
    {:ok, event} = TicketEvents.build_subject(:infrastructure, "infrastructure.github_job_not_rerun", payload, [])
    event
  end

  # What GitHub answered, in its own words: `gh`'s last line.
  defp cause({:gh_failed, _args, _status, output}) when is_binary(output), do: output |> String.split("\n", trim: true) |> List.last("") |> String.slice(0, 300)
  defp cause(reason), do: reason |> Api.sentence() |> String.trim_trailing(".")

  defp own?(github, opts) do
    own = opts |> Keyword.get_lazy(:build, &BuildInfo.current/0) |> Map.get(:repo) |> GitHubRepo.gh_repo_from_url()
    GitHubRepo.same?(own, github)
  end

  # `jobs` are of one workflow run. GitHub refuses while the run goes on: it is asked again at the next look.
  defp rerun(jobs, github, opts) do
    answer = Api.call(github, rerun_path(jobs), ["--method", "POST"], opts)

    for job <- jobs do
      fields = "github_job_id=#{job.github_job_id} repository=#{github}"

      case answer do
        {:ok, _empty} ->
          Logger.info("Reran a GitHub job whose runner broke #{fields}")
          mark(job, "asked")

        {:error, reason} ->
          judge_refusal(job, reason, "#{fields} reason=#{Api.sentence(reason)}")
      end
    end
  end

  # A job of the run that failed by itself is run again with several that broke: GitHub has no request for some of them.
  defp rerun_path([job]), do: "actions/jobs/#{job.github_job_id}/rerun"
  defp rerun_path([job | _others]), do: "actions/runs/#{job.run_id}/rerun-failed-jobs"

  # While the run goes on, and when GitHub could not answer, the next look asks again. A refusal stays until a person
  # changes something: it is kept on the job, and said once while GitHub says the same.
  defp judge_refusal(job, reason, fields) do
    case judge(reason) do
      :running -> Logger.info("GitHub does not rerun the job yet #{fields}")
      {:unanswered, _why} -> Logger.warning("GitHub could not be asked to rerun the job #{fields}")
      {:refused, refusal} -> if job[:rerun_refusal] != refusal, do: keep_refusal(job, refusal, Api.status(reason), fields)
    end
  end

  # Why GitHub reran nothing. Past its rate limit it has not judged the rerun: that is no refusal of it.
  defp judge(reason) do
    refusal = cause(reason)

    cond do
      refusal =~ "already running" -> :running
      Api.status(reason) not in 400..499 or refusal =~ ~r/rate limit/i -> {:unanswered, refusal}
      true -> {:refused, refusal}
    end
  end

  @doc """
  Has GitHub run the failed and cancelled jobs of the workflow run `run_id` of the repository `github` again, whoever's runners they ran on, with the jobs
  that waited for them: a person asked for it. `:running` when the run still goes on; else why not, in GitHub's words.
  """
  @spec rerun_failed_jobs(String.t(), String.t(), keyword()) :: :ok | :running | {:refused | :unanswered, String.t()}
  def rerun_failed_jobs(github, run_id, opts) do
    case Api.call(github, "actions/runs/#{run_id}/rerun-failed-jobs", ["--method", "POST"], opts) do
      {:ok, _empty} -> :ok
      {:error, reason} -> judge(reason)
    end
  end

  defp keep_refusal(job, refusal, http_status, fields) do
    Logger.warning("GitHub refused to rerun the job #{fields}")
    update(job, %{rerun_refusal: refusal}, [build_not_rerun_event(job, %{cause: refusal, http_status: http_status})])
  end

  defp ask(%{rerun: nil} = job, reason, github) do
    case Questions.ask(:symphony, request(job, reason, github), asked_by: @asker, step: step(job)) do
      {:ok, _question} -> mark(job, "question")
      {:error, error} -> Logger.warning("Could not ask about the release job github_job_id=#{job.github_job_id} reason=#{inspect(error)}")
    end
  end

  defp ask(job, _reason, _github) do
    case Enum.find(Questions.answered(:symphony), &(&1.step == step(job))) do
      %{answer: %{option: 1}} -> :rerun
      _open_or_left -> :ok
    end
  end

  defp step(job), do: "github_job:" <> job.id

  defp request(job, reason, github) do
    %{
      title: "#{github}'s release broke off",
      question: "\"#{PlainWords.scrub(job.name)}\" failed. #{PlainWords.scrub(reason)} Should Symphony run it again?",
      why: "It may have published something before it broke, so Symphony doesn't run it again by itself. The workflow's page on GitHub has its log.",
      if_unanswered: "The release stays failed.",
      options: [
        %{label: "Run it again", effect: "GitHub runs the job again, and those after it", recommended: true, tradeoffs: [%{kind: "good", text: "the release goes on"}]},
        %{label: "Leave it", effect: "The release stays failed", tradeoffs: [%{kind: "cost", text: "nothing is released until you run it on GitHub"}]}
      ],
      recommendation_reason: "A release that published only a part is finished by running it again."
    }
  end

  defp mark(job, rerun), do: update(job, %{rerun: rerun, rerun_refusal: nil}, [])

  defp update(job, changes, events), do: {:ok, _job, _events} = Store.write(fn -> with({:ok, job} <- Store.update(GitHubJob, job.id, changes, DateTime.utc_now()), do: {:ok, job, events}) end)
end
