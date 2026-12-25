defmodule SymphonyElixir.GitHubRunners.JobFailuresTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.GitHubRunners.JobFailures
  alias SymphonyElixir.Infrastructure.{Entity, Runner, Store}

  @now ~U[2026-12-24 12:00:00Z]

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> :ok = RunStore.clear() end)
  end

  defp put_runner(fields) do
    row = %{host_id: "hst_1", repository_id: "web", github: "acme/web", labels: ["symphony-linux"]}
    ended = %{state: "ended", state_at: DateTime.to_iso8601(@now), lost: false}
    runner = Entity.new(Runner, row |> Map.merge(ended) |> Map.merge(fields), @now)
    {:ok, _runner, []} = Store.write(fn -> with(:ok <- Store.insert(Runner, runner), do: {:ok, runner, []}) end)
    runner.id
  end

  test "a runner that broke says why, one that ended well says nothing, and one still going is waited for two minutes from its job's end" do
    broke = put_runner(%{lost: true, ended_why: "It was killed."})
    silent = put_runner(%{lost: true})
    well = put_runner(%{})
    busy = put_runner(%{state: "busy"})
    just_now = DateTime.add(@now, -119)

    assert JobFailures.find(%{broke => nil, silent => nil, well => just_now, busy => just_now, "GitHub Actions 7" => just_now}, @now) ==
             %{broke => "The job's runner broke. It was killed.", silent => "The job's runner broke.", busy => :not_ended}

    assert JobFailures.find(%{busy => DateTime.add(@now, -120)}, @now) == %{}
    assert JobFailures.find(%{busy => nil}, @now) == %{}
    assert JobFailures.find(%{}, @now) == %{}
    assert JobFailures.runner_end_timeout_ms() == 120_000
  end

  test "by job, says why Symphony does not run it again, which it never says before it knows how the runner ended" do
    broke = put_runner(%{lost: true})
    busy = put_runner(%{state: "busy"})
    job = fn id, fields -> Map.merge(%{github_job_id: id, runner_name: broke, run_attempt: 1, rerun: nil}, fields) end

    jobs = [
      job.(1, %{}),
      job.(2, %{rerun: "asked", run_attempt: nil}),
      job.(3, %{run_attempt: 2, rerun: "failed_again"}),
      job.(4, %{rerun: "unreadable"}),
      job.(5, %{rerun_refusal: "HTTP 403: Must have admin rights."}),
      job.(6, %{runner_name: busy, run_attempt: 2}),
      job.(7, %{runner_name: nil}),
      job.(8, %{}),
      job.(9, %{run_attempt: 2, rerun: "wanted"}),
      job.(10, %{run_attempt: 2, rerun: "left"}),
      job.(11, %{run_attempt: 2, rerun: "wanted", rerun_refusal: "HTTP 403: Must have admin rights"})
    ]

    failures = JobFailures.find_by_job(jobs, Map.new(Enum.to_list(1..7) ++ [9, 10, 11], &{&1, @now}), @now)

    assert Map.new(failures, fn {id, failure} -> {id, failure.no_rerun} end) == %{
             1 => nil,
             2 => nil,
             3 => "it had been run again already",
             4 => "GitHub could not show the workflow run",
             5 => "GitHub refused: HTTP 403: Must have admin rights",
             6 => nil,
             9 => nil,
             10 => "a person decides when it runs again",
             11 => "GitHub refused: HTTP 403: Must have admin rights"
           }

    assert for({id, failure} <- failures, JobFailures.left?(failure), do: id) == [10]

    assert failures[1].reason == "The job's runner broke."
    assert failures[6].reason == :not_ended
  end
end
