defmodule SymphonyElixir.PhaseSteps.FailedCheckTest do
  # The failed-check step of a CI Fix run (TP-1555): what it plans to run again for each check that
  # failed on GitHub, read from the check's own result, and a walk of the CI Fix default list from
  # that step through the step runner, with GitHub's read and the workspace's shell faked.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{PhaseSteps, Questions, RepoManifest, StepList, TicketEvents}
  alias SymphonyElixir.PhaseSteps.FailedCheck
  alias SymphonyElixir.RepoManifest.Scenario

  # A repository whose desktop app declares an end-to-end suite, so its coding runs have the End-to-end tests step.
  @desktop_app %RepoManifest{
    version: 7,
    scenarios: [%Scenario{id: "app-home", covers: ["app"], tool: "xcuitest", run: "xcodebuild test", dir: "macos", needs: [:desktop]}]
  }
  @no_test_runner ": the repository's manifest names no test runner for this check (`ci[].test_runners`)"
  @repo_key "default"
  @issue_id "issue-failed-check"
  @pr_url "https://github.com/acme/app/pull/42"
  @head "0123456789abcdef0123456789abcdef01234567"

  # A workflow file as YAML reads it, shaped as the repository's backend-ci: a summary job that
  # waits on the others and runs only shell lines, and jobs that check the repository out.
  @workflow %{
    "name" => "backend-ci",
    "jobs" => %{
      "lint" => %{"name" => "lint", "steps" => [%{"uses" => "actions/checkout@v5"}, %{"name" => "Run lint", "run" => "mix lint"}]},
      "coverage" => %{"name" => "coverage (${{ matrix.partition }}/4)", "steps" => [%{"uses" => "actions/checkout@v5"}, %{"run" => "mix test"}]},
      "coverage-report" => %{"name" => "coverage report", "needs" => "coverage", "steps" => [%{"uses" => "actions/checkout@v5"}, %{"run" => "mix cover"}]},
      "dialyzer" => %{"steps" => [%{"uses" => "actions/checkout@v5"}, %{"run" => "mix dialyzer"}]},
      "backend-ci" => %{
        "name" => "backend-ci",
        "needs" => ["lint", "coverage-report", "dialyzer"],
        "if" => "${{ !cancelled() }}",
        "steps" => [%{"name" => "Summarize gate results", "env" => %{"LINT_RESULT" => "${{ needs.lint.result }}"}, "run" => "echo \"lint: $LINT_RESULT\""}]
      }
    }
  }

  setup do
    :ok = RunStore.clear()
    :ok
  end

  defp changes(extra \\ %{}) do
    Map.merge(
      %{
        changed: ["lib/app/thing.ex"],
        existing: ["lib/app/thing.ex", "test/app/new_test.exs"],
        tests: ["test/app/thing_test.exs", "test/app/other_test.exs"],
        workflows: [%{"on" => "push"}, @workflow]
      },
      extra
    )
  end

  defp job(fields), do: Map.merge(%{failed_steps: [], annotations: [], log: ""}, fields)

  defp failure(checks), do: %{commit_sha: @head, failed_checks: checks, log_excerpt: "", approved: false}

  # GitHub's read of each job, by job id, as the CI log tool returns it.
  defp reads(jobs) do
    test = self()

    fn repo, {:job, job_id}, opts ->
      send(test, {:read, repo, job_id, opts})

      case Map.fetch(jobs, job_id) do
        {:ok, {:error, reason}} -> {:error, reason}
        {:ok, job} -> {:ok, %{jobs: [job]}}
        :error -> {:ok, %{jobs: []}}
      end
    end
  end

  # The workspace's shell: each command's answer, and every command it is given reported.
  defp runner(answers) do
    test = self()

    fn command, _env, _timeout_ms ->
      send(test, {:ran, command})
      Map.get(answers, command, {:ok, {"ok\n", 0}})
    end
  end

  defp context(checks, jobs, overrides \\ %{}) do
    Map.merge(
      %{
        repo_key: @repo_key,
        issue_id: @issue_id,
        identifier: "TP-88",
        phase: "CI Fix",
        run_id: "run-failed-check",
        workspace: "/tmp/workspace",
        base_branch: "main",
        manifest: @desktop_app,
        host: :macos,
        changes: changes(),
        ci_failure: failure(checks),
        pr_url: @pr_url,
        sink: SymphonyElixir.PhaseSteps.LocalSink,
        command_runner: runner(Map.get(overrides, :answers, %{})),
        failed_check_opts: [read: reads(jobs)] ++ Map.get(overrides, :opts, [])
      },
      Map.drop(overrides, [:answers, :opts])
    )
  end

  defp no_test_runner(name, _files, _ms), do: flunk("no test runner is named, not #{name}")

  defp walk(context) do
    steps = StepList.steps(:ci_fix, @desktop_app)
    PhaseSteps.run_machine_steps(steps, Enum.find(steps, &(&1.id == "failed_check")), context)
  end

  defp completed(step_id \\ "failed_check") do
    for %{payload: %{step_id: ^step_id} = payload} = event <- events("step.completed"), do: Map.put(payload, :artifacts, event.artifacts)
  end

  defp events(type), do: @issue_id |> TicketEvents.query(types: [type], limit: 200) |> Enum.sort_by(& &1.seq)

  defp output(%{artifacts: [artifact | _]}) do
    {:ok, path} = SymphonyElixir.Artifacts.path(artifact_id(artifact))
    File.read!(path)
  end

  defp artifact_id(%{id: id}), do: id
  defp artifact_id(id) when is_binary(id), do: id

  defp test_job, do: job(%{failed_steps: ["Run coverage partition"], annotations: ["failure ExUnit failure: 1) test it works (App.ThingTest)\n test/app/thing_test.exs:12"]})

  describe "the plan" do
    test "a check's name is the job's own, without a matrix's part, and the declared checks are CI's" do
      assert FailedCheck.normalize("coverage (2/4)") == "coverage"
      assert FailedCheck.normalize("checks / macOS Checks") == "macos checks"
      # The Mac checks' jobs, one per runner and one on Linux (TP-1591), keep the check's commands.
      for job <- ["checks / macos checks (app)", "checks / macos checks (tests)", "checks / macos checks (scripts)"],
          do: assert(FailedCheck.normalize(job) == "macos checks")

      assert %{why: why} = FailedCheck.ci_only("dialyzer")
      assert why =~ "takes longer than a run's step allows"
      assert FailedCheck.ci_only("checks / macos checks", "Test update, restart and rollback")
      refute FailedCheck.ci_only("macos checks")

      # A check under its name before the CI workflows were renamed, from an older run on a pull
      # request still open, is read as it is now.
      for {old, now} <- [
            {"make-all", "backend-ci"},
            {"macos", "macos-ci"},
            {"mac checks", "macos checks"},
            {"validate-pr-description", "pr-description-check"},
            {"protected paths", "protected-paths-check"},
            {"seatbelt tests", "sandbox-ci tests"},
            {"appkit dialog", "macos-dialog-check"}
          ],
          do: assert(FailedCheck.current(old) == now)

      assert FailedCheck.current("lint") == "lint"
      assert FailedCheck.ci_only("macos") == FailedCheck.ci_only("macos-ci")
      assert FailedCheck.ci_only("validate-pr-description").why =~ "description"
      assert FailedCheck.ci_only("release gate / mac checks (app)", "Test update, restart and rollback")
      assert [{:shell, "cd macos && swift test"}] = FailedCheck.plan(%{name: "checks / mac checks (tests)"}, {:ok, job(%{failed_steps: ["Run tests"]})}, changes())
      refute FailedCheck.ci_only("lint")

      assert [{:ci_only, "dialyzer", ^why}] = FailedCheck.plan(%{name: "dialyzer"}, {:error, :ci_only}, changes())
    end

    test "a red test job runs its failed test files still in the workspace, from its annotations before its log" do
      log = "test/app/other_test.exs:3: warning: unused\n"
      read = {:ok, job(%{annotations: ["failure 1) test x\n test/app/thing_test.exs:12", "failure test/app/gone_test.exs:4"], log: log})}
      assert [{:tests, ["test/app/thing_test.exs"]}] = FailedCheck.plan(%{name: "coverage (1/4)"}, read, changes())

      read = {:ok, job(%{log: "  1) test y (App.NewTest)\n     test/app/new_test.exs:9\n" <> log})}
      assert [{:tests, ["test/app/new_test.exs", "test/app/other_test.exs"]}] = FailedCheck.plan(%{name: "coverage (2/4)"}, read, changes())

      read = {:ok, job(%{annotations: ["failure test/app/gone_test.exs:4"]})}
      assert [{:unknown, why}] = FailedCheck.plan(%{name: "coverage (3/4)"}, read, changes())
      assert why == "the test files coverage (3/4) failed are no longer in the workspace: test/app/gone_test.exs"
    end

    test "a red coverage report runs the coverage of the modules it names below 100%" do
      annotations = [
        "failure lib/app/thing.ex:12 Coverage App.Thing 95.00%: uncovered lines 12 of lib/app/thing.ex: below 100%",
        "warning lib/app/old.ex:3 Coverage App.Old 90.00%: uncovered lines 3 of lib/app/old.ex: main had it at 100%",
        "failure Process completed with exit code 1."
      ]

      assert [{:coverage, ["lib/app/thing.ex"]}] = FailedCheck.plan(%{name: "coverage report"}, {:ok, job(%{annotations: annotations})}, changes())
    end

    test "any other red job runs the failed steps it knows, and names those it can't, a window-driving one included" do
      steps = [
        "Run tests",
        "Test update, restart and rollback",
        "Test the QA driver's scrolling",
        "Test the QA appearance library",
        "Set up mise tools"
      ]

      assert [
               {:shell, "cd macos && swift test"},
               {:ci_only, "checks / macos checks › Test update, restart and rollback", _why},
               {:unknown, "Symphony has no way to run the step Test the QA driver's scrolling of checks / macos checks outside GitHub" <> @no_test_runner},
               {:unknown, "Symphony has no way to run the step Test the QA appearance library of checks / macos checks outside GitHub" <> @no_test_runner},
               {:unknown, "Symphony has no way to run the step Set up mise tools of checks / macos checks outside GitHub" <> @no_test_runner}
             ] = FailedCheck.plan(%{name: "checks / macos checks"}, {:ok, job(%{failed_steps: steps})}, changes())

      assert [{:unknown, "GitHub names no failed step of lint"}] = FailedCheck.plan(%{name: "lint"}, {:ok, job(%{})}, changes())
      assert [{:unknown, "Symphony could not read the result of lint on GitHub (boom)"}] = FailedCheck.plan(%{name: "lint"}, {:error, :boom}, changes())
      assert FailedCheck.step_commands()[{"lint", "Run lint"}] == "mix lint"
    end

    test "a job that waits on others and runs only shell lines only adds them up, read from the workflow files, never from its log" do
      reported = ["lint", "coverage report", "dialyzer"]
      assert FailedCheck.summary("backend-ci", [@workflow]) == reported
      assert FailedCheck.summary("CI / backend-ci", [%{"jobs" => []}, @workflow]) == reported

      # A check from a run before `make-all` was renamed `backend-ci`, on a pull request still open.
      assert FailedCheck.summary("make-all", [@workflow]) == reported
      assert [{:summary, "make-all", ^reported}] = FailedCheck.plan(%{name: "make-all"}, {:error, :summary}, changes())

      # Its log is not read: the workflow file decides, whatever GitHub answered.
      assert [{:summary, "backend-ci", ^reported}] = FailedCheck.plan(%{name: "backend-ci"}, {:error, :summary}, changes())
      assert [{:summary, "backend-ci", ^reported}] = FailedCheck.plan(%{name: "backend-ci"}, {:ok, job(%{failed_steps: ["Summarize gate results"]})}, changes())

      # A job that checks the repository out or runs an action, or waits on nothing, is not one.
      for name <- ["lint", "coverage (1/4)", "coverage report", "dialyzer", "not a job"], do: assert(FailedCheck.summary(name, [@workflow]) == nil)

      shapes = [
        %{"needs" => ["lint"], "steps" => [%{"run" => "echo", "uses" => "actions/x@v1"}]},
        %{"needs" => ["lint"], "steps" => [%{"run" => ["echo"]}]},
        %{"needs" => ["lint"], "steps" => ["echo"]},
        %{"needs" => ["lint"], "steps" => []},
        %{"needs" => ["lint"]},
        %{"needs" => [], "steps" => [%{"run" => "echo"}]},
        %{"needs" => [7], "steps" => [%{"run" => "echo"}]},
        %{"steps" => [%{"run" => "echo"}]},
        %{"needs" => ["lint"], "uses" => "./.github/workflows/gate.yml", "steps" => [%{"run" => "echo"}]}
      ]

      for job <- shapes, do: assert(FailedCheck.summary("gate", [%{"jobs" => %{"gate" => job, "skip" => "junk"}}]) == nil)

      # A job with no name is its id, and one it needs that the file does not hold is named by its id.
      assert FailedCheck.summary("gate", [%{"jobs" => %{"gate" => %{"needs" => "elsewhere", "steps" => [%{"run" => "true"}]}}}]) == ["elsewhere"]
      assert FailedCheck.summary("backend-ci", []) == nil
      assert FailedCheck.summary("backend-ci", nil) == nil

      # Without the workflow files the step behaves as before and has no way to run it.
      assert [{:unknown, "Symphony has no way to run the step Summarize gate results of backend-ci outside GitHub" <> @no_test_runner}] =
               FailedCheck.plan(%{name: "backend-ci"}, {:ok, job(%{failed_steps: ["Summarize gate results"]})}, Map.delete(changes(), :workflows))
    end

    test "the checks come from the run's failure, with or without GitHub's job, in either key form" do
      assert FailedCheck.failed_checks(%{ci_failure: %{"failed_checks" => [%{"name" => "lint", "job_id" => 77}, %{"name" => nil}, "junk"]}}) ==
               [%{name: "lint", job_id: "77"}]

      assert FailedCheck.failed_checks(%{ci_failure: failure([%{name: "lint", job_id: ""}])}) == [%{name: "lint", job_id: nil}]
      assert FailedCheck.failed_checks(%{ci_failure: nil}) == []
      assert FailedCheck.failed_checks(%{}) == []

      assert FailedCheck.skip_reason(%{ci_failure: nil, pr_conflict: %{mergeable: "CONFLICTING"}}) ==
               "the run was sent for a merge conflict, and no check failed on GitHub for it"

      assert FailedCheck.skip_reason(%{ci_failure: failure([%{name: "lint"}]), pr_conflict: %{mergeable: "CONFLICTING"}}) == nil
      assert FailedCheck.skip_reason(%{ci_failure: nil, pr_conflict: nil}) == nil
      assert FailedCheck.skip_reason(%{ci_failure: nil}) == nil
    end
  end

  describe "a CI Fix run's step" do
    test "a red test job runs those test files again on the run's commit, and the run reaches the hand off only on a pass" do
      context = context([%{name: "coverage (2/4)", job_id: "101"}], %{"101" => test_job()})

      assert {:turn, %{id: "handoff"}, nil} = walk(context)

      assert_received {:read, "acme/app", "101", read_opts}
      assert read_opts == [failed_only: true, failed_tests: true, cwd: "/tmp/workspace"]
      assert_received {:ran, "mix test test/app/thing_test.exs"}
      assert [%{outcome: "passed", title: "The failed check"} = passed] = completed()
      output = output(passed)
      assert output =~ "What failed on GitHub on 01234567, run again on this run's commit:\n"
      assert output =~ "- coverage (2/4): its failed test files, test/app/thing_test.exs\n"
      assert output =~ "$ mix test test/app/thing_test.exs\nok\n"
      assert output =~ "(every failed check passed on this run's commit)"
      assert [%{outcome: "skipped", reason: "the change reaches no end-to-end scenario with a run line"}] = completed("e2e_tests")
    end

    test "a test that still fails returns the run to the fix step with the output, and nothing is pushed" do
      answers = %{"mix test test/app/thing_test.exs" => {:ok, {"1) test it works\nAssertion failed", 2}}}
      context = context([%{name: "coverage (2/4)", job_id: "101"}], %{"101" => test_job()}, %{answers: answers})

      assert {:turn, %{id: "fix"}, %{output: output}} = walk(context)
      assert output =~ "Assertion failed\n(exit status 2)\n"
      assert [%{outcome: "failed", returns_to: "fix", returns_to_title: "Fix the failed check"}] = completed()
      refute Enum.any?(events("step.started"), &(&1.payload.step_id in ["e2e_tests", "handoff"]))
    end

    test "a check on the only-CI list is not run: the step says it can only be proved by CI, with its name, and the run pushes" do
      context = context([%{name: "dialyzer", job_id: "103"}], %{})

      assert {:turn, %{id: "handoff"}, nil} = walk(context)
      refute_received {:read, _repo, _job, _opts}
      refute_received {:ran, _command}
      assert [%{outcome: "passed"} = passed] = completed()
      assert output(passed) =~ "- dialyzer: can only be proved by CI (its full run of the whole code base takes longer than a run's step allows)\n"
      assert output(passed) =~ "dialyzer can only be proved by CI, so the push goes ahead and CI proves it"
    end

    test "a check that only adds up other jobs counts as proved once the failed ones it reports on pass, and the run pushes without a question" do
      checks = [%{name: "coverage (2/4)", job_id: "101"}, %{name: "backend-ci", job_id: "102"}, %{name: "dialyzer", job_id: "103"}]
      context = context(checks, %{"101" => test_job(), "102" => job(%{failed_steps: ["Summarize gate results"]})})

      assert {:turn, %{id: "handoff"}, nil} = walk(context)
      assert_received {:read, "acme/app", "101", _opts}
      refute_received {:read, _repo, "102", _opts}
      assert_received {:ran, "mix test test/app/thing_test.exs"}
      assert [%{outcome: "passed"} = passed] = completed()
      output = output(passed)
      assert output =~ "- backend-ci: only adds up the results of lint, coverage report, dialyzer, so it is proved by them
"

      assert output =~
               "(every failed check Symphony can run passed; backend-ci only adds up the results of lint, coverage report, dialyzer, so it counts as proved by them; dialyzer can only be proved by CI"

      assert Questions.open({:ticket, @repo_key, @issue_id}) == []

      :ok = RunStore.clear()
      assert {:turn, %{id: "handoff"}, nil} = walk(context([%{name: "backend-ci", job_id: "102"}], %{}))
      assert [%{outcome: "passed"} = passed] = completed()
      assert output(passed) =~ "(every failed check passed on this run's commit; backend-ci only adds up the results of"
    end

    test "a check that only adds up other jobs hides none of them: one that fails again goes back to the fix, one it can't run still asks" do
      checks = [%{name: "coverage (2/4)", job_id: "101"}, %{name: "backend-ci", job_id: "102"}]
      answers = %{"mix test test/app/thing_test.exs" => {:ok, {"Assertion failed", 2}}}

      assert {:turn, %{id: "fix"}, %{output: output}} = walk(context(checks, %{"101" => test_job()}, %{answers: answers}))
      assert output =~ "Assertion failed
(exit status 2)
"
      assert [%{outcome: "failed", returns_to: "fix"}] = completed()

      :ok = RunStore.clear()
      checks = [%{name: "lint"}, %{name: "backend-ci", job_id: "102"}]
      assert {:turn, %{id: "handoff"}, nil} = walk(context(checks, %{}))
      assert [%{outcome: "passed"} = passed] = completed()
      assert output(passed) =~ "(left to CI, which runs it again on the push: Symphony could not read the result of lint on GitHub (the check has no job to read))
"
    end

    test "a run sent for a merge conflict, with no failed check, skips the step" do
      assert {:turn, %{id: "handoff"}, nil} = walk(context([], %{}, %{ci_failure: nil, pr_conflict: %{mergeable: "CONFLICTING"}}))
      assert [%{outcome: "skipped", reason: "the run was sent for a merge conflict, and no check failed on GitHub for it"}] = completed()
    end

    test "a CI Fix run that does not know which check failed leaves it to CI and goes on to the push" do
      for overrides <- [%{ci_failure: nil}, %{ci_failure: failure([])}] do
        :ok = RunStore.clear()

        assert {:turn, %{id: "handoff"}, nil} = walk(context([], %{}, Map.put(overrides, :pr_conflict, nil)))
        refute_received {:read, _repo, _job, _opts}
        refute_received {:ran, _command}
        assert [%{outcome: "passed"} = passed] = completed()
        assert output(passed) =~ "(left to CI, which runs it again on the push: Symphony does not know which check failed on GitHub for this run)"
        assert Questions.open({:ticket, @repo_key, @issue_id}) == []
      end
    end

    test "a coverage report and failed steps run once each, in order, and a failure stops the rest" do
      checks = [%{name: "coverage report", job_id: "1"}, %{name: "lint", job_id: "2"}, %{name: "lint", job_id: "3"}, %{name: "format", job_id: "4"}]

      jobs = %{
        "1" => job(%{annotations: ["failure lib/app/thing.ex:3 Coverage App.Thing 50.00%: uncovered lines 3"]}),
        "2" => job(%{failed_steps: ["Run lint"]}),
        "3" => job(%{failed_steps: ["Run lint"]}),
        "4" => job(%{failed_steps: ["Check formatting"]})
      }

      answers = %{"mix lint" => {:error, :enoent}}
      shell = fn command, _ms -> runner(answers).(command, %{}, 1) end

      assert {:ok, {output, 1}} = FailedCheck.run(context(checks, jobs), 60_000, shell, &no_test_runner/3)
      assert_received {:ran, "mix cover.changed --file lib/app/thing.ex"}
      assert_received {:ran, "mix lint"}
      refute_received {:ran, "mix lint"}
      refute_received {:ran, "mix format --check-formatted"}
      assert output =~ "- coverage report: the modules below 100% coverage, in lib/app/thing.ex\n"
      assert output =~ "- format: its failed step, `mix format --check-formatted`\n"
      assert output =~ "$ mix lint\n(could not run: no such file or directory)\n"

      timeout = fn _command, _ms -> {:timeout, "still going"} end
      assert {:timeout, output} = FailedCheck.run(context([%{name: "format", job_id: "4"}], jobs), 60_000, timeout, &no_test_runner/3)
      assert output =~ "$ mix format --check-formatted\nstill going\n"
    end

    test "a check it has no way to run is left to CI: the run goes on to the push with no question" do
      checks = [%{name: "sandbox-ci tests", job_id: "9"}, %{name: "lint"}, %{name: "audit", job_id: "8"}]
      jobs = %{"9" => job(%{failed_steps: ["Run the Seatbelt tests"]}), "8" => {:error, :gh_down}}

      assert {:turn, %{id: "handoff"}, nil} = walk(context(checks, jobs))
      assert [%{outcome: "passed", reason: "left to CI, which runs it again on the push: Symphony has no way to run the step" <> _why} = passed] = completed()
      assert output(passed) =~ "(left to CI, which runs it again on the push: Symphony has no way to run the step Run the Seatbelt tests of sandbox-ci tests outside GitHub#{@no_test_runner}; "
      assert output(passed) =~ "Symphony could not read the result of lint on GitHub (the check has no job to read); "
      assert output(passed) =~ "Symphony could not read the result of audit on GitHub (GitHub could not be reached))"
      assert Questions.open({:ticket, @repo_key, @issue_id}) == []
    end

    test "without the pull request, or GitHub's job, the check can't be read" do
      overrides = %{pr_url: nil, identifier: nil, ci_failure: %{failed_checks: [%{name: "lint", job_id: "2"}]}}
      context = context([], %{"2" => job(%{failed_steps: ["Run lint"]})}, overrides)
      assert {:ok, {output, 0}, %{reason: "left to CI, which runs it again on the push: " <> _why}} = FailedCheck.run(context, 60_000, fn _command, _ms -> flunk("nothing runs") end, &no_test_runner/3)
      assert output =~ "What failed on GitHub, run again on this run's commit:\n"
      assert output =~ "(no pull request)"

      context = context([%{name: "lint", job_id: "5"}], %{})
      assert {:ok, {output, 0}, %{reason: "left to CI, which runs it again on the push: " <> _why}} = FailedCheck.run(context, 60_000, fn _command, _ms -> flunk("nothing runs") end, &no_test_runner/3)
      assert output =~ "Symphony could not read the result of lint on GitHub (the check has no job to read)"
    end

    test "a failed step that drives an app's window never runs here: CI and the End-to-end tests step run it" do
      checks = [%{name: "checks / macos checks", job_id: "7"}]
      jobs = %{"7" => job(%{failed_steps: ["Test the QA driver's scrolling"]})}

      assert {:ok, {output, 0}, %{reason: "left to CI, which runs it again on the push: " <> _why}} =
               FailedCheck.run(context(checks, jobs), 60_000, fn _command, _ms -> flunk("an end-to-end test never runs on the host") end, &no_test_runner/3)

      assert output =~ "no way to run it: Symphony has no way to run the step Test the QA driver's scrolling of checks / macos checks outside GitHub"
    end
  end

  describe "a check whose test runners the manifest names" do
    @gallery %{"name" => "gallery", "test_files" => ["gallery/*.spec.ts"], "run" => "playwright test {files}", "tool" => "shell", "before" => [%{"run" => "build-storybook"}]}
    @unit %{"name" => "unit", "test_files" => ["src/*.test.ts"], "run" => "vitest {files}", "tool" => "shell"}

    setup do
      workspace = Path.join(System.tmp_dir!(), "failed_check_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(workspace) end)

      for file <- ~w(gallery/button.spec.ts gallery/card.spec.ts src/a.test.ts) do
        path = Path.join(workspace, file)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "")
      end

      %{workspace: workspace}
    end

    defp gallery_context(workspace, answers, runners \\ [@gallery, @unit]) do
      manifest = %{
        @desktop_app
        | toolchains: [struct!(RepoManifest.Toolchain, host: :linux, tests: runners)],
          raw: %{"ci" => [%{"name" => "lint"}, %{"name" => "Gallery", "test_runners" => ["gallery"]}]}
      }

      listed = "git ls-files --cached --others --exclude-standard -z"
      answers = Map.merge(%{listed => {:ok, {"gallery/button.spec.ts\0gallery/card.spec.ts\0src/a.test.ts\0", 0}}}, answers)
      changes = changes(%{changed: ["package.json"], existing: ["package.json"]})
      overrides = %{workspace: workspace, manifest: manifest, host: :linux, changes: changes, answers: answers}
      context([%{name: "ci / gallery (1/2)", job_id: "1"}], %{}, overrides)
    end

    test "runs all their tests, though the fix changed none, when the check's result names no failed test", %{workspace: workspace} do
      assert {:turn, %{id: "handoff"}, nil} = walk(gallery_context(workspace, %{}))

      assert_received {:ran, "build-storybook"}
      assert_received {:ran, "playwright test gallery/button.spec.ts gallery/card.spec.ts"}
      refute_received {:ran, "vitest" <> _files}
      assert [%{outcome: "passed"} = passed] = completed()
      assert output(passed) =~ "- ci / gallery (1/2): all the tests of gallery, which the repository's manifest names for it\n"
      assert output(passed) =~ "(every failed check passed on this run's commit)"
    end

    # The check's job on GitHub named `files`, one failed test of each.
    defp naming(context, files) do
      tests = for file <- files, do: %{name: "#{file} > renders", file: file}
      %{context | failed_check_opts: [read: reads(%{"1" => job(%{failed_tests: tests})})]}
    end

    test "runs only the test files the check's result names as failed, and Changed tests does not run them again", %{workspace: workspace} do
      changed = ["gallery/button.spec.ts", "src/a.test.ts"]
      changes = changes(%{changed: changed, existing: changed, head: @head, clean: true})
      context = %{gallery_context(workspace, %{}) | changes: changes}

      assert {:turn, %{id: "handoff"}, nil} = context |> naming(["gallery/button.spec.ts"]) |> walk()

      assert_received {:read, "acme/app", "1", opts}
      assert opts[:failed_tests]
      assert_received {:ran, "playwright test gallery/button.spec.ts"}
      assert_received {:ran, "vitest src/a.test.ts"}
      refute_received {:ran, "playwright test" <> _again}

      assert [%{outcome: "passed", signal_details: %{passed_test_files: ["gallery/button.spec.ts"]}} = passed] = completed()
      assert output(passed) =~ "- ci / gallery (1/2): its failed test files of gallery, gallery/button.spec.ts\n"
      assert [%{outcome: "passed"}] = completed("tests_changed")
    end

    test "Changed tests is skipped, saying why, once the failed-check step passed every test file the branch changes", %{workspace: workspace} do
      changed = ["gallery/button.spec.ts", "package.json"]
      changes = changes(%{changed: changed, existing: changed, head: @head, clean: true})
      reason = "the test files the branch changes passed in the failed-check step, on this commit"

      # Its failed file alone, or all the tests of its runner.
      for files <- [["gallery/button.spec.ts"], []] do
        :ok = RunStore.clear()
        context = %{gallery_context(workspace, %{}) | changes: changes}
        assert {:turn, %{id: "handoff"}, nil} = context |> naming(files) |> walk()
        assert [%{outcome: "skipped", reason: ^reason}] = completed("tests_changed")
      end

      # A pass that carries no commit (something was uncommitted) stands for nothing after it.
      :ok = RunStore.clear()
      context = naming(%{gallery_context(workspace, %{}) | changes: %{changes | clean: false}}, ["gallery/button.spec.ts"])
      assert {:turn, %{id: "handoff"}, nil} = walk(context)
      assert [%{outcome: "passed"}] = completed("tests_changed")
    end

    test "run whole when a failed file is gone, unnamed or no file of theirs", %{workspace: workspace} do
      for files <- [["gallery/button.spec.ts", "gallery/gone.spec.ts"], ["gallery/button.spec.ts", nil], ["src/a.test.ts"], ["README.md"]] do
        :ok = RunStore.clear()
        for file <- ["README.md"], do: File.write!(Path.join(workspace, file), "")
        assert {:turn, %{id: "handoff"}, nil} = workspace |> gallery_context(%{}) |> naming(files) |> walk()
        assert_received {:ran, "playwright test gallery/button.spec.ts gallery/card.spec.ts"}
      end
    end

    test "of two failed checks run once, with the files of both, or whole when one check needs them all", %{workspace: workspace} do
      failed = fn file -> job(%{failed_tests: [%{"name" => "renders", "file" => file}]}) end
      two = failure([%{name: "gallery (1/2)", job_id: "1"}, %{name: "gallery (2/2)", job_id: "2"}])

      for {second, ran} <- [
            {failed.("gallery/card.spec.ts"), "playwright test gallery/button.spec.ts gallery/card.spec.ts"},
            {job(%{failed_tests: []}), "playwright test gallery/button.spec.ts gallery/card.spec.ts"}
          ] do
        :ok = RunStore.clear()
        jobs = %{"1" => failed.("gallery/button.spec.ts"), "2" => second}
        context = %{gallery_context(workspace, %{}) | ci_failure: two, failed_check_opts: [read: reads(jobs)]}

        assert {:turn, %{id: "handoff"}, nil} = walk(context)
        assert_received {:ran, ^ran}
        refute_received {:ran, "playwright test" <> _again}
      end
    end

    test "that fail again return the run to the fix, with why and all they printed", %{workspace: workspace} do
      context = gallery_context(workspace, %{"build-storybook" => {:ok, {"no such script: storybook\n", 1}}})

      assert {:turn, %{id: "fix"}, %{output: output}} = walk(context)
      assert output =~ "Test runner gallery:\n"
      assert [%{outcome: "failed", returns_to: "fix", reason: reason} = failed] = completed()
      assert reason =~ "gallery: `build-storybook` failed before the tests (exit status 1)"
      assert output(failed) =~ "What failed on GitHub on 01234567"
      assert output(failed) =~ "$ build-storybook\nno such script: storybook\n"
    end

    test "that reach no result here are left to CI, saying why", %{workspace: workspace} do
      missing = %{"playwright test gallery/button.spec.ts gallery/card.spec.ts" => {:ok, {"sh: playwright: not found\n", 127}}}
      unlisted = %{"git ls-files --cached --others --exclude-standard -z" => {:ok, {"fatal: not a git repository\n", 128}}}

      for {context, why} <- [
            {gallery_context(workspace, missing), "gallery: "},
            {gallery_context(workspace, %{}, [Map.put(@gallery, "hosts", ["macos"])]), "no test of it runs on this host"},
            {gallery_context(workspace, unlisted), "git could not list the test files: fatal: not a git repository"}
          ] do
        :ok = RunStore.clear()
        assert {:turn, %{id: "handoff"}, nil} = walk(context)
        assert [%{outcome: "passed", reason: reason}] = completed()
        assert reason =~ "left to CI, which runs it again on the push: the test runner gallery reached no result here: #{why}"
      end
    end

    test "that fail with nothing printed return the run to the fix with their reason alone" do
      manifest = %{@desktop_app | raw: %{"ci" => [%{"name" => "gallery", "test_runners" => ["gallery"]}]}}
      context = context([%{name: "gallery"}], %{}, %{manifest: manifest})
      run = fn "gallery", :all, _ms -> {:failed, "stopped", %{reason: "stopped"}} end

      assert {:ok, {output, 1}, %{reason: "stopped"} = details} = FailedCheck.run(context, 60_000, fn _command, _ms -> flunk("no shell line runs") end, run)
      assert output =~ "Test runner gallery:\nstopped"
      refute is_map_key(details, :whole_output)
    end
  end

  describe "a host run's step" do
    test "Symphony reads the failed checks' jobs before the dispatch, and the host's step plans and runs from that read" do
      checks = [%{name: "format", job_id: 4}, %{name: "lint", job_id: "8"}, %{name: "dialyzer", job_id: "5"}, %{name: "audit"}]
      format_job = job(%{failed_steps: ["Check formatting"], name: "format", failed_tests: [%{name: "a", file: "a.exs"}]})
      jobs = %{"4" => format_job, "8" => {:error, :gh_down}}

      read = FailedCheck.read_for_host(failure(checks), "https://github.com/acme/app/pull/7", reads(jobs))
      assert_received {:read, "acme/app", "4", _opts}
      refute_received {:read, _repo, "5", _opts}
      assert %{commit_sha: @head, pr_url: "https://github.com/acme/app/pull/7", failed_checks: [format, lint, dialyzer, audit]} = read
      assert format == %{name: "format", job_id: "4", job: Map.delete(format_job, :name)}
      assert lint.error == "Symphony could not read the failed job from GitHub. GitHub could not be reached."
      refused = fn _repo, _target, _opts -> {:error, {:ci_log_unavailable, "8", {:gh_failed, ["api"], 1, "gh: Gone (HTTP 410)"}}} end
      lint_failure = failure([%{name: "lint", job_id: "8"}])
      assert %{failed_checks: [%{error: error}]} = FailedCheck.read_for_host(lint_failure, read.pr_url, refused)
      assert error =~ "from GitHub. The log of job 8 could not be read. GitHub answered: gh: Gone (HTTP 410) (gh ended with status 1)."
      assert dialyzer.error == "Symphony could not read the failed job from GitHub. The check runs only in CI."
      assert audit.error == "Symphony could not read the failed job from GitHub. The check has no job to read."

      carried = read |> Jason.encode!() |> Jason.decode!()
      context = Map.merge(context([], %{}), FailedCheck.host_context(carried))
      test = self()

      ran = fn command, _ms ->
        send(test, {:ran, command})
        {:ok, {"ok\n", 0}}
      end

      assert {:ok, {output, 0}, %{reason: "left to CI, which runs it again on the push: " <> _why}} = FailedCheck.run(context, 60_000, ran, &no_test_runner/3)
      assert_received {:ran, "mix format --check-formatted"}
      assert output =~ "What failed on GitHub on #{String.slice(@head, 0, 8)}"
      assert output =~ "(left to CI, which runs it again on the push: Symphony could not read the result of lint on GitHub"
      assert output =~ "Symphony could not read the result of audit on GitHub (the check has no job to read)"
    end

    test "with no failed check there is nothing to read or carry" do
      assert FailedCheck.read_for_host(nil, nil) == nil
      assert FailedCheck.read_for_host(failure([]), nil, fn _repo, _target, _opts -> flunk("nothing is read") end) == nil
      assert FailedCheck.host_context(nil) == %{}
    end
  end
end
