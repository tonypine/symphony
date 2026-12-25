defmodule SymphonyElixir.Infrastructure.WorkflowRun do
  @moduledoc """
  A GitHub workflow's run on a version of a repository that has an environment (table `workflow_runs`;
  `SymphonyElixir.Infrastructure.VersionBuilds`): what builds the version's images, or failed to.

  `run_id` is GitHub's id of it, `repository_id` the repository's key, and `workflow` (its name), `workflow_path` (its file)
  and `url` say which it is. `state` is
  `running` or `completed`, and `conclusion` how GitHub says it ended. A run that is run again is the same row at a later
  `run_attempt`, and a row never goes back. `failed_checks` are the names of the jobs that made it fail, as GitHub names them,
  nil until they are read, and `failed_check_url` the first one's page. `started_at` and `finished_at` are GitHub's times, `end_heard_at`
  when Symphony learned that it ended and `checked_at` when GitHub last said anything of it. `rerun_refusal` is why GitHub did
  not run it again when a person asked, nil once it does.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_workflow_runs

  @impl true
  def prefix, do: "wfr"

  @impl true
  def fields do
    ~w(repository_id commit run_id run_attempt workflow workflow_path url state conclusion failed_checks failed_check_url started_at finished_at end_heard_at
       checked_at rerun_refusal)a
  end

  @impl true
  def append_only?, do: false
end
