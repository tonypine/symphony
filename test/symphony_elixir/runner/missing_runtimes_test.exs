defmodule SymphonyElixir.Runner.MissingRuntimesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.{MissingRuntimes, Runtimes}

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

    install = fn {tool, version}, _timeout_ms ->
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

  test "a Python only the agent's shell has is still missing for a command of the repository's", ctx do
    test = self()
    # The run image: the agent's Python in its folder, and a PATH with no other.
    [bin, agent_python] = folders = for name <- ["bin", "agent-python"], do: Path.join(ctx.workspace, name)
    Enum.each(folders, &File.mkdir_p!/1)
    File.write!(Path.join(agent_python, "python3"), "#!/bin/sh\necho the agent python\n")
    File.chmod!(Path.join(agent_python, "python3"), 0o755)
    shell = fn command -> System.cmd("/bin/sh", ["-c", command], env: [{"PATH", bin}], stderr_to_stdout: true) end

    home = Path.join(ctx.workspace, "home")
    assert Runtimes.write_env_file(home) == :ok
    env_file = Runtimes.env_file(home)
    File.write!(env_file, env_file |> File.read!() |> String.replace(Runtimes.agent_python_folder(), agent_python))
    assert shell.(~s(. "#{env_file}" && python3 -c 1)) == {"the agent python\n", 0}

    {runner, _attempts} =
      MissingRuntimes.workspace_runner(nil,
        workspace: ctx.workspace,
        run_command: fn command, _directory, nil, _env, _timeout_ms -> {:ok, shell.(command)} end,
        added_runtimes: fn -> Runtimes.added(home) end,
        install: fn {tool, version}, _timeout_ms -> send(test, {:installed, tool, version}) && {:error, "no host"} end
      )

    for program <- ["python3", "python"] do
      assert {:ok, {_not_found, 127}} = runner.("#{program} -m unittest", ctx.workspace, %{}, 5_000)
    end

    assert_received {:installed, "python", "latest"}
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

  test "a runtime the host cannot install leaves the command's own answer, is tried once in the run, and zsh's words name the program" do
    test = self()
    run = fn _command, _directory, _env, _timeout_ms -> {:ok, {"zsh: command not found: go\n", 127}} end

    install = fn {tool, _version}, _timeout_ms ->
      send(test, {:installed, tool})
      {:error, "The host did not install go@latest (500): no"}
    end

    attempts = MissingRuntimes.start_attempts()
    options = [runtimes: fn -> %{} end, install: install, attempts: attempts, workspace: nil]
    runner = MissingRuntimes.command_runner(run, options)

    assert runner.("make test", "/tmp", %{}, 1_000) == {:ok, {"zsh: command not found: go\n", 127}}
    assert_received {:installed, "go"}

    # Neither the next command's look before it runs nor its "not found" after tries again.
    assert runner.("go test ./...", "/tmp", %{}, 1_000) == {:ok, {"zsh: command not found: go\n", 127}}
    refute_received {:installed, _tool}

    assert MissingRuntimes.notes(attempts, %{}, nil) == %{"runtimes_not_installed" => ["go: The host did not install go@latest (500): no"]}
  end

  test "an install that takes the command's time leaves it unrun, to be tried again at the next call" do
    test = self()

    run = fn
      "command -v " <> _program, _directory, _env, _timeout_ms -> {:ok, {"", 1}}
      command, _directory, _env, timeout_ms -> send(test, {:ran, command, timeout_ms}) && {:ok, {"", 0}}
    end

    slow = fn {_tool, _version}, timeout_ms ->
      send(test, {:install_within, timeout_ms})
      Process.sleep(timeout_ms + 5)
      {:error, "The host agent could not be asked: :timeout"}
    end

    attempts = MissingRuntimes.start_attempts()
    options = [runtimes: fn -> %{} end, install: slow, attempts: attempts, workspace: nil]
    runner = MissingRuntimes.command_runner(run, options)

    assert {:timeout, "Installing  for the command took its time" <> _rest} = runner.("node a.js", "/tmp", %{}, 20)
    assert_received {:install_within, within} when within <= 20
    refute_received {:ran, _command, _timeout}
    assert MissingRuntimes.notes(attempts, %{}, nil) == %{}

    # What is left of the time runs the command.
    fast = fn {_tool, _version}, _timeout_ms -> Process.sleep(10) && :ok end
    runner = MissingRuntimes.command_runner(run, runtimes: fn -> %{} end, install: fast, workspace: nil)
    assert runner.("node a.js", "/tmp", %{}, 1_000) == {:ok, {"", 0}}
    assert_received {:ran, "node a.js", left} when left < 1_000
  end

  test "a command that failed for another reason runs once and installs nothing; the shell's words are read past another's" do
    run = fn _command, _directory, _env, _timeout_ms -> {:ok, {"1 test, 1 failure\n", 1}} end
    install = fn {_tool, _version}, _timeout_ms -> flunk("nothing is missing") end
    runner = MissingRuntimes.command_runner(run, runtimes: fn -> %{} end, install: install, workspace: nil)

    assert runner.("make test", "/tmp", %{}, 1_000) == {:ok, {"1 test, 1 failure\n", 1}}

    test = self()
    {:ok, ran} = Agent.start_link(fn -> 0 end)

    twice = fn _command, _directory, _env, _timeout_ms ->
      if Agent.get_and_update(ran, &{&1, &1 + 1}) == 0, do: {:ok, {"Error: config: not found\nsh: 1: python3: not found\n", 127}}, else: {:ok, {"OK\n", 0}}
    end

    install = fn {tool, _version}, _timeout_ms -> send(test, {:installed, tool}) && :ok end
    runner = MissingRuntimes.command_runner(twice, runtimes: fn -> %{} end, install: install, workspace: nil)
    assert runner.("make test", "/tmp", %{}, 1_000) == {:ok, {"OK\n", 0}}
    assert_received {:installed, "python"}
  end

  test "the programs a command starts, past the variables it sets and the folders it enters" do
    assert MissingRuntimes.programs("cd macos && FOO=1 env python3 -m unittest | tee out; npx jest || exit 1") == ["python3", "tee", "npx", "exit"]
    assert MissingRuntimes.programs(~S['node' a.js; .venv/bin/python -m pytest; $(go) x]) == []
    assert MissingRuntimes.runtime("python3") == "python"
    assert MissingRuntimes.runtime("shellcheck") == nil
  end

  test "the version a repository pins: mise's config first, then .tool-versions, then the runtime's own file", ctx do
    assert MissingRuntimes.version("python", ctx.workspace) == "latest"
    File.write!(Path.join(ctx.workspace, ".nvmrc"), "v24.1\n")
    assert MissingRuntimes.version("node", ctx.workspace) == "24.1"
    File.write!(Path.join(ctx.workspace, ".tool-versions"), "erlang 28\nnodejs 22\n")
    assert MissingRuntimes.version("node", ctx.workspace) == "22"
    File.write!(Path.join(ctx.workspace, "mise.toml"), "[env]\nnode = \"18\"\n[tools]\nnode = \"20\"\n[settings]\ngo = \"9\"\n")
    assert MissingRuntimes.version("node", ctx.workspace) == "20"
    File.write!(Path.join(ctx.workspace, ".node-version"), "lts/*\n")
    assert MissingRuntimes.version("go", ctx.workspace) == "latest"
    File.write!(Path.join(ctx.workspace, ".python-version"), "$(reboot)\n")
    assert MissingRuntimes.version("python", ctx.workspace) == "latest"
    File.rm!(Path.join(ctx.workspace, ".python-version"))
    File.write!(Path.join(ctx.workspace, ".python-version"), "\n")
    assert MissingRuntimes.version("python", ctx.workspace) == "latest"
    assert MissingRuntimes.version("python", nil) == "latest"

    # What the change's manifest declares comes first: the run installs the runtime it declares.
    File.mkdir_p!(Path.join(ctx.workspace, ".symphony"))
    File.write!(Path.join(ctx.workspace, ".symphony/manifest.yml"), "toolchain:\n  runtimes:\n    node: \"24\"\n    go: 1\n    python: {version: \"3.12\", platforms: [linux]}\n")
    assert MissingRuntimes.version("node", ctx.workspace) == "24"
    assert MissingRuntimes.version("python", ctx.workspace) == "3.12"
    assert MissingRuntimes.version("go", ctx.workspace) == "latest"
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

    attempts = MissingRuntimes.start_attempts()
    assert %{"undeclared_runtimes" => ["python 3.12"]} = notes = MissingRuntimes.notes(attempts, added, ctx.workspace)
    refute Map.has_key?(notes, "runtimes_not_installed")
    assert MissingRuntimes.with_notes(%{"a" => 1}, fn -> notes end)["undeclared_runtimes"] == ["python 3.12"]
    assert MissingRuntimes.with_notes(%{"a" => 1}, nil) == %{"a" => 1}
  end
end
