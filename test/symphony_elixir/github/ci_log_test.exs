defmodule SymphonyElixir.GitHub.CiLogTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.CiLog
  alias SymphonyElixir.GitHub.CiRefusal
  alias SymphonyElixir.GitHub.StepLog
  alias SymphonyElixir.TestSupport.{JobLogs, RerunRun}

  @repo "acme/app"
  @run_url "https://github.com/acme/app/actions/runs/101"
  @run ["api", "repos/acme/app/actions/runs/101"]
  @jobs ["api", "repos/acme/app/actions/runs/101/attempts/1/jobs?per_page=100"]
  @job ["api", "repos/acme/app/actions/jobs/201"]
  @log ["api", "repos/acme/app/actions/jobs/201/logs"]

  # A `gh` that answers from `answers` (`fn args -> {output, status} end`) and reports each call.
  defp gh(answers) do
    recipient = self()

    fn args, _opts ->
      send(recipient, {:gh, args})
      answers.(args)
    end
  end

  # The answers of a repository with run 101: a failed `test` job (201) and a green `lint` job (202).
  defp answers(overrides \\ %{}) do
    fn args ->
      case Map.fetch(overrides, args) do
        {:ok, answer} -> answer
        :error -> default_answer(args)
      end
    end
  end

  defp default_answer(@run), do: json(run_payload())
  defp default_answer(@jobs), do: jobs([test_job(), lint_job()])
  defp default_answer(@job), do: json(test_job())
  defp default_answer(["api", "repos/acme/app/actions/jobs/202"]), do: json(lint_job())
  defp default_answer(["api", "repos/acme/app/check-runs/" <> _annotations]), do: json(annotations())
  defp default_answer(@log), do: {log(5), 0}
  defp default_answer(["api", "repos/acme/app/actions/jobs/202/logs"]), do: {"2026-10-20T06:30:00.000Z ok\n", 0}

  defp json(payload), do: {Jason.encode!(payload), 0}
  defp jobs(jobs), do: json(%{"jobs" => jobs})

  defp run_payload(attrs \\ %{}),
    do: Map.merge(%{"id" => 101, "html_url" => @run_url, "name" => "CI", "run_attempt" => 1, "status" => "completed", "conclusion" => "failure"}, attrs)

  defp test_job(attrs \\ %{}) do
    Map.merge(
      %{
        "id" => 201,
        "run_id" => 101,
        "run_attempt" => 1,
        "name" => "test",
        "conclusion" => "failure",
        "html_url" => @run_url <> "/job/201",
        "steps" => [
          %{"name" => "Set up job", "number" => 1, "conclusion" => "success"},
          %{"name" => "Verify app bundle", "number" => 2, "conclusion" => "failure", "started_at" => "2026-10-20T06:30:00Z", "completed_at" => "2026-10-20T06:31:00Z"}
        ]
      },
      attrs
    )
  end

  defp lint_job(attrs \\ %{}),
    do: test_job(Map.merge(%{"id" => 202, "name" => "lint", "conclusion" => "success", "html_url" => @run_url <> "/job/202", "steps" => []}, attrs))

  defp desktop_lock_job(steps), do: test_job(%{"name" => "release gate / mac checks (app)", "steps" => steps})

  defp annotations do
    [
      %{"annotation_level" => "failure", "path" => ".github", "start_line" => 26, "title" => "", "message" => "Process completed with exit code 1.\nSee the log."},
      %{"annotation_level" => "warning", "message" => "Node 16 is deprecated"},
      "not an annotation"
    ]
  end

  # `count` lines of the job's log as the jobs API serves it, the last one the cause.
  defp log(count) do
    lines = for n <- 1..(count - 1), do: "2026-10-20T06:30:0#{rem(n, 10)}.123Z line #{n}"
    Enum.join(lines ++ ["2026-10-20T06:31:00.000Z printf: write error: Broken pipe"], "\n") <> "\n"
  end

  defp read(target, opts \\ [], overrides \\ %{}) do
    CiLog.read(@repo, target, Keyword.merge([gh_runner: gh(answers(overrides))], opts))
  end

  describe "target/1" do
    test "takes exactly one of run_id, job_id and pr_number, as a number or a string of digits" do
      assert CiLog.target(%{"run_id" => 101}) == {:ok, {:run, "101"}}
      assert CiLog.target(%{"job_id" => "201"}) == {:ok, {:job, "201"}}
      assert CiLog.target(%{"pr_number" => 7, "failed_only" => true}) == {:ok, {:pr, "7"}}
      assert CiLog.target(%{}) == {:error, :missing_ci_log_target}
      assert CiLog.target(%{"run_id" => 1, "job_id" => 2}) == {:error, :ambiguous_ci_log_target}
      assert CiLog.target(%{"run_id" => "1; rm -rf /"}) == {:error, :invalid_ci_log_target}
      assert CiLog.target(%{"run_id" => 0}) == {:error, :invalid_ci_log_target}
      assert CiLog.target(%{"job_id" => 1.5}) == {:error, :invalid_ci_log_target}
    end
  end

  describe "repo_from_url/1" do
    test "reads the repository of a run, job or pull request URL" do
      assert CiLog.repo_from_url(@run_url) == "acme/app"
      assert CiLog.repo_from_url("https://github.com/acme/app/pull/7") == "acme/app"
      assert CiLog.repo_from_url("https://ghe.acme.test/acme/app/actions/runs/1/job/2") == "ghe.acme.test/acme/app"
      assert CiLog.repo_from_url("https://linear.app/acme/issue/TP-1") == nil
      assert CiLog.repo_from_url(nil) == nil
    end
  end

  describe "read/3 of a run" do
    test "reads the failed jobs: failed steps, annotations and the log without gh's columns" do
      assert {:ok, read} = read({:run, "101"})

      assert %{repo: @repo, target: "run 101", workflow: "CI", url: @run_url, failed_only: true, omitted_jobs: 0} = read
      assert [job] = read.jobs
      assert %{job_id: "201", run_id: "101", name: "test", conclusion: "FAILURE", url: @run_url <> "/job/201"} = job
      assert job.failed_steps == ["Verify app bundle"]
      assert job.annotations == ["failure .github:26 Process completed with exit code 1. See the log.", "warning Node 16 is deprecated"]
      assert job.log =~ ~r/\Aline 1\n/
      assert String.ends_with?(job.log, "printf: write error: Broken pipe")
      assert %{attempt: 1, first_line: 1, last_line: 5, total_lines: 5, truncated: false, rest: nil} = job
      assert %{attempt: 1, attempt_count: 1, attempts: [%{attempt: 1, conclusion: "failure"}], attempt_notice: nil} = read

      refute_received {:gh, ["api", "repos/acme/app/actions/jobs/202/logs"]}
    end

    test "asked for, each job names its failed tests: from its annotations, else from every line of its log" do
      annotations = ["api", "repos/acme/app/check-runs/201/annotations"]
      vitest = json([%{"annotation_level" => "failure", "path" => "app/src/a.test.ts", "title" => "src/a.test.ts > adds", "message" => "expected"}])

      assert {:ok, %{jobs: [%{failed_tests: [%{name: "app/src/a.test.ts > adds", file: "app/src/a.test.ts"}]} = job]}} =
               read({:run, "101"}, [failed_tests: true, annotations: false], %{annotations => vitest})

      assert job.annotations == []

      exunit = Enum.map_join(["  1) test adds (MyApp.ATest)", "     test/a_test.exs:12", "     boom", "", "1 test, 1 failure"] ++ List.duplicate("after", 20), "\n", &"2026-10-20T06:30:05.000Z #{&1}")
      assert {:ok, %{jobs: [job]}} = read({:run, "101"}, [failed_tests: true, line_limit: 3], %{@log => {exunit, 0}})
      assert job.failed_tests == [%{name: "test adds (MyApp.ATest)", file: "test/a_test.exs"}]

      # Neither names one, or it was not asked for.
      assert {:ok, %{jobs: [%{failed_tests: []}]}} = read({:run, "101"}, [failed_tests: true], %{annotations => {"HTTP 500", 1}})
      assert {:ok, %{jobs: [job]}} = read({:run, "101"})
      refute Map.has_key?(job, :failed_tests)
    end

    test "a long log is its end, each line clipped, and says how to read the lines before" do
      long = "2026-10-20T06:31:00.000Z " <> String.duplicate("x", 3_000)
      overrides = %{@log => {log(1_000) <> long <> "\n", 0}}

      assert {:ok, %{jobs: [job]}} = read({:run, "101"}, [], overrides)

      assert %{first_line: 602, last_line: 1_001, total_lines: 1_001, truncated: true} = job
      assert job.rest == "These are lines 602 to 1001 of 1001. Call {{tool:github_ci_log}} with job_id 201 and from_line 202 for the ones just before them."
      lines = String.split(job.log, "\n")
      assert length(lines) == CiLog.default_line_limit()
      assert hd(lines) == "line 602"
      assert Enum.at(lines, -2) == "printf: write error: Broken pipe"
      assert String.length(List.last(lines)) == StepLog.line_chars()

      # Those lines, read on from the one the first answer names, and the whole job's as well.
      assert {:ok, %{jobs: [page]}} = read({:job, "201"}, [from_line: 202], overrides)
      assert %{log: "line 202\n" <> _lines, first_line: 202, last_line: 601} = page
      assert page.rest == "These are lines 202 to 601 of 1001. Call {{tool:github_ci_log}} with job_id 201 and from_line 1 for the ones just before them, or from_line 602 for the ones after them."
      assert {:ok, %{jobs: [%{rest: rest}]}} = read({:job, "201"}, [from_line: 1, failed_only: false], overrides)
      assert rest =~ "with job_id 201, failed_only false and from_line 401 for the ones after them."

      assert {:error, {:ci_log, %{"code" => "from_line_past_end", "message" => "The log of job 201 has 1001 lines, so none from line 1002 on."}}} =
               read({:job, "201"}, [from_line: 1_002], overrides)
    end

    test "an answer holds at most its characters, shared between its jobs" do
      wide = Enum.map_join(1..400, "\n", fn _line -> "2026-10-20T06:30:01.000Z " <> String.duplicate("y", 499) end)
      overrides = %{@jobs => jobs([test_job(), lint_job(%{"conclusion" => "failure"})]), @log => {wide, 0}, ["api", "repos/acme/app/actions/jobs/202/logs"] => {wide, 0}}

      assert {:ok, %{jobs: [first, second]}} = read({:run, "101"}, [], overrides)
      assert String.length(first.log) + String.length(second.log) <= CiLog.answer_chars()
      assert %{first_line: 361, last_line: 400, total_lines: 400, truncated: true} = first
    end

    test "a smaller line limit keeps fewer lines" do
      assert {:ok, %{line_limit: 2, jobs: [job]}} = read({:run, "101"}, line_limit: 2)
      assert job.log == "line 4\nprintf: write error: Broken pipe"
      assert job.truncated
    end

    test "an empty log or invalid bytes still read" do
      no_steps = %{@jobs => jobs([test_job(%{"steps" => []})])}
      assert {:ok, %{jobs: [%{log: "", first_line: 0, last_line: 0, total_lines: 0, rest: nil}]}} = read({:run, "101"}, [], Map.put(no_steps, @log, {"", 0}))
      assert {:ok, %{jobs: [%{log: "bad ? byte"}]}} = read({:run, "101"}, [], Map.put(no_steps, @log, {<<"bad ", 0xFF, " byte">>, 0}))
    end

    test "a failed step followed by steps that print more reads the failed step's own end" do
      overrides = %{@jobs => jobs([desktop_lock_job(JobLogs.steps(:snake))]), @log => {JobLogs.log(), 0}}
      assert {:ok, %{jobs: [job]}} = read({:run, "101"}, [], overrides)
      assert %{failed_steps: ["Test the desktop lock"], log_of: "failed_steps", notice: nil} = job
      assert %{first_line: 1, last_line: 5, total_lines: 5, truncated: false} = job

      assert job.log ==
               "##[group]Run scripts/test-desktop-lock.sh\n##[endgroup]\nTesting the desktop lock\n#{JobLogs.failure()}\n##[error]Process completed with exit code 1."

      # One job reads the same, and the line limit keeps the step's end.
      overrides = %{@job => json(desktop_lock_job(JobLogs.steps(:snake))), @log => {JobLogs.log(), 0}}
      assert {:ok, %{jobs: [job]}} = read({:job, "201"}, [line_limit: 2], overrides)
      assert %{log: "#{JobLogs.failure()}\n##[error]Process completed with exit code 1.", total_lines: 5, truncated: true} == Map.take(job, [:log, :total_lines, :truncated])
    end

    test "several jobs are read by their ids, each failed, whole and without annotations when asked" do
      long = Enum.map_join(1..500, "\n", &"2026-12-02T07:22:05.0Z line #{&1}")
      answers = fn id, conclusion -> json(test_job(%{"id" => id, "conclusion" => conclusion, "steps" => []})) end
      job = fn id -> ["api", "repos/acme/app/actions/jobs/#{id}"] end
      logs = fn id -> ["api", "repos/acme/app/actions/jobs/#{id}/logs"] end
      ids = Enum.map(301..312, &to_string/1)
      overrides = Map.merge(Map.new(ids, &{job.(&1), answers.(&1, "failure")}), Map.new(ids, &{logs.(&1), {long, 0}}))

      assert {:ok, read} = read({:jobs, ids}, [whole: true, annotations: false], overrides)
      assert %{target: "jobs 301, 302" <> _more, omitted_jobs: 0} = read
      assert length(read.jobs) == 12
      assert Enum.all?(read.jobs, &(&1.total_lines == 500 and not &1.truncated and &1.annotations == []))

      # An agent's read of them is bounded.
      assert {:ok, %{omitted_jobs: 2, jobs: [first | _more]}} = read({:jobs, ids}, [annotations: false], overrides)
      assert first.truncated

      passed = Map.put(overrides, job.("302"), answers.("302", "success"))
      assert read({:jobs, ["301", "302"]}, [], passed) == {:error, {:job_not_failed, "302", "SUCCESS"}}
    end

    test "several failed steps each give their own lines, in order" do
      steps = for step <- JobLogs.steps(:snake), do: if(step["number"] == 9, do: %{step | "conclusion" => "failure"}, else: step)

      overrides = %{
        @jobs => jobs([desktop_lock_job(steps)]),
        @log => {JobLogs.log(), 0}
      }

      assert {:ok, %{jobs: [job]}} = read({:run, "101"}, [], overrides)
      assert %{failed_steps: ["Test the desktop lock", "Prune the build store"], log_of: "failed_steps", total_lines: 306} = job
      assert job.log =~ ~r/\A##\[group\]Run scripts\/test-desktop-lock.sh\n.*exit code 1\.\n##\[group\]Run scripts\/prune-build-store.sh\n/s
      refute job.log =~ "Downloading"
    end

    test "a failed step whose lines cannot be told apart is named, and the log is said to be the whole job's" do
      untimed = JobLogs.steps(:snake, times: false)

      overrides = %{
        @jobs => jobs([desktop_lock_job(untimed)]),
        @log => {JobLogs.log(), 0}
      }

      assert {:ok, %{jobs: [job]}} = read({:run, "101"}, [], overrides)
      assert %{log_of: "job", truncated: true, total_lines: 911} = job

      assert job.notice ==
               "The lines of the failed step 7 “Test the desktop lock” could not be separated from the job's log: GitHub's log names no step for them " <>
                 "and the step's times do not place them. The log below is the whole job's, every step's, not that step's own output."

      # Several, one without a number: each is named.
      steps = for step <- untimed, do: if(step["number"] == 9, do: %{step | "conclusion" => "failure", "number" => nil}, else: step)
      overrides = Map.put(overrides, @jobs, jobs([desktop_lock_job(steps)]))
      assert {:ok, %{jobs: [%{log_of: "job", notice: notice}]}} = read({:run, "101"}, [], overrides)
      assert notice =~ "The lines of the failed steps 7 “Test the desktop lock”, “Prune the build store” could not be separated"
      assert notice =~ "not those steps' own output."

      # A failed job that names no failed step reads its log as gh prints it, with no notice.
      no_steps = Map.put(overrides, @jobs, jobs([desktop_lock_job([])]))
      assert {:ok, %{jobs: [%{log_of: "job", notice: nil, failed_steps: []}]}} = read({:run, "101"}, [], no_steps)
    end

    test "reads at most ten jobs and counts the rest" do
      jobs = for n <- 1..12, do: test_job(%{"id" => 300 + n, "name" => "shard #{n}"})

      runner =
        gh(fn
          @run -> json(run_payload())
          @jobs -> jobs(jobs)
          ["api", path] -> if String.ends_with?(path, "/logs"), do: {"boom", 0}, else: {"[]", 0}
        end)

      assert {:ok, read} = CiLog.read(@repo, {:run, "101"}, gh_runner: runner)
      assert length(read.jobs) == CiLog.job_limit()
      assert read.omitted_jobs == 2
      assert hd(read.jobs).annotations == []
    end

    test "with failed_only false reads every job and its whole log" do
      assert {:ok, %{failed_only: false, jobs: [test, lint]}} = read({:run, "101"}, failed_only: false)
      assert test.job_id == "201"
      assert lint.job_id == "202"
      assert lint.log == "ok"
      assert lint.failed_steps == []
    end

    test "refuses a run of another repository" do
      other = %{@run => json(run_payload(%{"html_url" => "https://github.com/evil/app/actions/runs/101"}))}
      assert read({:run, "101"}, [], other) == {:error, {:run_not_in_repo, "101", @repo}}

      no_url = %{@run => json(Map.delete(run_payload(), "html_url"))}
      assert read({:run, "101"}, [], no_url) == {:error, {:run_not_in_repo, "101", @repo}}
    end

    test "a run with no failed job is an error when failed_only is set" do
      green = %{@run => json(run_payload(%{"conclusion" => "success"})), @jobs => jobs([nil, lint_job()])}
      assert read({:run, "101"}, [], green) == {:error, {:no_failed_jobs, "attempt 1 of run 101 (its attempts: 1 success)"}}
    end

    test "passes on gh's failures and payloads it cannot read" do
      missing = %{@run => {"HTTP 404: Not Found", 1}}
      assert {:error, {:gh_failed, _args, 1, "HTTP 404: Not Found"}} = read({:run, "101"}, [], missing)

      garbled = %{@run => {"[]", 0}}
      assert read({:run, "101"}, [], garbled) == {:error, :invalid_ci_run_payload}

      no_log = %{@log => {"log not found", 1}}
      assert {:error, {:ci_log_unavailable, "201", {:gh_failed, _args, 1, "log not found"}}} = read({:run, "101"}, [], no_log)
    end

    test "a job whose log cannot be read says why in GitHub's words, and the others are read" do
      cancelled = lint_job(%{"conclusion" => "cancelled"})
      gone = {~s|{"message":"Not Found"}gh: Not Found (HTTP 404)|, 1}
      overrides = %{@jobs => jobs([cancelled, test_job()]), ["api", "repos/acme/app/actions/jobs/202/logs"] => gone}
      assert {:ok, %{jobs: [unread, %{job_id: "201", total_lines: 5}]}} = read({:run, "101"}, [], overrides)
      assert %{job_id: "202", log: "", notice: notice} = unread
      assert notice == ~s|This job's log could not be read. GitHub answered: {"message":"Not Found"}gh: Not Found (HTTP 404) (gh ended with status 1).|
    end

    test "a job that has not ended has no log yet, and says so" do
      no_log = {"<Error><Code>BlobNotFound</Code></Error>gh: HTTP 404", 1}
      running = %{["api", "repos/acme/app/actions/jobs/201"] => json(test_job(%{"conclusion" => nil})), @log => no_log}
      assert {:error, reason} = read({:job, "201"}, [failed_only: false], running)
      assert reason == {:ci_log_unavailable, "201", :job_not_ended}
      sentence = CiRefusal.sentence(reason)
      assert sentence == "The log of job 201 could not be read. The job has not ended, and GitHub gives a job's log once it has."
    end

    test "annotations that cannot be read are left out" do
      overrides = %{["api", "repos/acme/app/check-runs/201/annotations"] => {"HTTP 403", 1}}
      assert {:ok, %{jobs: [%{annotations: []}]}} = read({:run, "101"}, [], overrides)
    end

    test "refuses a repository that is not owner/repo or host/owner/repo" do
      assert CiLog.read("acme", {:run, "101"}, gh_runner: gh(answers())) == {:error, {:invalid_ci_log_repo, "acme"}}
      assert CiLog.read("", {:run, "101"}) == {:error, {:invalid_ci_log_repo, ""}}
    end
  end

  describe "read/3 of a run that failed and passed when run again" do
    @failed_step_log Enum.join(
                       [
                         "##[group]Run pnpm images:publish",
                         "pnpm images:publish",
                         "shell: /usr/bin/bash -e {0}",
                         "env:",
                         "  PNPM_HOME: /home/runner/setup-pnpm/node_modules/.bin",
                         "##[endgroup]",
                         "",
                         "> app@ images:publish /home/runner/_work/app/app",
                         "> pnpm --silent --filter @app/images run images publish",
                         "",
                         RerunRun.cause(),
                         "\u2009ELIFECYCLE\u2009 Command failed with exit code 1.",
                         "##[error]Process completed with exit code 1."
                       ],
                       "\n"
                     )

    defp read_rerun(target, opts \\ []), do: CiLog.read(@repo, target, [gh_runner: RerunRun.gh()] ++ opts)

    test "reads the attempt that failed, its failed step's log whole, and names the others" do
      assert {:ok, read} = read_rerun({:run, RerunRun.run_id()})
      assert %{attempt: 1, attempt_count: 2, attempts: attempts} = read
      assert [%{attempt: 2, conclusion: "success"}, %{attempt: 1, conclusion: "failure"}] = attempts

      assert read.attempt_notice ==
               "This is attempt 1 of 2. The run's attempts, the latest first: 2 success, 1 failure. Pass `attempt` with the run_id to read another."

      assert [%{name: "publish-images", attempt: 1, log_of: "failed_steps", total_lines: 13, truncated: false, rest: nil} = job] = read.jobs
      assert job.job_id == RerunRun.failed_job_id()
      assert job.log == @failed_step_log

      # Its attempt named, or its job by id, it reads the same.
      assert {:ok, %{jobs: [%{log: @failed_step_log}]}} = read_rerun({:run, RerunRun.run_id()}, attempt: 1)
      assert {:ok, %{jobs: [%{log: @failed_step_log, attempt: 1}]}} = read_rerun({:job, RerunRun.failed_job_id()})
    end

    test "reads the attempt it is asked for, and the latest when any job will do" do
      assert read_rerun({:run, RerunRun.run_id()}, attempt: 2) == {:error, {:no_failed_jobs, "attempt 2 of run 50888396461 (its attempts: 2 success, 1 failure)"}}

      gh = RerunRun.gh()
      runner = fn ["api", path] = args, opts -> if String.ends_with?(path, "/logs"), do: {"2026-12-21T22:21:53.1Z ok", 0}, else: gh.(args, opts) end
      any_job = [failed_only: false, gh_runner: runner]
      assert {:ok, %{attempt: 2, jobs: [_publish, _gate]}} = read_rerun({:run, RerunRun.run_id()}, any_job)

      assert {:error, {:ci_log, %{"code" => "attempt_not_found", "message" => "Run 50888396461 has no attempt 3: it has 2."}}} =
               read_rerun({:run, RerunRun.run_id()}, attempt: 3)
    end

    test "an attempt GitHub does not give, or that has not ended, is said so" do
      running = json(run_payload(%{"run_attempt" => 3, "status" => "in_progress", "conclusion" => nil}))

      overrides = %{
        @run => running,
        ["api", "repos/acme/app/actions/runs/101/attempts/2"] => {"HTTP 502", 1},
        ["api", "repos/acme/app/actions/runs/101/attempts/1"] => json(%{"conclusion" => nil, "status" => nil}),
        ["api", "repos/acme/app/actions/runs/101/attempts/3/jobs?per_page=100"] => jobs([test_job()])
      }

      assert {:ok, %{attempt: 3, attempt_notice: notice}} = read({:run, "101"}, [], overrides)
      assert notice =~ "the latest first: 3 in_progress, 2 could not be read (GitHub answered: HTTP 502 (gh ended with status 1)), 1 has no conclusion."
    end
  end

  test "options/1 takes an attempt with a run, and a line with a job" do
    assert CiLog.options(%{"run_id" => 1, "attempt" => "2"}) == {:ok, [attempt: 2, from_line: nil]}
    assert CiLog.options(%{"job_id" => 1, "from_line" => 201, "attempt" => nil}) == {:ok, [attempt: nil, from_line: 201]}

    for {args, code} <- [
          {%{"job_id" => 1, "attempt" => 1}, "attempt_without_run"},
          {%{"run_id" => 1, "from_line" => 1}, "from_line_without_job"},
          {%{"run_id" => 1, "attempt" => 0}, "invalid_attempt"},
          {%{"job_id" => 1, "from_line" => "end"}, "invalid_from_line"}
        ],
        do: assert({:error, {:ci_log, %{"code" => ^code}}} = CiLog.options(args))
  end

  describe "read/3 of a job" do
    test "reads one failed job" do
      assert {:ok, %{target: "job 201", url: url, jobs: [job]}} = read({:job, "201"})
      assert url == @run_url <> "/job/201"
      assert %{job_id: "201", run_id: "101", failed_steps: ["Verify app bundle"]} = job
    end

    test "refuses a job that did not fail when failed_only is set, and reads it when it is not" do
      assert read({:job, "202"}) == {:error, {:job_not_failed, "202", "SUCCESS"}}
      assert {:ok, %{jobs: [%{job_id: "202", log: "ok"}]}} = read({:job, "202"}, failed_only: false)

      bare = %{["api", "repos/acme/app/actions/jobs/202"] => json(lint_job(%{"conclusion" => nil, "run_id" => nil}))}
      assert {:ok, %{jobs: [job]}} = read({:job, "202"}, [failed_only: false], bare)
      assert %{job_id: "202", run_id: nil, conclusion: nil, failed_steps: []} = job
    end

    test "refuses a job of another repository" do
      other = %{@job => json(test_job(%{"html_url" => "https://github.com/evil/app/actions/runs/9/job/201"}))}
      assert read({:job, "201"}, [], other) == {:error, {:job_not_in_repo, "201", @repo}}

      garbled = %{@job => {"not json", 0}}
      assert read({:job, "201"}, [], garbled) == {:error, :invalid_ci_job_payload}
    end

    test "on GitHub Enterprise reads through the host" do
      runner =
        gh(fn
          ["api", "--hostname", "ghe.acme.test", "repos/acme/app/actions/jobs/201"] ->
            json(test_job(%{"steps" => [], "html_url" => "https://ghe.acme.test/acme/app/actions/runs/101/job/201", "run_id" => "101"}))

          ["api", "--hostname", "ghe.acme.test", "repos/acme/app/check-runs/201/annotations"] ->
            {"[]", 0}

          ["api", "--hostname", "ghe.acme.test", "repos/acme/app/actions/jobs/201/logs"] ->
            {"boom", 0}
        end)

      assert {:ok, %{jobs: [%{log: "boom", run_id: "101"}]}} = CiLog.read("ghe.acme.test/acme/app", {:job, "201"}, gh_runner: runner)
    end
  end

  describe "read/3 of a pull request" do
    defp pr_answer(checks) do
      %{
        [
          "pr",
          "view",
          "https://github.com/acme/app/pull/7",
          "--json",
          "id,number,state,title,url,headRefName,headRefOid,baseRefName,isCrossRepository,headRepository,mergeable,mergeStateStatus,autoMergeRequest,statusCheckRollup"
        ] => json(%{"url" => "https://github.com/acme/app/pull/7", "headRefOid" => "abc", "statusCheckRollup" => checks})
      }
    end

    defp check(name, conclusion, url), do: %{"__typename" => "CheckRun", "name" => name, "status" => "COMPLETED", "conclusion" => conclusion, "detailsUrl" => url}

    test "reads the jobs of its failed GitHub Actions checks in this repository" do
      checks = [
        check("test", "FAILURE", @run_url <> "/job/201"),
        check("lint", "SUCCESS", @run_url <> "/job/202"),
        check("other repo", "FAILURE", "https://github.com/evil/app/actions/runs/9/job/9"),
        check("an app's check", "FAILURE", "https://ci.example.test/build/1"),
        %{"__typename" => "StatusContext", "context" => "deploy", "state" => "FAILURE"}
      ]

      assert {:ok, %{target: "pr 7", url: "https://github.com/acme/app/pull/7", jobs: [job], omitted_jobs: 0}} = read({:pr, "7"}, [], pr_answer(checks))
      assert job.job_id == "201"
    end

    test "with failed_only false reads every job check" do
      checks = [check("test", "FAILURE", @run_url <> "/job/201"), check("lint", "SUCCESS", @run_url <> "/job/202")]
      assert {:ok, %{jobs: [%{job_id: "201"}, %{job_id: "202"}]}} = read({:pr, "7"}, [failed_only: false], pr_answer(checks))
    end

    test "a pull request with no failed job is an error" do
      checks = [check("lint", "FAILURE", "https://ci.example.test/build/1")]
      assert read({:pr, "7"}, [], pr_answer(checks)) == {:error, {:no_failed_jobs, "the checks of pull request 7, each as its latest attempt ended"}}
    end

    test "reads at most ten jobs and counts the rest" do
      checks = for n <- 1..11, do: check("shard #{n}", "FAILURE", "#{@run_url}/job/#{300 + n}")

      runner =
        gh(fn
          ["pr", "view" | _rest] = args -> pr_answer(checks) |> Map.fetch!(args)
          ["api", "repos/acme/app/check-runs/" <> _annotations] -> {"[]", 0}
          ["api", path] -> if String.ends_with?(path, "/logs"), do: {"boom", 0}, else: json(test_job(%{"steps" => []}))
        end)

      assert {:ok, read} = CiLog.read(@repo, {:pr, "7"}, gh_runner: runner)
      assert length(read.jobs) == 10
      assert read.omitted_jobs == 1
      refute_received {:gh, ["api", "repos/acme/app/actions/jobs/311"]}
    end

    test "a job that cannot be read fails the read" do
      checks = [check("test", "FAILURE", @run_url <> "/job/201")]
      overrides = Map.put(pr_answer(checks), @job, {"HTTP 404", 1})
      assert {:error, {:gh_failed, _args, 1, "HTTP 404"}} = read({:pr, "7"}, [], overrides)
    end

    test "a pull request that cannot be read fails the read" do
      overrides = %{
        [
          "pr",
          "view",
          "https://github.com/acme/app/pull/7",
          "--json",
          "id,number,state,title,url,headRefName,headRefOid,baseRefName,isCrossRepository,headRepository,mergeable,mergeStateStatus,autoMergeRequest,statusCheckRollup"
        ] => {"no pull requests found", 1}
      }

      assert {:error, _reason} = read({:pr, "7"}, [], overrides)
    end
  end

  test "failed?/1 reads any failed conclusion, in any case" do
    assert CiLog.failed?("failure")
    assert CiLog.failed?("TIMED_OUT")
    refute CiLog.failed?("success")
    refute CiLog.failed?(nil)
  end
end
