defmodule SymphonyElixir.GitHub.CiRunsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.CiRuns
  alias SymphonyElixir.TestSupport.RerunRun

  @repo "acme/app"
  @sha "103298b05c0ffee0000000000000000000000000"

  # A `gh` that answers each `repos/acme/app/` path from `answers`, JSON unless the answer is a tuple.
  defp gh(answers) do
    fn ["api", "repos/acme/app/" <> path], _opts ->
      case Map.fetch(answers, path) do
        {:ok, {_output, _status} = answer} -> answer
        {:ok, answer} -> {Jason.encode!(answer), 0}
        :error -> {"HTTP 404: #{path}", 1}
      end
    end
  end

  defp read(args, answers), do: CiRuns.read(@repo, args, gh_runner: gh(answers))

  defp run(attrs \\ %{}) do
    Map.merge(
      %{
        "id" => 101,
        "name" => "e2e",
        "path" => ".github/workflows/linux-e2e.yml",
        "event" => "push",
        "head_branch" => "main",
        "head_sha" => @sha,
        "display_title" => "feat: hosts",
        "html_url" => "https://github.com/acme/app/actions/runs/101",
        "run_attempt" => 1,
        "status" => "completed",
        "conclusion" => "success"
      },
      attrs
    )
  end

  defp runs(runs), do: %{"total_count" => length(runs), "workflow_runs" => runs}

  defp zip(files) do
    {:ok, {_name, zip}} = :zip.create(~c"logs.zip", for({name, contents} <- files, do: {to_charlist(name), contents}), [:memory])
    zip
  end

  defp artifact(attrs \\ %{}), do: Map.merge(%{"id" => 7, "name" => "logs", "size_in_bytes" => 900, "expired" => false}, attrs)

  describe "a list of runs" do
    test "says what a workflow did on main, and that a run failed before it passed on the same commit" do
      answers = %{
        "actions/workflows/linux-e2e.yml/runs?branch=main&per_page=10" => runs([run(%{"run_attempt" => 2}), run(%{"id" => 100, "conclusion" => "failure"})]),
        "actions/runs/101/attempts/1" => %{"run_attempt" => 1, "status" => "completed", "conclusion" => "failure"}
      }

      for workflow <- ["linux-e2e.yml", ".github/workflows/linux-e2e.yml"] do
        args = %{"workflow" => workflow, "on_branch" => "main", "commit" => ""}
        assert {:ok, %{repo: @repo, total: 2, runs: [rerun, failed]}} = read(args, answers)
        assert %{run_id: 101, workflow: "e2e", branch: "main", commit: @sha, started_by: "push"} = rerun
        assert %{attempt: 2, conclusion: "success"} = rerun
        assert rerun.attempt_count == 2
        assert [%{attempt: 1, conclusion: "failure"}] = rerun.earlier_attempts
        assert %{run_id: 100, conclusion: "failure", earlier_attempts: []} = failed
      end
    end

    test "finds a workflow by its name or id, and filters by a short commit, a result and a limit" do
      answers = %{
        "actions/workflows?per_page=100" => %{"workflows" => [%{"id" => 5, "name" => "Linux hosts", "path" => ".github/workflows/linux-e2e.yml"}]},
        "commits/103298b" => %{"sha" => @sha},
        "actions/workflows/5/runs?head_sha=#{@sha}&status=failure&per_page=3" => runs([run()]),
        "actions/workflows/5/runs?per_page=10" => runs([]),
        "actions/runs?head_sha=#{@sha}&per_page=10" => runs([])
      }

      assert {:ok, %{runs: [_run]}} = read(%{"workflow" => "Linux hosts", "commit" => "103298b", "result" => "failure", "limit" => 3}, answers)
      for workflow <- ["linux-e2e", 5], do: assert({:ok, %{runs: []}} = read(%{"workflow" => workflow}, answers))
      assert {:ok, %{runs: []}} = read(%{"commit" => @sha}, answers)
      assert {:error, {:ci_runs, %{"code" => "workflow_not_found", "message" => message}}} = read(%{"workflow" => "../../secrets"}, answers)
      assert message =~ "It has: Linux hosts."
    end

    test "passes on what GitHub could not answer" do
      assert {:error, {:gh_failed, _args, 1, "HTTP 404" <> _path}} = read(%{}, %{})
      assert {:error, {:gh_failed, _args, 1, _output}} = read(%{"workflow" => "e2e"}, %{})
      for odd <- [%{"message" => "?"}, {"not json", 0}], do: assert({:error, :invalid_ci_runs_payload} = read(%{}, %{"actions/runs?per_page=10" => odd}))
      assert {:error, :invalid_ci_runs_payload} = read(%{"workflow" => "e2e"}, %{"actions/workflows?per_page=100" => %{}})
      assert {:error, {:invalid_ci_log_repo, "acme"}} = CiRuns.read("acme", %{})
    end
  end

  test "one run holds its attempts with the jobs of each, and its artifacts" do
    step = fn name, conclusion -> %{"name" => name, "conclusion" => conclusion} end

    answers = %{
      "actions/runs/101" => run(%{"run_attempt" => 2}),
      "actions/runs/101/attempts/1" => %{"run_attempt" => 1, "conclusion" => "failure"},
      "actions/runs/101/attempts/1/jobs?per_page=100" => %{"jobs" => [%{"id" => 9, "name" => "hosts", "conclusion" => "failure", "steps" => [step.("Build", "success"), step.("Run it", "failure")]}]},
      "actions/runs/101/artifacts?per_page=100" => %{"artifacts" => [artifact()]}
    }

    for id <- [101, "101"] do
      assert {:ok, %{run: %{run_id: 101, attempts: [second, first]}, artifacts: artifacts}} = read(%{"run_id" => id}, answers)
      assert artifacts == [%{artifact_id: 7, name: "logs", bytes: 900, expired: false}]
      assert %{attempt: 1, conclusion: "failure", jobs: [%{job_id: 9, name: "hosts", failed_steps: ["Run it"]}]} = first
      assert %{attempt: 2, conclusion: "success", jobs: %{unread: "The jobs of attempt 2 could not be read" <> _why}} = second
    end
  end

  test "an answer that holds no jobs says so in words, and the run still reads" do
    answers = %{
      "actions/runs/101" => run(),
      "actions/runs/101/attempts/1/jobs?per_page=100" => %{"message" => "Server Error"},
      "actions/runs/101/artifacts?per_page=100" => %{"artifacts" => []}
    }

    assert {:ok, %{run: %{attempts: [%{jobs: %{unread: unread}}]}}} = read(%{"run_id" => 101}, answers)

    assert unread ==
             "The jobs of attempt 1 could not be read. GitHub's answer could not be read: invalid run jobs payload."
  end

  test "a run that failed and passed when run again says what each attempt came to, and reads the one it is asked for" do
    read = fn args -> CiRuns.read(@repo, Map.put(args, "run_id", RerunRun.run_id()), gh_runner: RerunRun.gh()) end

    assert {:ok, %{run: %{attempt_count: 2, conclusion: "success", attempts: [second, first]}}} = read.(%{})
    assert %{attempt: 2, conclusion: "success"} = second
    assert %{attempt: 1, conclusion: "failure", jobs: [%{name: "ci-gate"}, failed]} = first
    assert %{name: "publish-images", conclusion: "failure", failed_steps: ["Publish the app images"]} = failed
    assert to_string(failed.job_id) == RerunRun.failed_job_id()

    assert {:ok, %{run: %{attempt: 2, attempts: [^first]}}} = read.(%{"attempt" => "1"})
    assert {:error, {:ci_runs, %{"code" => "attempt_not_found", "message" => "Run 50888396461 has no attempt 3: it has 2."}}} = read.(%{"attempt" => 3})
  end

  test "an attempt GitHub does not give says why, and is not left out" do
    answers = %{"actions/runs?per_page=10" => runs([run(%{"run_attempt" => 7})])}
    assert {:ok, %{runs: [%{attempt_count: 7, earlier_attempts: earlier}]}} = read(%{}, answers)
    assert [%{attempt: 6, unread: unread} | _older] = earlier
    assert unread == "GitHub answered: HTTP 404: actions/runs/101/attempts/6 (gh ended with status 1)."
    assert Enum.map(earlier, & &1.attempt) == [6, 5, 4, 3]
  end

  describe "an artifact" do
    test "reads its text files, the last lines of each, or one file alone" do
      long = Enum.map_join(1..300, "\n", &"line #{&1}")
      files = [{"out/build.log", "docker: pull rate limit\n"}, {"out/image.bin", <<0, 1, 255>>}, {"run.log", long}]
      answers = %{"actions/artifacts/7" => artifact(), "actions/artifacts/7/zip" => {zip(files), 0}}

      assert {:ok, %{artifact: %{name: "logs"}, omitted_files: [], files: [build, image, run]}} = read(%{"artifact_id" => 7}, answers)
      assert %{name: "out/build.log", text: "docker: pull rate limit", total_lines: 1, truncated: false} = build
      assert %{name: "out/image.bin", text: nil, binary: true, bytes: 3} = image
      assert %{total_lines: 300, truncated: true, text: "line 101\n" <> _rest} = run

      assert {:ok, %{files: [%{name: "run.log", truncated: false, text: ^long}]}} = read(%{"artifact_id" => 7, "file" => "run.log"}, answers)
      assert {:error, {:ci_runs, %{"code" => "file_not_found", "message" => message}}} = read(%{"artifact_id" => 7, "file" => "x"}, answers)
      assert message =~ "It has: out/build.log, out/image.bin, run.log."
    end

    test "names the files past the first twenty" do
      files = for number <- 10..31, do: {"#{number}.log", "x"}
      answers = %{"actions/artifacts/7" => artifact(), "actions/artifacts/7/zip" => {zip(files), 0}}
      assert {:ok, %{files: shown, omitted_files: [%{name: "30.log", bytes: 1}, %{name: "31.log"}]}} = read(%{"artifact_id" => 7}, answers)
      assert length(shown) == 20
    end

    test "holds what fits one answer, and the end of a file too long for it" do
      wide = Enum.map_join(1..200, "\n", fn _line -> String.duplicate("a", 500) end) <> "\nthe end"
      answers = %{"actions/artifacts/7" => artifact(), "actions/artifacts/7/zip" => {zip([{"a.log", wide}, {"b.log", "b"}]), 0}}
      assert {:ok, %{files: [file], omitted_files: omitted}} = read(%{"artifact_id" => 7}, answers)
      assert %{name: "a.log", truncated: true, text: text} = file
      assert omitted == [%{name: "b.log", bytes: 1}]
      assert String.length(text) == 60_000
      assert String.ends_with?(text, "the end")
    end

    test "is refused when it is gone, too large or no zip" do
      code = fn artifact, zip ->
        assert {:error, {:ci_runs, %{"code" => code}}} = read(%{"artifact_id" => 7}, %{"actions/artifacts/7" => artifact, "actions/artifacts/7/zip" => {zip, 0}})
        code
      end

      assert code.(artifact(%{"expired" => true}), "") == "artifact_expired"
      assert code.(artifact(%{"size_in_bytes" => 20_000_001}), "") == "artifact_too_large"
      assert code.(artifact(), "<html>") == "artifact_unreadable"
      assert code.(artifact(), zip([{"zeros", :binary.copy(<<0>>, 50_000_001)}])) == "artifact_too_large"
    end
  end

  test "arguments that ask nothing it can answer are refused before GitHub is asked" do
    for {args, code} <- [
          {%{"run_id" => 1, "artifact_id" => 2}, "ambiguous_ci_runs_target"},
          {%{"run_id" => 1, "on_branch" => "main"}, "ambiguous_ci_runs_target"},
          {%{"file" => "a.log"}, "file_without_artifact"},
          {%{"attempt" => 1}, "attempt_without_run"},
          {%{"run_id" => 1, "attempt" => 0}, "invalid_id"},
          {%{"run_id" => "../1"}, "invalid_id"},
          {%{"artifact_id" => 0}, "invalid_id"},
          {%{"commit" => "main"}, "invalid_commit"},
          {%{"result" => "red"}, "invalid_result"},
          {%{"limit" => 21}, "invalid_limit"}
        ] do
      assert {:error, {:ci_runs, %{"code" => ^code}}} = CiRuns.read(@repo, args, gh_runner: fn _args, _opts -> flunk("asked GitHub") end)
    end

    assert "on_branch" in CiRuns.arguments()
  end
end
