defmodule SymphonyElixir.GitHub.FailedJobsTest do
  @moduledoc """
  The evidence of a failed run's attempt, read from GitHub's jobs API: run 48706815977 of
  `backend-ci` (attempt 1), whose `coverage (2/4)` job failed one ExUnit test and whose `backend-ci`
  gate job only summed that up. The fixtures are trimmed copies of what the jobs API answered.
  """

  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.{FailedJobs, PullRequest, StepLog}
  alias SymphonyElixir.TestSupport.JobLogs

  @fixtures "test/fixtures/github_actions"
  @repo "tonypine/symphony"
  @job_url "https://github.com/tonypine/symphony/actions/runs/48706815977/job/149720024670"
  @test "test TP-1560: a merged parent waits on its one sub-ticket, and closes once the Director cancels it (SymphonyElixir.QaSeedTest)"

  defp jobs do
    runner = fn ["api", "repos/tonypine/symphony/actions/runs/48706815977/attempts/1/jobs?per_page=100"], _opts ->
      {File.read!(Path.join(@fixtures, "backend_ci_attempt_1_jobs.json")), 0}
    end

    {:ok, jobs} = PullRequest.attempt_jobs(@repo, "48706815977", 1, gh_runner: runner)
    jobs
  end

  defp coverage_log, do: File.read!(Path.join(@fixtures, "coverage_job.log"))

  defp job(name), do: Enum.find(jobs(), &(&1.name == name))

  test "the gate job that only sums up the others is no cause; the coverage partition that failed is" do
    assert ["coverage (2/4)"] = Enum.map(FailedJobs.causes(jobs()), & &1.name)

    # Without times, every failed job is a cause; a job that started before the other completed is one too.
    untimed = for job <- jobs(), do: %{job | started_at: "not a time"}
    assert ["coverage (2/4)", "backend-ci"] = Enum.map(FailedJobs.causes(untimed), & &1.name)
    untimed = for job <- jobs(), do: %{job | completed_at: nil}
    assert ["coverage (2/4)", "backend-ci"] = Enum.map(FailedJobs.causes(untimed), & &1.name)
    assert FailedJobs.causes([]) == []
  end

  test "the failed test of the coverage job's log, with its file and line, assertion, code, totals, links and command" do
    assert %{
             job: "coverage (2/4)",
             url: @job_url,
             step: %{name: "Run coverage partition", number: 8},
             step_url: @job_url <> "#step:8:1",
             isolated: true,
             tool: :exunit,
             counts: %{passed: 2712, failed: 1, skipped: 0},
             reproduce: ["mix test test/symphony_elixir/qa_seed_test.exs:155"],
             excerpt: nil,
             error: nil,
             tests: [%{test: @test, location: "test/symphony_elixir/qa_seed_test.exs:155", lines: lines}]
           } = FailedJobs.evidence(job("coverage (2/4)"), coverage_log())

    assert lines == [
             "Expected false or nil, got true",
             ~s{code: refute RunStore.merged_wait?("qa-seed-114")},
             "stacktrace:",
             "  test/symphony_elixir/qa_seed_test.exs:204: (test)"
           ]

    assert FailedJobs.test_name(@test) =~ ~r/\ATP-1560: a merged parent .+ \(SymphonyElixir.QaSeedTest\)\z/
    assert FailedJobs.test_name("pkg.TestDial") == "pkg.TestDial"
  end

  test "read/3 reads each cause job's log once; a log GitHub refuses, or a job with no id, is left out" do
    runner = fn
      ["api", "repos/tonypine/symphony/actions/jobs/149720024670/logs"], _opts -> {coverage_log(), 0}
      ["api", "repos/tonypine/symphony/actions/jobs/" <> _other], _opts -> {"HTTP 410", 1}
    end

    assert [%{job: "coverage (2/4)", tests: [%{test: @test}]}] = FailedJobs.read(@repo, jobs(), gh_runner: runner)

    other = %{job("coverage (2/4)") | id: "1", name: "other"}
    assert FailedJobs.read(@repo, [other, %{other | id: nil}], gh_runner: runner) == []
  end

  test "lines GitHub's log does not place are read up to the job's first error, and the evidence says so" do
    untimed = %{job("coverage (2/4)") | steps: [%{name: "Run coverage partition", number: 8, conclusion: "FAILURE"}]}
    assert %{isolated: false, tests: [%{test: @test}]} = FailedJobs.evidence(untimed, coverage_log())

    # No failed step and no error line: the whole log, its end quoted.
    assert %{isolated: false, step: nil, step_url: nil, tests: [], excerpt: "2026-12-11 done", error: "2026-12-11 done"} =
             FailedJobs.evidence(%{name: "lint", url: nil, steps: []}, "2026-12-11T03:35:02.1Z 2026-12-11 done\n")
  end

  test "a failed step that names no test gives the end of its own lines and its first error, colours removed" do
    gate = %{name: "release gate", url: "https://github.com/acme/x/actions/runs/1/job/2", steps: StepLog.steps(JobLogs.steps(:snake))}
    log = JobLogs.log(job: "release gate") |> String.replace("Testing the desktop lock", "\e[36;1mTesting the desktop lock\e[0m")

    assert %{isolated: true, tests: [], tool: nil, reproduce: [], excerpt: excerpt, error: error, step_url: "https://github.com/acme/x/actions/runs/1/job/2#step:7:1"} =
             FailedJobs.evidence(gate, log)

    assert error == JobLogs.failure()
    assert excerpt == "#{JobLogs.failure()}\n##[error]Process completed with exit code 1."
    refute excerpt =~ "Downloading"
  end

  test "go test's and xcodebuild's failed tests are read by their own readers" do
    events = [
      %{Action: "run", Package: "example.com/agent", Test: "TestDial"},
      %{Action: "output", Package: "example.com/agent", Test: "TestDial", Output: "    dial_test.go:12: refused\n"},
      %{Action: "fail", Package: "example.com/agent", Test: "TestDial", Elapsed: 0.1},
      %{Action: "fail", Package: "example.com/broken", Elapsed: 0.0},
      %{Action: "fail", Package: "example.com/agent", Elapsed: 0.2}
    ]

    go_log = Enum.map_join(events, "\n", &"2026-12-11T03:35:03.1Z #{Jason.encode!(&1)}") <> "\n2026-12-11T03:35:04.1Z ##[error]Process completed with exit code 1."

    assert %{tool: :go, tests: [%{test: "example.com/agent.TestDial", location: "dial_test.go:12"}, %{test: "example.com/broken (did not build)"}]} =
             evidence = FailedJobs.evidence(%{name: "agent", steps: []}, go_log)

    assert evidence.reproduce == ["go test -run '^TestDial$' example.com/agent"]

    xcode_log =
      Enum.map_join(
        [
          "Test Case '-[SymphonyWindowTests.HomeTests testOpen]' passed (1.0 seconds).",
          "/Users/runner/HomeTests.swift:40: error: -[SymphonyWindowTests.HomeTests testDrag] : XCTAssertEqual failed",
          "Test Case '-[SymphonyWindowTests.HomeTests testDrag]' failed (2.0 seconds).",
          "Failing tests:",
          "\tHomeTests.testDrag()",
          "** TEST FAILED **"
        ],
        "\n",
        &"2026-12-11T03:35:03.1Z #{&1}"
      )

    assert %{tool: :xcode, counts: %{passed: 1, failed: 1}, reproduce: [], tests: [%{test: "HomeTests.testDrag()", location: nil} = test]} =
             FailedJobs.evidence(%{name: "mac", steps: []}, xcode_log)

    lines = test.lines

    assert lines == ["XCTAssertEqual failed (HomeTests.swift:40)"]
  end
end
