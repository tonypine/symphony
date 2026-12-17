defmodule SymphonyElixir.Runner.MissingRuntimesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.MissingRuntimes

  setup do
    workspace = Path.join(System.tmp_dir!(), "missing-runtimes-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf!(workspace) end)
    %{workspace: workspace}
  end

  # A run whose runtimes are `runtimes` (python added by `install`), where `missing` programs are not
  # found until their runtime is installed, and the command answers `answer` once it has them all.
  defp runner(test, workspace, missing, answer) do
    {:ok, added} = Agent.start_link(fn -> %{} end)
    have? = fn program -> program not in missing or Map.has_key?(Agent.get(added, & &1), MissingRuntimes.runtime(program)) end

    run = fn command, _directory, _env, _timeout_ms ->
      send(test, {:ran, command})
      answer_of(command, have?, answer, missing)
    end

    install = fn {tool, version} ->
      send(test, {:installed, tool, version})
      Agent.update(added, &Map.put(&1, tool, version))
    end

    MissingRuntimes.command_runner(run, runtimes: fn -> Map.merge(%{"erlang" => "28"}, Agent.get(added, & &1)) end, install: install, workspace: workspace)
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end

  defp answer_of("command -v " <> program, have?, _answer, _missing), do: if(have?.(program), do: {:ok, {"/bin/#{program}\n", 0}}, else: {:ok, {"", 1}})
  defp answer_of(_command, have?, answer, missing), do: answer.(Enum.all?(missing, have?))

  test "a command whose allow-listed program is missing gets its runtime before it runs, at the version the repository pins", ctx do
    File.write!(Path.join(ctx.workspace, ".python-version"), "3.12\n")
    runner = runner(self(), ctx.workspace, ["python3"], fn _ready -> {:ok, {"OK\n", 0}} end)

    assert runner.("python3 -m unittest discover -s test/support/tests", ctx.workspace, %{}, 1_000) == {:ok, {"OK\n", 0}}
    assert_received {:installed, "python", "3.12"}
    assert_received {:ran, "python3 -m unittest discover -s test/support/tests"}
    flush()

    # Installed once: the next command looks for nothing.
    assert runner.("python3 -m unittest", ctx.workspace, %{}, 1_000) == {:ok, {"OK\n", 0}}
    refute_received {:installed, _tool, _version}
    refute_received {:ran, "command -v python3"}
  end

  test "a program a script calls is installed after its shell says it is not found, and the command runs once more", ctx do
    answer = fn ready -> if ready, do: {:ok, {"ok\n", 0}}, else: {:ok, {"tests.sh: 3: node: not found\n", 127}} end
    runner = runner(self(), ctx.workspace, ["node"], answer)

    assert runner.("sh tests.sh", ctx.workspace, %{}, 1_000) == {:ok, {"ok\n", 0}}
    assert_received {:installed, "node", "latest"}
  end

  test "a program off the allow list, or one the run has, installs nothing and the command answers as it did", ctx do
    not_found = {:ok, {"bash: shellcheck: command not found\n", 127}}
    runner = runner(self(), ctx.workspace, ["shellcheck"], fn _ready -> not_found end)
    assert runner.("shellcheck a.sh", ctx.workspace, %{}, 1_000) == not_found

    present = runner(self(), ctx.workspace, [], fn _ready -> {:ok, {"", 0}} end)
    assert present.("cd test && python3 -m unittest", ctx.workspace, %{}, 1_000) == {:ok, {"", 0}}
    assert_received {:ran, "command -v python3"}
    refute_received {:installed, _tool, _version}
  end

  test "a runtime the host cannot install leaves the command's own answer, and zsh's words name the program" do
    test = self()
    run = fn _command, _directory, _env, _timeout_ms -> {:ok, {"zsh: command not found: go\n", 127}} end

    install = fn {tool, _version} ->
      send(test, {:installed, tool})
      {:error, "The host did not install go@latest (500): no"}
    end

    runner = MissingRuntimes.command_runner(run, runtimes: fn -> %{} end, install: install, workspace: nil)

    assert runner.("make test", "/tmp", %{}, 1_000) == {:ok, {"zsh: command not found: go\n", 127}}
    assert_received {:installed, "go"}
  end

  test "a command that failed for another reason runs once and installs nothing" do
    run = fn _command, _directory, _env, _timeout_ms -> {:ok, {"1 test, 1 failure\n", 1}} end
    install = fn {_tool, _version} -> flunk("nothing is missing") end
    runner = MissingRuntimes.command_runner(run, runtimes: fn -> %{} end, install: install, workspace: nil)

    assert runner.("make test", "/tmp", %{}, 1_000) == {:ok, {"1 test, 1 failure\n", 1}}
  end

  test "the programs a command starts, past the variables it sets and the folders it enters" do
    assert MissingRuntimes.programs("cd macos && FOO=1 env python3 -m unittest | tee out; npx jest || exit 1") == ["python3", "tee", "npx", "exit"]
    assert MissingRuntimes.programs(~s('node' a.js)) == ["node"]
    assert MissingRuntimes.runtime("/usr/bin/python3") == "python"
    assert MissingRuntimes.runtime("shellcheck") == nil
  end

  test "the version a repository pins: mise's config first, then .tool-versions, then the runtime's own file", ctx do
    assert MissingRuntimes.version("python", ctx.workspace) == "latest"
    File.write!(Path.join(ctx.workspace, ".nvmrc"), "v24.1\n")
    assert MissingRuntimes.version("node", ctx.workspace) == "24.1"
    File.write!(Path.join(ctx.workspace, ".tool-versions"), "erlang 28\nnode 22\n")
    assert MissingRuntimes.version("node", ctx.workspace) == "22"
    File.write!(Path.join(ctx.workspace, "mise.toml"), "[tools]\nnode = \"20\"\n")
    assert MissingRuntimes.version("node", ctx.workspace) == "20"
    File.write!(Path.join(ctx.workspace, ".ruby-version"), "$(reboot)\n")
    assert MissingRuntimes.version("ruby", ctx.workspace) == "latest"
    File.write!(Path.join(ctx.workspace, ".python-version"), "\n")
    assert MissingRuntimes.version("python", ctx.workspace) == "latest"
    assert MissingRuntimes.version("python", nil) == "latest"
  end

  test "the runtimes the run added that the change's manifest does not declare, even while it does not validate", ctx do
    added = %{"python" => "3.12", "go" => "1.26"}
    assert MissingRuntimes.undeclared(added, ctx.workspace) == ["go 1.26", "python 3.12"]
    assert MissingRuntimes.undeclared(added, nil) == ["go 1.26", "python 3.12"]

    File.mkdir_p!(Path.join(ctx.workspace, ".symphony"))
    File.write!(Path.join(ctx.workspace, ".symphony/manifest.yml"), "version: 7\nbroken: [\ntoolchain:\n")
    assert MissingRuntimes.undeclared(added, ctx.workspace) == ["go 1.26", "python 3.12"]

    File.write!(Path.join(ctx.workspace, ".symphony/manifest.yml"), "version: 99\ntoolchain:\n  runtimes:\n    go: \"1.26\"\n")
    assert MissingRuntimes.undeclared(added, ctx.workspace) == ["python 3.12"]
    assert MissingRuntimes.undeclared_message(["python 3.12"]) =~ "This run has python 3.12, which the repository's manifest does not declare"
  end
end
