defmodule SymphonyElixir.Infrastructure.Runner do
  @moduledoc """
  A GitHub runner Symphony starts on a VM, which takes one job and ends (table `runners`;
  `SymphonyElixir.GitHubRunners`). It holds a place of its host until it ended (`SymphonyElixir.RemoteRuns.Places`).

  `host_id` is the VM, `repository_id` the repository's key, `github` its name on GitHub and `labels` what it offers. Its id is its name on GitHub. `state` is
  `starting`, `waiting` (GitHub has it and gave it no job yet), `busy` or `ended`, since `state_at`. `github_runner_id` is
  GitHub's id of its registration, and `github_job_id` the job it really got, which GitHub chooses. `took_job_at` is when its VM's
  agent first said that it got one, which may be before GitHub says which. `ended_why` is why it ended and
  `output` the last lines it printed. `failed_without_job` is true for one whose start or program failed before it got a job. `lost` says that it broke, or its VM did, whatever became of its job. `last_error` is what
  Symphony last failed to do of it with GitHub, in words (its registration not made or not removed), nil once that went through.
  `disks` are the job's own disks as its VM measured them (`SymphonyElixir.GitHubRunners.Disks`), told as it ended,
  and `memory_kill` what the VM's system killed of the job for memory (`SymphonyElixir.GitHubRunners.MemoryKill`), nil for nothing.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_runners

  @impl true
  def prefix, do: "rnr"

  @impl true
  def fields, do: ~w(host_id repository_id github labels state state_at github_runner_id github_job_id took_job_at lost ended_why failed_without_job output last_error disks memory_kill)a

  @impl true
  def append_only?, do: false
end
