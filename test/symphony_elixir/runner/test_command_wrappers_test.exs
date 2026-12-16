defmodule SymphonyElixir.Runner.TestCommandWrappersTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentEnv
  alias SymphonyElixir.Runner.{Runtimes, TestCommandWrappers}

  @commands [
    %{program: "swift", arguments: ["test"]},
    # No system has one: after a login shell's profile, the system's own programs come before `bin`'s.
    %{program: "suite", arguments: ["test"]},
    %{program: "python3", arguments: ["-m", "unittest"]},
    %{program: "go", arguments: ["test"]},
    %{program: "pytest", arguments: []},
    %{program: "sh", arguments: ["scripts/ci/retry-test.sh"]}
  ]

  setup do
    root = Path.join(System.tmp_dir!(), "wrappers-#{System.unique_integer([:positive])}")
    # A folder whose name a shell would split, were it not quoted.
    folder = Path.join(root, "it's a folder")
    bin = Path.join(root, "bin")
    home = Path.join(root, "home")
    Enum.each([bin, home], &File.mkdir_p!/1)
    on_exit(fn -> File.rm_rf(root) end)

    # The real programs: each says its arguments, one a line, what it read and the caller's own variable.
    for program <- ~w(swift suite python3 go pytest mise) do
      executable!(Path.join(bin, program), """
      #!/bin/sh
      echo "real #{program}"
      for argument in "$@"; do echo "<$argument>"; done
      case "$1" in input) cat ;; status) exit 7 ;; folder) echo "$folder" ;; wait) echo "$$"; while :; do sleep 0.05; done ;; esac
      """)
    end

    :ok = TestCommandWrappers.place(folder, @commands)
    %{root: root, folder: folder, bin: bin, home: home, path: bin <> ":/usr/bin:/bin"}
  end

  defp executable!(path, contents) do
    File.write!(path, contents)
    File.chmod!(path, 0o755)
  end

  # The agent's environment, as a harness's process gets it: over `path`, the PATH it would have had.
  defp environment(ctx, path) do
    wrapped = ctx.folder |> TestCommandWrappers.session_env(path) |> Map.put("HOME", ctx.home)
    # `session_env/2` finds the programs on this process's PATH: here they are the test's own.
    folders = for program <- ~w(swift suite python3 go pytest sh mise), do: Path.join(ctx.folder, program)
    AgentEnv.build(%{"PATH" => path}, %{wrapped | "PATH" => Enum.join(folders ++ [path], ":")})
  end

  # Runs `argv` with nothing but the agent's environment, its stderr apart from its output.
  defp run(ctx, argv, path \\ nil) do
    inherited = for {name, _value} <- System.get_env(), do: {String.to_charlist(name), false}
    env = inherited ++ environment(ctx, path || ctx.path)
    errors = Path.join(ctx.root, "errors")
    File.rm(errors)
    arguments = ["-c", ~s(errors=$1; shift; exec "$@" 2>"$errors" </dev/null), "sh", errors | argv]
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: arguments, env: env, cd: ctx.root])
    {output, status} = collect(port, "")
    %{output: output, status: status, errors: File.read!(errors)}
  end

  defp collect(port, output) do
    receive do
      {^port, {:data, data}} -> collect(port, output <> data)
      {^port, {:exit_status, status}} -> {output, status}
    end
  end

  defp shells, do: for(shell <- ["/bin/bash", "/bin/zsh"], File.exists?(shell), flag <- ["-c", "-lc"], do: [shell, flag]) ++ [["/bin/sh", "-c"]]

  test "in every shell a harness may use, a test command is refused with the reason and any other call is the real program's", ctx do
    for shell <- shells() do
      refused = run(ctx, shell ++ ["suite test --filter 'A B'"])
      assert {shell, refused.status, refused.output} == {shell, 1, ""}
      assert refused.errors =~ "run_tests"
      assert TestCommandWrappers.take_refusals(ctx.folder) == ["suite test --filter 'A B'"]

      built = run(ctx, shell ++ ["suite build --product 'A B'"])
      assert {shell, built.status, built.output} == {shell, 0, "real suite\n<build>\n<--product>\n<A B>\n"}
    end

    assert TestCommandWrappers.take_refusals(ctx.folder) == []
  end

  test "what makes a call a test is its leading words, its options before them aside", ctx do
    for command <- [
          "python3 -m unittest discover",
          "python3 -u -W error -m unittest",
          "go -C host_agent test ./...",
          "pytest",
          "pytest -q tests/a.py",
          "sh ./scripts/ci/retry-test.sh",
          "sh -x macos/scripts/ci/retry-test.sh",
          "mise exec swift@6 -- swift test",
          "mise x -- sh scripts/ci/retry-test.sh"
        ] do
      assert {command, run(ctx, ["/bin/sh", "-c", command]).status} == {command, 1}
      assert TestCommandWrappers.take_refusals(ctx.folder) == [command]
    end

    for command <- [
          "python3 -c 'print(1)' -m unittest",
          "python3 tool.py -m unittest",
          "python3 -m http.server",
          "python3",
          "go vet ./...",
          "go help test",
          "swift test --help",
          "pytest --version",
          "mise exec -- swift build",
          "mise exec swift",
          "mise install"
        ] do
      assert %{status: 0, output: "real " <> _rest} = run(ctx, ["/bin/sh", "-c", command]), command
    end

    assert run(ctx, ["/bin/sh", "-c", "sh -c 'echo plain shell'"]).output == "plain shell\n"
    assert TestCommandWrappers.take_refusals(ctx.folder) == []
  end

  test "the real program gets the call unchanged: its input, its arguments, its status, the caller's variables", ctx do
    assert run(ctx, ["/bin/sh", "-c", "printf 'a\\nb' | swift input 'two  words' '' '*'"]).output == "real swift\n<input>\n<two  words>\n<>\n<*>\na\nb"
    assert run(ctx, ["/bin/sh", "-c", "swift status"]).status == 7
    assert run(ctx, ["/bin/sh", "-c", "folder=mine swift folder"]).output =~ "\nmine\n"
  end

  test "a signal sent to the call reaches the real program", ctx do
    script = "swift wait >pid & child=$!; while ! grep -q '^[0-9]' pid 2>/dev/null; do sleep 0.02; done; kill -TERM $child; wait $child; echo $? $child; tail -1 pid"
    assert [status_and_child, real] = ctx |> run(["/bin/sh", "-c", script]) |> Map.fetch!(:output) |> String.split("\n", trim: true)
    assert status_and_child == "143 #{real}"
  end

  test "a script that calls a test program is refused there, and the script goes on as it would on a failure", ctx do
    executable!(Path.join(ctx.root, "ci.sh"), "#!/usr/bin/env bash\nswift build\nswift test || echo 'tests failed'\n")
    result = run(ctx, ["./ci.sh"])
    assert result.output == "real swift\n<build>\ntests failed\n"
    assert TestCommandWrappers.take_refusals(ctx.folder) == ["swift test"]
  end

  test "a program the machine lacks is not found, as without its wrapper, until it is there", ctx do
    File.rm!(Path.join(ctx.bin, "pytest"))
    assert run(ctx, ["/bin/bash", "-lc", "command -v pytest || echo none"]).output == "none\n"
    # `sh -c` keeps the PATH the session started with: the wrapper itself says so there.
    assert %{status: 127, errors: "go: command not found\n"} = run(ctx, ["/bin/sh", "-c", "go vet"], "/usr/bin:/bin")
  end

  test "the zsh startup files read the user's own first", ctx do
    if File.exists?("/bin/zsh") do
      File.write!(Path.join(ctx.home, ".zshenv"), "export MINE=env\nPATH=/somewhere:$PATH\n")
      File.write!(Path.join(ctx.home, ".zprofile"), "export MINE=$MINE+profile\n")
      assert run(ctx, ["/bin/zsh", "-lc", "echo $MINE; command -v swift"]).output == "env+profile\n#{ctx.folder}/swift/swift\n"
    end
  end

  test "Claude Code's file reads the runtimes' file, then puts the wrappers first", ctx do
    env = TestCommandWrappers.session_env(ctx.folder, ctx.path)
    assert File.read!(env["CLAUDE_ENV_FILE"]) =~ Runtimes.env_file()
    command = ~s(PATH=#{ctx.bin}:/usr/bin:/bin; . "$CLAUDE_ENV_FILE" && command -v swift)
    assert run(ctx, ["/bin/bash", "-c", command]).output == "#{ctx.folder}/swift/swift\n"
  end

  test "the session's PATH leads with the wrappers of the programs this machine has", ctx do
    path = TestCommandWrappers.session_env(ctx.folder, "/rest")["PATH"]
    assert String.ends_with?(path, ":/rest")
    assert path =~ Path.join(ctx.folder, "sh")
  end

  test "refusals come oldest first; what is no refusal's file is left", ctx do
    refusals = Path.join(ctx.folder, "refusals")
    for {name, command, time} <- [{"2", "go test", 1_000}, {"1", "pytest", 2_000}], do: write_refusal!(Path.join(refusals, "#{name}.refused"), command, time)
    File.write!(Path.join(refusals, "3.part"), "swift")
    File.mkdir_p!(Path.join(refusals, "4.refused"))
    assert TestCommandWrappers.take_refusals(ctx.folder) == ["go test", "pytest"]
    assert Path.wildcard(Path.join(refusals, "*.part")) != []
    assert TestCommandWrappers.take_refusals(Path.join(ctx.root, "none")) == []
  end

  defp write_refusal!(path, command, time) do
    File.write!(path, command |> String.split() |> Enum.map_join(&(&1 <> <<0>>)))
    File.touch!(path, time)
  end

  test "no command writes nothing; a folder that cannot be written says why", ctx do
    none = Path.join(ctx.root, "none")
    assert TestCommandWrappers.place(none, []) == :ok
    refute File.exists?(none)
    File.write!(Path.join(ctx.root, "file"), "")
    assert TestCommandWrappers.place(Path.join(ctx.root, "file/under"), @commands) == {:error, "not a directory"}
  end
end
