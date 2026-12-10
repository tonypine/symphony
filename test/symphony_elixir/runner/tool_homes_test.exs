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

  test "the folders the tools install programs into lead the PATH" do
    assert ToolHomes.env(@home, "/usr/bin:/bin")["PATH"] ==
             "#{@home}/go/bin:#{@home}/.mix/escripts:#{@home}/.npm-global/bin:#{@home}/.gem/bin:/usr/bin:/bin"

    assert ToolHomes.env(@home, nil)["PATH"] == "#{@home}/go/bin:#{@home}/.mix/escripts:#{@home}/.npm-global/bin:#{@home}/.gem/bin"
    assert ToolHomes.env(@home, "")["PATH"] == ToolHomes.env(@home, nil)["PATH"]
  end

  test "set puts them in the runner's environment and lets them through to every command" do
    names = ToolHomes.env(@home, nil) |> Map.keys()
    saved = Map.new(names, &{&1, System.get_env(&1)})
    passed = :persistent_term.get(AgentEnv, [])

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      :persistent_term.put(AgentEnv, passed)
    end)

    path = System.get_env("PATH")
    assert ToolHomes.set(@home) == :ok

    assert System.get_env("MIX_HOME") == "#{@home}/.mix"
    assert System.get_env("PATH") == ToolHomes.env(@home, path)["PATH"]

    built = AgentEnv.build(System.get_env())

    for name <- names do
      assert {String.to_charlist(name), String.to_charlist(System.get_env(name))} in built
    end

    # The runner's own home is the sandbox user's.
    assert ToolHomes.set() == :ok
    assert System.get_env("MIX_HOME") == Path.join(System.user_home!(), ".mix")
  end
end
