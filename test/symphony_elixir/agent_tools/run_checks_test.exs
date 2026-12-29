defmodule SymphonyElixir.AgentTools.RunChecksTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.{CodeStep, RunChecks}
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.Runner.ReportBuffer

  @repo_key "default"
  @issue_id "issue-run-checks"

  # What the changed-files listing says: two changed files, one new, one deleted.
  @listing "M\tlib/app.ex\nM\tREADME.md\nA\tlib/new.ex\nD\tlib/gone.ex\n"

  # Symphony's own checks, as its manifest names them; the slow Swift build is left out of the tool.
  @manifest %RepoManifest{
    version: 6,
    toolchains: [
      %Toolchain{
        host: :linux,
        format: [%{"name" => "mix format", "check" => "mix format --check-formatted", "fix" => "mix format", "files" => ["**/*.ex"], "cost" => "fast", "tool" => "mix-format", "source" => "s"}],
        lint: [%{"name" => "credo", "check" => "mix credo --strict {files}", "files" => ["lib/**/*.ex"], "cost" => "fast", "tool" => "credo", "source" => "s"}],
        types: [
          %{"name" => "compile", "check" => "mix compile --warnings-as-errors", "files" => ["lib/**/*.ex"], "cost" => "fast", "tool" => "mix-compile", "source" => "s"},
          %{"name" => "swift build", "check" => "swift build", "files" => ["**/*.ex"], "cost" => "slow", "tool" => "swift", "source" => "s"}
        ]
      }
    ]
  }

  setup do
    :ok = RunStore.clear()
    :ok = put_ticket_record(@issue_id, @repo_key)

    workspace = Path.join(System.tmp_dir!(), "run-checks-#{System.unique_integer([:positive])}")
    for {path, text} <- [{"lib/app.ex", "defmodule  App do\nend\n"}, {"lib/new.ex", ""}, {"README.md", ""}], do: write!(workspace, path, text)
    on_exit(fn -> File.rm_rf(workspace) end)

    test_pid = self()

    # The listing, then each tool: `mix format` rewrites `lib/app.ex`, credo answers from the test.
    runner = fn command, dir, _env, _timeout_ms ->
      cond do
        command =~ "merge-base" ->
          {:ok, {Process.get(:listing, @listing), 0}}

        command =~ "git status --porcelain" ->
          {:ok, {"", 0}}

        command =~ "mix format" ->
          send(test_pid, {:ran, command})
          File.write!(Path.join(dir, "lib/app.ex"), "defmodule App do\nend\n")
          Process.get(:format, {:ok, {"", 0}})

        true ->
          send(test_pid, {:ran, command})
          if command =~ "credo", do: Process.get(:credo, {:ok, {"", 0}}), else: {:ok, {"", 0}}
      end
    end

    %{workspace: workspace, runner: runner}
  end

  defp write!(workspace, path, text) do
    File.mkdir_p!(Path.dirname(Path.join(workspace, path)))
    File.write!(Path.join(workspace, path), text)
  end

  defp session(ctx, extra \\ []) do
    [issue: %Issue{id: @issue_id, identifier: "TP-1"}, workspace: ctx.workspace, run_id: "run-1", run_kind: "implementation", host: :linux, checks_command_runner: ctx.runner, manifest: @manifest]
    |> Keyword.merge(extra)
  end

  # A slow check a call leaves out, as its box says it.
  @left_out ["swift build: a slow check: it runs after your code step, or now with `slow: true`"]

  defp call(opts, args \\ %{}) do
    response = DynamicTool.execute("run_checks", args, opts)
    {response["success"], Jason.decode!(response["output"])}
  end

  defp ran(commands \\ []) do
    receive do
      {:ran, command} -> ran([command | commands])
    after
      0 -> Enum.reverse(commands)
    end
  end

  test "a coding run has the tool, whose one argument is `slow`; the reviewer and QA do not" do
    assert "run_checks" in Enum.map(DynamicTool.tool_specs(), & &1["name"])
    refute "run_checks" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])
    refute "run_checks" in Enum.map(DynamicTool.tool_specs(:qa), & &1["name"])

    spec = RunChecks.tool_spec()
    assert %{"slow" => %{"type" => "boolean"}} = spec["inputSchema"]["properties"]
    assert map_size(spec["inputSchema"]["properties"]) == 1

    assert spec["description"] ==
             "Format the files this run changed and run the repo's fast static checks on them. " <>
               "Returns the files it formatted (commit them) and the findings only, never the full output."
  end

  test "it formats the changed files that still exist, runs the checks, and records checks.ran with the counts", ctx do
    Process.put(:credo, {:ok, {"[R] ↗ lib/new.ex:1:11 Modules should have a @moduledoc tag.\n", 8}})

    assert {true, result} = call(session(ctx))

    assert ran() == ["mix format", "mix credo --strict lib/app.ex lib/new.ex --format oneline", "mix compile --warnings-as-errors"]

    assert %{"formatted" => ["lib/app.ex"], "formatted_note" => "{{tool:run_checks}} rewrote these files: commit them.", "recorded" => event_id} = result

    assert result["checks"] == [
             %{"box" => "format", "ran" => ["mix format"], "result" => "ok"},
             %{"box" => "lint", "ran" => ["credo"], "result" => "findings", "findings" => ["credo: lib/new.ex:1: Modules should have a @moduledoc tag."]},
             %{"box" => "types", "ran" => ["compile"], "result" => "ok", "not_run" => @left_out}
           ]

    refute Map.has_key?(result, "more_findings")
    refute Map.has_key?(result, "undeclared_runtimes")

    assert [event] = RunStore.list_ticket_events(@issue_id, types: ["checks.ran"])
    assert %{id: ^event_id, run_id: "run-1", actor: %{kind: :agent}, payload: %{findings: 1, formatted: 1}} = event
  end

  test "it returns at most 30 findings over all the checks; a check the host lacks or that timed out did not run", ctx do
    issues = Enum.map_join(1..33, "\n", &"[R] ↗ lib/new.ex:#{&1}:1 Issue #{&1}.")
    Process.put(:credo, {:ok, {issues, 8}})
    File.write!(Path.join(ctx.workspace, "lib/app.ex"), "defmodule App do\nend\n")

    assert {true, %{"formatted" => [], "checks" => [_format, %{"findings" => findings}, _types], "more_findings" => "and 3 more"} = result} = call(session(ctx))
    assert length(findings) == 30
    refute Map.has_key?(result, "formatted_note")
    assert [%{payload: %{findings: 33, formatted: 0}}] = RunStore.list_ticket_events(@issue_id, types: ["checks.ran"])

    Process.put(:credo, {:ok, {"sh: mix: command not found\n", 127}})
    assert {true, %{"checks" => [_format, credo, _types]}} = call(session(ctx))
    assert credo == %{"box" => "lint", "ran" => [], "result" => "not_run", "not_run" => ["credo: not installed on this host (exit status 127)"]}

    Process.put(:credo, {:timeout, ""})
    assert {true, %{"checks" => [_format, %{"result" => "not_run", "not_run" => ["credo: stopped: no result within " <> _seconds]}, _types]}} = call(session(ctx))
  end

  test "findings a tool counted and did not print are among the ones it says are more", ctx do
    diagnostic = %{"category" => "lint/a", "message" => "Bad.", "location" => %{"path" => "lib/new.ex"}}
    report = Jason.encode!(%{"summary" => %{"diagnosticsNotPrinted" => 4}, "diagnostics" => [diagnostic]})
    Process.put(:credo, {:ok, {report, 1}})
    manifest = put_in(@manifest, [Access.key!(:toolchains), Access.at(0), Access.key!(:lint), Access.at(0), "tool"], "biome")

    assert {true, %{"checks" => [_format, lint, _types], "more_findings" => "and 4 more"}} = call(session(ctx, manifest: manifest))
    assert %{"result" => "findings", "findings" => ["credo: lib/new.ex: lint/a: Bad."]} = lint
    assert [%{payload: %{findings: 5}}] = RunStore.list_ticket_events(@issue_id, types: ["checks.ran"])
  end

  test "it runs as often as the agent asks, each call formatting and checking, and recorded", ctx do
    for _call <- 1..4 do
      write!(ctx.workspace, "lib/app.ex", "defmodule  App do\nend\n")
      assert {true, %{"formatted" => ["lib/app.ex"], "recorded" => <<_id::binary>>}} = call(session(ctx))
    end

    assert length(CodeStep.recorded_this_round(@issue_id, "run-1", "checks.ran")) == 4
  end

  test "a run that has a runtime its manifest does not declare is asked to declare it", ctx do
    assert {true, result} = call(session(ctx, runtime_notes: fn -> %{"undeclared_runtimes" => ["python 3.12"], "undeclared_runtimes_message" => "This run has python 3.12"} end))
    assert %{"undeclared_runtimes" => ["python 3.12"], "undeclared_runtimes_message" => "This run has python 3.12" <> _rest} = result
  end

  test "a finding with no line names its file alone; one that names none has what the command printed", ctx do
    Process.put(:credo, {:ok, {"** (Mix) The task \"credo\" could not be found\n", 1}})
    assert {true, %{"checks" => [_format, %{"findings" => [unread]}, _types]}} = call(session(ctx))
    assert unread == "credo: ended with status 1, and Symphony could not read a finding in what it printed:\n    ** (Mix) The task \"credo\" could not be found"

    Process.put(:credo, {:ok, {"", 2}})
    assert {true, %{"checks" => [_format, %{"result" => "findings", "findings" => ["credo: `credo` ended with status 2 and printed nothing"]}, _types]}} = call(session(ctx))
    Process.delete(:credo)

    Process.put(:format, {:ok, {"** (Mix) mix format failed due to --check-formatted.\nThe following files are not formatted:\n\nlib/new.ex\n", 1}})

    assert {true, %{"checks" => [%{"box" => "format", "result" => "findings", "findings" => ["mix format: lib/new.ex: not formatted"]}, _lint, _types]}} = call(session(ctx))
  end

  test "a change with nothing to format or check runs nothing and counts for nothing; a box with nothing for the files is empty", ctx do
    Process.put(:listing, "M\tREADME.md\nD\tlib/gone.ex\n")

    assert {true, %{"formatted" => [], "checks" => [], "message" => message} = result} = call(session(ctx))
    assert message =~ "nothing ran"
    assert message =~ "`toolchain.format`, `toolchain.lint` and `toolchain.types` entries with `cost: fast`"
    assert message =~ "Call {{tool:manifest_check}}"

    assert result["looked_for"] == %{
             "changed_files" => ["README.md"],
             "more_changed_files" => 0,
             "fast_entries" => [
               %{"box" => "format", "name" => "mix format", "files" => ["**/*.ex"]},
               %{"box" => "lint", "name" => "credo", "files" => ["lib/**/*.ex"]},
               %{"box" => "types", "name" => "compile", "files" => ["lib/**/*.ex"]}
             ]
           }

    refute Map.has_key?(result, "recorded")
    assert ran() == []

    Process.put(:listing, "M\ttest/a.ex\n")
    assert {true, %{"checks" => [%{"box" => "format", "result" => "ok"}, %{"box" => "lint", "result" => "empty"}, types]}} = call(session(ctx))
    assert types == %{"box" => "types", "ran" => [], "result" => "not_run", "not_run" => @left_out}
    assert ran() == ["mix format"]
    :ok = RunStore.clear()
    :ok = put_ticket_record(@issue_id, @repo_key)
    Process.put(:listing, "M\tREADME.md\n")
    assert {true, %{"checks" => [], "message" => _nothing} = result} = call(session(ctx))
    refute Map.has_key?(result, "recorded")
    assert ran() == []
    assert RunStore.list_ticket_events(@issue_id, types: ["checks.ran"]) == []
  end

  test "with `slow` it runs the slow checks too, and leaves none out", ctx do
    assert {true, %{"checks" => [_format, _lint, types]}} = call(session(ctx), %{"slow" => true})
    assert types == %{"box" => "types", "ran" => ["compile", "swift build"], "result" => "ok"}
    assert List.last(ran()) =~ "swift build"
  end

  test "a change only a slow check applies to runs nothing and names it", ctx do
    [toolchain] = @manifest.toolchains
    manifest = %{@manifest | toolchains: [%{toolchain | format: [], lint: [], types: Enum.filter(toolchain.types, &(&1["cost"] == "slow"))}]}

    assert {true, %{"checks" => checks, "message" => message} = result} = call(session(ctx, manifest: manifest))
    assert checks == [%{"box" => "types", "ran" => [], "result" => "not_run", "not_run" => @left_out}]
    assert message =~ "nothing ran"
    refute Map.has_key?(result, "recorded")
    assert ran() == []
  end

  test "with no runner given it reads the changed files from the workspace itself", ctx do
    capture_log(fn -> assert {true, %{"checks" => [], "message" => _nothing}} = call(session(ctx, checks_command_runner: nil)) end)
  end

  test "a result the record refuses is still returned, with nothing recorded", ctx do
    log = capture_log(fn -> assert {true, %{"formatted" => ["lib/app.ex"], "recorded" => nil}} = call(session(ctx, run_kind: "nonsense")) end)
    assert log =~ "checks.ran could not be recorded"
  end

  test "it refuses a session it cannot run in, naming why", ctx do
    refused = fn opts ->
      assert {false, %{"error" => %{"reason" => reason, "message" => _message}}} = call(opts)
      reason
    end

    assert refused.(session(ctx, command_security: %{worker_host: "w1"})) == "unsupported_for_ssh_worker"
    assert refused.(session(ctx, workspace: nil)) == "no_workspace"
    assert refused.(session(ctx, manifest: nil)) == "no_manifest"
    assert {false, %{"error" => %{"message" => message}}} = call(session(ctx, manifest: nil))
    assert message =~ "Call {{tool:manifest_check}}"
    assert refused.(session(ctx, manifest: %RepoManifest{version: 6, toolchains: []})) == "no_manifest"
    assert {:error, {:run_checks, %{"reason" => "no_workspace"}}} = RunChecks.run(%{})

    capture_log(fn -> assert refused.(session(ctx, issue: %Issue{id: "no-record"})) == "no_repo" end)

    assert {false, %{"error" => %{"code" => "tool_scope_rejected"}}} = call(session(ctx, tool_scope: :read_only))
  end

  describe "in a remote run's runner" do
    setup ctx do
      buffer = :"run_checks_buffer_#{System.unique_integer([:positive])}"
      start_supervised!({ReportBuffer, directory: Path.join(ctx.workspace, ".buffer"), name: buffer}, id: buffer)
      test_pid = self()

      runner = fn command, dir, env, timeout_ms ->
        if command =~ "merge-base", do: send(test_pid, {:base_branch, env["SYMPHONY_BASE_BRANCH"]})
        ctx.runner.(command, dir, env, timeout_ms)
      end

      # The runner's ticket has no record in Symphony's stores: it is the spec's.
      remote = [
        issue: %Issue{id: "issue-remote", identifier: "SY-9"},
        report_buffer: buffer,
        repo_key: "remote-repo",
        base_branch: "dev",
        checks_command_runner: runner
      ]

      %{buffer: buffer, remote: remote}
    end

    test "it records checks.ran as a report of the run, compared with the spec's base branch", ctx do
      assert {true, %{"recorded" => "runner:run-1:1"}} = call(session(ctx, ctx.remote))
      assert_received {:base_branch, "dev"}

      assert [%{"seq" => 1, "type" => "checks.ran", "payload" => %{"findings" => 0, "formatted" => 1}}] = ReportBuffer.journal(ctx.buffer)
      assert RunStore.list_ticket_events("issue-remote", types: ["checks.ran"]) == []
    end

    test "a run with no base branch compares with main, and one with no repository is refused", ctx do
      assert {true, _result} = call(session(ctx, Keyword.delete(ctx.remote, :base_branch)))
      assert_received {:base_branch, "main"}

      capture_log(fn -> assert {false, %{"error" => %{"reason" => "no_repo"}}} = call(session(ctx, Keyword.delete(ctx.remote, :repo_key))) end)
      capture_log(fn -> assert {false, %{"error" => _no_ticket}} = call(session(ctx, Keyword.put(ctx.remote, :issue, nil))) end)
    end
  end
end
