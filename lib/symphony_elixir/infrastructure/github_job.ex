defmodule SymphonyElixir.Infrastructure.GitHubJob do
  @moduledoc """
  A job of a GitHub workflow that waits for, runs on or ran on one of Symphony's runners (table `github_jobs`;
  `SymphonyElixir.GitHubRunners.Jobs`).

  `github_job_id` is GitHub's id of it, `repository_id` the repository's key, and `run_id`, `workflow`, `name` and `url`
  say which it is. `labels` are what it asks of a runner. `state` is `queued`, `in_progress` or `completed`, and only
  goes forward; `conclusion` is how it ended. `runner_name` is the runner GitHub gave it, which need not be the one
  Symphony made for it. `head_repository` is the repository its code comes from (`owner/name`), read from its workflow run with the workflow's file (`workflow_path`), nil until then: a job whose
  code is another repository's, a fork's, gets no runner. `rerun` is `asked` for one whose runner broke and that Symphony had
  GitHub run again, `wanted` for one a person asked to run again until GitHub was asked, `left` for one a person chose not to have run
  again, `question` for a release's a person decides on, `failed_again` for one that was no first attempt and failed for its runner too
  (`SymphonyElixir.GitHubRunners.JobFailures`), `outside_code` for one
  GitHub gave a runner of Symphony's though its code is a fork's, whose runner Symphony stopped, and `unreadable` for one that is not run again because its
  workflow run could not be read: GitHub answered 404, or failed `workflow_read_failures` (counted here, so a restart goes on
  from them) three times. `rerun_refusal` is GitHub's answer when it refused to run it again for a reason other than its run
  going on, nil once it did. `queued_at`, `started_at` and `completed_at` are GitHub's times.
  """

  @behaviour SymphonyElixir.Infrastructure.Entity

  @impl true
  def table, do: :symphony_infrastructure_github_jobs

  @impl true
  def prefix, do: "ghj"

  @impl true
  def fields do
    ~w(github_job_id repository_id run_id run_attempt workflow workflow_path name url labels head_repository head_branch head_sha state conclusion
       runner_name queued_at started_at completed_at rerun workflow_read_failures rerun_refusal)a
  end

  @impl true
  def append_only?, do: false
end
