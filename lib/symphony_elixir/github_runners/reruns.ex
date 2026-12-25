defmodule SymphonyElixir.GitHubRunners.Reruns do
  @moduledoc """
  A job whose runner broke, or whose VM did, or that filled a disk of its runner's (`SymphonyElixir.GitHubRunners.Disks`), runs
  again: once, when GitHub has called it failed and its workflow run is over, since GitHub reruns no job before. The disk it filled
  went with its runner, so it starts on an empty one. A job on its second attempt already is left failed; when it filled a disk,
  `infrastructure.github_job_not_rerun` says so on the infrastructure stream, with the disk.

  A job whose workflow Symphony has not read yet is neither rerun nor asked about: it may be a release's. A release's job is never rerun by itself,
  as it may have published something before it broke: Symphony asks a person
  (`SymphonyElixir.Questions`, step `github_job:<row id>`). The release of Symphony's own repository is asked about by
  `SymphonyElixir.ReleaseBuild`, as any failure of it is.

  Its workflow run is read again at each look. When GitHub answers 404 for it, or it could not be read three times (counted on
  the job, so a restart goes on from them), the job is not run again and no person is asked:
  `infrastructure.github_job_not_rerun` says so on the infrastructure stream, with the cause.
  """

  require Logger

  alias SymphonyElixir.{BuildInfo, Questions, TicketEvents}
  alias SymphonyElixir.GitHub.Repo, as: GitHubRepo
  alias SymphonyElixir.GitHubRunners.{Api, Demand, Disks, Jobs, Runners}
  alias SymphonyElixir.Infrastructure.{GitHubJob, Store}

  @asker %{kind: :rule, name: "github_runners"}
  @most_workflow_read_failures 3

  @doc "Reruns, or asks about, each job of `repositories` (key and GitHub name) that had a broken runner or a full disk."
  @spec look([%{key: String.t(), github: String.t()}], keyword()) :: :ok
  def look(repositories, opts) do
    runners = Runners.list()
    # What each job that filled a disk of its runner's filled, by the runner's id, which is its name on GitHub.
    full = for runner <- runners, sentence = Disks.describe_full(runner[:disks]), into: %{}, do: {runner.id, sentence}
    broken = MapSet.new(for(%{lost: true, id: id} <- runners, do: id) ++ Map.keys(full))
    githubs = Map.new(repositories, &{&1.key, &1.github})
    for {%{workflow_path: nil} = job, github} <- list_broken_jobs(broken, githubs), do: read_workflow(job, github, opts)

    # A job whose workflow is not read yet may be a release's: it waits for the next look.
    for {job, github} <- list_broken_jobs(broken, githubs), job.workflow_path != nil do
      rerun_or_ask(job, full[job.runner_name], github, opts)
    end

    :ok
  end

  # The failed jobs of the `broken` runners that were not rerun yet, each with its repository's GitHub name.
  defp list_broken_jobs(broken, githubs) do
    for %{state: "completed", conclusion: "failure", runner_name: name, rerun: rerun} = job <- Jobs.list(),
        rerun in [nil, "question"],
        name in broken,
        github = githubs[job.repository_id],
        do: {job, github}
  end

  defp rerun_or_ask(job, full, github, opts) do
    cond do
      (job.run_attempt || 1) > 1 -> if full, do: tell_full_again(job, full, github)
      not Demand.release?(job) -> rerun(job, github, opts)
      own?(github, opts) -> :ok
      true -> ask(job, full, github, opts)
    end
  end

  # An empty disk was too small for it, or its job fills any: a third attempt would end the same way.
  defp tell_full_again(job, full, github) do
    Logger.warning("A GitHub job run again already filled its disk github_job_id=#{job.github_job_id} repository=#{github} run_attempt=#{job.run_attempt} reason=#{full}")
    update(job, %{rerun: "disk_full"}, [build_not_rerun_event(job, %{cause: full, run_attempt: job.run_attempt})])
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

  # GitHub refuses while the job's run goes on: it is asked again at the next look.
  defp rerun(job, github, opts) do
    case Api.call(github, "actions/jobs/#{job.github_job_id}/rerun", ["--method", "POST"], opts) do
      {:ok, _empty} ->
        Logger.info("Reran a GitHub job whose runner broke github_job_id=#{job.github_job_id} repository=#{github}")
        mark(job, "asked")

      {:error, reason} ->
        keep_refusal(job, reason, "github_job_id=#{job.github_job_id} repository=#{github} reason=#{Api.sentence(reason)}")
    end
  end

  # GitHub refuses while the run goes on. Any other refusal stays until a person changes something: it is kept on
  # the job, and said once while GitHub says the same.
  defp keep_refusal(job, reason, fields) do
    refusal = cause(reason)

    cond do
      refusal =~ "already running" -> Logger.info("GitHub does not rerun the job yet #{fields}")
      Map.get(job, :rerun_refusal) == refusal -> :ok
      true -> refuse(job, refusal, fields)
    end
  end

  defp refuse(job, refusal, fields) do
    Logger.warning("GitHub refused to rerun the job #{fields}")
    update(job, %{rerun_refusal: refusal}, [])
  end

  defp ask(%{rerun: nil} = job, full, github, _opts) do
    case Questions.ask(:symphony, request(job, full, github), asked_by: @asker, step: step(job)) do
      {:ok, _question} -> mark(job, "question")
      {:error, reason} -> Logger.warning("Could not ask about the release job github_job_id=#{job.github_job_id} reason=#{inspect(reason)}")
    end
  end

  defp ask(job, _full, github, opts) do
    case Enum.find(Questions.answered(:symphony), &(&1.step == step(job))) do
      %{answer: %{option: 1}} -> rerun(job, github, opts)
      _open_or_left -> :ok
    end
  end

  defp step(job), do: "github_job:" <> job.id

  defp request(job, full, github) do
    %{
      title: "#{github}'s release broke off",
      question: "#{if full, do: "\"#{job.name}\" failed. #{full}", else: "The VM running \"#{job.name}\" broke before the job ended."} Should Symphony run it again?",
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
