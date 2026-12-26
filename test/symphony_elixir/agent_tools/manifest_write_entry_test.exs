defmodule SymphonyElixir.AgentTools.ManifestWriteEntryTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentTools.ManifestWriteEntry
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.{McpServer, RepoManifest}

  @manifest """
  version: 7
  status: empty
  # What the tests need.
  services:
    - name: postgres
      version: "16"
      required_by:
        - stage: tests
      source: compose.yml
  toolchain:
    host: linux
    runtimes: {node: "22"}
    tests:
      # The unit tests.
      - name: vitest
        test_files: ["**/*.test.ts"]
        run: vitest run {files}
        tool: vitest
        source: package.json
  """
  @gallery %{"test_files" => ["gallery/**/*.spec.ts"], "run" => "pnpm exec playwright test {files}", "tool" => "playwright", "source" => "package.json"}

  setup do
    workspace = Path.join(System.tmp_dir!(), "manifest-write-entry-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(workspace, ".symphony"))
    on_exit(fn -> File.rm_rf(workspace) end)
    file = Path.join(workspace, ".symphony/manifest.yml")
    File.write!(file, @manifest)
    {:ok, manifest} = RepoManifest.parse(@manifest)
    %{workspace: workspace, manifest_file: file, manifest: manifest}
  end

  defp write(ctx, section, name, entry, opts \\ []) do
    call(%{"section" => section, "name" => name, "entry" => entry}, Keyword.merge([workspace: ctx.workspace, manifest: ctx.manifest], opts))
  end

  defp call(args, opts) do
    response = DynamicTool.execute("manifest_write_entry", args, opts)
    {response["success"], Jason.decode!(response["output"])}
  end

  test "a coding run has the tool, answered in the sandbox; the reviewer, the Conductor and QA do not" do
    assert "manifest_write_entry" in Enum.map(DynamicTool.tool_specs(), & &1["name"])
    for scope <- [:read_only, :conductor, :plan_trace, :qa], do: refute("manifest_write_entry" in Enum.map(DynamicTool.tool_specs(scope), & &1["name"]))
    assert ManifestWriteEntry.tool_spec()["inputSchema"]["properties"]["section"]["enum"] == ~w(services toolchain.runtimes toolchain.tests)
    assert "manifest_write_entry" in McpServer.local_tool_names()
    assert %{"success" => false} = DynamicTool.execute("manifest_write_entry", %{}, tool_scope: :qa)
  end

  test "an entry whose command has a shell operator is not written; another's, there before, does not hold it", ctx do
    with_operator = %{@gallery | "run" => "pnpm build && playwright test {files}"}
    assert {false, %{"error" => %{"reason" => "not_accepted", "errors" => [error]}}} = write(ctx, "toolchain.tests", "gallery", with_operator)
    assert %{"at" => "#/toolchain/tests/1/run", "problem" => "`&&` in this `run` would be passed to `pnpm`" <> _why} = error
    assert File.read!(ctx.manifest_file) == @manifest

    File.write!(ctx.manifest_file, String.replace(@manifest, "run: vitest run {files}", "run: vitest run {files} && true"))
    assert {true, %{"written" => true}} = write(ctx, "toolchain.tests", "gallery", @gallery)
  end

  test "a new test runner is added after the last, and the answer has it as written", ctx do
    assert {true, answer} = write(ctx, "toolchain.tests", "gallery", @gallery)
    entry = "- name: gallery\n  test_files: [\"gallery/**/*.spec.ts\"]\n  run: pnpm exec playwright test {files}\n  tool: playwright\n  source: package.json"
    assert %{"written" => true, "path" => ".symphony/manifest.yml", "entry" => ^entry, "message" => message, "in_this_run" => in_this_run} = answer
    assert message =~ "Symphony wrote the test runner gallery in .symphony/manifest.yml."
    assert message =~ "is part of this ticket's change: commit it with the change and name it in the pull request."
    assert in_this_run =~ "{{tool:run_tests}} runs its files from the next call"
    assert File.read!(ctx.manifest_file) == @manifest <> (entry |> String.split("\n") |> Enum.map_join(&"    #{&1}\n"))

    assert {true, %{"written" => false, "message" => message}} = write(ctx, "toolchain.tests", "gallery", @gallery)
    assert message =~ "nothing was written"
    assert {true, %{"in_this_run" => "This run started with no toolchain" <> _rest}} = write(ctx, "toolchain.tests", "gallery", @gallery, manifest: nil)
  end

  test "a test runner the run started with is replaced in the file, and runs as it started", ctx do
    entry = %{"name" => "vitest", "test_files" => ["**/*.test.ts"], "run" => "vitest {files}", "tool" => "vitest", "source" => "package.json"}
    assert {true, %{"written" => true, "message" => "Symphony replaced the test runner vitest" <> _rest, "in_this_run" => in_this_run}} = write(ctx, "toolchain.tests", "vitest", entry)
    assert in_this_run =~ "keeps running it as it was then"
    assert File.read!(ctx.manifest_file) == String.replace(@manifest, "vitest run {files}", "vitest {files}")
  end

  test "a runtime is its version, with its platforms when it names them, and a service an entry of its own", ctx do
    assert {true, %{"entry" => ~s(python: "3.12"), "in_this_run" => in_this_run}} = write(ctx, "toolchain.runtimes", "python", %{"version" => "3.12"})
    assert in_this_run =~ "{{tool:runtime_add}} (tool python, version 3.12)"
    assert {true, %{"entry" => entry}} = write(ctx, "toolchain.runtimes", "xcodegen", %{"version" => "2.49.0", "platforms" => ["macos"]})
    assert entry == "xcodegen:\n  version: \"2.49.0\"\n  platforms: [macos]"
    assert {true, %{"entry" => entry, "in_this_run" => in_this_run}} = write(ctx, "services", "redis", %{"version" => "7", "required_by" => [%{"stage" => "tests"}], "source" => "compose.yml"})
    assert entry == "- name: redis\n  version: \"7\"\n  required_by:\n    - stage: tests\n  source: compose.yml"
    assert in_this_run =~ "{{tool:start_service}} (service redis)"

    assert {:ok, %{raw: raw, toolchains: [toolchain]}} = ctx.manifest_file |> File.read!() |> RepoManifest.parse()
    assert toolchain.runtimes == %{"node" => "22", "python" => "3.12", "xcodegen" => "2.49.0"}
    assert Enum.map(raw["services"], & &1["name"]) == ["postgres", "redis"]
    assert File.read!(ctx.manifest_file) =~ "# What the tests need.\nservices:\n"
  end

  test "a manifest with no such section gets it", ctx do
    File.write!(ctx.manifest_file, "version: 7\nstatus: empty\n")
    assert {true, %{"written" => true}} = write(ctx, "toolchain.tests", "gallery", @gallery)
    assert {true, %{"written" => true}} = write(ctx, "toolchain.runtimes", "node", %{"version" => "24"})
    assert File.read!(ctx.manifest_file) =~ "version: 7\nstatus: empty\n\ntoolchain:\n  tests:\n    - name: gallery\n"
  end

  test "an entry the manifest refuses is not written, and its problems are listed", ctx do
    assert {false, %{"error" => %{"reason" => "not_accepted", "message" => message, "errors" => errors}}} = write(ctx, "toolchain.tests", "gallery", Map.delete(@gallery, "source"))
    assert [%{"at" => "#/toolchain/tests/1" <> _place, "problem" => problem}] = errors
    assert message =~ problem
    assert File.read!(ctx.manifest_file) == @manifest

    File.write!(ctx.manifest_file, "version: [")
    assert {false, %{"error" => %{"errors" => [%{"at" => "yaml"}]}}} = write(ctx, "toolchain.tests", "gallery", @gallery)
  end

  test "a file it cannot edit safely, a link and a missing file are left alone", ctx do
    commented = String.replace(@manifest, ~s(runtimes: {node: "22"}), ~s(runtimes: {node: "22"} # as CI))
    File.write!(ctx.manifest_file, commented)
    assert {false, %{"error" => %{"reason" => "not_written", "message" => message}}} = write(ctx, "toolchain.runtimes", "go", %{"version" => "1.26"})
    assert message =~ "the lines to replace hold a comment"
    assert message =~ "edit the file by hand"
    assert File.read!(ctx.manifest_file) == commented

    elsewhere = Path.join(ctx.workspace, "elsewhere.yml")
    File.rename!(ctx.manifest_file, elsewhere)
    assert {false, %{"error" => %{"message" => message}}} = write(ctx, "toolchain.tests", "gallery", @gallery)
    assert message =~ "no such file or directory"
    File.ln_s!(elsewhere, ctx.manifest_file)
    assert {false, %{"error" => %{"message" => message}}} = write(ctx, "toolchain.tests", "gallery", @gallery)
    assert message =~ "is a link to another file"
    assert File.read!(elsewhere) == commented
  end

  test "a call that names no entry, or a session with no workspace here, is refused", ctx do
    reason = fn args, opts ->
      assert {false, %{"error" => %{"reason" => reason}}} = call(args, opts)
      reason
    end

    args = %{"section" => "toolchain.tests", "name" => "gallery", "entry" => @gallery}
    assert reason.(%{args | "section" => "parts"}, workspace: ctx.workspace) == "invalid_entry"
    assert reason.(%{args | "name" => " "}, workspace: ctx.workspace) == "invalid_entry"
    assert reason.(%{args | "entry" => %{"name" => "other"}}, workspace: ctx.workspace) == "invalid_entry"
    assert reason.(args, []) == "no_workspace"
    assert reason.(args, workspace: ctx.workspace, command_security: %{worker_host: "w1"}) == "unsupported_for_ssh_worker"
  end
end
