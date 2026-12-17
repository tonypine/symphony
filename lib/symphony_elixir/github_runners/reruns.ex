defmodule SymphonyElixir.GitHubRunners.Reruns do
  @moduledoc """
  A job whose runner broke, or whose VM did, runs again: once, when GitHub has called it failed and its workflow run is over,
  since GitHub reruns no job before. A job on its second attempt already is left failed.

  A release's job is never rerun by itself, as it may have published something before it broke: Symphony asks a person
  (`SymphonyElixir.Questions`, step `github_job:<row id>`). The release of Symphony's own repository is asked about by
  `SymphonyElixir.ReleaseBuild`, as any failure of it is.
  """

  require Logger

  alias SymphonyElixir.{BuildInfo, Questions}
  alias SymphonyElixir.GitHub.Repo, as: GitHubRepo
  alias SymphonyElixir.GitHubRunners.{Api, Demand, Jobs, Runners}
  alias SymphonyElixir.Infrastructure.{GitHubJob, Store}

  @asker %{kind: :rule, name: "github_runners"}

  @doc "Reruns, or asks about, each job of `repositories` (key and GitHub name) that a broken runner had."
  @spec look([%{key: String.t(), github: String.t()}], keyword()) :: :ok
  def look(repositories, opts \\ []) do
    lost = for %{lost: true, id: name} <- Runners.list(), into: MapSet.new(), do: name
    githubs = Map.new(repositories, &{&1.key, &1.github})

    for %{state: "completed", conclusion: "failure", runner_name: name, rerun: rerun} = job <- Jobs.list(), rerun != "asked", name in lost, github = githubs[job.repository_id] do
      cond do
        (job.run_attempt || 1) > 1 -> :ok
        not Demand.release?(job) -> rerun(job, github, opts)
        own?(github, opts) -> :ok
        true -> ask(job, github, opts)
      end
    end

    :ok
  end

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
        Logger.info("GitHub does not rerun the job yet github_job_id=#{job.github_job_id} repository=#{github} reason=#{Api.sentence(reason)}")
    end
  end

  defp ask(%{rerun: nil} = job, github, _opts) do
    case Questions.ask(:symphony, request(job, github), asked_by: @asker, step: step(job)) do
      {:ok, _question} -> mark(job, "question")
      {:error, reason} -> Logger.warning("Could not ask about the release job github_job_id=#{job.github_job_id} reason=#{inspect(reason)}")
    end
  end

  defp ask(job, github, opts) do
    case Enum.find(Questions.answered(:symphony), &(&1.step == step(job))) do
      %{answer: %{option: 1}} -> rerun(job, github, opts)
      _open_or_left -> :ok
    end
  end

  defp step(job), do: "github_job:" <> job.id

  defp request(job, github) do
    %{
      title: "#{github}'s release broke off",
      question: "The VM running \"#{job.name}\" broke before the job ended. Should Symphony run it again?",
      why: "It may have published something before it broke, so Symphony doesn't run it again by itself. The workflow's page on GitHub has its log.",
      if_unanswered: "The release stays failed.",
      options: [
        %{label: "Run it again", effect: "GitHub runs the job again, and those after it", recommended: true, tradeoffs: [%{kind: "good", text: "the release goes on"}]},
        %{label: "Leave it", effect: "The release stays failed", tradeoffs: [%{kind: "cost", text: "nothing is released until you run it on GitHub"}]}
      ],
      recommendation_reason: "A release that published only a part is finished by running it again."
    }
  end

  defp mark(job, rerun), do: {:ok, _job, []} = Store.write(fn -> with({:ok, job} <- Store.update(GitHubJob, job.id, %{rerun: rerun}, DateTime.utc_now()), do: {:ok, job, []}) end)
end
