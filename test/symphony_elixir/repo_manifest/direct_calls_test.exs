defmodule SymphonyElixir.RepoManifest.DirectCallsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{DirectCalls, Reach}

  @yaml """
  version: 7
  status: empty
  parts:
    - {id: runner, kind: worker, paths: [lib/runner], reach: direct_calls, delivery: deploy}
    - {id: helper, kind: worker, paths: [lib/helper], reach: direct_calls, delivery: deploy}
    - {id: server, kind: service, paths: [lib], delivery: deploy}
  scenarios:
    - {id: host-e2e, covers: [runner], workflow: .github/workflows/host.yml, source: host.yml}
  """

  @graph %{
    "lib/runner/run.ex" => %{"lib/shared.ex" => "runtime", "lib/runner/other.ex" => "runtime", "lib/macro.ex" => "compile"},
    "lib/helper/help.ex" => %{"lib/shared.ex" => "export"},
    "lib/shared.ex" => %{"lib/deep.ex" => "runtime"}
  }

  setup do
    {:ok, manifest} = RepoManifest.parse(@yaml)
    %{manifest: manifest}
  end

  test "each file a direct_calls part's code calls names the parts that call it, its own files and deeper calls left out", %{manifest: manifest} do
    assert DirectCalls.any?(manifest)
    assert DirectCalls.called_by(manifest, @graph) == %{"lib/shared.ex" => ["runner", "helper"], "lib/macro.ex" => ["runner"]}
  end

  test "a changed file a part calls reaches the part and its scenarios, as its own files do", %{manifest: manifest} do
    called_by = DirectCalls.called_by(manifest, @graph)

    assert Reach.trace(manifest, ["lib/shared.ex"], called_by: called_by).code_parts == ["runner", "helper", "server"]
    assert Reach.trace(manifest, ["lib/shared.ex"]).code_parts == ["server"]
    assert Enum.map(RepoManifest.reached_scenarios(manifest, ["lib/shared.ex"], called_by: called_by), & &1.id) == ["host-e2e"]
    assert RepoManifest.reached_scenarios(manifest, ["lib/deep.ex"], called_by: called_by) == []
  end

  test "a map with no direct_calls part reads none, and reach takes only direct_calls" do
    {:ok, manifest} = RepoManifest.parse(String.replace(@yaml, ", reach: direct_calls", ""))
    refute DirectCalls.any?(manifest)
    assert DirectCalls.called_by(manifest, @graph) == %{}

    assert {:error, _invalid} = RepoManifest.parse(String.replace(@yaml, "reach: direct_calls", "reach: everything", global: false))
  end

  describe "read_graph/2" do
    test "reads the graph mix xref wrote" do
      run = fn "mix", ["xref", "graph", "--format", "json", "--output", output], [cd: "/repo", env: [], stderr_to_stdout: true] ->
        File.write!(output, Jason.encode!(@graph))
        {"Generated", 0}
      end

      assert DirectCalls.read_graph("/repo", run: run) == {:ok, @graph}
    end

    test "reads the build of the environment it is given" do
      run = fn "mix", ["xref", "graph", "--format", "json", "--output", output], [cd: "/repo", env: [{"MIX_ENV", "test"}], stderr_to_stdout: true] ->
        File.write!(output, Jason.encode!(@graph))
        {"Generated", 0}
      end

      assert DirectCalls.read_graph("/repo", mix_env: :test, run: run) == {:ok, @graph}
    end

    test "a failed command, no file, or an answer that is no graph is an error, never an empty graph" do
      writing = fn content -> fn "mix", args, _opts -> File.write!(List.last(args), content) && {"", 0} end end

      assert {:error, "mix xref graph exited with 1: ** (CompileError) boom"} = DirectCalls.read_graph(".", run: fn _cmd, _args, _opts -> {"** (CompileError) boom\n", 1} end)
      assert {:error, "mix xref graph wrote no graph: " <> _reason} = DirectCalls.read_graph(".", run: fn _cmd, _args, _opts -> {"", 0} end)
      assert DirectCalls.read_graph(".", run: writing.("not json")) == {:error, "mix xref graph's answer is not JSON"}
      assert DirectCalls.read_graph(".", run: writing.(~s({"lib/a.ex": ["lib/b.ex"]}))) == {:error, "mix xref graph's answer is not a graph"}
      assert DirectCalls.read_graph(".", run: writing.(~s({"lib/a.ex": {"lib/b.ex": 1}}))) == {:error, "mix xref graph's answer is not a graph"}
      assert DirectCalls.read_graph(".", run: writing.(~s([1]))) == {:error, "mix xref graph's answer is not JSON"}
    end
  end
end
