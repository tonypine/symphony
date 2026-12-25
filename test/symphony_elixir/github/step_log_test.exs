defmodule SymphonyElixir.GitHub.StepLogTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.StepLog
  alias SymphonyElixir.TestSupport.{JobLogs, RerunRun}

  @failed_lines [
    "##[group]Run scripts/test-desktop-lock.sh",
    "##[endgroup]",
    "Testing the desktop lock",
    JobLogs.failure(),
    "##[error]Process completed with exit code 1."
  ]

  defp failed_step(keys \\ :camel, opts \\ []), do: keys |> JobLogs.steps(opts) |> StepLog.steps() |> StepLog.failed() |> hd()

  defp contents({:ok, lines}), do: Enum.map(lines, &(&1 |> String.split("Z ", parts: 2) |> List.last()))

  test "steps/1 reads gh's and the jobs API's steps alike, and failed/1 keeps the failed ones" do
    assert StepLog.steps(JobLogs.steps(:camel)) == StepLog.steps(JobLogs.steps(:snake))

    assert [%{number: 7, name: "Test the desktop lock", conclusion: "FAILURE", started_at: "2026-12-02T07:22:02Z", completed_at: "2026-12-02T07:22:15Z"}] =
             StepLog.failed(StepLog.steps(JobLogs.steps() ++ ["not a step"]))

    assert StepLog.steps(nil) == []
    assert [%{name: nil, conclusion: nil}] = StepLog.steps([%{}])
    assert StepLog.failed?("timed_out")
    refute StepLog.failed?(nil)
  end

  test "isolate/3 reads the step's lines from gh's step column when it names the step" do
    assert contents(StepLog.isolate(JobLogs.log(step_column: :named), nil, failed_step(:camel, times: false))) == @failed_lines
  end

  test "isolate/3 reads them from the step's times when gh names no step, trimmed at the steps that share its boundary seconds" do
    assert contents(StepLog.isolate(JobLogs.log(), nil, failed_step())) == @failed_lines
    assert contents(StepLog.isolate(JobLogs.log(), nil, failed_step(:snake))) == @failed_lines
    # A step without a name is placed by its times alone.
    assert contents(StepLog.isolate(JobLogs.log(), nil, %{failed_step() | name: nil})) == @failed_lines
  end

  test "isolate/3 cannot tell the step's lines apart without its times, with times it cannot read, or with no line in them" do
    log = JobLogs.log()
    step = failed_step()

    assert StepLog.isolate(log, nil, failed_step(:camel, times: false)) == :error
    assert StepLog.isolate(log, nil, %{step | started_at: "yesterday"}) == :error
    assert StepLog.isolate(log, nil, %{step | completed_at: "2026-12-02T07:00:00Z"}) == :error
    assert StepLog.isolate(log, nil, %{step | started_at: "2026-12-03T07:00:00Z", completed_at: "2026-12-03T07:00:10Z"}) == :error
    assert StepLog.isolate("", nil, step) == :error
  end

  test "isolate/3 keeps the named job's lines of a run's log, and a line gh printed without columns stays with the one before" do
    other = "other job\tUNKNOWN STEP\t2026-12-02T07:22:05.0Z ERROR: the other job's failure"
    run_log = Enum.join([JobLogs.log(job: "release gate"), other, "a line without columns"], "\n")

    assert contents(StepLog.isolate(run_log, "release gate", failed_step())) == @failed_lines
    assert {:ok, [_other, "a line without columns"]} = StepLog.isolate(run_log, "other job", failed_step())

    # A job named otherwise than the log's only job reads the whole log; among several, none.
    assert contents(StepLog.isolate(JobLogs.log(), "mac checks", failed_step())) == @failed_lines
    assert StepLog.isolate(run_log, "missing job", failed_step()) == :error

    # Lines before any with columns have no time.
    assert StepLog.isolate("no columns\nat all", nil, failed_step()) == :error
  end

  test "isolate/3 ends a failed step at the runner's exit line, whatever the next step printed in the same second" do
    {log, 0} = RerunRun.answer("actions/jobs/#{RerunRun.failed_job_id()}/logs")
    step = %{name: "Publish the app images", started_at: "2026-12-21T20:12:51Z", completed_at: "2026-12-21T20:12:53Z"}

    assert {:ok, lines} = StepLog.isolate(log, nil, step)
    assert length(lines) == 13
    assert StepLog.plain(hd(lines)) == "##[group]Run pnpm images:publish"
    assert StepLog.plain(Enum.at(lines, 1)) == "pnpm images:publish"
    assert List.last(lines) =~ "##[error]Process completed with exit code 1."
  end

  test "page/2 gives every line when they fit, else the end, or the lines from one on, within both limits" do
    lines = for n <- 1..5, do: "2026-12-02T07:22:05.0Z line #{n}"
    page = fn opts -> StepLog.page(lines, Keyword.merge([max_lines: 10, max_chars: 100], opts)) end

    assert page.([]) == %{log: "line 1\nline 2\nline 3\nline 4\nline 5", first_line: 1, last_line: 5, total_lines: 5, truncated: false}
    assert %{log: "line 4\nline 5", first_line: 4, last_line: 5, truncated: true} = page.(max_lines: 2)
    assert %{log: "line 4\nline 5", first_line: 4} = page.(max_chars: 15)
    assert %{log: "line 2\nline 3", first_line: 2, last_line: 3, truncated: true} = page.(from_line: 2, max_lines: 2)
    assert %{log: "line 2\nline 3", first_line: 2, last_line: 3} = page.(from_line: 2, max_chars: 15)
    assert %{log: "line 5", first_line: 5, truncated: true} = page.(max_chars: 2)
    assert %{log: "", first_line: 0, last_line: 0, total_lines: 5} = page.(from_line: 6)
    assert StepLog.page([], max_lines: 1, max_chars: 1) == %{log: "", first_line: 0, last_line: 0, total_lines: 0, truncated: false}
  end

  test "isolate/3 reads one job's log as the jobs API serves it, its lines placed by their times alone" do
    api_log = "\uFEFF" <> (JobLogs.log() |> String.replace("release gate / mac checks (app)\tUNKNOWN STEP\t", ""))
    assert contents(StepLog.isolate(api_log, nil, failed_step())) == @failed_lines
  end
end
