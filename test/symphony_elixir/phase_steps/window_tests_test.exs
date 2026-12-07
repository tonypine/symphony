defmodule SymphonyElixir.PhaseSteps.WindowTestsTest do
  # The Window tests step (TP-1554): which tests a change selects from the manifest beside the
  # scripts, and a run of the step through the step runner against a fake QA VM whose home is a
  # temporary folder, where the step's run script runs for real.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{PathSafety, PhaseSteps, Questions, RepoManifest, StepList, TicketEvents}
  alias SymphonyElixir.PhaseSteps.WindowTests
  alias SymphonyElixir.QaDriver.{DevServerLease, Host}

  # A repository whose manifest declares a desktop app, so its coding runs have the Window tests step.
  @desktop_app %RepoManifest{version: 5, raw: %{"products" => [%{"name" => "App", "kind" => "frontend", "platform" => "macos"}]}}
  @repo_key "default"
  @issue_id "issue-window-tests"
  @qa_vm "99999999-8888-7777-6666-555544443333"
  @symphony_mac "1A2B3C4D-0000-1111-2222-333344445555"
  @app "/Users/qa/.symphony-qa/store/default/builds/abc/Demo.app"

  @manifest %{
    "tests" => [
      %{"script" => "macos/Tests/pass-test.sh", "title" => "passing test", "run" => "sh Tests/pass-test.sh", "covers" => ["priv/qa_driver/**"]},
      %{"script" => "macos/Tests/flaky-test.sh", "title" => "breakable test", "run" => "sh Tests/flaky-test.sh", "covers" => ["macos/Sources/Window/*.swift"]},
      %{"script" => "macos/Tests/off-test.sh", "title" => "test off in the VM", "run" => "sh Tests/off-test.sh", "covers" => ["priv/off/**"], "off" => "it fails on main there"}
    ]
  }

  setup do
    :ok = RunStore.clear()
    File.mkdir_p!(System.tmp_dir!())
    {:ok, tmp} = PathSafety.canonicalize(System.tmp_dir!())
    root = Path.join(tmp, "window-tests-test-#{System.unique_integer([:positive])}")
    home = Path.join(root, "qa-home")
    repo = Path.join(root, "repo")
    bin = Path.join(root, "bin")
    File.mkdir_p!(home)
    File.mkdir_p!(repo)
    File.mkdir_p!(bin)
    on_exit(fn -> File.rm_rf(root) end)

    # The QA VM's tools, as the run script looks for them.
    for tool <- ["xcodebuild", "xcodegen"] do
      File.write!(Path.join(bin, tool), "#!/bin/sh\nexit 0\n")
      File.chmod!(Path.join(bin, tool), 0o755)
    end

    lease = :"window_tests_lease_#{System.unique_integer([:positive])}"
    start_supervised!({DevServerLease, name: lease})

    git!(repo, ["init", "--quiet", "-b", "main"])
    files = %{"macos/Tests/pass-test.sh" => "echo all good\n", "macos/Tests/flaky-test.sh" => "echo flaky fine\n", "README.md" => "x\n"}
    # Main's own list of window tests: it runs the passing and the breakable test, the third is off.
    base = commit!(repo, Map.put(files, WindowTests.manifest_path(), Jason.encode!(@manifest)))
    git!(repo, ["update-ref", "refs/remotes/origin/main", "HEAD"])
    %{home: home, repo: repo, bin: bin, lease: lease, base: base}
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

  # A fake QA VM: `ioreg` names another machine, the run directory is a real folder under its home,
  # and every other command runs here for real, with the VM's tools on the path and the remote
  # environment as its own.
  defp host(ctx, overrides) do
    test = self()

    cmd = fn
      "/usr/sbin/ioreg", _args, _opts ->
        {:ok, {~s(    "IOPlatformUUID" = "#{@qa_vm}"\n), 0}}

      executable, args, opts ->
        send(test, {:vm_cmd, List.last(args), opts})
        env = [{~c"HOME", String.to_charlist(ctx.home)}, {~c"PATH", String.to_charlist("#{ctx.bin}:/usr/bin:/bin")}]
        env = env ++ for({name, value} <- Keyword.get(opts, :remote_env, []), do: {String.to_charlist(name), String.to_charlist(value)})
        run = fn -> Host.cmd(executable, args, [env: env] ++ Keyword.take(opts, [:timeout_ms, :output_limit])) end
        Map.get(overrides, :cmd, fn _args, run -> run.() end).(args, run)
    end

    %{
      cmd: cmd,
      prepare:
        Map.get(overrides, :prepare, fn _operator_home, _canary ->
          dir = Path.join(ctx.home, ".symphony-qa/runs/run.#{System.unique_integer([:positive])}")
          File.mkdir_p!(dir)
          {:ok, dir}
        end),
      ship:
        Map.get(overrides, :ship, fn tar, dest ->
          File.mkdir_p!(dest)
          :ok = :erl_tar.extract(String.to_charlist(tar), cwd: String.to_charlist(dest))
        end),
      cleanup: fn dir ->
        send(test, {:cleaned, dir})
        File.rm_rf!(dir)
        :ok
      end
    }
    |> Map.merge(Map.take(overrides, [:hold_desktop]))
  end

  defp built(sha), do: %{status: :ready, app: @app, sha: sha}

  defp opts(ctx, overrides \\ %{}) do
    test = self()

    [
      plan: fn @repo_key -> {:ok, %{worker_host: "qa-vm", build: "make app", app: "build/Demo.app", build_timeout_ms: 60_000}} end,
      fetch: fn @repo_key, sha, %{identifier: "TP-77", issue_id: @issue_id}, [ask_again: true] ->
        send(test, {:built, sha})
        Map.get(overrides, :build, &built/1).(sha)
      end,
      lease: ctx.lease,
      host: fn "qa-vm" -> host(ctx, Map.get(overrides, :host, %{})) end,
      local_uuid: fn -> {:ok, @symphony_mac} end
    ]
    |> Keyword.merge(Map.get(overrides, :opts, []))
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

  defp change_flaky!(ctx, script), do: commit!(ctx.repo, %{"macos/Tests/flaky-test.sh" => script, "macos/Sources/Window/View.swift" => "// changed\n"})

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

    test "a change nothing covers skips the step with the reason; one a test that is off in the QA VM covers does not" do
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
      refute_received {:vm_cmd, _run, _opts}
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
    test "builds the change with the QA build, runs each selected test in the QA VM from macos/ and passes with their output", ctx do
      head = commit!(ctx.repo, %{"macos/Tests/pass-test.sh" => "echo \"app=$TEST_RUNNER_SYMPHONY_QA_APP\"\necho all good\n"})

      assert {:turn, %{id: "handoff"}, nil} = walk(context(ctx, ["macos/Tests/pass-test.sh"], opts(ctx)))

      assert_received {:built, ^head}
      assert_received {:vm_cmd, "sh Tests/pass-test.sh", vm_opts}
      assert vm_opts[:remote_env] == [{"TEST_RUNNER_SYMPHONY_QA_APP", @app}]
      assert_received {:cleaned, _dir}

      assert [%{outcome: "passed"} = passed] = completed()
      output = output(passed)
      assert output =~ "Window tests in the QA VM, on #{String.slice(head, 0, 8)}"
      assert output =~ "== macos/Tests/pass-test.sh (in macos/: sh Tests/pass-test.sh)\n"
      assert output =~ "the QA VM lacks the pinned Xcode"
      assert output =~ "app=#{@app}\nall good\n"
      assert output =~ "(passed)"
      assert DevServerLease.holder(ctx.lease, {"qa-vm", :desktop}) == nil
    end

    test "a test the change broke fails the step back to the code with the output, and nothing goes on to the hand off", ctx do
      change_flaky!(ctx, "echo it broke\nexit 3\n")

      assert {:turn, %{id: "code"}, %{output: output}} = walk(context(ctx, ["macos/Sources/Window/View.swift"], opts(ctx)))

      base = ctx.base
      assert_received {:built, ^base}
      assert output =~ "it broke\n(failed: exit status 3)"
      assert output =~ "The failing tests again, on the base branch (#{String.slice(base, 0, 8)})"
      assert output =~ "flaky fine\n(passed)"
      assert output =~ "Broken by this change: macos/Tests/flaky-test.sh passes on the base branch."
      assert [%{outcome: "failed", returns_to: "code", reason: reason, failures: [failure]}] = completed()
      assert reason == "Failed in the QA VM: the breakable test (macos/Tests/flaky-test.sh) exited 3: it broke"

      assert %{
               script: "macos/Tests/flaky-test.sh",
               title: "breakable test",
               exit_status: 3,
               printed: printed,
               base: %{exit_status: 0, printed: base_printed}
             } = failure

      assert printed =~ ~r/\nit broke\z/
      assert base_printed =~ ~r/flaky fine\z/

      # The code step's prompt carries what each failing test printed.
      assert output =~ "What each failing test printed in the QA VM:\n- the breakable test (macos/Tests/flaky-test.sh), exit status 3:\n"
      assert output =~ "    it broke\n  on the base branch, exit status 0:\n"
    end

    test "a test this change turns on that is off on main fails back to the code with what it printed, never asking whether main fails it (TP-1569)",
         ctx do
      # Main has the breakable test off; the change turns it on, and it fails in the QA VM. The
      # passing test, on on main, fails beside it: the change's own test decides.
      off_on_main = put_in(@manifest, ["tests", Access.at(1), "off"], "it fails on main there")
      commit!(ctx.repo, %{WindowTests.manifest_path() => Jason.encode!(off_on_main)})
      git!(ctx.repo, ["update-ref", "refs/remotes/origin/main", "HEAD"])
      base = git!(ctx.repo, ["rev-parse", "HEAD"])
      commit!(ctx.repo, %{WindowTests.manifest_path() => Jason.encode!(@manifest), "macos/Tests/flaky-test.sh" => "echo turned on\nexit 3\n", "macos/Tests/pass-test.sh" => "echo not today\nexit 2\n"})

      assert {:turn, %{id: "code"}, %{output: output}} = walk(context(ctx, [WindowTests.manifest_path(), "macos/Tests/flaky-test.sh"], opts(ctx)))

      refute_received {:built, ^base}
      assert Questions.open({:ticket, @repo_key, @issue_id}) == []
      refute output =~ "on the base branch ("
      assert output =~ "Failed: macos/Tests/flaky-test.sh. The base branch does not run it in the QA VM (off or not in its list of window tests)"
      assert output =~ "- the passing test (macos/Tests/pass-test.sh), exit status 2:\n"
      assert output =~ "- the breakable test (macos/Tests/flaky-test.sh), exit status 3:\n"
      assert output =~ "    turned on\n"

      assert [%{outcome: "failed", returns_to: "code", reason: reason, failures: [pass, flaky]}] = completed()
      assert reason =~ "Failed in the QA VM: the passing test (macos/Tests/pass-test.sh) exited 2: not today; the breakable test (macos/Tests/flaky-test.sh) exited 3: turned on"
      assert %{exit_status: 2} = pass
      assert %{exit_status: 3, printed: printed} = flaky
      assert printed =~ "turned on"
      refute Map.has_key?(flaky, :base)
    end

    test "a test main's list lacks, or main has no list, is the change's own too; one that printed nothing says so", ctx do
      # Main pins the Xcode, so the test's own output is all it printed.
      commit!(ctx.repo, %{"scripts/ci/xcode-developer-dir.sh" => "echo /Applications/Xcode.app\n"})
      git!(ctx.repo, ["rm", "--quiet", WindowTests.manifest_path()])
      git!(ctx.repo, ["commit", "--quiet", "-m", "no list"])
      git!(ctx.repo, ["update-ref", "refs/remotes/origin/main", "HEAD"])
      base = git!(ctx.repo, ["rev-parse", "HEAD"])
      commit!(ctx.repo, %{WindowTests.manifest_path() => Jason.encode!(@manifest), "macos/Tests/flaky-test.sh" => "exit 1\n"})

      assert {:turn, %{id: "code"}, %{output: output}} = walk(context(ctx, ["macos/Tests/flaky-test.sh"], opts(ctx)))

      refute_received {:built, ^base}
      assert output =~ "- the breakable test (macos/Tests/flaky-test.sh), exit status 1:\n    (it printed nothing)\n"
      assert [%{outcome: "failed", reason: reason, failures: [failure]}] = completed()
      assert reason == "Failed in the QA VM: the breakable test (macos/Tests/flaky-test.sh) exited 1"
      assert failure == %{script: "macos/Tests/flaky-test.sh", title: "breakable test", exit_status: 1}
    end

    test "a test that fails on the base branch too stops the run on a question naming the VM problem, and never passes", ctx do
      commit!(ctx.repo, %{"macos/Tests/flaky-test.sh" => "echo broken everywhere\nexit 1\n"})
      git!(ctx.repo, ["update-ref", "refs/remotes/origin/main", "HEAD"])
      change_flaky!(ctx, "echo broken everywhere\nexit 1\n")

      assert {:paused, %{id: "window_tests"}, question_id} = walk(context(ctx, ["macos/Sources/Window/View.swift"], opts(ctx)))
      assert [%{outcome: "paused", question_id: ^question_id} = paused] = completed()
      assert output(paused) =~ "(could not run: the breakable test also fails in the QA VM on the base branch"
      assert output(paused) =~ "    broken everywhere\n  on the base branch, exit status 1:\n"

      # The paused step names the failing test and keeps what it printed, here and on the base.
      assert paused.reason == "Failed in the QA VM: the breakable test (macos/Tests/flaky-test.sh) exited 1: broken everywhere"

      assert [
               %{
                 script: "macos/Tests/flaky-test.sh",
                 exit_status: 1,
                 printed: printed,
                 base: %{exit_status: 1, printed: base_printed}
               }
             ] = paused.failures

      assert printed =~ "broken everywhere"
      assert base_printed =~ "broken everywhere"

      question = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert question.title == "TP-77: the window tests fail without this change too"
      assert question.why =~ "the QA VM or the main branch itself is broken, not this change"
      assert question.why =~ "the breakable test also fails in the QA VM on the base branch"
      assert question.recommendation_reason =~ "The fault is the QA VM's or the main branch's"
      assert [%{label: "Run it again", recommended?: true}, %{label: "Send it back to the code", recommended?: false}] = question.options
      assert PhaseSteps.machine_resume(%{question | answer: %{option: 1, text: "Run it again"}}) == :again
      assert PhaseSteps.machine_resume(%{question | answer: %{option: 2, text: "Send it back to the code"}}) == :words
    end

    test "a change a test that is off in the QA VM covers stops on a question naming it, and never hands off with it unrun", ctx do
      assert {:paused, %{id: "window_tests"}, question_id} = walk(context(ctx, ["macos/Tests/off-test.sh"], opts(ctx)))
      refute_received {:vm_cmd, _run, _opts}
      assert [%{outcome: "paused", question_id: ^question_id} = paused] = completed()
      assert output(paused) =~ "(could not run: the change touches what a window test covers that is off in the QA VM"
      question = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert question.title == "TP-77: a window test this change needs is turned off"
      assert question.why =~ "The QA VM works; the test is off"
      assert question.why =~ "the test off in the VM (it fails on main there)"
      refute question.recommendation_reason =~ "QA VM works again"
      assert question.recommendation_reason =~ "Running again stops again while the test is off"
      assert [%{label: "Run it again", recommended?: false}, %{label: "Send it back to the code", recommended?: true}] = question.options
      assert PhaseSteps.machine_resume(%{question | answer: %{option: 2, text: "Send it back to the code"}}) == :words
      refute Enum.any?(events("step.started"), &(&1.payload.step_id == "handoff"))
    end

    test "the tests that are on still run first: one the change broke goes back to the code, and passing ones stop for the off one", ctx do
      change_flaky!(ctx, "echo it broke\nexit 3\n")
      both = ["macos/Sources/Window/View.swift", "priv/off/driver.swift"]
      assert {:turn, %{id: "code"}, %{output: output}} = walk(context(ctx, both, opts(ctx)))
      assert output =~ "Broken by this change: macos/Tests/flaky-test.sh"

      :ok = RunStore.clear()
      change_flaky!(ctx, "echo fine again\n")
      assert {:paused, %{id: "window_tests"}, _question_id} = walk(context(ctx, both, opts(ctx)))
      assert [%{outcome: "paused"} = paused] = completed()
      assert output(paused) =~ "fine again\n(passed)"
      assert output(paused) =~ "(could not run: the change touches what a window test covers that is off in the QA VM"
    end

    test "a remote run on a macOS host runs the tests as the host's desktop jobs, with no QA VM", ctx do
      commit!(ctx.repo, %{"macos/Tests/pass-test.sh" => "echo desktop\n"})
      test = self()

      jobs = fn
        %{workspace: workspace}, [%{script: "macos/Tests/pass-test.sh"}], deadline when is_integer(deadline) ->
          send(test, {:desktop_jobs, workspace})
          {:done, "Window tests as desktop jobs of this host, from macos/\n(passed)\n", 0}
      end

      assert {:turn, %{id: "handoff"}, nil} = walk(context(ctx, ["macos/Tests/pass-test.sh"], desktop_jobs: jobs))
      assert_received {:desktop_jobs, workspace}
      assert workspace == ctx.repo
      refute_received {:built, _sha}
      assert [%{outcome: "passed"} = passed] = completed()
      assert output(passed) =~ "Window tests as desktop jobs of this host"

      refused = fn _context, _tests, _deadline -> {:could_not_run, "the host does not run the breakable test as a desktop job: not allowed", ""} end
      change_flaky!(ctx, "echo fine\n")
      assert {:paused, %{id: "window_tests"}, question_id} = walk(context(ctx, ["macos/Tests/flaky-test.sh"], desktop_jobs: refused))
      assert %{why: why} = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert why =~ "the host does not run the breakable test as a desktop job: not allowed"
    end

    test "the tests run while the QA VM's own desktop lock is held, and give it back when they end", ctx do
      commit!(ctx.repo, %{"macos/Tests/pass-test.sh" => "echo held\n"})
      test = self()

      hold = fn ->
        desktop = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", "read line"]])
        send(test, {:desktop, desktop})
        {:ok, desktop}
      end

      assert {:turn, %{id: "handoff"}, nil} = walk(context(ctx, ["macos/Tests/pass-test.sh"], opts(ctx, %{host: %{hold_desktop: hold}})))
      assert_received {:desktop, desktop}
      assert_received {:vm_cmd, "sh Tests/pass-test.sh", _vm_opts}
      assert Port.info(desktop) == nil
    end

    test "a QA VM whose desktop a coding run's desktop job keeps holds the run on a question, with nothing run", ctx do
      change_flaky!(ctx, "echo fine\n")
      busy = %{hold_desktop: fn -> {:error, "the QA host's desktop lock was not taken (exit 75): Desktop busy for 30 min"} end}

      assert {:paused, %{id: "window_tests"}, question_id} = walk(context(ctx, ["macos/Tests/flaky-test.sh"], opts(ctx, %{host: busy})))
      assert %{why: why} = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert why =~ "the QA VM's desktop stayed in use by a coding run's desktop job"
      refute_received {:vm_cmd, _command, _opts}
    end

    test "an unreachable QA VM holds the run on a question, with nothing run and nothing pushed", ctx do
      change_flaky!(ctx, "echo fine\n")
      unreachable = %{cmd: fn _args, _run -> {:ok, {"ssh: connect to host qa-vm port 22: Operation timed out\n", 255}} end}

      assert {:paused, %{id: "window_tests"}, question_id} = walk(context(ctx, ["macos/Tests/flaky-test.sh"], opts(ctx, %{host: unreachable})))
      assert %{why: why} = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert why =~ "the QA VM could not be reached or could not run the breakable test (exit 255)"
      assert [%{outcome: "paused"}] = completed()
      refute Enum.any?(events("step.started"), &(&1.payload.step_id == "handoff"))
    end

    test "an unreachable QA VM and an off test the change needs: the VM problem leads, naming the off test beside it", ctx do
      change_flaky!(ctx, "echo fine\n")
      unreachable = %{cmd: fn _args, _run -> {:ok, {"ssh: connect to host qa-vm port 22: Operation timed out\n", 255}} end}
      both = ["macos/Tests/flaky-test.sh", "priv/off/driver.swift"]
      assert {:paused, _step, question_id} = walk(context(ctx, both, opts(ctx, %{host: unreachable})))
      question = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      assert question.title == "TP-77: the window tests could not run in the QA VM"
      assert question.why =~ "(exit 255); and the change touches what a window test covers that is off in the QA VM"
      assert [%{label: "Run it again", recommended?: true}, _back] = question.options
    end

    test "a QA VM the safety checks refuse, a commit it can't take, a tool it lacks or a test it can't say how ended all could not run", ctx do
      change_flaky!(ctx, "echo fine\n")
      changed = ["macos/Tests/flaky-test.sh"]

      no_archive = fn
        ["archive" | _rest], _cwd -> {"fatal: bad object", 128}
        args, cwd -> System.cmd("git", ["-C", cwd | args], stderr_to_stdout: true)
      end

      cases = [
        {%{host: %{prepare: fn _home, _canary -> {:error, {:unsafe, "has a private key"}} end}}, "the QA VM could not be used (qa_worker_unsafe)"},
        {%{host: %{ship: fn _tar, _dest -> {:error, "no space"} end}}, "the commit could not be copied to the QA VM: no space"},
        {%{host: %{cmd: fn _args, _run -> {:ok, {"symphony-qa-window-setup:the QA VM has no xcodegen\n", 0}} end}}, "the QA VM has no xcodegen"},
        {%{host: %{cmd: fn _args, _run -> {:ok, {"half an answer", 0}} end}}, "the QA VM ended the breakable test without saying how"},
        {%{host: %{cmd: fn _args, _run -> {:error, :closed} end}}, "the QA VM could not run the breakable test: :closed"},
        {%{build: fn _sha -> %{status: :unavailable, reason: "the QA host was unreachable"} end}, "the QA build of this change could not run in the QA VM"},
        {%{build: fn _sha -> nil end}, "Symphony's QA builder is not running"},
        {%{opts: [plan: fn _repo -> :none end]}, "no QA VM that builds the app is set up for this repository"},
        {%{opts: [git: fn _args, _cwd -> {"fatal: not a git repository", 128} end]}, "Symphony could not read the commit to test (git exited 128"},
        {%{opts: [git: no_archive]}, "git archive of "}
      ]

      for {overrides, why} <- cases do
        :ok = RunStore.clear()
        assert {:paused, _step, question_id} = walk(context(ctx, changed, opts(ctx, overrides)))
        assert [%{outcome: "paused"} = paused] = completed()
        assert output(paused) =~ "(could not run: #{why}", why
        assert %{options: [_again, _back]} = Questions.find({:ticket, @repo_key, @issue_id}, question_id)
      end
    end

    test "the QA VM makes the window tests' project with XcodeGen first, and one it can't make could not run", ctx do
      xcodegen = Path.join(ctx.bin, "xcodegen")
      File.write!(xcodegen, ~s(#!/bin/sh\necho "args=$*" > "$HOME/xcodegen-args"\nexit 0\n))
      commit!(ctx.repo, %{"macos/UITests/project.yml" => "name: SymphonyWindowTests\n"})
      change_flaky!(ctx, "echo fine\n")
      changed = ["macos/Tests/flaky-test.sh"]

      assert {:turn, %{id: "handoff"}, nil} = walk(context(ctx, changed, opts(ctx)))
      assert File.read!(Path.join(ctx.home, "xcodegen-args")) == "args=generate --spec UITests/project.yml --quiet\n"

      :ok = RunStore.clear()
      File.write!(xcodegen, "#!/bin/sh\necho 'Spec validation error: bad target'\nexit 1\n")
      assert {:paused, _step, _question} = walk(context(ctx, changed, opts(ctx)))
      assert [%{outcome: "paused"} = paused] = completed()
      assert output(paused) =~ "(could not run: xcodegen could not make the window tests project: Spec validation error: bad target"
    end

    test "a build the change broke fails back to the code; a base that can't be read or built could not run", ctx do
      change_flaky!(ctx, "exit 1\n")
      changed = ["macos/Tests/flaky-test.sh"]
      failed = %{status: :failed, command: "make app", exit_status: 2, output: "error: no such module"}

      broken_build = opts(ctx, %{build: fn _sha -> failed end})
      assert {:turn, %{id: "code"}, %{output: output}} = walk(context(ctx, changed, broken_build))
      assert output =~ "The QA build of this change"
      assert output =~ "failed: `make app` exited 2.\nerror: no such module"

      :ok = RunStore.clear()
      head = git!(ctx.repo, ["rev-parse", "HEAD"])
      base_broken = fn sha -> if sha == head, do: built(sha), else: failed end
      assert {:paused, _step, _question} = walk(context(ctx, changed, opts(ctx, %{build: base_broken})))
      assert [paused] = completed()
      assert output(paused) =~ "does not build in the QA VM"

      :ok = RunStore.clear()
      git!(ctx.repo, ["update-ref", "-d", "refs/remotes/origin/main"])
      assert {:paused, _step, _question} = walk(context(ctx, changed, opts(ctx)))
      assert [paused] = completed()
      assert output(paused) =~ "could not run: Symphony could not read the base branch's commit"
    end

    test "a test that runs past the step's time gives no result, and the step runs again", ctx do
      change_flaky!(ctx, "echo fine\n")
      slow = %{cmd: fn _args, _run -> {:error, :timeout} end}

      assert {:paused, %{id: "window_tests"}, _question} = walk(context(ctx, ["macos/Tests/flaky-test.sh"], opts(ctx, %{host: slow})))
      assert [%{outcome: "failed", returns_to: "window_tests"} = first, %{outcome: "paused"}] = completed()
      assert output(first) =~ "(macos/Tests/flaky-test.sh gave no result before the step's timeout)"
    end

    test "a failing test whose rerun on the base branch runs past the step's time gives no result", ctx do
      change_flaky!(ctx, "exit 1\n")
      test = self()

      # The change's run runs for real and fails; the base's rerun runs out of time.
      slow_base = %{
        cmd: fn args, run ->
          send(test, {:ran, args})

          if Process.get(:ran_once) do
            {:error, :timeout}
          else
            Process.put(:ran_once, true)
            run.()
          end
        end
      }

      context = context(ctx, ["macos/Tests/flaky-test.sh"], opts(ctx, %{host: slow_base}))
      assert {:paused, %{id: "window_tests"}, _question} = walk(context)
      assert [%{outcome: "failed", returns_to: "window_tests"} = first | _rest] = completed()
      assert output(first) =~ "(failed: exit status 1)"
      assert output(first) =~ "gave no result before the step's timeout"
    end

    test "a failing test whose rerun on the base branch the QA VM can't run could not run, and keeps the change's output", ctx do
      change_flaky!(ctx, "echo broke here\nexit 1\n")

      # The change's run runs for real and fails; the VM drops the base's rerun.
      dropped_base = %{
        cmd: fn _args, run ->
          if Process.get(:ran_once) do
            {:error, :closed}
          else
            Process.put(:ran_once, true)
            run.()
          end
        end
      }

      context = context(ctx, ["macos/Tests/flaky-test.sh"], opts(ctx, %{host: dropped_base}))
      assert {:paused, %{id: "window_tests"}, question_id} = walk(context)
      assert [%{outcome: "paused", question_id: ^question_id} = paused] = completed()
      assert output(paused) =~ "broke here"
      assert output(paused) =~ "(could not run: the QA VM could not run the breakable test: :closed"
      assert paused.reason =~ "Failed in the QA VM: the breakable test (macos/Tests/flaky-test.sh) exited 1"
    end
  end

  describe "the QA VM is one machine" do
    test "the step waits while a QA pass holds the VM, says whom it waits for, and a QA pass waits while the step runs", ctx do
      change_flaky!(ctx, "echo fine\n")
      test = self()
      key = {"qa-vm", :desktop}

      qa_pass = spawn_link(fn -> receive(do: (:done -> :ok)) end)
      :ok = DevServerLease.acquire(ctx.lease, key, %{pid: qa_pass, issue_id: "issue-qa", ticket: "TP-900", use: "QA pass"})

      # The step's test blocks until the test lets it go, so a second QA pass can ask for the VM meanwhile.
      hold = %{
        cmd: fn _args, run ->
          send(test, {:running, self()})
          receive(do: (:go -> run.()))
        end
      }

      step = Task.async(fn -> walk(context(ctx, ["macos/Tests/flaky-test.sh"], opts(ctx, %{host: hold}))) end)

      assert_eventually(fn -> Enum.any?(events("note"), &(&1.payload.text =~ "Window tests wait for the QA VM: TP-900's QA pass is using it.")) end)
      refute_received {:running, _pid}

      send(qa_pass, :done)
      assert_receive {:running, runner}, 5_000

      second_pass = spawn_link(fn -> receive(do: (:done -> :ok)) end)
      waiter = Task.async(fn -> DevServerLease.acquire(ctx.lease, key, %{pid: second_pass, issue_id: "issue-qa-2", ticket: "TP-901"}) end)

      assert_eventually(fn -> DevServerLease.waiting(ctx.lease, "issue-qa-2") == %{worker_host: "qa-vm", port: :desktop, held_by: "TP-77", held_for: "window tests"} end)
      assert DevServerLease.reason(DevServerLease.waiting(ctx.lease, "issue-qa-2")) == "waiting for the QA VM: qa-vm is in use by TP-77's window tests"

      send(runner, :go)
      assert {:turn, %{id: "handoff"}, nil} = Task.await(step, 10_000)
      assert :ok = Task.await(waiter, 5_000)
      assert %{ticket: "TP-901"} = DevServerLease.holder(ctx.lease, key)
      assert DevServerLease.use_of(DevServerLease.holder(ctx.lease, key)) == "QA pass"
      send(second_pass, :done)
    end

    test "without the lease manager the step goes ahead" do
      assert DevServerLease.holder(:no_such_lease_manager, {"qa-vm", :desktop}) == nil
      assert DevServerLease.holder({"no-such-vm", :desktop}) == nil
    end
  end

  defp assert_eventually(fun, attempts \\ 200) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("the condition never held")
      true -> Process.sleep(10) && assert_eventually(fun, attempts - 1)
    end
  end
end
