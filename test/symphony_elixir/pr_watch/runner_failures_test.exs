defmodule SymphonyElixir.PrWatch.RunnerFailuresTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.GitHubRunners.Jobs
  alias SymphonyElixir.Infrastructure.{Entity, Runner, Store}
  alias SymphonyElixir.PrWatch.RunnerFailures

  @now ~U[2026-12-24 12:00:00Z]
  @repo "acme/app"

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> :ok = RunStore.clear() end)
  end

  # The failed job `github_job_id` of a runner that broke.
  defp put_broken_job!(github_job_id, run_attempt) do
    row = %{host_id: "hst_1", repository_id: "app", github: @repo, labels: ["symphony-linux"]}
    ended = %{state: "ended", state_at: DateTime.to_iso8601(@now), lost: true}
    runner = Entity.new(Runner, Map.merge(row, ended), @now)
    {:ok, _runner, []} = Store.write(fn -> with(:ok <- Store.insert(Runner, runner), do: {:ok, runner, []}) end)

    said = %{
      "id" => github_job_id,
      "run_id" => 100,
      "run_attempt" => run_attempt,
      "name" => "images",
      "labels" => ["symphony-linux"],
      "status" => "completed",
      "conclusion" => "failure",
      "head_sha" => "abc",
      "runner_name" => runner.id
    }

    :ok = said |> Jobs.read() |> Jobs.record("app")
  end

  defp check(name, job_id, conclusion \\ "FAILURE") do
    %{
      name: name,
      status: "COMPLETED",
      conclusion: conclusion,
      details_url: nil,
      workflow_name: "ci",
      run_id: "100",
      run_attempt: 1,
      job_id: job_id,
      started_at: nil,
      completed_at: @now
    }
  end

  defp settle(checks, gh \\ fn _args, _opts -> flunk("nothing of GitHub's is needed") end), do: RunnerFailures.settle(checks, @repo, "abc", now: @now, gh_runner: gh)

  test "a cancelled job, a job of GitHub's own runners and a passed one are left as they are" do
    :ok = put_broken_job!(1, 1)
    checks = [check("images", 1, "CANCELLED"), check("lint", 2), check("specs", 3, "SUCCESS")]
    assert settle(checks) == checks
    assert RunnerFailures.describe(checks, :awaited) == nil
  end

  test "a check run again counts as one still to report" do
    :ok = put_broken_job!(1, 1)
    assert [%{status: "QUEUED", conclusion: nil, completed_at: nil}] = settled = settle([check("images", 1)])
    assert RunnerFailures.describe(settled, :awaited) == %{checks: ["images"], reason: "The job's runner broke.", no_rerun: nil}
    assert RunnerFailures.describe(settled, :not_rerun) == nil
  end

  test "of a run whose jobs can't be read, only the job not run again is said to have failed for its runner, and its other failures count with it until they can" do
    :ok = put_broken_job!(1, 2)
    checks = [check("images", 1), check("gate", 2)]
    log = capture_log(fn -> send(self(), {:settled, settle(checks, fn _args, _opts -> {"HTTP 502", 1} end)}) end)
    assert log =~ "PR watch could not read which jobs of a run failed for their runner repository=acme/app run_id=100"
    assert_received {:settled, [images, gate]}
    assert %{conclusion: "FAILURE", runner_failure: %{no_rerun: "this was a second attempt already"}} = images
    assert %{name: "gate", conclusion: "FAILURE", runner_failure: :sums_up} = gate
  end

  test "with Symphony's jobs unreadable every check is left as it was" do
    :ok = put_broken_job!(1, 1)
    checks = [check("images", 1)]
    table = :symphony_infrastructure_github_jobs
    {:atomic, :ok} = :mnesia.delete_table(table)
    on_exit(fn -> {:atomic, :ok} = :mnesia.create_table(table, attributes: [:id, :record], disc_copies: [node()]) end)
    assert capture_log(fn -> assert settle(checks) == checks end) =~ "The GitHub jobs could not be read"
  end
end
