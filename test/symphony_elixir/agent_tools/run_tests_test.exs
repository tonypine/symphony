defmodule SymphonyElixir.AgentTools.RunTestsTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.RunTests
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.PlaywrightRun
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Part, Scenario, Toolchain}
  alias SymphonyElixir.Runner.ReportBuffer
  alias SymphonyElixir.TicketEvents

  @repo_key "default"
  @issue_id "issue-run-tests"

  @exunit %{"name" => "exunit", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "tool" => "exunit", "source" => "s"}
  @app_exunit %{"name" => "app tests", "test_files" => ["app/test/**/*_test.exs"], "run" => "mix test {files}", "dir" => "app", "when" => ["test/**"], "tool" => "exunit", "source" => "s"}
  @swift %{"name" => "swift tests", "test_files" => ["macos/Tests/**/*.swift"], "run" => "swift test", "hosts" => ["macos"], "tool" => "swift", "source" => "s"}
  @manifest %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [@exunit, @app_exunit, @swift]}]}

  @failing """
    1) test adds (AppTest)
       test/a_test.exs:4
       Assertion with == failed
       left:  1
       right: 2

  Finished in 0.2 seconds
  3 tests, 1 failure, 1 skipped
  """

  setup do
    :ok = RunStore.clear()
    :ok = put_ticket_record(@issue_id, @repo_key)

    workspace = Path.join(System.tmp_dir!(), "run-tests-#{System.unique_integer([:positive])}")
    for path <- ["mix.exs", "test/a_test.exs", "test/b_test.exs", "lib/app.ex", "macos/Tests/AppTests.swift"], do: write!(workspace, path)
    {_out, 0} = System.cmd("git", ["init", "-q"], cd: workspace)
    on_exit(fn -> File.rm_rf(workspace) end)

    test_pid = self()

    runner = fn command, _dir, _env, _timeout_ms ->
      send(test_pid, {:ran, command})
      {:ok, {Process.get(:test_output, @failing), Process.get(:test_status, 2)}}
    end

    %{workspace: workspace, runner: runner}
  end

  defp write!(workspace, path) do
    File.mkdir_p!(Path.dirname(Path.join(workspace, path)))
    File.write!(Path.join(workspace, path), "")
  end

  defp session(ctx, extra \\ []) do
    [issue: %Issue{id: @issue_id, identifier: "TP-1"}, workspace: ctx.workspace, run_id: "run-1", run_kind: "implementation", host: :linux, test_command_runner: ctx.runner, manifest: @manifest]
    |> Keyword.merge(extra)
  end

  defp call(args, opts) do
    response = DynamicTool.execute("run_tests", args, opts)
    {response["success"], Jason.decode!(response["output"])}
  end

  defp machine_event!(type, payload), do: {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, type, payload, run_id: "run-1")

  test "the host end-to-end jobs' scripted agent calls it with a test file its fixture's manifest runs", ctx do
    # Linux's runs the shell test, then the page's Playwright test; the Mac's one file.
    for {script, fixture, calls} <- [{"linux-run.json", "repo", 2}, {"macos-run.json", "mac_repo", 1}] do
      replies = Path.expand("../../../scripts/ci/host-e2e/" <> script, __DIR__) |> File.read!() |> Jason.decode!()
      all_arguments = for reply <- replies, %{"name" => "mcp__symphony__run_tests", "input" => input} <- reply, do: input
      assert length(all_arguments) == calls, script
      workspace = Path.expand("../../fixtures/remote_run_e2e/" <> fixture, __DIR__)
      {:ok, manifest} = workspace |> Path.join(".symphony/manifest.yml") |> File.read!() |> RepoManifest.parse()
      ends!("1 test, 0 failures", 0)
      :ok = RunStore.clear()
      :ok = put_ticket_record(@issue_id, @repo_key)

      for arguments <- all_arguments do
        opts = session(%{ctx | workspace: workspace}, manifest: manifest)
        assert {true, %{"ran" => ran}} = call(arguments, opts), script
        assert ran == arguments["files"]
      end
    end

    # The Mac's also runs one test alone, by the name Symphony lists.
    assert [%{files: [_whole]}, %{tests: ["test/greet_check.exs: greets the world"]}] = recorded()
  end

  test "a coding run has the tool; the reviewer and QA do not" do
    assert "run_tests" in Enum.map(DynamicTool.tool_specs(), & &1["name"])
    refute "run_tests" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])
    refute "run_tests" in Enum.map(DynamicTool.tool_specs(:qa), & &1["name"])
    assert RunTests.tool_spec()["description"] =~ "they run whenever the code, a test or a fixture changed since their last run"
    assert RunTests.tool_spec()["description"] =~ "At most 20 files and tests a call"
  end

  test "it runs the files, returns the failures only and records tests.ran with the files", ctx do
    assert {true, result} = call(%{"files" => ["test/a_test.exs", "test/a_test.exs"]}, session(ctx))
    assert_received {:ran, "mix test test/a_test.exs"}
    # The app's runner matched by `when` only, with none of its tests: it would run its whole suite, so it does not run.
    refute_received {:ran, _command}

    assert %{"passed" => 1, "failed" => 1, "skipped" => 1, "excluded" => 0, "duration_ms" => 200, "ran" => ["test/a_test.exs"], "recorded" => event_id} = result
    assert result["failures"] == [%{"test" => "test adds (AppTest)", "location" => "test/a_test.exs:4", "lines" => ["Assertion with == failed", "left:  1", "right: 2"]}]

    assert [%{id: ^event_id, run_id: "run-1", payload: payload}] = RunStore.list_ticket_events(@issue_id, types: ["tests.ran"])
    assert %{passed: 1, failed: 1, skipped: 1, duration_ms: 200, files: ["test/a_test.exs"], failed_files: ["test/a_test.exs"]} = payload
  end

  test "a failure names the file that holds all its commands printed, and so does a pass", ctx do
    folder = Path.join(ctx.workspace, "agent-tmp")
    noise = Enum.map_join(1..300, "\n", &"compiling #{&1}")
    Process.put(:test_output, "** (CompileError) lib/app.ex:3\n#{noise}\nthe build stopped\n")
    Process.put(:test_status, 1)

    assert {true, answer} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, agent_tmp_dir: folder))
    assert %{"errors" => [%{"lines" => lines}], "whole_output" => "The whole output is in " <> named} = answer
    assert length(lines) == 40
    assert hd(lines) == "** (CompileError) lib/app.ex:3" and List.last(lines) == "the build stopped"
    assert Enum.any?(lines, &(&1 =~ "lines left out"))

    path = String.trim_trailing(named, ".")
    assert Path.dirname(path) == folder
    assert File.read!(path) =~ "$ mix test test/a_test.exs\n** (CompileError) lib/app.ex:3\n#{noise}\nthe build stopped\n"

    # The ticket keeps the start and the end too.
    assert %{command_errors: [_why, "** (CompileError) lib/app.ex:3" | kept]} = List.last(recorded())
    assert List.last(kept) == "the build stopped" and length(kept) == 18

    # MA-129: a test that measures says so by what it prints, and it passed.
    ends!("peak 317 MB\n3 tests, 0 failures\n", 0)
    assert {true, %{"whole_output" => "The whole output is in " <> named}} = call(%{"files" => ["test/b_test.exs"]}, session(ctx, agent_tmp_dir: folder))
    assert named |> String.trim_trailing(".") |> File.read!() == "$ mix test test/b_test.exs\npeak 317 MB\n3 tests, 0 failures\n\n"

    # With nowhere to write it, the answer is as it was.
    ends!("boom\n", 1)
    File.write!(Path.join(ctx.workspace, "blocked"), "")

    ExUnit.CaptureLog.capture_log(fn ->
      assert {true, answer} = call(%{"files" => ["test/b_test.exs"]}, session(ctx, agent_tmp_dir: Path.join(ctx.workspace, "blocked")))
      refute Map.has_key?(answer, "whole_output")
    end)
  end

  test "output that is not valid UTF-8 reaches the agent with its bad bytes replaced, not as a failed call", ctx do
    Process.put(:test_output, "  1) test bytes (AppTest)\n     test/a_test.exs:4\n     got <<0xFF>> " <> <<0xFF, 0xFE>> <> "\n\n3 tests, 1 failure\n")
    assert {true, %{"failures" => [%{"lines" => lines}]}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
    assert Enum.any?(lines, &String.contains?(&1, "\uFFFD"))
  end

  # A change of the code, as an agent's edit makes.
  defp edit!(ctx, text), do: File.write!(Path.join(ctx.workspace, "lib/app.ex"), text)
  defp passing!, do: ends!("3 tests, 0 failures\n", 0)

  defp ends!(output, status) do
    Process.put(:test_output, output)
    Process.put(:test_status, status)
  end

  defp handoff(session), do: RunTests.handoff_refusal(Map.new(session), %{issue_id: @issue_id, repo_key: @repo_key})

  describe "a command that did not pass is no pass of anything it was given" do
    test "one that failed with no failing test: a build error, a crash, an exit status its results do not explain", ctx do
      a_file = %{"files" => ["test/a_test.exs"]}

      for {output, status, passed} <- [{"** (CompileError) lib/app.ex:3\n", 1, 0}, {"2 tests, 0 failures\nSegmentation fault: 11\n", 139, 2}, {"0 tests, 0 failures\n", 0, 0}] do
        passing!()
        edit!(ctx, "works before #{status}")
        assert {true, %{"failed" => 0}} = call(a_file, session(ctx))

        ends!(output, status)
        edit!(ctx, "broken by #{status}")
        assert {true, %{"errors" => [error], "message" => message} = answer} = call(a_file, session(ctx))
        assert %{"ran" => [], "passed" => ^passed, "failed" => 1, "failures" => []} = answer
        assert %{"exit_status" => ^status, "lines" => lines} = error
        assert List.last(lines) == output |> String.split("\n", trim: true) |> List.last()
        assert message =~ "no test of test/a_test.exs counts as passed"

        assert %{files: ["test/a_test.exs"], failed_files: ["test/a_test.exs"], failed: 1, command_errors: ["exunit: " <> _why | printed]} = List.last(recorded())
        assert printed == lines
        assert {:refused, message} = handoff(session(ctx))
        assert message =~ List.last(lines)

        # What broke it may lie outside the workspace's state, as dependencies that were not fetched do.
        passing!()
        assert {true, %{"failed" => 0}} = call(a_file, session(ctx))
      end
    end

    test "one that gave no result: it ran out of time, or its tool is missing", ctx do
      a_file = %{"files" => ["test/a_test.exs"]}

      for {result, n} <- Enum.with_index([{:timeout, "compiling\n"}, {:ok, {"mix: command not found\n", 127}}, {:error, :enoent}]) do
        edit!(ctx, "works before #{n}")
        passing!()
        assert {true, %{"failed" => 0}} = call(a_file, session(ctx))
        edit!(ctx, "hangs #{n}")
        hanging = session(ctx, test_command_runner: fn _command, _dir, _env, _timeout -> result end)
        assert {true, %{"ran" => false, "recorded" => id, "message" => message, "errors" => [_why]}} = call(a_file, hanging)
        assert is_binary(id)
        assert message =~ "nothing counts as passed"
        assert %{passed: 0, failed: 0, files: ["test/a_test.exs"], files_without_result: ["test/a_test.exs"], command_errors: [_reason | _lines]} = List.last(recorded())
        assert {:refused, message} = handoff(session(ctx))
        assert message =~ "A test command failed or gave no result"

        # It told nothing, so it may run again as it is.
        assert {true, %{"failed" => 0}} = call(a_file, session(ctx))
        assert handoff(session(ctx)) == :ok
      end
    end

    test "a test that failed and is then skipped no longer holds the step, and the answer and the ticket say so", ctx do
      File.write!(Path.join(ctx.workspace, "test/a_test.exs"), "\n\n\ntest \"adds\", do: :ok\ntest \"ends\", do: :ok\n")
      a_file = %{"files" => ["test/a_test.exs"]}
      ends!(String.replace(@failing, ", 1 skipped", ""), 2)
      assert {true, answer} = call(a_file, session(ctx))
      refute Map.has_key?(answer, "failed_then_skipped")
      assert [%{failed_tests: ["test/a_test.exs: adds"]}] = recorded()

      # Named by its runner, as `mix cover.changed` does; another test skipped is not it.
      for {line, said} <- [{"not run: test/a_test.exs:4: adds", ["test/a_test.exs: adds"]}, {"not run: test/a_test.exs", ["test/a_test.exs: adds"]}, {"not run: test/a_test.exs:5: ends", nil}] do
        edit!(ctx, line)
        ends!(line <> "\n2 tests, 0 failures, 1 skipped\n", 0)
        assert {true, answer} = call(a_file, session(ctx))
        assert answer["failed_then_skipped"] == said
        assert Map.get(List.last(recorded()), :failed_then_skipped) == said
        assert handoff(session(ctx)) == :ok
        if said, do: assert(answer["skipped_message"] =~ "Failed earlier in this round and skipped now: test/a_test.exs: adds")
      end

      # Only counted, it is not known to be it: never named, until it runs alone and nothing passes.
      edit!(ctx, "fails again")
      ends!(String.replace(@failing, ", 1 skipped", ""), 2)
      assert {true, %{"failed" => 1}} = call(a_file, session(ctx))
      edit!(ctx, "counted")
      ends!("2 tests, 0 failures, 1 skipped\n", 0)
      assert {true, answer} = call(a_file, session(ctx))
      refute Map.has_key?(answer, "failed_then_skipped")
      ends!("1 test, 0 failures, 1 skipped\n", 0)
      assert {true, %{"failed_then_skipped" => ["test/a_test.exs: adds"]}} = call(%{"tests" => [%{"file" => "test/a_test.exs", "name" => "adds"}]}, session(ctx))
      assert %{tests: ["test/a_test.exs: adds"], failed_then_skipped: ["test/a_test.exs: adds"]} = List.last(recorded())

      # Another round does not know of it.
      machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})
      assert {true, answer} = call(a_file, session(ctx))
      refute Map.has_key?(answer, "failed_then_skipped")
    end

    test "a test that passed since it failed is never said to be skipped after its failure", ctx do
      File.write!(Path.join(ctx.workspace, "test/a_test.exs"), "\n\n\ntest \"adds\", do: :ok\ntest \"ends\", do: :ok\n")
      a_file = %{"files" => ["test/a_test.exs"]}
      adds = %{"tests" => [%{"file" => "test/a_test.exs", "name" => "adds"}]}
      ends_excluded = "not run: test/a_test.exs:5: ends\n"
      adds_skipped = "not run: test/a_test.exs:4: adds\n2 tests, 0 failures, 1 skipped\n"
      other_fails = "  1) test ends (AppTest)\n     test/a_test.exs:5\n     no\n\n2 tests, 1 failure\n"

      # Each pass, and whether it forgets the failure: what a run does not say is no pass.
      for {name, args, {output, status}, forgets?} <- [
            {"its whole file", a_file, {"2 tests, 0 failures\n", 0}, true},
            {"its whole file, another test excluded for good", a_file, {ends_excluded <> "1 test, 0 failures (1 excluded)\n", 0}, true},
            {"its whole file, one of its tests skipped", a_file, {"2 tests, 0 failures, 1 skipped\n", 0}, false},
            {"its file, where another test fails", a_file, {other_fails, 2}, true},
            {"its file, which broke", a_file, {"** (CompileError)\n", 1}, false},
            {"another file", %{"files" => ["test/b_test.exs"]}, {"2 tests, 0 failures\n", 0}, false},
            {"alone", adds, {"1 test, 0 failures\n", 0}, true}
          ] do
        machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})
        ends!(@failing, 2)
        edit!(ctx, name <> " fails")
        assert {true, %{"failed" => 1}} = call(a_file, session(ctx)), name
        edit!(ctx, name <> " passes")
        ends!(output, status)
        assert {true, answer} = call(args, session(ctx)), name
        refute Map.has_key?(answer, "failed_then_skipped"), name
        edit!(ctx, name <> " is skipped")
        ends!(adds_skipped, 0)
        assert {true, answer} = call(a_file, session(ctx)), name
        assert Map.has_key?(answer, "failed_then_skipped") != forgets?, name
      end
    end

    # What a command of two files ended as, against what reads it: what holds the code step, what
    # may run again with nothing changed, and how three repeats went; then the same of one test of the first file,
    # run alone.
    test "the table of outcomes: what the report holds, the exit status and the coverage check, against every reader", ctx do
      for file <- ["a", "b"], do: File.write!(Path.join(ctx.workspace, "test/#{file}_test.exs"), "\n\n\ntest \"adds\", do: :ok\n")
      passed = "2 tests, 0 failures\n"
      failed = "  1) test adds (ATest)\n     test/a_test.exs:4\n     no\n\n2 tests, 1 failure\n"
      gap = passed <> "cover.changed: App 50.00%, uncovered: lib/app.ex:3\n"
      all = ["a", "b"]

      good = %{held: [], again: [], repeats: {3, nil}} |> Map.merge(%{test_held: false, test_repeats: {3, nil}})
      broke = %{held: all, again: all, repeats: {0, 1}, test_held: true, test_repeats: {0, 1}}
      no_result = %{broke | repeats: {0, nil}, test_repeats: {0, nil}}
      skipped = %{good | repeats: {0, nil}, test_repeats: {0, nil}}
      one_failed = %{broke | held: ["a"], again: []}

      in_both = [
        {"passed", {passed, 0}, good},
        {"passed, then an exit nothing explains", {passed, 1}, broke},
        {"passed, then killed", {passed, 139}, broke},
        {"a gap named, then killed", {gap, 139}, broke},
        {"one failed", {failed, 2}, one_failed},
        {"one failed, and passed when the runner ran it again", {failed, 0}, one_failed},
        {"one failed, then an exit nothing explains", {failed, 1}, broke},
        {"one failed, then killed", {failed, 137}, broke},
        {"every test skipped", {"2 tests, 0 failures, 2 skipped\n", 0}, skipped},
        {"every test excluded", {"0 tests, 0 failures (2 excluded)\n", 0}, skipped},
        {"every test skipped, then an exit nothing explains", {"2 tests, 0 failures, 2 skipped\n", 1}, broke},
        {"one skipped, unnamed", {"2 tests, 0 failures, 1 skipped\n", 0}, good},
        {"no test ran", {"0 tests, 0 failures\n", 0}, broke},
        {"no report, passed", {"", 0}, broke},
        {"no report, failed", {"** (CompileError)\n", 1}, broke},
        {"no tool", {"sh: mix: command not found\n", 127}, no_result},
        {"out of time", :timeout, no_result}
      ]

      # A gap fails its files, is the same in each repeat, and is no check of one test run alone.
      of_gap = %{broke | again: [], repeats: {3, nil}}

      for {coverage, rows} <- [{false, [{"a gap named, with no coverage check", {gap, 1}, broke} | in_both]}, {true, [{"a gap named", {gap, 1}, of_gap} | in_both]}],
          {label, ends, expected} <- rows do
        toolchain = %Toolchain{host: :linux, tests: [Map.put(@exunit, "coverage", coverage)]}
        result = if ends == :timeout, do: {:timeout, "slow\n"}, else: {:ok, ends}
        runner = fn _command, _dir, _env, _timeout -> result end
        manifest = %RepoManifest{version: 6, toolchains: [toolchain]}
        session = session(ctx, manifest: manifest, test_command_runner: runner)
        files = for file <- all, do: "test/#{file}_test.exs"
        test = %{"tests" => [%{"file" => hd(files), "name" => "adds"}]}

        after_call = fn args, read ->
          :ok = RunStore.clear()
          :ok = put_ticket_record(@issue_id, @repo_key)
          assert {true, answer} = call(args, session)
          read.(answer)
        end

        held? = fn names -> match?({:refused, _message}, handoff(session)) and elem(handoff(session), 1) =~ "the last {{tool:run_tests}} of #{names} in" end
        repeats = fn answer -> {answer["repeats_passed"], answer["failed_repeat"]} end

        seen =
          after_call.(%{"files" => files}, fn _answer ->
            %{
              held: if(handoff(session) == :ok, do: [], else: Enum.filter([["a"], ["b"], all], &held?.(Enum.map_join(&1, ", ", fn file -> "test/#{file}_test.exs" end))) |> List.flatten()),
              again: for({name, file} <- Enum.zip(all, files), match?({true, _ran}, call(%{"files" => [file]}, session)), do: name)
            }
          end)

        seen =
          Map.merge(seen, %{
            repeats: after_call.(%{"files" => files, "repeat" => 3}, repeats),
            test_held: after_call.(test, fn _answer -> handoff(session) != :ok end),
            test_repeats: after_call.(Map.put(test, "repeat", 3), repeats)
          })

        assert {label, coverage, seen} == {label, coverage, expected}
      end
    end

    test "a file a crash left unreached after another's failure: named, held, and it may run again as it is", ctx do
      ends!(@failing, 139)
      files = ["test/a_test.exs", "test/b_test.exs"]
      assert {true, %{"ran" => ["test/a_test.exs"], "no_result" => ["test/b_test.exs"], "failed" => 1, "errors" => [error]}} = call(%{"files" => files}, session(ctx))
      assert %{"exit_status" => 139, "reason" => reason, "lines" => [_ | _]} = error
      assert reason =~ "do not show that it reached test/b_test.exs"
      assert [%{files: ^files, failed_files: ["test/a_test.exs"], files_without_result: ["test/b_test.exs"], command_errors: [_ | _]}] = recorded()
      assert {:refused, message} = handoff(session(ctx))
      assert message =~ "test/b_test.exs"

      passing!()
      assert {true, %{"ran" => ["test/b_test.exs"]}} = call(%{"files" => ["test/b_test.exs"]}, session(ctx))

      # The same of single tests of one file.
      File.write!(Path.join(ctx.workspace, "test/a_test.exs"), "\n\n\ntest \"adds\", do: :ok\ntest \"ends\", do: :ok\n")
      ends!(@failing, 139)
      tests = for name <- ["adds", "ends"], do: %{"file" => "test/a_test.exs", "name" => name}
      assert {true, %{"no_result" => ["test/a_test.exs: ends"], "ran_tests" => [%{"name" => "adds"}]}} = call(%{"tests" => tests}, session(ctx))
      assert %{failed_tests: ["test/a_test.exs: adds"], tests_without_result: ["test/a_test.exs: ends"]} = List.last(recorded())
    end

    test "a host that never has the tool does not hold the step for good", ctx do
      missing = session(ctx, test_command_runner: fn _command, _dir, _env, _timeout -> {:ok, {"", 127}} end)

      for _try <- 1..4 do
        assert {true, %{"ran" => false}} = call(%{"files" => ["test/a_test.exs"]}, missing)
      end

      assert handoff(missing) == :ok
    end

    test "a single test is no pass either, and one beside a file that broke keeps its own result", ctx do
      File.write!(Path.join(ctx.workspace, "test/a_test.exs"), ~s(test "adds", do: :ok\n))
      one = %{"tests" => [%{"file" => "test/a_test.exs", "name" => "adds"}]}
      ends!("** (EXIT) killed\n", 1)
      assert {true, %{"failed" => 1, "errors" => [%{"exit_status" => 1}]}} = call(one, session(ctx))
      assert [%{tests: ["test/a_test.exs: adds"], failed_tests: ["test/a_test.exs: adds"]}] = recorded()

      edit!(ctx, "hangs")
      hanging = session(ctx, test_command_runner: fn _command, _dir, _env, _timeout -> {:timeout, ""} end)
      assert {true, %{"ran" => false}} = call(one, hanging)
      assert %{tests: ["test/a_test.exs: adds"], tests_without_result: ["test/a_test.exs: adds"], failed_tests: []} = List.last(recorded())
      assert {:refused, _message} = handoff(session(ctx))
      passing!()
      assert {true, %{"failed" => 0}} = call(one, session(ctx))
      assert handoff(session(ctx)) == :ok
    end
  end

  describe "nothing holds the code step that a call could not clear" do
    test "a file that is a test file no more, holds no test or is not built here, and a test its file no longer declares", ctx do
      go = %{"name" => "go tests", "test_files" => ["tools/*_test.go"], "run" => "go test ./... -run ^({test_names/|})$", "related" => "go vet ./...", "tool" => "go", "source" => "s"}
      manifest = fn runners -> %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: runners}]} end
      path = Path.join(ctx.workspace, "tools/a_test.go")
      write!(ctx.workspace, "tools/a_test.go")
      test_a = "func TestA(t *testing.T) {}\n"
      fails = fn _command, _dir, _env, _timeout -> {:ok, {~s({"Action":"fail","Package":"x/tools","Test":"TestA"}\n), 1}} end
      session = session(ctx, manifest: manifest.([go]), test_command_runner: fails)
      whole = %{"files" => ["tools/a_test.go"]}
      single = %{"tests" => [%{"file" => "tools/a_test.go", "name" => "TestA"}]}

      for {args, held, released} <- [
            {whole, "package a\n" <> test_a, "package a\n\nvar helper = 1\n"},
            {whole, "package a\n\n" <> test_a, "//go:build integration\n\npackage a\n" <> test_a},
            {single, "//go:build integration\n\npackage a\n" <> test_a, "//go:build integration\n\npackage a\n"}
          ] do
        machine_event!("step.started", %{step_id: "code", title: "Code", mode: "delegated"})
        File.write!(path, held)
        assert {true, %{"failed" => 1}} = call(args, session)
        assert {:refused, _message} = handoff(session)
        File.write!(path, released)
        assert handoff(session) == :ok
      end

      machine_event!("step.started", %{step_id: "code", title: "Code", mode: "delegated"})
      File.write!(path, "package a\n// again\n" <> test_a)
      assert {true, %{"failed" => 1}} = call(whole, session)
      assert {:refused, _message} = handoff(session)
      # With no manifest only the file itself can say it.
      assert {:refused, _message} = handoff(Keyword.delete(session, :manifest))
      assert handoff(Keyword.put(session, :manifest, manifest.([%{go | "test_files" => ["other/*_test.go"]}]))) == :ok
    end
  end

  defp recorded, do: for(%{payload: payload} <- RunStore.list_ticket_events(@issue_id, types: ["tests.ran"]), do: payload)

  describe "a file runs again whenever something its result rests on changed" do
    test "as often as the code changes, and an identical rerun is refused with the result it had", ctx do
      a_file = %{"files" => ["test/a_test.exs"]}

      for n <- 1..8 do
        edit!(ctx, "edit #{n}")
        assert {true, %{"failed" => 1}} = call(a_file, session(ctx))
        assert {false, %{"error" => %{"reason" => "nothing_changed", "message" => message}}} = call(a_file, session(ctx))
        assert message =~ "test/a_test.exs failed (that call: 1 passed, 1 failed)"
        assert message =~ "or give `repeat`"
      end

      edit!(ctx, "fixed")
      passing!()
      assert {true, %{"failed" => 0}} = call(a_file, session(ctx))
      assert {false, %{"error" => %{"message" => message}}} = call(a_file, session(ctx))
      assert message =~ "test/a_test.exs passed (that call: 3 passed, 0 failed)"
      assert length(recorded()) == 9
    end

    test "an untracked file, a test's own text and a fixture are changes; a commit and an ignored file are none", ctx do
      passing!()
      a_file = %{"files" => ["test/a_test.exs"]}
      git = fn args -> {_out, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@example.com" | args], cd: ctx.workspace) end
      write!(ctx.workspace, ".gitignore")
      File.write!(Path.join(ctx.workspace, ".gitignore"), "*.log\n")
      assert {true, _ran} = call(a_file, session(ctx))

      git.(["add", "-A"])
      git.(["commit", "-qm", "all"])
      File.write!(Path.join(ctx.workspace, "out.log"), "noise")
      assert {false, %{"error" => %{"reason" => "nothing_changed"}}} = call(a_file, session(ctx))

      for {path, text} <- [{"test/a_test.exs", "# edited"}, {"test/fixtures/new.json", "{}"}, {"lib/new.ex", "new"}] do
        write!(ctx.workspace, path)
        File.write!(Path.join(ctx.workspace, path), text)
        assert {true, _ran} = call(a_file, session(ctx)), path
        assert {false, _unchanged} = call(a_file, session(ctx)), path
      end

      # Reading the state leaves the workspace's own index as it was: nothing is staged.
      assert {staged, 0} = System.cmd("git", ["diff", "--cached", "--name-only"], cd: ctx.workspace)
      assert staged == ""
    end

    test "a call runs what may run and names the rest with its result; another run's and another round's are their own", ctx do
      machine_event!("run.started", %{run_id: "run-1", run_kind: "implementation"})
      assert {true, %{"failed" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
      passing!()

      assert {true, %{"ran" => ["test/b_test.exs"], "not_run" => ["test/a_test.exs failed (that call: 1 passed, 1 failed)"]}} =
               call(%{"files" => ["test/b_test.exs", "test/a_test.exs"]}, session(ctx))

      assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, run_id: "run-2"))
      machine_event!("step.started", %{step_id: "code", title: "Code", mode: "delegated"})
      assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
    end

    test "a workspace git cannot read never refuses a rerun", ctx do
      File.rm_rf!(Path.join(ctx.workspace, ".git"))
      for _run <- 1..2, do: assert({true, %{"failed" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx)))
      refute Enum.any?(recorded(), &Map.has_key?(&1, :workspace_state))
    end

    test "a new test file git does not track yet runs like any other; gone again, its failure holds nothing", ctx do
      machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})
      write!(ctx.workspace, "test/throwaway_test.exs")
      ends!(String.replace(@failing, "a_test", "throwaway_test"), 2)
      assert {true, %{"failed" => 1, "ran" => ["test/throwaway_test.exs"]}} = call(%{"files" => ["test/throwaway_test.exs"]}, session(ctx))
      assert_received {:ran, "mix test test/throwaway_test.exs"}
      assert {false, %{"error" => %{"reason" => "tests_not_passed"}}} = end_code_step(session(ctx))
      File.rm!(Path.join(ctx.workspace, "test/throwaway_test.exs"))
      assert {true, _event} = end_code_step(session(ctx))
    end

    test "a failure names its file by its path, relative to its runner's directory or the workspace, or by its test; one that tells neither fails every file of its command", ctx do
      write!(ctx.workspace, "app/test/c_test.exs")
      files = ["app/test/c_test.exs", "test/a_test.exs", "test/b_test.exs"]
      File.write!(Path.join(ctx.workspace, "test/b_test.exs"), ~s(test "y", do: :ok\n))
      ends!("  1) test x (CTest)\n     test/c_test.exs:4\n     boom\n\n3 tests, 1 failure\n", 2)
      assert {true, %{"failed" => 2}} = call(%{"files" => files}, session(ctx))
      # The other runner's command printed the same, which names neither of its own two: both failed.
      assert %{files: ran, failed_files: ran} = List.last(recorded())
      assert Enum.sort(ran) == files

      edit!(ctx, "again")
      ends!("  1) test y (BTest)\n     nowhere\n\n3 tests, 1 failure\n", 2)
      assert {true, %{"failed" => 1}} = call(%{"files" => tl(files)}, session(ctx))
      assert %{failed_files: ["test/b_test.exs"]} = List.last(recorded())

      # A file that does not read names no test: the failure may be its own.
      File.write!(Path.join(ctx.workspace, "test/b_test.exs"), "defmodule (")
      assert {true, %{"failed" => 1}} = call(%{"files" => tl(files)}, session(ctx))
      assert %{failed_files: ["test/a_test.exs", "test/b_test.exs"]} = List.last(recorded())
    end
  end

  describe "SY-60: the code step ends passed only once the run's own last run of each file passed" do
    @covered %{@exunit | "run" => "mix cover.changed {files}"} |> Map.put("coverage", true)
    @gap_line "cover.changed: SymphonyElixir.Runner.QaSteps 57.14%, uncovered: lib/symphony_elixir/runner/qa_steps.ex:40"

    setup ctx do
      runner = fn _command, _dir, _env, _timeout_ms -> {:ok, Process.get(:covered_result, {"3 tests, 0 failures\n" <> @gap_line <> "\n", 1})} end
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [@covered]}]}
      %{covered: session(ctx, test_command_runner: runner, manifest: manifest)}
    end

    defp end_code_step(session, outcome \\ "passed") do
      payload = %{"step_id" => "code", "title" => "Write the code", "mode" => "delegated", "outcome" => outcome}
      payload = if outcome == "skipped", do: Map.put(payload, "reason", "Nothing to change."), else: payload
      call_tool("ticket_record", %{"type" => "step.completed", "payload" => payload}, session)
    end

    defp call_tool(name, args, opts) do
      response = DynamicTool.execute(name, args, opts)
      {response["success"], Jason.decode!(response["output"])}
    end

    test "a coverage gap is recorded with the check's own lines, holds the step, and clears on a clean rerun", ctx do
      machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})

      assert {true, %{"passed" => 3, "failed" => 0, "errors" => [%{"lines" => lines}]}} = call(%{"files" => ["test/a_test.exs"]}, ctx.covered)
      assert @gap_line in lines
      assert [%{payload: %{coverage_gap: gap, failed_files: []}}] = RunStore.list_ticket_events(@issue_id, types: ["tests.ran"])
      assert @gap_line in gap

      assert {false, %{"error" => %{"reason" => "tests_not_passed", "message" => message}}} = end_code_step(ctx.covered)
      assert message =~ "the last {{tool:run_tests}} of test/a_test.exs in this round did not pass"
      # Ended skipped, which the walk goes on from as passed, it is held the same way.
      assert {false, %{"error" => %{"reason" => "tests_not_passed"}}} = end_code_step(ctx.covered, "skipped")
      assert message =~ @gap_line
      assert RunStore.list_ticket_events(@issue_id, types: ["step.completed"]) == []

      # Closed by a new test, the file runs again.
      edit!(ctx, "covered")
      Process.put(:covered_result, {"3 tests, 0 failures\n", 0})
      assert {true, %{"failed" => 0, "ran" => ["test/a_test.exs"]}} = call(%{"files" => ["test/a_test.exs"]}, ctx.covered)
      assert {true, %{"event" => %{"type" => "step.completed"}}} = end_code_step(ctx.covered)
    end

    test "a failing test holds the step until it passes or fails a fourth time in a row; another file passing does not clear it", ctx do
      machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})
      assert {true, %{"failed" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
      runner = fn _command, _dir, _env, _timeout_ms -> {:ok, {"3 tests, 0 failures\n", 0}} end
      assert {true, %{"failed" => 0}} = call(%{"files" => ["test/b_test.exs"]}, session(ctx, test_command_runner: runner))

      assert {false, %{"error" => %{"reason" => "tests_not_passed", "message" => message}}} = end_code_step(session(ctx))
      assert message =~ "Tests failed in test/a_test.exs"
      refute message =~ "test/b_test.exs"

      # Failed four times in a row, the file no longer holds the step: the step list runs it again.
      Process.delete(:test_output)

      for n <- 1..3 do
        assert {false, _held} = end_code_step(session(ctx))
        edit!(ctx, "try #{n}")
        assert {true, %{"failed" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
      end

      assert {true, _event} = end_code_step(session(ctx))
    end

    test "a step that is not the code step, a failed end, and a run with no tests are not held", ctx do
      machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})
      assert {true, %{"failed" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))

      failed = %{"step_id" => "code", "title" => "Write the code", "mode" => "delegated", "outcome" => "failed", "returns_to" => "code", "reason" => "it broke"}
      assert {true, _event} = call_tool("ticket_record", %{"type" => "step.completed", "payload" => failed}, session(ctx))
      handoff = %{"step_id" => "handoff", "title" => "Hand off", "mode" => "delegated", "outcome" => "passed"}
      assert {true, _event} = call_tool("ticket_record", %{"type" => "step.completed", "payload" => handoff}, session(ctx))
      assert {true, _event} = end_code_step(session(ctx, run_id: "run-2"))
    end
  end

  describe "repeat proves a flaky test fixed" do
    # A runner whose runs end as `results` say, one each: `:passed`, `:failed` or what it returns. Past them it passes.
    defp repeating(ctx, results) do
      test = self()
      {:ok, left} = Agent.start_link(fn -> results end)

      runner = fn _command, _dir, _env, timeout_ms ->
        send(test, {:repeat, timeout_ms})
        left |> Agent.get_and_update(&{List.first(&1, :passed), Enum.drop(&1, 1)}) |> run_result()
      end

      session(ctx, test_command_runner: runner)
    end

    defp run_result(:passed), do: {:ok, {"Finished in 0.1 seconds\n3 tests, 0 failures\n", 0}}
    defp run_result(:failed), do: {:ok, {@failing, 2}}
    defp run_result(result), do: result

    defp repeats_run(count \\ 0) do
      receive do
        {:repeat, _timeout_ms} -> repeats_run(count + 1)
      after
        0 -> count
      end
    end

    test "a file runs as many times as asked, also one that passed before, and is recorded once", ctx do
      session = repeating(ctx, [])
      assert {true, %{"failed" => 0} = once} = call(%{"files" => ["test/a_test.exs"]}, session)
      refute Map.has_key?(once, "repeat")
      assert repeats_run() == 1

      assert {true, %{"repeat" => 5, "repeats_passed" => 5, "passed" => 3, "duration_ms" => 500} = result} = call(%{"files" => ["test/a_test.exs"], "repeat" => 5}, session)
      refute Map.has_key?(result, "failed_repeat")
      refute Map.has_key?(result, "repeats_message")
      assert repeats_run() == 5
      assert [_once, %{repeat: 5, repeats_passed: 5, files: ["test/a_test.exs"], failed_files: [], duration_ms: 500}] = recorded()

      # More repeats are more proof: they run though nothing changed.
      assert {true, %{"repeats_passed" => 5}} = call(%{"files" => ["test/a_test.exs"], "repeat" => 5}, session)
    end

    # MA-131, 2026-12-29: five repeats of a test that measures left the numbers of the last alone.
    test "the file of the whole output holds what every repeat printed", ctx do
      peaks = for peak <- [317, 402], do: {:ok, {"peak #{peak} MB\n3 tests, 0 failures\n", 0}}
      session = [agent_tmp_dir: Path.join(ctx.workspace, "agent-tmp")] ++ repeating(ctx, peaks)

      assert {true, %{"whole_output" => "The whole output is in " <> named}} = call(%{"files" => ["test/a_test.exs"], "repeat" => 2}, session)

      assert named |> String.trim_trailing(".") |> File.read!() ==
               "$ mix test test/a_test.exs # repeat 1 of 2\npeak 317 MB\n3 tests, 0 failures\n\n\n" <>
                 "$ mix test test/a_test.exs # repeat 2 of 2\npeak 402 MB\n3 tests, 0 failures\n\n"
    end

    test "it stops at the first repeat that fails and names it; the failure holds the code step", ctx do
      session = repeating(ctx, [:passed, :passed, :failed])

      assert {true, %{"repeat" => 10, "repeats_passed" => 2, "failed_repeat" => 3, "failed" => 1, "failures" => [%{"location" => "test/a_test.exs:4"}]}} =
               call(%{"files" => ["test/a_test.exs"], "repeat" => 10}, session)

      assert repeats_run() == 3
      assert [%{repeat: 10, repeats_passed: 2, failed_repeat: 3, failed_files: ["test/a_test.exs"]}] = recorded()
      assert {:refused, message} = RunTests.handoff_refusal(Map.new(session), %{issue_id: @issue_id, repo_key: @repo_key})
      assert message =~ "test/a_test.exs"
    end

    test "a repeat in which every test was skipped proves nothing, and the answer says so", ctx do
      skipped = {:ok, {"3 tests, 0 failures, 3 skipped\n", 0}}
      a_file = %{"files" => ["test/a_test.exs"], "repeat" => 5}
      assert {true, %{"repeats_message" => message} = answer} = call(a_file, repeating(ctx, [:passed, skipped]))
      assert answer["repeats_passed"] == 1
      assert message =~ "Every test was skipped in repeat 2 of 5"
      refute Map.has_key?(answer, "failed_repeat")
      assert repeats_run() == 2

      # Beside a file that passes, a single test that is skipped stops the call too.
      File.write!(Path.join(ctx.workspace, "test/a_test.exs"), ~s(test "adds", do: :ok\n))
      args = %{"files" => ["test/b_test.exs"], "tests" => [%{"file" => "test/a_test.exs", "name" => "adds"}], "repeat" => 5}
      assert {true, %{"repeats_passed" => 0, "repeats_message" => message}} = call(args, repeating(ctx, [:passed, skipped]))
      assert message =~ "Every test was skipped in repeat 1 of 5"
      assert [_before, %{repeats_passed: 1}, %{repeats_passed: 0, tests: [_adds]}] = recorded()
    end

    test "a failure the runner's own second try got past fails the repeat", ctx do
      session = repeating(ctx, [:passed, {:ok, {@failing, 0}}])
      assert {true, %{"failed_repeat" => 2}} = call(%{"files" => ["test/a_test.exs"], "repeat" => 3}, session)
    end

    test "a repeat that crashes fails, whatever the ones before it passed", ctx do
      session = repeating(ctx, [:passed, {:ok, {"** (EXIT) killed\n", 1}}])

      assert {true, %{"failed_repeat" => 2, "repeats_passed" => 1, "passed" => 0, "failed" => 1, "errors" => [%{"lines" => ["** (EXIT) killed"]}]}} =
               call(%{"files" => ["test/a_test.exs"], "repeat" => 3}, session)

      assert [%{failed_repeat: 2, failed_files: ["test/a_test.exs"], passed: 0, failed: 1}] = recorded()
    end

    test "a repeat that gives no result ends the call, says how far it came, and is a pass nowhere", ctx do
      machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})
      a_file = %{"files" => ["test/a_test.exs"]}
      assert {true, %{"failed" => 1}} = call(a_file, repeating(ctx, [:failed]))
      assert {:refused, _held} = handoff(session(ctx))

      session = repeating(ctx, [:passed, {:timeout, ""}])
      assert {true, %{"repeats_passed" => 1, "repeats_message" => message, "ran" => false} = result} = call(Map.put(a_file, "repeat", 3), session)
      assert message =~ "Repeat 2 of 3 reached no result"
      refute Map.has_key?(result, "failed_repeat")
      assert %{repeat: 3, repeats_passed: 1, passed: 0, files_without_result: ["test/a_test.exs"]} = List.last(recorded())
      assert {:refused, _still_held} = handoff(session)

      # It proved less than was asked: it may run again, once or as often.
      assert {true, %{"failed" => 0}} = call(a_file, session)
      assert handoff(session) == :ok
      assert {true, %{"repeats_passed" => 3}} = call(Map.put(a_file, "repeat", 3), session)
    end

    test "with files and single tests in one call, each is judged by its own repeats", ctx do
      File.write!(Path.join(ctx.workspace, "test/a_test.exs"), ~s(test "adds", do: :ok\n))
      args = %{"files" => ["test/b_test.exs"], "tests" => [%{"file" => "test/a_test.exs", "name" => "adds"}], "repeat" => 3}

      ended = fn broken, result ->
        fn command, _dir, _env, _timeout -> run_result(if(command =~ broken, do: result, else: :passed)) end
      end

      assert {true, %{"failed_repeat" => 1}} = call(args, session(ctx, test_command_runner: ended.("b_test", {:ok, {"** (EXIT) killed\n", 1}})))
      assert [%{files: [_b], failed_repeat: 1}, %{failed_tests: [], repeats_passed: 1} = single] = recorded()
      refute Map.has_key?(single, :failed_repeat)
      assert {true, %{"failed_repeat" => 1}} = call(args, session(ctx, test_command_runner: ended.("a_test", :failed)))
      assert [_b, _a, whole, %{failed_tests: [_adds], failed_repeat: 1}] = recorded()
      assert %{failed_files: [], repeats_passed: 1} = whole
      refute Map.has_key?(whole, :failed_repeat)
    end

    test "all repeats share the time of one call", ctx do
      assert {true, _result} = call(%{"files" => ["test/a_test.exs"], "repeat" => 2}, repeating(ctx, []))
      assert_received {:repeat, first}
      assert_received {:repeat, second}
      assert second <= first and first <= SymphonyElixir.TestRunner.timeout_ms()
    end

    test "a coverage gap is the same in every repeat and stops none; it is still told", ctx do
      covered = @exunit |> Map.put("run", "mix cover.changed {files}") |> Map.put("coverage", true)
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [covered]}]}
      gap = {:ok, {"3 tests, 0 failures\ncover.changed: App 50.00%, uncovered: lib/app.ex:3\n", 1}}
      session = ctx |> repeating([gap, gap]) |> Keyword.put(:manifest, manifest)
      assert {true, %{"repeats_passed" => 2, "errors" => [_gap]}} = call(%{"files" => ["test/a_test.exs"], "repeat" => 2}, session)
      assert [%{repeats_passed: 2, coverage_gap: [_ | _]}] = recorded()
    end

    test "it is a whole number from 2 to 50", ctx do
      for repeat <- [0, 1, 51, "5", 2.5] do
        assert {false, %{"error" => %{"reason" => "invalid_repeat", "message" => message}}} = call(%{"files" => ["test/a_test.exs"], "repeat" => repeat}, repeating(ctx, []))
        assert message == "`repeat` must be a whole number from 2 to 50."
      end

      assert {false, %{"error" => %{"reason" => "invalid_files"}}} = call(%{"files" => ["lib/app.ex"], "repeat" => 2}, repeating(ctx, []))
      assert repeats_run() == 0
      assert %{"minimum" => 2, "maximum" => 50} = RunTests.tool_spec()["inputSchema"]["properties"]["repeat"]
    end
  end

  describe "single tests" do
    @tests_of_a """
    defmodule AppTest do
      test "adds", do: :ok
      test "ends", do: :ok
      test "starts", do: :ok
    end
    """

    setup ctx do
      File.write!(Path.join(ctx.workspace, "test/a_test.exs"), @tests_of_a)
      write!(ctx.workspace, "test/a.sh")
      shell = %{"name" => "script", "test_files" => ["test/*.sh"], "run" => "sh test/a.sh", "tool" => "shell", "source" => "s"}
      toolchain = %Toolchain{host: :linux, tests: [@exunit, @app_exunit, @swift, shell]}
      manifest = %RepoManifest{version: 6, toolchains: [toolchain]}
      %{picks: session(ctx, manifest: manifest)}
    end

    defp named(names, file \\ "test/a_test.exs"), do: %{"tests" => Enum.map(names, &%{"file" => file, "name" => &1})}

    defp failing!(line, name), do: ends!("  1) test #{name} (AppTest)\n     test/a_test.exs:#{line}\n     boom\n\n2 tests, 1 failure (1 excluded)\n", 2)

    test "a test runs alone, is recorded by its name and no file, and a failure's file and name go straight back", ctx do
      failing!(3, "ends")
      assert {true, %{"failed" => 1, "passed" => 1, "skipped" => 0, "ran" => [], "ran_tests" => ran, "failures" => [failure]}} = call(named(["ends", "adds"]), ctx.picks)
      assert_received {:ran, "mix test test/a_test.exs:3:2"}
      assert ran == named(["ends", "adds"])["tests"]
      assert %{"file" => "test/a_test.exs", "name" => "ends"} = failure
      assert [%{tests: ["test/a_test.exs: ends", "test/a_test.exs: adds"], failed_tests: ["test/a_test.exs: ends"]} = payload] = recorded()
      refute Map.has_key?(payload, :files)

      assert {false, %{"error" => %{"reason" => "nothing_changed", "message" => message}}} = call(%{"tests" => [Map.take(failure, ["file", "name"])]}, ctx.picks)
      assert message =~ "test/a_test.exs: ends failed"
      edit!(ctx, "fixed")
      passing!()
      assert {true, %{"failed" => 0}} = call(%{"tests" => [Map.take(failure, ["file", "name"])]}, ctx.picks)
    end

    test "a test that passed alone is no pass of its file", ctx do
      machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})
      failing!(3, "ends")
      assert {true, %{"failed" => 1}} = call(%{"files" => ["test/a_test.exs"]}, ctx.picks)
      # The file failed: how the test does alone is not known yet.
      passing!()
      assert {true, %{"failed" => 0}} = call(named(["ends"]), ctx.picks)
      assert {false, %{"error" => %{"message" => message}}} = end_code_step(ctx.picks)
      assert message =~ "the last {{tool:run_tests}} of test/a_test.exs in this round"

      edit!(ctx, "fixed")
      assert {true, %{"failed" => 0}} = call(%{"files" => ["test/a_test.exs"]}, ctx.picks)
      # It passed with its file in this very state.
      assert {false, %{"error" => %{"message" => message}}} = call(named(["ends"]), ctx.picks)
      assert message =~ "test/a_test.exs: ends passed with its whole file"
      assert {true, _event} = end_code_step(ctx.picks)
    end

    test "a test that failed alone holds the step until it passes, or its file does", ctx do
      machine_event!("step.started", %{step_id: "code", title: "Write the code", mode: "delegated"})
      passing!()
      assert {true, _passed} = call(%{"files" => ["test/a_test.exs"]}, ctx.picks)

      for clear <- [named(["ends"]), %{"files" => ["test/a_test.exs"]}] do
        edit!(ctx, "broken for #{inspect(clear)}")
        failing!(3, "ends")
        assert {true, %{"failed" => 1}} = call(named(["ends"]), ctx.picks)
        assert {false, %{"error" => %{"message" => message}}} = end_code_step(ctx.picks)
        assert message =~ "the last {{tool:run_tests}} of test/a_test.exs: ends in this round did not pass"
        edit!(ctx, "mended for #{inspect(clear)}")
        passing!()
        assert {true, %{"failed" => 0}} = call(clear, ctx.picks)
        assert RunTests.handoff_refusal(Map.new(ctx.picks), %{issue_id: @issue_id, repo_key: @repo_key}) == :ok
      end
    end

    test "with whole files beside them each kind is its own event; failures the results do not name fail every test that ran", ctx do
      passing!()
      args = Map.put(named(["adds", "ends"]), "files", ["test/b_test.exs"])
      assert {true, %{"passed" => 6, "ran" => ["test/b_test.exs"], "recorded" => recorded}} = call(args, ctx.picks)
      assert [file_event, tests_event] = RunStore.list_ticket_events(@issue_id, types: ["tests.ran"])
      assert recorded == "#{file_event.id}, #{tests_event.id}"
      assert %{files: ["test/b_test.exs"], passed: 3} = file_event.payload
      assert %{tests: [_adds, _ends], failed_tests: []} = tests_event.payload

      edit!(ctx, "broken")
      ends!("  1) test other (Other)\n     nowhere\n     boom\n\n2 tests, 1 failure\n", 2)
      assert {true, %{"failures" => [failure]}} = call(named(["adds", "ends"]), ctx.picks)
      refute Map.has_key?(failure, "name")
      assert %{failed_tests: ["test/a_test.exs: adds", "test/a_test.exs: ends"]} = List.last(recorded())
    end

    test "a test that its file's run skipped, or may have, did not pass with it", ctx do
      runs = fn output -> Keyword.put(ctx.picks, :test_command_runner, fn _command, _dir, _env, _timeout -> {:ok, {output, 0}} end) end
      told = "not run: test/a_test.exs:3: ends\n3 tests, 0 failures, 1 excluded\n"

      assert {true, _ran} = call(%{"files" => ["test/a_test.exs"]}, runs.(told))
      assert {false, %{"error" => %{"message" => message}}} = call(named(["adds"]), runs.(told))
      assert message =~ "test/a_test.exs: adds passed with its whole file"
      assert {true, %{"ran_tests" => [%{"name" => "ends"}]}} = call(named(["ends"]), runs.("1 test, 0 failures\n"))

      # A runner that names none of them leaves every test of the file in doubt.
      edit!(ctx, "again")
      assert {true, _ran} = call(%{"files" => ["test/a_test.exs"]}, runs.("3 tests, 0 failures, 1 excluded\n"))
      assert {true, %{"ran_tests" => [%{"name" => "adds"}]}} = call(named(["adds"]), runs.("1 test, 0 failures\n"))

      # Every test skipped is told as that, never as a pass.
      edit!(ctx, "skips")
      assert {true, _ran} = call(%{"files" => ["test/b_test.exs"]}, runs.("2 tests, 0 failures, 2 skipped\n"))
      assert {false, %{"error" => %{"message" => message}}} = call(%{"files" => ["test/b_test.exs"]}, runs.(""))
      assert message =~ "test/b_test.exs ran and every test was skipped"
    end

    test "a runner whose filter may run more than the test it was given says what ran", ctx do
      write!(ctx.workspace, "web/a.test.js")
      File.write!(Path.join(ctx.workspace, "web/a.test.js"), "test('more', f); test('adds more', f); test('ends', f);\n")
      vitest = %{"name" => "web", "test_files" => ["web/*.test.js"], "run" => "npx vitest run {files}", "tool" => "vitest", "source" => "s"}

      junit = fn command, _dir, _env, _timeout ->
        [_flag, report] = Regex.run(~r/--outputFile=(\S+)/, command)
        File.write!(report, ~s(<testsuites><testcase name="more"/><testcase name="adds more"/><testcase name="ends"><skipped/></testcase></testsuites>))
        {:ok, {"", 0}}
      end

      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [vitest]}]}
      session = session(ctx, manifest: manifest, test_command_runner: junit)
      assert {true, %{"passed" => 2, "ran_tests" => [%{"name" => "more"}], "tests_run" => ["more", "adds more"]}} = call(named(["more"], "web/a.test.js"), session)
    end

    # MA-77, MA-129, and MA-80 of a test a helper of another file declares: the names were refused, and the runs ran the
    # whole file.
    test "a Vitest test runs alone by the name its reports give it, a title made as the tests run too", ctx do
      file = "web/rows.test.js"
      write!(ctx.workspace, file)
      File.write!(Path.join(ctx.workspace, file), ~S|describe("rows", () => { it("adds", f); for (const s of all) it(`${s}: kept`, f); memoryTest("holds", f) })|)
      vitest = %{"name" => "web", "test_files" => ["web/*.test.js"], "run" => "npx vitest run {files}", "tool" => "vitest", "source" => "s"}
      test = self()

      runner = fn command, _dir, _env, _timeout ->
        send(test, {:ran, command})
        {:ok, {"", 0}}
      end

      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [vitest]}]}
      run = session(ctx, manifest: manifest, test_command_runner: runner)

      names = [{"rows adds", "adds"}, {"rows calcadas: kept", "calcadas: kept"}, {"rows > calcadas: kept", "calcadas: kept"}, {"rows > holds", "holds"}]

      for {name, title} <- names do
        assert {true, _answer} = call(named([name], file), run)
        assert_received {:ran, command}
        assert command =~ "--testNamePattern=(?:^| )(?:#{title})$", command
        assert List.last(recorded()).tests == ["#{file}: #{title}"]
      end

      assert {false, %{"error" => %{"reason" => "unknown_test"}}} = call(named(["columns adds"], file), run)
      # As the file writes it, the title is every test it makes.
      assert {false, %{"error" => %{"reason" => "no_single_tests", "message" => message}}} = call(named(["${s}: kept"], file), run)
      assert message =~ "name the one you want as the runner prints it"
    end

    test "a Playwright test runs alone by the name its failure gave, and a flaky one is named and fails a repeat", ctx do
      file = "a11y/stories.spec.ts"
      write!(ctx.workspace, file)
      File.write!(Path.join(ctx.workspace, file), PlaywrightRun.source())
      gallery = %{"name" => "gallery", "test_files" => ["a11y/**/*.spec.ts"], "run" => "pnpm exec playwright test {files}", "tool" => "playwright", "source" => "s"}
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [gallery]}]}
      test = self()

      run = fn mended ->
        runner = fn command, dir, env, _timeout ->
          send(test, {:ran, command})
          {:ok, PlaywrightRun.run(command, dir, env, mended)}
        end

        session(ctx, manifest: manifest, test_command_runner: runner)
      end

      assert {true, whole} = call(%{"files" => [file]}, run.([]))
      assert %{"passed" => 18, "failed" => 6, "failures" => [failure | _rest], "flaky" => [%{"name" => "[desktop] › states › now and then"}, _phone]} = whole
      assert %{"file" => ^file, "name" => "[desktop] › button--default in dark renders and passes axe" = name, "location" => "a11y/story.ts:3"} = failure
      assert_received {:ran, "pnpm exec playwright test a11y/stories.spec.ts --reporter=list,json"}
      assert %{failed: 6, failed_files: [^file], failed_tests: [first | _others]} = List.last(recorded())
      assert first == "#{file}: #{name}"

      # Two by the names given back, then one by its title alone, which runs in both projects.
      both = named([name, "[phone] › states › opens"], file)
      assert {true, %{"passed" => 1, "failed" => 1, "failures" => [%{"name" => "[phone] › states › opens"}]}} = call(both, run.(["button--default"]))
      assert %{tests: [_story, opens], failed_tests: [opens]} = List.last(recorded())
      assert {:refused, message} = handoff(run.([]))
      assert message =~ file
      assert {true, %{"failed" => 2}} = call(named(["opens"], file), run.([]))
      assert %{failed_tests: ["a11y/stories.spec.ts: opens"]} = List.last(recorded())

      assert {true, %{"failed_repeat" => 1, "passed" => 1, "flaky" => [_flaky]}} = call(Map.put(named(["[desktop] › states › now and then"], file), "repeat", 2), run.([]))
      assert {false, %{"error" => %{"reason" => "unknown_test"}}} = call(named(["closes"], file), run.([]))
    end

    test "the two kinds share the time of one call, also when the first ran out of it", ctx do
      test = self()

      slow = fn command, _dir, _env, timeout_ms ->
        send(test, {:given, command, timeout_ms})
        if command =~ "b_test", do: Process.sleep(60) && {:timeout, ""}, else: {:ok, {"1 test, 0 failures\n", 0}}
      end

      assert {true, %{"passed" => 1}} = call(Map.put(named(["adds"]), "files", ["test/b_test.exs"]), Keyword.put(ctx.picks, :test_command_runner, slow))
      assert_received {:given, "mix test test/b_test.exs", first}
      assert_received {:given, "mix test test/a_test.exs:2", second}
      assert second <= first - 50
    end

    test "one flaky test is repeated alone; a crash fails it", ctx do
      passes = Keyword.put(ctx.picks, :test_command_runner, fn _command, _dir, _env, _timeout -> {:ok, {"1 test, 0 failures\n", 0}} end)
      assert {true, %{"repeats_passed" => 3, "passed" => 1}} = call(Map.put(named(["ends"]), "repeat", 3), passes)
      {:ok, left} = Agent.start_link(fn -> [{"1 test, 0 failures\n", 0}, {"** (EXIT) killed\n", 1}] end)
      crashing = fn _command, _dir, _env, _timeout -> {:ok, Agent.get_and_update(left, &{hd(&1), tl(&1)})} end
      assert {true, %{"failed_repeat" => 2}} = call(Map.put(named(["ends"]), "repeat", 3), Keyword.put(ctx.picks, :test_command_runner, crashing))
      assert %{repeats_passed: 1, failed_repeat: 2, failed_tests: ["test/a_test.exs: ends"]} = List.last(recorded())
    end

    test "a name the file does not hold, a runner with no names and a test that is none are refused, each saying what to do", ctx do
      refused = fn args ->
        assert {false, %{"error" => %{"reason" => reason, "message" => message}}} = call(args, ctx.picks)
        {reason, message}
      end

      assert {"unknown_test", message} = refused.(named(["add"]))

      assert message ==
               ~s|Symphony lists no test named "add" in test/a_test.exs. It lists: adds; ends; starts. A test another file makes (a shared suite, a macro) is not among them: give the file in `files` to run those.|

      assert {"unknown_test", "Symphony lists no test named \"x\" in test/b_test.exs. It lists none there. " <> _run_whole} = refused.(named(["x"], "test/b_test.exs"))
      assert {"no_single_tests", "test/a.sh has no tests by name: its runner runs the whole file. Give it in `files`."} = refused.(named(["x"], "test/a.sh"))

      File.write!(Path.join(ctx.workspace, "test/b_test.exs"), "defmodule (")
      assert {"no_single_tests", message} = refused.(named(["x"], "test/b_test.exs"))
      assert message =~ "could not read the tests of test/b_test.exs"

      File.write!(Path.join(ctx.workspace, "macos/Tests/AppTests.swift"), "class AppTests: XCTestCase { func testA() {} }\nclass B: Base {}\n")
      swift = %{@swift | "test_files" => ["Tests/Core/*.swift"], "hosts" => ["linux", "macos"]} |> Map.put("dir", ".")
      File.mkdir_p!(Path.join(ctx.workspace, "Tests/Core"))
      File.rename!(Path.join(ctx.workspace, "macos/Tests/AppTests.swift"), Path.join(ctx.workspace, "Tests/Core/AppTests.swift"))
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [swift]}]}
      assert {false, %{"error" => %{"message" => message}}} = call(named(["testA"], "Tests/Core/AppTests.swift"), Keyword.put(ctx.picks, :manifest, manifest))
      assert message =~ "It lists: AppTests/testA. Not listed: any tests B inherits from Base. Give the file in `files` to run those."

      mac_only = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [%{swift | "hosts" => ["macos"]}]}]}
      assert {false, %{"error" => %{"reason" => "no_single_tests", "message" => message}}} = call(named(["AppTests/testA"], "Tests/Core/AppTests.swift"), Keyword.put(ctx.picks, :manifest, mac_only))
      assert message =~ "cannot run alone: its runner does not run on a linux host"
      # Beside a whole file it is refused before that file runs: no result is lost.
      both = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [@exunit, %{swift | "hosts" => ["macos"]}]}]}
      args = Map.put(named(["AppTests/testA"], "Tests/Core/AppTests.swift"), "files", ["test/a_test.exs"])
      assert {false, %{"error" => %{"reason" => "no_single_tests"}}} = call(args, Keyword.put(ctx.picks, :manifest, both))
      refute_received {:ran, _command}

      for bad <- [%{"file" => "test/a_test.exs"}, %{"file" => "", "name" => "x"}], do: assert({"invalid_tests", _message} = refused.(%{"tests" => [bad]}))
      for tests <- ["adds", ["adds"]], do: assert({false, %{"error" => %{"code" => "argument_shape"}}} = call(%{"tests" => tests}, ctx.picks))
    end

    test "a file of many tests names the first hundred", ctx do
      File.write!(Path.join(ctx.workspace, "test/a_test.exs"), Enum.map_join(1..103, "\n", &~s(test "t#{&1}", do: :ok)))
      assert {false, %{"error" => %{"message" => message}}} = call(named(["x"]), ctx.picks)
      assert message =~ "t100, and 3 more ({{tool:list_tests}} gives them all)."
    end
  end

  test "the full suite is out of a call's reach: at most 20 files and tests", ctx do
    files = for n <- 1..19, do: "test/n#{n}_test.exs"
    Enum.each(files, &write!(ctx.workspace, &1))
    tests = for n <- 1..2, do: %{"file" => "test/a_test.exs", "name" => "t#{n}"}
    assert {false, %{"error" => %{"reason" => "too_many_files", "message" => message}}} = call(%{"files" => files, "tests" => tests}, session(ctx))
    assert message == "{{tool:run_tests}} takes at most 20 files and tests a call, and this one names 21. Run the tests of what you changed: CI runs the full suite."
    assert {true, _ran} = call(%{"files" => ["test/a_test.exs" | files]}, session(ctx))
  end

  test "it shows at most 20 failures", ctx do
    blocks = for n <- 1..22, do: "  #{n}) test t#{n} (AppTest)\n     test/a_test.exs:#{n}\n     boom\n"
    Process.put(:test_output, Enum.join(blocks, "\n") <> "\n22 tests, 22 failures\n")

    assert {true, %{"failures" => failures, "more_failures" => "and 2 more"}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx))
    assert length(failures) == 20
  end

  test "a result the record refuses is still returned, with nothing recorded", ctx do
    long = "test/" <> String.duplicate("d", 200) <> "/" <> String.duplicate("e", 200) <> "/" <> String.duplicate("f", 100) <> "_test.exs"
    write!(ctx.workspace, long)

    log = capture_log(fn -> assert {true, %{"failed" => 1, "recorded" => nil}} = call(%{"files" => [long]}, session(ctx)) end)
    assert log =~ "tests.ran could not be recorded"
  end

  test "a file of helpers runs the related tests, and one no test is found for says so", ctx do
    swift = %{@swift | "run" => "swift test {test_names:--filter %}", "hosts" => ["linux"]} |> Map.put("dir", "macos")
    manifest = fn runner -> %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [runner]}]} end
    write!(ctx.workspace, "macos/Tests/Core/Doubles.swift")
    File.write!(Path.join(ctx.workspace, "macos/Tests/Core/Doubles.swift"), "struct FakeClock {}\n")
    runner = fn command, _dir, _env, _timeout -> send(self(), {:ran, command}) && {:ok, {"", 0}} end
    session = &session(ctx, manifest: manifest.(&1), test_command_runner: runner)
    helper = %{"files" => ["macos/Tests/Core/Doubles.swift"]}

    assert {true, %{"ran" => false, "recorded" => nil, "message" => "There was no test to run, so nothing was recorded."}} = call(helper, session.(Map.put(swift, "related", "swift test --related")))
    assert_received {:ran, "swift test --related" <> _flags}
  end

  test "a file this machine does not build is refused as not run on it, and named when others ran", ctx do
    go = %{"name" => "go tests", "test_files" => ["tools/*_test.go"], "run" => "go test ./...", "dir" => "tools", "tool" => "go", "source" => "s"}
    manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [go]}]}
    for path <- ["tools/a_test.go", "tools/a_plan9_test.go"], do: write!(ctx.workspace, path)
    passes = fn _command, _dir, _env, _timeout -> {:ok, {~s({"Action":"pass","Package":"a","Test":"TestA"}\n{"Action":"skip","Package":"a","Test":"TestB"}), 0}} end
    session = session(ctx, manifest: manifest, test_command_runner: passes)

    assert {false, %{"error" => %{"reason" => "not_run_on_this_host", "message" => message}}} = call(%{"files" => ["tools/a_plan9_test.go"]}, session)
    assert message =~ "this host does not build tools/a_plan9_test.go"
    assert {true, %{"passed" => 1, "ran" => ["tools/a_test.go"], "not_run_on_this_host" => ["tools/a_plan9_test.go"]}} = call(%{"files" => ["tools/a_test.go", "tools/a_plan9_test.go"]}, session)

    # One behind a build tag, which may not have run.
    write!(ctx.workspace, "tools/c_test.go")
    write!(ctx.workspace, "tools/int_test.go")
    File.write!(Path.join(ctx.workspace, "tools/int_test.go"), "//go:build integration\n\npackage a\n")
    assert {true, %{"ran" => ["tools/c_test.go"], "not_counted_as_run" => ["tools/int_test.go"]}} = call(%{"files" => ["tools/c_test.go", "tools/int_test.go"]}, session)
  end

  test "the tests a run skipped are on its tests.ran when its runner names them", ctx do
    runner = fn _command, _dir, _env, _timeout -> {:ok, {"not run: test/a_test.exs:3: adds\n2 tests, 0 failures, 1 skipped\n", 0}} end
    assert {true, %{"passed" => 1, "skipped" => 1}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, test_command_runner: runner))
    not_run = [%{file: "test/a_test.exs", line: 3, name: "adds"}]
    assert [%{payload: %{tests_not_run: ^not_run}}] = RunStore.list_ticket_events(@issue_id, types: ["tests.ran"])
  end

  test "it refuses a Playwright test this run left to CI with the same words as the test steps' note, and runs the others", ctx do
    e2e = %{"name" => "e2e", "tool" => "exit_status", "run" => "npx playwright test", "test_files" => ["e2e/**/*.spec.ts"]}
    manifest = %{@manifest | toolchains: [%Toolchain{host: :linux, tests: [@exunit, e2e]}]}
    write!(ctx.workspace, "e2e/home.spec.ts")
    why = "the repository's root package installs Playwright 1.65.0, and the only browser here is for Playwright 1.66.1, so the Playwright tests of the test entry \"e2e\" are left to CI."
    # The run's check as it kept it: the workspace installs nothing new since, so it stands.
    kept = %{left_to_ci: [{e2e, why}], versions: %{}, asked: {%{}, manifest, ctx.workspace, []}}
    :persistent_term.put(SymphonyElixir.Runner.PlaywrightBrowser, kept)
    on_exit(fn -> :persistent_term.erase(SymphonyElixir.Runner.PlaywrightBrowser) end)

    assert {false, %{"error" => %{"reason" => "left_to_ci", "message" => message}}} = call(%{"files" => ["test/a_test.exs", "e2e/home.spec.ts"]}, session(ctx, manifest: manifest))
    assert message == ~s("e2e/home.spec.ts" is not run here: ) <> why
    assert RunStore.list_ticket_events(@issue_id, types: ["tests.ran"]) == []
    {_passed, result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, manifest: manifest))
    refute Map.has_key?(result, "error")
    assert_received {:ran, "mix test test/a_test.exs"}
  end

  @added_runner """
  version: 6
  status: mapped
  facts_hash: abcdef12
  products:
    - name: web
      kind: frontend
      platform: web
      path: apps/web
      source: src
  toolchain:
    host: linux
    runtimes: {node: "22"}
    install:
      - run: pnpm install --frozen-lockfile
        source: src
    tests:
      - name: exunit
        tool: exunit
        run: mix test --changed-by-the-run {files}
        test_files: ["test/**/*_test.exs"]
        source: src
      - name: gallery
        tool: playwright
        run: pnpm exec playwright test {files}
        test_files: ["gallery/**/*.spec.ts"]
        secrets: [GALLERY_TOKEN]
        source: src
  """

  describe "a test file named by its path from its product's folder" do
    setup ctx do
      apps = %{"name" => "apps", "test_files" => ["apps/**/*_test.exs"], "run" => "mix test {files}", "tool" => "exunit", "source" => "s"}

      parts = [
        %Part{id: "api", kind: :service, paths: ["apps/api"]},
        %Part{id: "site", kind: :client, paths: ["apps/site", "site.config.js"]},
        %Part{id: "queue", kind: :queue}
      ]

      paths = ~w(apps/site/src/map_test.exs apps/api/src/both_test.exs apps/site/src/both_test.exs packages/ui/src/button_test.exs)
      for path <- paths, do: write!(ctx.workspace, path)
      File.write!(Path.join(ctx.workspace, "apps/site/src/map_test.exs"), "test \"adds\", do: :ok\n")
      ends!("1 test, 0 failures\n", 0)
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [@exunit, apps]}], parts: parts}
      %{session: session(ctx, manifest: manifest)}
    end

    test "is that file, once, in the command, the answer and the record", ctx do
      file = "apps/site/src/map_test.exs"
      assert {true, %{"ran" => [^file]}} = call(%{"files" => ["src/map_test.exs", file]}, ctx.session)
      assert_received {:ran, "mix test apps/site/src/map_test.exs"}
      assert [%{files: [^file]}] = recorded()

      # Named either way it is one file, which ran already.
      assert {false, %{"error" => %{"reason" => "nothing_changed"}}} = call(%{"files" => ["src/map_test.exs"]}, ctx.session)

      edit!(ctx, "changed")
      assert {true, _result} = call(%{"tests" => [%{"file" => "src/map_test.exs", "name" => "adds"}]}, ctx.session)
      assert %{tests: ["apps/site/src/map_test.exs: adds"]} = List.last(recorded())
    end

    test "is refused with every file it may be when two products have one, and as before when none has", ctx do
      not_a_file = fn path -> ~s("#{path}" is not a file in the workspace: name each test file by its path relative to the workspace, with no `..`, folder, glob or `file:line`.) end

      refused = fn path ->
        assert {false, %{"error" => %{"reason" => "invalid_files", "message" => message}}} = call(%{"files" => [path]}, ctx.session)
        message
      end

      assert refused.("src/both_test.exs") == not_a_file.("src/both_test.exs") <> " It may be any of these: apps/api/src/both_test.exs, apps/site/src/both_test.exs."

      for path <- ["src/button_test.exs", "src", "src/*_test.exs", "src/map_test.exs:1", "../site/src/map_test.exs", "/src/map_test.exs"],
          do: assert(refused.(path) == not_a_file.(path))

      refute_received {:ran, _command}
    end

    test "is the workspace's own file when there is one", ctx do
      write!(ctx.workspace, "apps/site/test/a_test.exs")
      assert {true, %{"ran" => ["test/a_test.exs"]}} = call(%{"files" => ["test/a_test.exs"]}, ctx.session)
      assert_received {:ran, "mix test test/a_test.exs"}
    end
  end

  test "a runner the change adds to the workspace's manifest runs its files in the run that adds it", ctx do
    write!(ctx.workspace, "gallery/states.spec.ts")
    parent = self()

    runner = fn command, _dir, env, _timeout_ms ->
      send(parent, {:ran, command, env})
      {:ok, {"1 passed\n", 0}}
    end

    session = session(ctx, test_command_runner: runner, secrets: fn name -> {:ok, "secret-of-" <> name} end)
    # The run started with a manifest that has no runner for the file.
    assert {false, %{"error" => %{"reason" => "invalid_files"}}} = call(%{"files" => ["gallery/states.spec.ts"]}, session)

    File.mkdir_p!(Path.join(ctx.workspace, ".symphony"))
    File.write!(Path.join(ctx.workspace, ".symphony/manifest.yml"), @added_runner)
    assert {true, _result} = call(%{"files" => ["gallery/states.spec.ts"]}, session)
    assert_received {:ran, command, env}
    assert command =~ "pnpm exec playwright test gallery/states.spec.ts"
    # It names no secret of its own.
    refute Enum.any?(env, fn {_name, value} -> value == "secret-of-GALLERY_TOKEN" end)

    # A runner the run started with is run as it started, whatever the workspace's manifest says of it now.
    assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session)
    assert_received {:ran, command, _env}
    refute command =~ "--changed-by-the-run"

    # A manifest that does not parse adds none.
    File.write!(Path.join(ctx.workspace, ".symphony/manifest.yml"), "version: [")
    assert {false, %{"error" => %{"reason" => "invalid_files"}}} = call(%{"files" => ["gallery/states.spec.ts"]}, session)
  end

  describe "a call that gives the runner of a new kind of test file" do
    @spec_file "gallery/states.spec.ts"
    @gallery %{"name" => "gallery", "test_files" => ["gallery/**/*.spec.ts"], "run" => "pnpm exec playwright test {files}", "tool" => "playwright", "secrets" => ["GALLERY_TOKEN"], "source" => "src"}
    @new_kind %{"files" => [@spec_file], "runner" => @gallery}
    @without_gallery @added_runner |> String.split("    - name: gallery\n") |> hd()

    setup ctx do
      write!(ctx.workspace, @spec_file)
      write!(ctx.workspace, ".symphony/manifest.yml")
      File.write!(manifest_file(ctx), @without_gallery)
      :ok
    end

    defp manifest_file(ctx), do: Path.join(ctx.workspace, ".symphony/manifest.yml")

    test "runs the file, passed or failed, and writes the runner to the workspace's manifest for later calls", ctx do
      for status <- [0, 1] do
        File.write!(manifest_file(ctx), @without_gallery)
        :ok = RunStore.clear()
        :ok = put_ticket_record(@issue_id, @repo_key)
        ends!("1 test", status)

        assert {true, %{"passed" => passed, "ran" => [@spec_file], "manifest" => written}} =
                 call(@new_kind, session(ctx))

        assert passed == 1 - status
        assert_received {:ran, "pnpm exec playwright test gallery/states.spec.ts --reporter=list,json"}
        assert [%{files: [@spec_file]}] = recorded()
        assert %{"written" => true, "path" => ".symphony/manifest.yml", "entry" => "- name: gallery\n" <> _fields, "message" => message} = written
        assert message =~ "is part of this ticket's change: commit it with the change and name it in the pull request."
        assert File.read!(manifest_file(ctx)) == @without_gallery <> (written["entry"] |> String.split("\n") |> Enum.map_join(&"    #{&1}\n"))
      end

      # The next call has the runner, and needs none.
      assert {true, result} = call(%{"files" => [@spec_file]}, session(ctx))
      refute Map.has_key?(result, "manifest")
      assert {false, %{"error" => %{"reason" => "runner_not_needed", "message" => message}}} = call(@new_kind, session(ctx))
      assert message =~ "gallery/states.spec.ts is run by gallery (`pnpm exec playwright test {files}`)"
      assert message =~ "{{tool:manifest_write_entry}}"
    end

    test "writes nothing when the runner gave no test result, and says so", ctx do
      results = [{:ok, {"sh: pnpm: not found", 127}}, {:timeout, "starting"}, {:error, :enoent}]

      for result <- results do
        runner = fn _command, _dir, _env, _timeout_ms -> result end

        assert {true, %{"ran" => false, "errors" => [_why], "manifest" => %{"written" => false, "message" => message}}} =
                 call(@new_kind, session(ctx, test_command_runner: runner))

        assert message =~ "gave no test result (see `errors`), so nothing was written to .symphony/manifest.yml"
        assert File.read!(manifest_file(ctx)) == @without_gallery
      end

      # Nor when a step before the tests failed, which counts as a failed test and is none of the runner's.
      ends!("no seed", 1)
      seeded = Map.put(@gallery, "before", [%{"run" => "pnpm seed", "source" => "src"}])
      assert {true, %{"failed" => 1, "manifest" => %{"written" => false}}} = call(%{"files" => [@spec_file], "runner" => seeded}, session(ctx))
      assert_received {:ran, "pnpm seed"}
    end

    test "writes a runner whose command broke after tests passed, and one whose earlier repeat passed", ctx do
      write!(ctx.workspace, "more/a_test.exs")
      more = %{"name" => "more", "test_files" => ["more/*_test.exs"], "run" => "mix test {files}", "tool" => "exunit", "source" => "src"}
      File.write!(Path.join(ctx.workspace, "more/a_test.exs"), "defmodule ATest do\n  test \"a\", do: :ok\nend\n")
      ends!("2 tests, 0 failures\n", 1)
      assert {true, %{"passed" => 2, "failed" => 1, "manifest" => %{"written" => true}}} = call(%{"files" => ["more/a_test.exs"], "runner" => more}, session(ctx))

      calls = :counters.new(1, [])

      second_times_out = fn _command, _dir, _env, _timeout_ms ->
        :counters.add(calls, 1, 1)
        if :counters.get(calls, 1) == 1, do: {:ok, {"ok", 0}}, else: {:timeout, ""}
      end

      assert {true, %{"repeats_passed" => 1, "manifest" => %{"written" => true}}} =
               call(%{"files" => [@spec_file], "runner" => @gallery, "repeat" => 3}, session(ctx, test_command_runner: second_times_out))
    end

    test "says why when the file changed under it and the runner cannot be written any more", ctx do
      runner = fn _command, _dir, _env, _timeout_ms ->
        File.rm!(manifest_file(ctx))
        {:ok, {"ok", 0}}
      end

      assert {true, %{"passed" => 1, "manifest" => %{"written" => false, "message" => message}}} =
               call(@new_kind, session(ctx, test_command_runner: runner))

      assert message =~ "no such file or directory"
    end

    test "refuses a runner the manifest would refuse, one of a taken name and one that does not take the file, and runs nothing", ctx do
      refused = fn runner, files ->
        assert {false, %{"error" => error}} = call(%{"files" => files, "runner" => runner}, session(ctx))
        error
      end

      assert %{"reason" => "not_accepted", "errors" => [_ | _] = errors} = refused.(Map.put(@gallery, "command", "x"), [@spec_file])
      assert Enum.all?(errors, &(&1["at"] =~ "#/toolchain/tests/1"))
      assert %{"reason" => "invalid_runner", "message" => message} = refused.(%{@gallery | "name" => "exunit"}, [@spec_file])
      assert message =~ "has a test runner named exunit already"
      assert %{"reason" => "invalid_runner", "message" => message} = refused.(%{@gallery | "test_files" => ["other/**"]}, [@spec_file])
      assert message =~ ~s|`test_files` (other/**) do not match "gallery/states.spec.ts"|
      assert %{"reason" => "invalid_runner"} = refused.(Map.delete(@gallery, "name"), [@spec_file])
      assert %{"code" => "argument_shape", "message" => "`runner` must be an object" <> _wanted} = refused.("playwright", [@spec_file])

      # An end-to-end suite's file stays the suite's.
      suite = %Scenario{id: "gallery", covers: ["app"], tool: "playwright", run: "pnpm e2e", test_files: ["gallery/**"]}
      with_suite = session(ctx, manifest: %{@manifest | scenarios: [suite]})
      assert {false, %{"error" => %{"message" => message}}} = call(@new_kind, with_suite)
      assert message =~ "is a file of an end-to-end suite"
      refute_received {:ran, _command}
      assert File.read!(manifest_file(ctx)) == @without_gallery
    end
  end

  test "it refuses what it cannot run, naming why", ctx do
    refused = fn args, opts ->
      assert {false, %{"error" => %{"reason" => reason, "message" => message}}} = call(args, opts)
      {reason, message}
    end

    assert {"invalid_files", _message} = refused.(%{"files" => []}, session(ctx))
    assert {:error, {:run_tests, %{"reason" => "invalid_files"}}} = RunTests.run(%{}, %{})
    assert {"invalid_files", "1 is not a file path."} = refused.(%{"files" => [1]}, session(ctx))
    assert {"invalid_files", message} = refused.(%{"files" => ["../a_test.exs"]}, session(ctx))
    assert message =~ "is not a file in the workspace"
    assert {"invalid_files", _message} = refused.(%{"files" => ["test"]}, session(ctx))
    assert {"invalid_files", _message} = refused.(%{"files" => ["test/a_test.exs:4"]}, session(ctx))
    assert {"invalid_files", message} = refused.(%{"files" => ["lib/app.ex"]}, session(ctx))
    assert message =~ ~s("lib/app.ex" is not a test file of any test runner in the repository's manifest.)
    assert message =~ "a `toolchain.tests` entry whose `test_files` globs match the file"

    assert message =~
             "The runners: exunit takes test/**/*_test.exs; app tests takes app/test/**/*_test.exs, dir app; swift tests takes macos/Tests/**/*.swift, hosts macos."

    assert message =~ "Call {{tool:run_tests}} again with the same files and `runner`, how to run them"
    assert message =~ "by hand or with {{tool:manifest_write_entry}}, under a name no runner has: the next call of this tool reads it and runs the file."

    assert message =~ "Call {{tool:manifest_check}}"

    no_runners = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux}]}
    assert {"invalid_files", message} = refused.(%{"files" => ["test/a_test.exs"]}, session(ctx, manifest: no_runners))
    assert message =~ "The runners: none (`toolchain.tests` is empty)."

    # A file of an end-to-end suite is the suite's to run, never a runner's.
    suite = %Scenario{id: "app-home", covers: ["app"], tool: "xcuitest", run: "xcodebuild test", dir: "app", test_files: ["app/UITests/**"]}
    File.mkdir_p!(Path.join(ctx.workspace, "app/UITests"))
    File.write!(Path.join(ctx.workspace, "app/UITests/HomeTests.swift"), "final class HomeTests {}\n")
    assert {"invalid_files", message} = refused.(%{"files" => ["app/UITests/HomeTests.swift"]}, session(ctx, manifest: %{@manifest | scenarios: [suite]}))
    assert message =~ ~s("app/UITests/HomeTests.swift" is a file of an end-to-end suite)
    assert message =~ "run_e2e_tests"

    assert {"no_test_runner", message} = refused.(%{"files" => ["macos/Tests/AppTests.swift"]}, session(ctx))
    assert message =~ "No test runner of the repository's manifest runs macos/Tests/AppTests.swift on this host."
    assert message =~ "runs on a linux host (`hosts`)"
    assert message =~ "swift tests takes macos/Tests/**/*.swift, hosts macos"
    assert {"no_manifest", message} = refused.(%{"files" => ["test/a_test.exs"]}, session(ctx, manifest: nil))
    assert message =~ "Call {{tool:manifest_check}}"

    assert {"unsupported_for_ssh_worker", _message} = refused.(%{"files" => ["test/a_test.exs"]}, session(ctx, command_security: %{worker_host: "w1"}))
    assert {"no_workspace", _message} = refused.(%{"files" => ["test/a_test.exs"]}, session(ctx, workspace: nil))

    capture_log(fn ->
      assert {"no_repo", _message} = refused.(%{"files" => ["test/a_test.exs"]}, session(ctx, issue: %Issue{id: "no-record"}))
    end)

    assert {false, %{"error" => %{"code" => "tool_scope_rejected"}}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, tool_scope: :read_only))
  end

  describe "in a remote run's runner" do
    setup ctx do
      buffer = :"run_tests_buffer_#{System.unique_integer([:positive])}"
      start_supervised!({ReportBuffer, directory: ctx.workspace <> "-buffer", name: buffer}, id: buffer)
      on_exit(fn -> File.rm_rf(ctx.workspace <> "-buffer") end)
      test_pid = self()

      runner = fn command, _dir, env, _timeout_ms ->
        send(test_pid, {:ran, command, env})
        {:ok, {"3 tests, 0 failures\n", 0}}
      end

      # The runner's ticket has no record in Symphony's stores: it is the spec's.
      remote = [issue: %Issue{id: "issue-remote", identifier: "SY-9"}, report_buffer: buffer, repo_key: "remote-repo", test_command_runner: runner]
      %{buffer: buffer, remote: remote}
    end

    test "it records tests.ran as a report of the run, and counts its round from the run's own reports", ctx do
      assert {true, %{"recorded" => "runner:run-1:1"}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, ctx.remote))
      assert [%{"type" => "tests.ran", "payload" => %{"passed" => 3, "files" => ["test/a_test.exs"]}}] = ReportBuffer.journal(ctx.buffer)
      assert RunStore.list_ticket_events("issue-remote", types: ["tests.ran"]) == []

      assert {false, %{"error" => %{"reason" => "nothing_changed"}}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, ctx.remote))
      # A service the run started may change a result no file says.
      ReportBuffer.append("service.started", %{service: "redis", image: "redis:8", by: "agent"}, nil, server: ctx.buffer)
      assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, ctx.remote))
      assert {false, _unchanged} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, ctx.remote))

      ReportBuffer.append("step.started", %{step_id: "code", title: "Code", mode: "delegated"}, nil, server: ctx.buffer)
      assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, ctx.remote))
    end

    test "a failure's whole output is in the runner's own folder, which the agent reads", ctx do
      runner = fn _command, _dir, _env, _timeout_ms -> {:ok, {"boom\n3 tests, 1 failure\n", 2}} end
      remote = Keyword.put(ctx.remote, :test_command_runner, runner)
      assert {true, %{"whole_output" => "The whole output is in " <> named}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, remote))
      path = String.trim_trailing(named, ".")
      assert Path.dirname(path) == ReportBuffer.directory(ctx.buffer)
      assert File.read!(path) =~ "boom\n3 tests, 1 failure\n"
    end

    test "a service its runner needed, started by the call itself, is part of the state it ran in: the same call again is refused", ctx do
      start_services = fn %{"name" => _runner}, ["test/a_test.exs"], timeout_ms when timeout_ms > 0 ->
        ReportBuffer.append("service.started", %{service: "postgres", image: "postgres:16", by: "manifest"}, nil, server: ctx.buffer)
        {:ok, %{"DATABASE_URL" => "postgres://postgres"}}
      end

      opts = [start_test_services: start_services] ++ ctx.remote
      assert {true, %{"passed" => 3}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, opts))
      assert_received {:ran, "mix test test/a_test.exs" <> _flags, %{"DATABASE_URL" => "postgres://postgres"}}
      assert {false, %{"error" => %{"reason" => "nothing_changed"}}} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, opts))
    end

    test "the code step's end is held on the run's own reports, a coverage gap included", ctx do
      gap = %{passed: 3, failed: 0, files: ["test/a_test.exs"], failed_files: [], coverage_gap: ["cover.changed: App 50.00%, uncovered: lib/app.ex:2"]}
      ReportBuffer.append("tests.ran", gap, nil, server: ctx.buffer)
      assert {:refused, message} = RunTests.handoff_refusal(%{report_buffer: ctx.buffer}, nil)
      assert message =~ "cover.changed: App 50.00%"

      ReportBuffer.append("tests.ran", %{gap | coverage_gap: []}, nil, server: ctx.buffer)
      assert :ok = RunTests.handoff_refusal(%{report_buffer: ctx.buffer}, nil)
    end

    test "the secrets its runner names are read with the session's reader", ctx do
      with_secret = Map.put(@exunit, "secrets", ["API_KEY"])
      manifest = %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, tests: [with_secret]}]}
      secrets = fn name -> if name == "API_KEY", do: "api-value" end

      assert {true, _result} = call(%{"files" => ["test/a_test.exs"]}, session(ctx, ctx.remote ++ [manifest: manifest, secrets: secrets]))
      assert_received {:ran, "mix test test/a_test.exs" <> _flags, %{"API_KEY" => "api-value"}}

      assert {true, %{"errors" => [%{"reason" => "the secret API_KEY the manifest names has no value in this run"}]}} =
               call(%{"files" => ["test/b_test.exs"]}, session(ctx, ctx.remote ++ [manifest: manifest, secrets: fn _name -> nil end]))
    end
  end
end
