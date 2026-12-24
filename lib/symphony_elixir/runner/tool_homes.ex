defmodule SymphonyElixir.Runner.ToolHomes do
  @moduledoc """
  Where a remote run's tools keep their per-user state: folders of the sandbox user's home, which
  only that sandbox writes, never the host's runtime cache.

  A run's runtimes come from the host's runtime cache (`/usr/local/share/mise/installs`), shared by
  every sandbox and read-only to all of them. Left alone, mise points some tools' homes into the
  runtime's install folder: Elixir's `MIX_HOME` and `MIX_ARCHIVES`
  (`<install>/.mix`), Go's `GOBIN` (`<install>/bin`), and npm's and RubyGems' own defaults are
  the install folder too. There `mix local.hex`, `go install`, `npm install -g` or `gem install`
  fail ("could not make directory … not owner"). mise sets such a variable only when it is unset,
  so the runner sets them all in its own environment at its start (`set/1`), before any setup step
  runs, and lets them through to every command and the agent (`SymphonyElixir.AgentEnv`): the
  setup steps, the machine steps, `run_tests` and `run_checks`, `runtime_add`, a QA pass's app
  commands (`SymphonyElixir.Runner.AppEnvironment`), and the agent's shell, whose env file runs
  `mise env` (`SymphonyElixir.Runner.Runtimes`).

  The folders are under the sandbox user's home, which a ticket's runs share, so what one run
  downloaded (Hex and rebar, packages, build caches) serves the next. The folders where those
  tools put programs (`GOBIN`, Mix's escripts, npm's and RubyGems' `bin`) come first on the PATH,
  where mise had put the install folder's.

  Claude Code keeps its own temp files in `/tmp/claude-<uid>` unless `CLAUDE_CODE_TMPDIR` names
  another folder, and a sandbox can't write `/tmp`. So the agent gets a private folder in the
  sandbox's own temp folder (`$TMPDIR`) as `CLAUDE_CODE_TMPDIR`, with the rest of the session env
  a local run gives it (`SymphonyElixir.AgentTmpDir.env/3`).
  """

  alias SymphonyElixir.{AgentEnv, AgentTmpDir}

  @doc """
  The tools' variables for a sandbox user whose home is `home`, with `path`, the PATH, led by the
  folders the tools install programs into.
  """
  @spec env(Path.t(), String.t() | nil) :: %{String.t() => String.t()}
  def env(home, path) do
    mix_home = Path.join(home, ".mix")
    go_path = Path.join(home, "go")
    npm_prefix = Path.join(home, ".npm-global")
    gem_home = Path.join(home, ".gem")
    bins = [Path.join(go_path, "bin"), Path.join(mix_home, "escripts"), Path.join(npm_prefix, "bin"), Path.join(gem_home, "bin")]

    %{
      "MIX_HOME" => mix_home,
      "MIX_ARCHIVES" => Path.join(mix_home, "archives"),
      "HEX_HOME" => Path.join(home, ".hex"),
      "REBAR_CACHE_DIR" => Path.join([home, ".cache", "rebar3"]),
      "GOPATH" => go_path,
      "GOBIN" => Path.join(go_path, "bin"),
      "GOCACHE" => Path.join([home, ".cache", "go-build"]),
      "GOMODCACHE" => Path.join([go_path, "pkg", "mod"]),
      "NPM_CONFIG_PREFIX" => npm_prefix,
      "NPM_CONFIG_CACHE" => Path.join(home, ".npm"),
      "GEM_HOME" => gem_home,
      "PATH" => Enum.join(bins ++ List.wrap(blank_to_nil(path)), ":")
    }
  end

  @doc "The names of the tools' variables (`env/2`), PATH among them."
  @spec names() :: [String.t()]
  def names, do: "/" |> env(nil) |> Map.keys()

  @doc """
  Sets the tools' variables (`env/2`) in the runner's own environment, for the sandbox user whose
  home is `home`, and lets them through to every command and the agent.
  """
  @spec set(Path.t(), Path.t()) :: :ok
  def set(home \\ System.user_home!(), tmp_dir \\ System.tmp_dir!()) do
    variables = Map.merge(env(home, System.get_env("PATH")), agent_tmp_env(tmp_dir))
    System.put_env(variables)
    AgentEnv.pass_through(Map.keys(variables))
  end

  @doc """
  Sets `variables` in the runner's own environment and lets them through to every command and the
  agent, as `set/2` does for the tools' homes: a variable the run learns after its start (the browser
  of `SymphonyElixir.Runner.PlaywrightBrowser`). None sets nothing.
  """
  @spec put(%{String.t() => String.t()}) :: :ok
  def put(variables) when variables == %{}, do: :ok

  def put(variables) do
    System.put_env(variables)
    AgentEnv.pass_through(Map.keys(variables))
  end

  @doc "The agent's temp folder, `claude` in `tmp_dir`, made private, as its session env; none when it can't be made."
  @spec agent_tmp_env(Path.t()) :: %{String.t() => String.t()}
  def agent_tmp_env(tmp_dir) do
    case AgentTmpDir.create([Path.join(tmp_dir, "claude")]) do
      {:ok, dir} -> AgentTmpDir.env("claude", dir)
      :error -> %{}
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(path), do: path
end
