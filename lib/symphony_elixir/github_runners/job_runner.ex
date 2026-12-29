defmodule SymphonyElixir.GitHubRunners.JobRunner do
  @moduledoc """
  What an agent that reads a GitHub job's log is told of the runner it ran on, when that is one of Symphony's own: what the
  job shares with others, how full its Docker disk got, and why the job failed for its runner when it did
  (`SymphonyElixir.GitHubRunners.JobFailures`). The log says none of it, so an agent would guess at the cause of a full disk
  or of a container that failed to start.
  """

  alias SymphonyElixir.GitHubRunners.{Disks, JobFailures, Runners}

  @linux "One of Symphony's own Linux runners. The job had a container, a Docker daemon, a Docker disk and a cache disk of its own, which no other job " <>
           "uses while it runs. The disks then go to this repository's next job in the same place on that host, or are made again empty when too little room is left on them."
  @macos "One of Symphony's own macOS runners, in a VM that this repository's macOS jobs share, side by side and one after the other: what one leaves there, the next finds."

  @doc "Each of `jobs` with its `runner` in words when it ran on one of Symphony's, in place of the `runner_name` GitHub gives."
  @spec put_runners([map()]) :: [map()]
  def put_runners(jobs) do
    runners = if Enum.any?(jobs, & &1.runner_name), do: Map.new(Runners.list(), &{&1.id, &1}), else: %{}

    for job <- jobs do
      {name, job} = Map.pop(job, :runner_name)
      if runner = runners[name], do: Map.put(job, :runner, describe(runner)), else: job
    end
  end

  defp describe(runner) do
    kind = if "symphony-macos" in runner.labels, do: @macos, else: @linux
    failure = if why = JobFailures.describe(runner), do: "#{why} The job failed for its runner, not for the repository's code."
    Enum.join(Enum.reject([kind, Disks.describe_docker_use(runner[:disks]), failure], &is_nil/1), " ")
  end
end
