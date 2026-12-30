defmodule SymphonyElixir.GitHub.FailedLogTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.FailedLog
  alias SymphonyElixir.TestSupport.RerunRun

  # Answers the log read as the test process's dictionary says, and reports it.
  defmodule GitHub do
    def read_ci_log(repo, target, opts) do
      send(self(), {:read_ci_log, repo, target, opts})
      Process.get(:answer)
    end
  end

  defp job(id, log, attrs \\ %{}), do: Map.merge(%{job_id: id, name: "job #{id}", log: log, notice: nil}, attrs)

  defp read(jobs, ids, opts \\ []) do
    Process.put(:answer, {:ok, %{jobs: jobs}})
    FailedLog.read(ids, 3, [github: GitHub, repo: "acme/app"] ++ opts)
  end

  test "job_ids/1 names each GitHub Actions job once, and no job for another app's check" do
    jobs = [%{name: "test", job_id: 7}, %{name: "test", job_id: "7"}, %{name: "lint", job_id: "8"}]
    assert FailedLog.job_ids(jobs ++ [%{name: "external", job_id: nil}, %{name: "status"}]) == ["7", "8"]
  end

  test "read/3 reads a red check by its job's id, which is one attempt's, though a rerun has passed since" do
    opts = [repo: "acme/app", gh_runner: RerunRun.gh()]
    assert {:ok, %{excerpt: excerpt, error: error}} = FailedLog.read([RerunRun.failed_job_id()], 200, opts)
    assert excerpt =~ RerunRun.cause()
    assert error == "ELIFECYCLE\u2009 Command failed with exit code 1."

    # A run is read at the attempt seen red.
    assert {:ok, text} = FailedLog.text({:run, RerunRun.run_id()}, [attempt: 1] ++ opts)
    assert text =~ RerunRun.cause()
    assert {:error, {:no_failed_jobs, _where}} = FailedLog.text({:run, RerunRun.run_id()}, [attempt: 2] ++ opts)
  end

  test "read/3 gives one job's excerpt alone, and heads each of several with its name and id" do
    assert read([job("1", "noise\nERROR: broken\nstack")], ["1"]) == {:ok, %{excerpt: "noise\nERROR: broken\nstack", error: "ERROR: broken"}}
    assert_received {:read_ci_log, "acme/app", {:jobs, ["1"]}, [failed_only: true, annotations: false, line_limit: 3]}

    # The first error line is the first job's that has one.
    assert {:ok, %{excerpt: excerpt, error: "FAILED: two"}} = read([job("1", "stack"), job("2", "ok\nFAILED: two")], ["1", "2"])
    assert excerpt == "Job job 1 (job_id 1) failed log:\nstack\n\nJob job 2 (job_id 2) failed log:\nok\nFAILED: two"
    assert {:ok, %{error: "stack"}} = read([job("1", ""), job("2", "\nstack\nlast")], ["1", "2"])

    # The jobs past the read's limit are named.
    assert {:ok, %{excerpt: excerpt}} = read([job("1", "stack")], ["1", "2", "3"])
    assert excerpt =~ "\n\n2 more failed jobs are not quoted here: job_id 2, 3."
  end

  test "read/3 says what the log is when it is not the failed step's own, and why there is none" do
    unread = job("1", "", %{notice: "This job's log could not be read."})
    assert read([unread], ["1"]) == {:ok, %{excerpt: "This job's log could not be read.", error: ""}}
    assert {:ok, %{excerpt: "The whole job's.\n\nlast"}} = read([job("1", "last", %{notice: "The whole job's."})], ["1"])

    none = "The failed checks name no GitHub Actions job, so there is no log of theirs to read."
    assert FailedLog.read([], 3, []) == {:ok, %{excerpt: none, error: none}}

    Process.put(:answer, {:error, :gone})
    assert FailedLog.read(["1", "2"], 3, github: GitHub) == {:error, {:failed_log_unavailable, "1, 2", :gone}}
    assert FailedLog.text({:job, "1"}, github: GitHub) == {:error, :gone}
  end

  test "asked for, read/3 lists the jobs with the tests each names, and test_names/2 falls back to the log's lines" do
    named = job("1", "stack", %{failed_tests: [%{name: "a.test.ts > adds", file: "a.test.ts"}]})
    lines = job("2", "FAILED tests/test_app.py::test_sum - assert")
    assert {:ok, %{jobs: jobs}} = read([named, lines], ["1", "2"], failed_tests: true)
    first = %{job_id: "1", name: "job 1", failed_tests: named.failed_tests}
    assert jobs == [first, %{job_id: "2", name: "job 2", failed_tests: []}]
    assert FailedLog.test_names({:jobs, ["1", "2"]}, github: GitHub) == {:ok, ["a.test.ts > adds", "tests/test_app.py::test_sum"]}
    Process.put(:answer, {:error, :gone})
    assert FailedLog.test_names({:job, "1"}, github: GitHub) == {:error, :gone}
  end

  test "error_line/1 is the first line that reads like an error, without the timestamp that changes every run" do
    log = "2026-10-16T21:02:11.4410921Z   1) sums\n2026-10-16T21:02:11.4410921Z   ** (ExUnit.AssertionError) expected 2\nERROR: later"
    assert FailedLog.error_line(log) == "** (ExUnit.AssertionError) expected 2"
    assert FailedLog.error_line("setup\nmore") == nil
  end

  # MA-166: the fix ticket named a test that passed as the first error, and its duration changes with every run.
  test "error_line/1 passes over a test that passed, whatever its name says" do
    passed = ["  \e[32m✓\e[39m reports processing, ready and failed with its reason 1242ms", "ok 3 - a failed job's panel", "--- PASS: TestFailedPull (0.02s)", "PASS src/errors.test.ts"]
    log = Enum.join(passed ++ [" ❯ test/drawing-pool.test.ts (3 tests | 2 failed)", "TestTimeoutError: Test timed out in 30000ms."], "\n")
    assert FailedLog.error_line(log) == "❯ test/drawing-pool.test.ts (3 tests | 2 failed)"
    assert FailedLog.error_line(Enum.join(passed, "\n")) == nil
  end

  test "failed_tests/1 names the tests a job failed, once each: ExUnit, XCTest and pytest" do
    exunit = "  1) test renders the block (MyApp.WatchTest)\n     test/my_app/watch_test.exs:56\n  2) test renders a (nested) title (MyApp.WatchTest)\n  1) test renders the block (MyApp.WatchTest)"
    assert FailedLog.failed_tests(exunit) == ["test renders the block (MyApp.WatchTest)", "test renders a (nested) title (MyApp.WatchTest)"]
    assert FailedLog.failed_tests("Test Case '-[AppTests.MenuTests testOpens]' failed (0.012 seconds).") == ["-[AppTests.MenuTests testOpens]"]
    assert FailedLog.failed_tests(<<"FAILED tests/test_app.py::test_sum - assert 2 == 3\nsummary ", 0xFF>>) == ["tests/test_app.py::test_sum"]
    assert FailedLog.failed_tests("line too long") == []
  end
end
