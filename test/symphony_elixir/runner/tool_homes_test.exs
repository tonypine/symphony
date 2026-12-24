defmodule SymphonyElixir.Runner.ToolHomesTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.AgentEnv
  alias SymphonyElixir.Runner.ToolHomes

  @home "/Users/symphony-run-t"

  test "every runtime's per-user state is in the sandbox user's home, never the runtime cache" do
    env = ToolHomes.env(@home, "/usr/bin:/bin")

    assert env["MIX_HOME"] == "#{@home}/.mix"
    assert env["MIX_ARCHIVES"] == "#{@home}/.mix/archives"
    assert env["HEX_HOME"] == "#{@home}/.hex"
    assert env["REBAR_CACHE_DIR"] == "#{@home}/.cache/rebar3"
    assert env["GOPATH"] == "#{@home}/go"
    assert env["GOBIN"] == "#{@home}/go/bin"
    assert env["GOCACHE"] == "#{@home}/.cache/go-build"
    assert env["GOMODCACHE"] == "#{@home}/go/pkg/mod"
    assert env["NPM_CONFIG_PREFIX"] == "#{@home}/.npm-global"
    assert env["NPM_CONFIG_CACHE"] == "#{@home}/.npm"
    assert env["GEM_HOME"] == "#{@home}/.gem"

    for {name, value} <- Map.delete(env, "PATH") do
      assert String.starts_with?(value, @home <> "/"), "#{name} is outside the home: #{value}"
    end
  end

  test "names are the tools' variables" do
    assert Enum.sort(ToolHomes.names()) == @home |> ToolHomes.env(nil) |> Map.keys() |> Enum.sort()
    assert "MIX_HOME" in ToolHomes.names() and "PATH" in ToolHomes.names()
  end

  test "the folders the tools install programs into lead the PATH" do
    assert ToolHomes.env(@home, "/usr/bin:/bin")["PATH"] ==
             "#{@home}/go/bin:#{@home}/.mix/escripts:#{@home}/.npm-global/bin:#{@home}/.gem/bin:/usr/bin:/bin"

    assert ToolHomes.env(@home, nil)["PATH"] == "#{@home}/go/bin:#{@home}/.mix/escripts:#{@home}/.npm-global/bin:#{@home}/.gem/bin"
    assert ToolHomes.env(@home, "")["PATH"] == ToolHomes.env(@home, nil)["PATH"]
  end

  @tag :tmp_dir
  test "set puts them in the runner's environment and lets them through to every command", %{tmp_dir: tmp_dir} do
    names = Map.keys(ToolHomes.env(@home, nil)) ++ Map.keys(SymphonyElixir.AgentTmpDir.env("claude", "/x"))
    saved = Map.new(["TMPDIR" | names], &{&1, System.get_env(&1)})
    passed = :persistent_term.get(AgentEnv, [])

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      :persistent_term.put(AgentEnv, passed)
    end)

    path = System.get_env("PATH")
    assert ToolHomes.set(@home, tmp_dir) == :ok

    assert System.get_env("MIX_HOME") == "#{@home}/.mix"
    assert System.get_env("CLAUDE_CODE_TMPDIR") == Path.join(tmp_dir, "claude")
    assert System.get_env("PATH") == ToolHomes.env(@home, path)["PATH"]

    built = AgentEnv.build(System.get_env())

    for name <- names do
      assert {String.to_charlist(name), String.to_charlist(System.get_env(name))} in built
    end

    # The runner's own home is the sandbox user's, and the agent's temp folder is in its own.
    System.put_env("TMPDIR", Path.join(tmp_dir, "own"))
    File.mkdir_p!(Path.join(tmp_dir, "own"))
    assert ToolHomes.set() == :ok
    assert System.get_env("MIX_HOME") == Path.join(System.user_home!(), ".mix")
    assert System.get_env("CLAUDE_CODE_TMPDIR") == Path.join([tmp_dir, "own", "claude"])
  end

  @tag :tmp_dir
  test "the agent gets a private temp folder in the sandbox's temp folder, not Claude Code's /tmp default", %{tmp_dir: tmp_dir} do
    env = ToolHomes.agent_tmp_env(tmp_dir)
    dir = Path.join(tmp_dir, "claude")

    assert env["CLAUDE_CODE_TMPDIR"] == dir
    assert File.stat!(dir).access == :read_write
    assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
  end

  @tag :tmp_dir
  test "no agent temp folder env when the folder can't be made", %{tmp_dir: tmp_dir} do
    assert ToolHomes.agent_tmp_env(Path.join([tmp_dir, "missing", "deeper"])) == %{}
  end

  test "put sets a variable the run learns later in the runner's environment and lets it through to every command" do
    passed = :persistent_term.get(AgentEnv, [])

    on_exit(fn ->
      System.delete_env("SYMPHONY_TOOL_HOMES_PUT_TEST")
      :persistent_term.put(AgentEnv, passed)
    end)

    assert ToolHomes.put(%{}) == :ok
    assert ToolHomes.put(%{"SYMPHONY_TOOL_HOMES_PUT_TEST" => "/browsers"}) == :ok
    assert System.get_env("SYMPHONY_TOOL_HOMES_PUT_TEST") == "/browsers"
    assert {~c"SYMPHONY_TOOL_HOMES_PUT_TEST", ~c"/browsers"} in AgentEnv.build(System.get_env())
  end
end
