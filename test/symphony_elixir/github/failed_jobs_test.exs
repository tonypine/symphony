defmodule SymphonyElixir.GitHub.FailedJobsTest do
  @moduledoc """
  The evidence of a failed run's attempt, read from GitHub's jobs API: run 48706815977 of
  `backend-ci` (attempt 1), whose `coverage (2/4)` job failed one ExUnit test and whose `backend-ci`
  gate job only summed that up. The fixtures are trimmed copies of what the jobs API answered.
  """

  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.{FailedJobs, PullRequest, StepLog}
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Scenario
  alias SymphonyElixir.TestSupport.{JobLogs, RerunRun}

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

    # Times already read are compared as they are.
    parsed = fn at -> with {:ok, time, _offset} <- DateTime.from_iso8601(at || ""), do: time end
    timed = for job <- jobs(), do: %{job | started_at: parsed.(job.started_at), completed_at: parsed.(job.completed_at)}
    assert ["coverage (2/4)"] = Enum.map(FailedJobs.causes(timed), & &1.name)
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

  test "read/3 reads each failed job's log once, and keeps a job whose log GitHub does not give with its step and why" do
    runner = fn
      ["api", "repos/tonypine/symphony/actions/jobs/149720024670/logs"], _opts -> {coverage_log(), 0}
      ["api", "repos/tonypine/symphony/actions/jobs/" <> _other], _opts -> {"HTTP 410", 1}
    end

    # Whether the gate that ran after it adds anything is not known without its log, so it is kept too.
    assert [%{job: "coverage (2/4)", tests: [%{test: @test}], unread: nil}, gate] = FailedJobs.read(@repo, jobs(), gh_runner: runner)
    assert %{job: "backend-ci", job_id: "149721859241", step: %{name: _name}, tests: [], excerpt: nil, own_evidence: false} = gate
    assert gate.unread == "GitHub answered: HTTP 410 (gh ended with status 1)."

    other = %{job("coverage (2/4)") | id: "1", name: "other"}
    assert [%{job: "other", job_id: "1"}] = FailedJobs.read(@repo, [other, %{other | id: nil}], gh_runner: runner)

    empty = fn _args, _opts -> {"", 0} end
    assert [%{job: "other", unread: "GitHub gave an empty log."}] = FailedJobs.read(@repo, [other], gh_runner: empty)
  end

  # The `backend-ci` gate job's step: the runner's echo of its script (which reads `failed=0`), the
  # results it sums up, and the runner's exit line, then `extra` printed by the step itself.
  defp gate_log(extra) do
    [
      {"03:39:09.1", "##[group]Run if [ \"$CODE\" = \"false\" ]; then"},
      {"03:39:09.1", "failed=0"},
      {"03:39:09.1", "##[endgroup]"},
      {"03:39:09.2", "format: success"},
      {"03:39:09.2", "coverage report: skipped"}
    ]
    |> Kernel.++(Enum.map(extra, &{"03:39:09.5", &1}))
    |> Kernel.++([{"03:39:10.1", "##[error]Process completed with exit code 1."}])
    |> Enum.map_join("\n", fn {at, line} -> "2026-12-11T#{at}Z #{line}" end)
  end

  test "a failed job that started after another is kept when its own step gives evidence, and left out when it only sums up" do
    runner = fn log ->
      fn
        ["api", "repos/tonypine/symphony/actions/jobs/149720024670/logs"], _opts -> {coverage_log(), 0}
        ["api", "repos/tonypine/symphony/actions/jobs/149721859241/logs"], _opts -> {log, 0}
      end
    end

    # The gate prints nothing of its own, in its real log as in a made one: only the coverage job.
    real_gate = File.read!(Path.join(@fixtures, "gate_job.log"))
    assert ["coverage (2/4)"] = @repo |> FailedJobs.read(jobs(), gh_runner: runner.(real_gate)) |> Enum.map(& &1.job)
    assert %{own_evidence: false} = FailedJobs.evidence(job("backend-ci"), real_gate)
    assert ["coverage (2/4)"] = @repo |> FailedJobs.read(jobs(), gh_runner: runner.(gate_log([]))) |> Enum.map(& &1.job)
    assert %{own_evidence: false, error: nil} = FailedJobs.evidence(job("backend-ci"), gate_log([]))

    # A later job whose step prints an error of its own is kept, with that error.
    own = gate_log(["error: the coverage report is missing"])
    assert [_coverage, %{job: "backend-ci", own_evidence: true, error: "error: the coverage report is missing"}] = FailedJobs.read(@repo, jobs(), gh_runner: runner.(own))

    # And one whose step names a failed test.
    tests = gate_log(["  1) test a (M)", "     test/m_test.exs:3", "     boom"])
    assert [_coverage, %{job: "backend-ci", own_evidence: true, tests: [%{test: "test a (M)"}]}] = FailedJobs.read(@repo, jobs(), gh_runner: runner.(tests))
  end

  test "a job that failed for its runner is no cause and never read, and one that only sums it up goes with it" do
    [coverage, gate] = [job("coverage (2/4)"), job("backend-ci")]
    passed = %{coverage | id: "1", conclusion: "SUCCESS"}
    full = Map.put(coverage, :runner_failure, "The job's Docker disk was full: 17.0 of 17.0 GB.")
    gate_url = "repos/tonypine/symphony/actions/jobs/149721859241/logs"
    log = fn text -> [gh_runner: fn ["api", ^gate_url], _opts -> {text, 0} end] end

    assert FailedJobs.causes([full, gate]) == []
    assert FailedJobs.reject_runner_failures(@repo, [passed, full, gate], log.(gate_log([]))) == [passed]
    # A later job with a failure of its own stays, and so does one whose log says nothing yet.
    assert FailedJobs.reject_runner_failures(@repo, [full, gate], log.(gate_log(["error: the coverage report is missing"]))) == [gate]
    assert FailedJobs.reject_runner_failures(@repo, [full, gate], log.("")) == [gate]

    # More failed than are read: the ones left out stay, and the full one is none of them.
    others = for n <- 1..5, do: %{coverage | id: "other-#{n}"}
    opts = [gh_runner: fn _args, _opts -> {coverage_log(), 0} end]
    assert FailedJobs.reject_runner_failures(@repo, [full | others], opts) == others
  end

  test "the causes are read first, so later jobs listed before them never take their place" do
    runner = fn
      ["api", "repos/tonypine/symphony/actions/jobs/149720024670/logs"], _opts -> {coverage_log(), 0}
      ["api", "repos/tonypine/symphony/actions/jobs/" <> _later], _opts -> {gate_log([]), 0}
    end

    gate = job("backend-ci")
    later = for n <- 1..4, do: %{gate | id: "gate-#{n}", name: "gate #{n}"}
    failed = later ++ [job("coverage (2/4)")]
    assert [%{job: "coverage (2/4)"}] = evidence = FailedJobs.read(@repo, failed, gh_runner: runner)

    # More failed than are read: the others are the ones left out. A read of them all leaves none out.
    assert FailedJobs.left_out(failed, evidence) == later
    assert FailedJobs.left_out(tl(failed), evidence) == []
  end

  test "lines GitHub's log does not place are read up to the job's first error, and the evidence says so" do
    untimed = %{job("coverage (2/4)") | steps: [%{name: "Run coverage partition", number: 8, conclusion: "FAILURE"}]}
    assert %{isolated: false, tests: [%{test: @test}]} = FailedJobs.evidence(untimed, coverage_log())

    # No failed step and no error line: the whole log, its end quoted.
    assert %{isolated: false, step: nil, step_url: nil, tests: [], excerpt: "2026-12-11 done", total_lines: nil, error: nil} =
             FailedJobs.evidence(%{name: "lint", url: nil, steps: []}, "2026-12-11T03:35:02.1Z 2026-12-11 done\n")
  end

  test "a failed step that names no test gives its own lines and its first error, colours removed" do
    gate = %{name: "release gate", url: "https://github.com/acme/x/actions/runs/1/job/2", steps: StepLog.steps(JobLogs.steps(:snake))}
    log = JobLogs.log() |> String.replace("Testing the desktop lock", "\e[36;1mTesting the desktop lock\e[0m")

    assert %{isolated: true, tests: [], tool: nil, reproduce: [], excerpt: excerpt, error: error, step_url: "https://github.com/acme/x/actions/runs/1/job/2#step:7:1"} =
             FailedJobs.evidence(gate, log)

    assert error == JobLogs.failure()
    assert excerpt == "##[group]Run scripts/test-desktop-lock.sh\n##[endgroup]\nTesting the desktop lock\n#{JobLogs.failure()}\n##[error]Process completed with exit code 1."
  end

  test "the excerpt of a failed attempt holds the line that names the cause, which reads like no error, and the job's id" do
    {:ok, jobs} = PullRequest.attempt_jobs("acme/app", RerunRun.run_id(), 1, gh_runner: RerunRun.gh())

    assert [%{job: "publish-images", isolated: true, excerpt: excerpt, total_lines: nil, error: nil, own_evidence: true} = evidence] =
             FailedJobs.read("acme/app", jobs, gh_runner: RerunRun.gh())

    assert evidence.job_id == RerunRun.failed_job_id()
    assert ["##[group]Run pnpm images:publish" | _lines] = lines = String.split(excerpt, "\n")
    assert length(lines) == 13
    assert Enum.at(lines, 10) == RerunRun.cause()
  end

  test "a long failed step is quoted by its last sixty lines, and the evidence says of how many" do
    log = Enum.map_join(1..100, "\n", &"2026-12-11T03:35:02.1Z line #{&1}")
    assert %{excerpt: "line 41\n" <> _rest, total_lines: 100} = FailedJobs.evidence(%{name: "lint", steps: []}, log)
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

    mac = %{name: "mac", steps: []}

    assert %{tool: :xcode, counts: %{passed: 1, failed: 1}, tests: [%{test: "HomeTests.testDrag()", target: "SymphonyWindowTests", location: nil} = test]} =
             FailedJobs.evidence(mac, xcode_log)

    assert test.lines == ["XCTAssertEqual failed (HomeTests.swift:40)"]

    # The manifest's XCUITest scenario whose `-scheme` is the test's target runs it alone, from its
    # dir, as run_e2e_tests does; with no such scenario the evidence says so.
    app = %Scenario{id: "app-home", covers: ["app"], tool: "xcuitest", run: "xcodebuild test -project UITests/W.xcodeproj -scheme SymphonyWindowTests", dir: "macos", needs: [:desktop]}
    web = %Scenario{id: "web-e2e", covers: ["web"], tool: "playwright", run: "npx playwright test", dir: "web"}
    manifest = %RepoManifest{version: 7, scenarios: [web, app]}

    assert %{reproduce: [command], unreproducible: []} = FailedJobs.evidence(mac, xcode_log, manifest: manifest)
    assert command == "cd macos && xcodebuild test -project UITests/W.xcodeproj -scheme SymphonyWindowTests -only-testing:SymphonyWindowTests/HomeTests/testDrag"

    at_root = fn -> %{manifest | scenarios: [%{app | dir: "."}]} end
    assert %{reproduce: ["xcodebuild test " <> _rest]} = FailedJobs.evidence(mac, xcode_log, manifest: at_root)

    for none <- [%{manifest | scenarios: [web]}, nil] do
      assert %{reproduce: [], unreproducible: [note]} = FailedJobs.evidence(mac, xcode_log, manifest: none)
      assert note =~ "HomeTests.testDrag(): no scenario of the repository's manifest has an XCUITest suite whose `-scheme` is `SymphonyWindowTests`"
    end

    # A failing list with no test case line names no target.
    listed_only = Enum.map_join(["Failing tests:", "\tHomeTests.testDrag()", "** TEST FAILED **"], "\n", &"2026-12-11T03:35:03.1Z #{&1}")
    assert %{reproduce: [], unreproducible: [note]} = FailedJobs.evidence(mac, listed_only, manifest: manifest)
    assert note =~ "names no test target"
  end
end
