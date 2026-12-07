defmodule SymphonyElixir.PhaseSteps.WindowTestsTest do
  # The Window tests step (TP-1554): which tests a change selects from the manifest, and a run of the
  # step through the step runner, whose tests run only as the host's desktop jobs (a fake here).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{PathSafety, PhaseSteps, Questions, RepoManifest, StepList, TicketEvents}
  alias SymphonyElixir.PhaseSteps.WindowTests

  # A repository whose manifest declares a desktop app, so its coding runs have the Window tests step.
  @desktop_app %RepoManifest{version: 5, raw: %{"products" => [%{"name" => "App", "kind" => "frontend", "platform" => "macos"}]}}
  @repo_key "default"
  @issue_id "issue-window-tests"

  @manifest %{
    "tests" => [
      %{"script" => "macos/Tests/pass-test.sh", "title" => "passing test", "run" => "sh Tests/pass-test.sh", "covers" => ["priv/qa_driver/**"]},
      %{"script" => "macos/Tests/flaky-test.sh", "title" => "breakable test", "run" => "sh Tests/flaky-test.sh", "covers" => ["macos/Sources/Window/*.swift"]},
      %{"script" => "macos/Tests/off-test.sh", "title" => "test off on main", "run" => "sh Tests/off-test.sh", "covers" => ["priv/off/**"], "off" => "it fails on main there"}
    ]
  }

  setup do
    :ok = RunStore.clear()
    File.mkdir_p!(System.tmp_dir!())
    {:ok, tmp} = PathSafety.canonicalize(System.tmp_dir!())
    root = Path.join(tmp, "window-tests-test-#{System.unique_integer([:positive])}")
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf(root) end)

    git!(repo, ["init", "--quiet", "-b", "main"])
    files = %{"macos/Tests/pass-test.sh" => "echo all good\n", "macos/Tests/flaky-test.sh" => "echo flaky fine\n", "README.md" => "x\n"}
    commit!(repo, Map.put(files, WindowTests.manifest_path(), Jason.encode!(@manifest)))
    %{repo: repo}
  end

  defp git!(repo, args) do
    {output, 0} = System.cmd("git", ["-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false" | args], stderr_to_stdout: true)
    String.trim(output)
  end

  defp commit!(repo, files) do
    for {name, content} <- files do
      File.mkdir_p!(Path.dirname(Path.join(repo, name)))
      File.write!(Path.join(repo, name), content)
    end

    git!(repo, ["add", "--all"])
    git!(repo, ["commit", "--quiet", "-m", "change"])
    git!(repo, ["rev-parse", "HEAD"])
  end

  defp entries, do: @manifest |> Jason.encode!() |> WindowTests.parse() |> elem(1)

  defp changes(changed), do: %{changed: changed, existing: changed, tests: [], window_tests: {:ok, entries()}}

  # The host's desktop jobs: each test ends as `ends` says (`{status, printed}` by script, else
  # passed), and the run tells the test which tests it ran, from which workspace.
  defp jobs(ends \\ %{}) do
    test = self()

    fn context, tests, deadline when is_integer(deadline) ->
      send(test, {:desktop_jobs, context[:workspace], Enum.map(tests, & &1.script)})
      results = for entry <- tests, do: Tuple.insert_at(Map.get(ends, entry.script, {0, "fine\n"}), 0, entry)
      output = Enum.map_join(results, "", fn {entry, status, printed} -> "\n== #{entry.script}\n#{printed}(exit #{status})\n" end)
      {:ok, results, "Window tests as desktop jobs of this host, from macos/\n" <> output}
    end
  end

  defp context(ctx, changed, window_opts) do
    %{
      repo_key: @repo_key,
      issue_id: @issue_id,
      identifier: "TP-77",
      phase: "In Progress",
      run_id: "run-window-tests",
      sink: SymphonyElixir.PhaseSteps.LocalSink,
      workspace: ctx.repo,
      base_branch: "main",
      changes: changes(changed),
      window_tests_opts: window_opts
    }
  end

  defp walk(context) do
    steps = StepList.steps(:implementation, @desktop_app)
    PhaseSteps.run_machine_steps(steps, Enum.find(steps, &(&1.id == "window_tests")), context)
  end

  defp completed, do: for(%{payload: %{step_id: "window_tests"} = payload} = event <- events("step.completed"), do: Map.put(payload, :artifacts, event.artifacts))
  defp events(type), do: @issue_id |> TicketEvents.query(types: [type], limit: 200) |> Enum.sort_by(& &1.seq)

  defp output(%{artifacts: [id | _]}) do
    {:ok, path} = SymphonyElixir.Artifacts.path(artifact_id(id))
    File.read!(path)
  end

  defp artifact_id(%{id: id}), do: id
  defp artifact_id(id) when is_binary(id), do: id

  describe "the manifest" do
    test "reads each test's script, title, command, covered paths and why it is off" do
      assert [
               %{script: "macos/Tests/pass-test.sh", title: "passing test", run: "sh Tests/pass-test.sh", covers: ["priv/qa_driver/**"], off: nil},
               _breakable,
               %{script: "macos/Tests/off-test.sh", off: "it fails on main there"}
             ] = entries()

      assert WindowTests.parse("{") == {:error, "macos/Tests/window-tests.json is not JSON"}
      assert WindowTests.parse(~s({"scripts": []})) == {:error, "macos/Tests/window-tests.json has no `tests` list"}
      assert {:error, "macos/Tests/window-tests.json: every test needs a `script`, a `title`, a `run` and a `covers` list"} = WindowTests.parse(~s({"tests": [{"script": "a"}]}))
      assert {:error, message} = WindowTests.parse(~s({"tests": [{"script": "a", "title": "t", "run": "r", "covers": [1]}]}))
      assert message =~ "the test a has a `covers` that is not a list of paths"
      assert {:error, _off} = WindowTests.parse(~s({"tests": [{"script": "a", "title": "t", "run": "r", "covers": [], "off": true}]}))
    end

    test "the repository's own manifest declares each window test as an XCUITest class of the window tests' project, run by xcodebuild test" do
      assert {:ok, tests} = File.read!(WindowTests.manifest_path()) |> WindowTests.parse()
      project = YamlElixir.read_from_file!("macos/UITests/project.yml")
      bundle = project["targets"]["SymphonyWindowTests"]

      assert bundle["type"] == "bundle.ui-testing"
      assert "SymphonyWindowTests" in project["schemes"]["SymphonyWindowTests"]["test"]["targets"]

      classes =
        for test <- tests do
          assert [_all, class] = Regex.run(~r{^xcodebuild test -project UITests/SymphonyWindowTests\.xcodeproj -scheme SymphonyWindowTests -only-testing:SymphonyWindowTests/(\w+)$}, test.run)
          assert test.script == "macos/UITests/SymphonyWindowTests/#{class}.swift"
          assert File.read!(test.script) =~ ~r/^final class #{class}: XCTestCase \{$/m, "#{test.script} declares no XCUITest class #{class}"
          class
        end

      assert Enum.sort(classes) == ["HomeDragTests", "QaAppearanceTests", "QaDragTests", "QaKeyTests", "QaScrollTests"]
      assert Enum.all?(tests, &is_nil(&1.off)), "TP-1563 turned every window test on once its Window tests step saw it pass in the QA VM"

      for script <- ["home-drag-test.py", "qa-appearance-test.sh", "qa-drag-test.py", "qa-key-test.py", "qa-scroll-test.py"] do
        refute File.exists?(Path.join("macos/Tests", script)), "#{script} is replaced by its XCUITest class"
      end
    end
  end

  describe "which tests a change selects" do
    test "a change to a script, or to a path it covers, selects it; a change to the manifest selects every test that is on" do
      assert [%{script: "macos/Tests/flaky-test.sh"}] = WindowTests.selected(changes(["macos/Tests/flaky-test.sh"]))
      assert [%{script: "macos/Tests/pass-test.sh"}] = WindowTests.selected(changes(["priv/qa_driver/symphony-qa-driver.swift"]))
      assert [%{script: "macos/Tests/flaky-test.sh"}] = WindowTests.selected(changes(["macos/Sources/Window/View.swift"]))
      assert [_pass, _flaky] = WindowTests.selected(changes([WindowTests.manifest_path()]))
      assert WindowTests.skip_reason(changes(["priv/qa_driver/x.swift"])) == nil
    end

    test "a change nothing covers skips the step with the reason; one a test that is off covers does not" do
      assert WindowTests.selected(changes(["lib/symphony_elixir/foo.ex"])) == []
      assert WindowTests.skip_reason(changes(["lib/symphony_elixir/foo.ex"])) == "nothing a window test covers changed"
      assert WindowTests.off_covering(changes(["lib/symphony_elixir/foo.ex"])) == []

      assert WindowTests.selected(changes(["macos/Tests/off-test.sh"])) == []
      assert [%{script: "macos/Tests/off-test.sh"}] = WindowTests.off_covering(changes(["priv/off/driver.swift"]))
      assert WindowTests.off_covering(changes([WindowTests.manifest_path()])) == []
      assert WindowTests.skip_reason(changes(["macos/Tests/off-test.sh"])) == nil
      assert WindowTests.off_covering(%{changed: ["macos/Tests/off-test.sh"]}) == []

      assert WindowTests.selected(%{changed: ["macos/Tests/pass-test.sh"]}) == []
      assert WindowTests.skip_reason(%{changed: []}) == "the workspace declares no window tests (macos/Tests/window-tests.json)"
      assert WindowTests.skip_reason(%{changed: [], window_tests: {:error, "broken"}}) == nil
    end

    test "the step runner reads the manifest with the changed files and skips the step when nothing it covers changed", ctx do
      File.mkdir_p!(Path.join(ctx.repo, "macos/Tests"))
      File.write!(Path.join(ctx.repo, WindowTests.manifest_path()), Jason.encode!(@manifest, pretty: true))
      File.write!(Path.join(ctx.repo, "lib.ex"), "x")

      changes = PhaseSteps.changes(%{workspace: ctx.repo, base_branch: "main"})
      assert {:ok, [_pass, _flaky, _off]} = changes.window_tests
      refute Enum.any?(changes.changed, &String.starts_with?(&1, "{"))

      assert {:turn, %{id: "handoff"}, nil} = walk(%{context(ctx, [], []) | changes: Map.put(changes, :changed, ["lib.ex"])})
      assert [%{outcome: "skipped", reason: "nothing a window test covers changed"}] = completed()
      refute_received {:desktop_jobs, _workspace, _scripts}
    end

    test "a manifest the change broke fails the step back to the code, naming why", ctx do
      broken = %{changed: [WindowTests.manifest_path()], existing: [], tests: [], window_tests: {:error, "macos/Tests/window-tests.json is not JSON"}}
      context = %{context(ctx, [], []) | changes: broken}

      assert {:turn, %{id: "code"}, %{output: output}} = walk(context)
      assert output =~ "The window tests could not be read: macos/Tests/window-tests.json is not JSON."
      assert [%{outcome: "failed", returns_to: "code"}] = completed()
    end
  end

  describe "a run of the step" do
    test "runs each selected test as the host's desktop jobs from the workspace and passes with their output", ctx do
      assert {:turn, %{id: "handoff"}, nil} = walk(context(ctx, ["macos/Tests/pass-test.sh"], desktop_jobs: jobs()))

      workspace = ctx.repo
      assert_received {:desktop_jobs, ^workspace, ["macos/Tests/pass-test.sh"]}
      assert [%{outcome: "passed"} = passed] = completed()
      assert output(passed) =~ "Window tests as desktop jobs of this host, from macos/\n\n== macos/Tests/pass-test.sh\nfine\n(exit 0)\n"
    end

    test "a failing test fails the step back to the code with what it printed, and nothing goes on to the hand off", ctx do
      ends = %{"macos/Tests/flaky-test.sh" => {3, "built\nit broke\n"}, "macos/Tests/pass-test.sh" => {2, ""}}

      context = context(ctx, [WindowTests.manifest_path()], desktop_jobs: jobs(ends))
      assert {:turn, %{id: "code"}, %{output: output}} = walk(context)

      # The code step's prompt carries what each failing test printed.
      assert output =~
               "What each failing test printed:\n" <>
                 "- the passing test (macos/Tests/pass-test.sh), exit status 2:\n    (it printed nothing)\n" <>
                 "- the breakable test (macos/Tests/flaky-test.sh), exit status 3:\n    built\n    it broke\n"

      assert [%{outcome: "failed", returns_to: "code", reason: reason, failures: [pass, flaky]}] = completed()
      assert reason == "Failed: the passing test (macos/Tests/pass-test.sh) exited 2; the breakable test (macos/Tests/flaky-test.sh) exited 3: it broke"
      assert pass == %{script: "macos/Tests/pass-test.sh", title: "passing test", exit_status: 2}
      assert flaky == %{script: "macos/Tests/flaky-test.sh", title: "breakable test", exit_status: 3, printed: "built\nit broke"}
      refute Enum.any?(events("step.started"), &(&1.payload.step_id == "handoff"))
    end

    test "a run on no macOS host's desktop could not run: it stops on a question, with nothing pushed", ctx do
      assert {:paused, %{id: "window_tests"}, question_id} = walk(context(ctx, ["macos/Tests/flaky-test.sh"], []))
      assert [%{outcome: "paused", question_id: ^question_id} = paused] = completed()
      assert output(paused) =~ "(could not run: window tests run only as desktop jobs of a macOS host, as symphony-desktop, and this run is on none)"

      question = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert question.title == "TP-77: the window tests could not run on the host's desktop"
      assert question.why =~ "those run only on a macOS host's desktop"
      assert question.recommendation_reason =~ "Once the host's desktop works again"
      assert [%{label: "Run it again", recommended?: true}, %{label: "Send it back to the code", recommended?: false}] = question.options
      assert PhaseSteps.machine_resume(%{question | answer: %{option: 1, text: "Run it again"}}) == :again
      assert PhaseSteps.machine_resume(%{question | answer: %{option: 2, text: "Send it back to the code"}}) == :words
      refute Enum.any?(events("step.started"), &(&1.payload.step_id == "handoff"))
    end

    test "a test the host refuses could not run, naming why", ctx do
      refused = fn _context, _tests, _deadline -> {:could_not_run, "the host does not run the breakable test as a desktop job: not allowed", "partial\n"} end

      assert {:paused, %{id: "window_tests"}, question_id} = walk(context(ctx, ["macos/Tests/flaky-test.sh"], desktop_jobs: refused))
      assert [paused] = completed()
      assert output(paused) =~ "partial\n\n(could not run: the host does not run the breakable test as a desktop job: not allowed)"
      assert %{why: why} = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert why =~ "the host does not run the breakable test as a desktop job: not allowed"
    end

    test "a change a test that is off covers stops on a question naming it, and never hands off with it unrun", ctx do
      assert {:paused, %{id: "window_tests"}, question_id} = walk(context(ctx, ["macos/Tests/off-test.sh"], desktop_jobs: jobs()))
      refute_received {:desktop_jobs, _workspace, _scripts}
      assert [%{outcome: "paused", question_id: ^question_id} = paused] = completed()
      assert output(paused) =~ "(could not run: the change touches what a window test covers that is off until it passes on main"
      question = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert question.title == "TP-77: a window test this change needs is turned off"
      assert question.why =~ "The host's desktop works; the test is off"
      assert question.why =~ "the test off on main (it fails on main there)"
      assert question.recommendation_reason =~ "Running again stops again while the test is off"
      assert [%{label: "Run it again", recommended?: false}, %{label: "Send it back to the code", recommended?: true}] = question.options
      assert PhaseSteps.machine_resume(%{question | answer: %{option: 2, text: "Send it back to the code"}}) == :words
      refute Enum.any?(events("step.started"), &(&1.payload.step_id == "handoff"))
    end

    test "the tests that are on still run first: a failing one goes back to the code, and passing ones stop for the off one", ctx do
      both = ["macos/Sources/Window/View.swift", "priv/off/driver.swift"]
      failing = jobs(%{"macos/Tests/flaky-test.sh" => {3, "it broke\n"}})
      assert {:turn, %{id: "code"}, %{output: output}} = walk(context(ctx, both, desktop_jobs: failing))
      assert output =~ "- the breakable test (macos/Tests/flaky-test.sh), exit status 3:\n    it broke\n"

      :ok = RunStore.clear()
      assert {:paused, %{id: "window_tests"}, _question_id} = walk(context(ctx, both, desktop_jobs: jobs()))
      assert [%{outcome: "paused"} = paused] = completed()
      assert output(paused) =~ "fine\n(exit 0)"
      assert output(paused) =~ "(could not run: the change touches what a window test covers that is off until it passes on main"
    end

    test "no desktop and an off test the change needs: the desktop leads, naming the off test beside it", ctx do
      both = ["macos/Tests/flaky-test.sh", "priv/off/driver.swift"]
      assert {:paused, _step, question_id} = walk(context(ctx, both, []))
      question = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert question.title == "TP-77: the window tests could not run on the host's desktop"
      assert question.why =~ "this run is on none; and the change touches what a window test covers that is off until it passes on main"
      assert [%{label: "Run it again", recommended?: true}, _back] = question.options
    end

    test "a test that runs past the step's time gives no result, and the step runs again", ctx do
      slow = fn _context, _tests, _deadline -> {:timeout, "\n== macos/Tests/flaky-test.sh\n(macos/Tests/flaky-test.sh gave no result before the step's timeout)\n"} end

      assert {:paused, %{id: "window_tests"}, _question} = walk(context(ctx, ["macos/Tests/flaky-test.sh"], desktop_jobs: slow))
      assert [%{outcome: "failed", returns_to: "window_tests"} = first, %{outcome: "paused"}] = completed()
      assert output(first) =~ "(macos/Tests/flaky-test.sh gave no result before the step's timeout)"
    end

    test "a CI Fix run's failed checks run the tests it names, and end could not run naming those that are off" do
      [pass, _flaky, off] = entries()
      context = %{identifier: "TP-77", window_tests_opts: [desktop_jobs: jobs()]}

      assert {:ok, {output, 0}} = WindowTests.run_entries(context, [pass], [], 60_000)
      assert output =~ "== macos/Tests/pass-test.sh\nfine\n(exit 0)\n"
      assert {:ask, output, %{title: "TP-77: a window test this change needs is turned off"}} = WindowTests.run_entries(context, [], [off], 60_000)
      assert output =~ "(could not run: the change touches what a window test covers that is off until it passes on main: the test off on main (it fails on main there))"
    end
  end
end
