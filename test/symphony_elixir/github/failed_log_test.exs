defmodule SymphonyElixir.GitHub.FailedLogTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.{FailedLog, StepLog}
  alias SymphonyElixir.TestSupport.JobLogs

  defmodule GitHub do
    def fetch_failed_log(run_id, opts) do
      send(self(), {:fetch_failed_log, run_id, opts})

      case run_id do
        "bad" -> {:error, :gone}
        "2" -> {:ok, "setup\nall good\nFAILED: second run"}
        _run -> {:ok, "setup\nnoise\nERROR: broken\nstack\nlast"}
      end
    end
  end

  # Runs whose job failed early in step 7 while later steps printed more: "timed" with the steps'
  # times, "untimed" without, "unread" whose jobs cannot be read and "unnamed" whose jobs name no
  # failed step.
  defmodule JobsLog do
    def fetch_failed_log(_run_id, _opts), do: {:ok, JobLogs.log(job: "release gate")}

    def run_steps("unread", _opts), do: {:error, :gone}
    def run_steps("unnamed", _opts), do: {:ok, [%{name: "release gate", conclusion: "FAILURE", steps: []}]}
    def run_steps(run_id, _opts), do: {:ok, [%{name: "release gate", conclusion: "FAILURE", steps: StepLog.steps(JobLogs.steps(:camel, times: run_id == "timed"))}]}
  end

  defmodule GhLog do
    def fetch_failed_log("gh", _opts) do
      {:ok, "build\tSet up job\t2026-10-16T21:02:01.1Z Current runner version: '2.329.0'\ntest\tRun mix test\t2026-10-16T21:02:11.4Z ** (ExUnit.AssertionError) expected 2, got 3"}
    end
  end

  test "excerpt/2 keeps the last lines, the ones before the first error among them, and survives bad bytes" do
    log = "early error\nnoise\nERROR: broken\nstack\nlast"
    assert FailedLog.excerpt(log, 4) == "noise\nERROR: broken\nstack\nlast"
    assert FailedLog.excerpt("plain\nlines", 5) == "plain\nlines"
    assert FailedLog.excerpt("ERROR: broken\n" <> <<0xFF>> <> "\nlast", 5) == "ERROR: broken\n?\nlast"
    assert FailedLog.excerpt(nil, 5) == ""
    assert FailedLog.excerpt("log", 0) == ""
  end

  test "first_error/1 is the first error line, else the first line" do
    assert FailedLog.first_error("  \nsetup\n  ERROR: broken  \nmore") == "ERROR: broken"
    assert FailedLog.first_error("setup\nmore") == "setup"
    assert FailedLog.first_error("") == ""
  end

  test "first_error/1 drops gh's job, step and timestamp columns, so the same error reads the same each run" do
    run = fn stamp ->
      Enum.join(
        [
          "test\tRun mix test\t#{stamp} ##[group]Run mix test",
          "test\tRun mix test\t#{stamp}   1) test sums (MathTest)",
          "test\tRun mix test\t#{stamp}      ** (ExUnit.AssertionError) expected 2, got 3",
          "test\tRun mix test\t#{stamp} ##[error]Process completed with exit code 2."
        ],
        "\n"
      )
    end

    first = run.("2026-10-16T21:02:11.4410921Z")
    second = run.("\uFEFF2026-10-16T22:47:59.0000003Z")

    assert FailedLog.first_error(first) == "** (ExUnit.AssertionError) expected 2, got 3"
    assert FailedLog.first_error(second) == FailedLog.first_error(first)
    assert FailedLog.excerpt(first, 10) == first
    assert {:ok, %{error: "** (ExUnit.AssertionError) expected 2, got 3"}} = FailedLog.read(["gh"], 10, github: __MODULE__.GhLog)

    # Without a timestamp the tab columns stay: only gh's prefix is dropped.
    assert FailedLog.first_error("a\tb\tERROR: kept") == "a\tb\tERROR: kept"
  end

  test "failed_tests/2 names the tests one job failed, once each: ExUnit, XCTest and pytest" do
    stamp = "2026-10-16T21:02:11.4Z"

    log =
      Enum.join(
        [
          "coverage (4/4)\tRun mix test\t#{stamp}   1) test renders the block (MyApp.WatchTest)",
          "coverage (4/4)\tRun mix test\t#{stamp}      test/my_app/watch_test.exs:56",
          "coverage (3/4)\tRun mix test\t#{stamp}   1) test races the clock (MyApp.ClockTest)",
          "coverage (4/4)\tRun mix test\t#{stamp}   2) test renders a (nested) title (MyApp.WatchTest)",
          "coverage (4/4)\tRun mix test\t#{stamp}   1) test renders the block (MyApp.WatchTest)",
          "macos\tswift test\t#{stamp} Test Case '-[AppTests.MenuTests testOpens]' failed (0.012 seconds).",
          "py\tpytest\t#{stamp} FAILED tests/test_app.py::test_sum - assert 2 == 3",
          <<"py\tpytest\t#{stamp} short test summary ", 0xFF>>
        ],
        "\n"
      )

    assert FailedLog.failed_tests(log, "coverage (4/4)") == ["test renders the block (MyApp.WatchTest)", "test renders a (nested) title (MyApp.WatchTest)"]
    assert FailedLog.failed_tests(log, "coverage (3/4)") == ["test races the clock (MyApp.ClockTest)"]
    assert FailedLog.failed_tests(log, "macos") == ["-[AppTests.MenuTests testOpens]"]
    assert FailedLog.failed_tests(log, "py") == ["tests/test_app.py::test_sum"]
    assert FailedLog.failed_tests(log, "lint") == []
    assert FailedLog.failed_tests(nil, "lint") == []
  end

  test "read/3 fetches each run's failed log, with its excerpt and first error line" do
    assert {:ok, %{excerpt: "ERROR: broken\nstack\nlast", error: "ERROR: broken"}} = FailedLog.read(["1"], 3, github: GitHub, repo: "acme/app")
    assert_received {:fetch_failed_log, "1", [repo: "acme/app"]}

    # Several runs head each excerpt with the run, and the first error line is the first run's that has one.
    assert {:ok, %{excerpt: excerpt, error: "FAILED: second run"}} = FailedLog.read(["1", "2"], 2, github: GitHub)
    assert excerpt == "Run 1 failed log:\nstack\nlast\n\nRun 2 failed log:\nall good\nFAILED: second run"
    assert {:ok, %{error: "ERROR: broken"}} = FailedLog.read(["1", "2"], 3, github: GitHub)
    assert {:ok, %{error: "stack"}} = FailedLog.read(["1", "1"], 2, github: GitHub)

    assert {:ok, %{excerpt: "No GitHub Actions run id was available for the failed check.", error: _error}} = FailedLog.read([], 3)
    assert {:error, {:failed_log_unavailable, "bad", :gone}} = FailedLog.read(["1", "bad"], 3, github: GitHub)
  end

  test "read/3 with isolate_steps cuts the excerpt from the failed step's own lines, not the later steps'" do
    assert {:ok, %{excerpt: excerpt, error: error}} = FailedLog.read(["timed"], 60, github: JobsLog, isolate_steps: true, repo: "acme/app")
    assert error == JobLogs.failure()
    assert [_script, _script_end, _output, first, "release gate\tUNKNOWN STEP\t2026-12-02T07:22:15.1234567Z ##[error]Process completed with exit code 1."] = String.split(excerpt, "\n")
    assert first =~ JobLogs.failure()

    # Its lines cannot be told apart without the step's times: the excerpt names the step and no line is quoted.
    assert {:ok, %{excerpt: notice, error: ""}} = FailedLog.read(["untimed"], 60, github: JobsLog, isolate_steps: true)
    assert notice =~ "The lines of the failed step “Test the desktop lock” (job “release gate”) could not be separated from the job's log"

    # Several runs: the first error is the first isolated run's.
    assert {:ok, %{error: error}} = FailedLog.read(["untimed", "timed"], 60, github: JobsLog, isolate_steps: true)
    assert error == JobLogs.failure()
    assert {:ok, %{error: ""}} = FailedLog.read(["untimed", "untimed"], 60, github: JobsLog, isolate_steps: true)

    # Jobs that cannot be read, or name no failed step, keep the excerpt of the log as gh prints it.
    for run_id <- ["unread", "unnamed"] do
      assert {:ok, %{excerpt: excerpt}} = FailedLog.read([run_id], 3, github: JobsLog, isolate_steps: true)
      assert excerpt =~ "Pruned build"
    end
  end
end
