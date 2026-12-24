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
    %{program: "sh", arguments: ["scripts/ci/retry-test.sh"]},
    %{program: "make", arguments: ["smoke"]},
    %{program: "./gradlew", arguments: ["test"], dir: "android"},
    %{program: "scripts/launcher_test.sh", arguments: [], dir: "."},
    %{program: "./{odd}", arguments: ["test"], dir: nil}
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
    for program <- ~w(swift suite python3 go pytest mise make xcrun) do
      executable!(Path.join(bin, program), """
      #!/bin/sh
      echo "real #{program}"
      for argument in "$@"; do echo "<$argument>"; done
      case "$1" in input) cat ;; status) exit 7 ;; folder) echo "$folder" ;; wait) echo "$$"; while :; do sleep 0.05; done ;; esac
      """)
    end

    :ok = TestCommandWrappers.place(folder, @commands, root, nil)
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
    folders = for program <- ~w(swift suite python3 go pytest sh mise make xcrun), do: Path.join(ctx.folder, program)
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

  # A machine's `sh` is bash or dash (Debian, Ubuntu). Each of them this machine has is `sh` in turn, with
  # the options `sh` is started with: those both take, and those of bash alone, which dash exits 2 on.
  defp each_sh(ctx, both, of_bash, check) do
    sh = Path.join(ctx.bin, "sh")

    for {shell, options} <- [{"/bin/bash", both ++ of_bash}, {"/bin/dash", both}], File.exists?(shell) do
      File.ln_s!(shell, sh)
      for option <- options, do: check.({shell, option}, option)
      File.rm!(sh)
    end
  end

  test "in every shell a harness may use, a test command is refused with the reason and any other call is the real program's", ctx do
    # Debian's profile sets the PATH anew: the user's own adds the folder of their programs again.
    File.write!(Path.join(ctx.home, ".bash_profile"), "PATH=#{ctx.bin}:$PATH\n")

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
          "mise x -- sh scripts/ci/retry-test.sh",
          "mise exec -- python3 -u -m unittest",
          "xcrun swift test",
          "xcrun --sdk macosx -v swift test --filter A",
          "xcrun -r swift test",
          "make -C macos smoke"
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
          "mise install",
          "make -n smoke",
          "make smoke --dry-run",
          "make -C macos -sn smoke",
          "go test -list . ./...",
          "go test -list=. ./...",
          "go test ./... --list=Add",
          "pytest --collect-only",
          "swift test list",
          "xcrun swift build",
          "xcrun --find swift test",
          "xcrun --show-sdk-path",
          "xcrun simctl test",
          "xcrun --sdk"
        ] do
      assert %{status: 0, output: "real " <> _rest} = run(ctx, ["/bin/sh", "-c", command]), command
    end

    assert run(ctx, ["/bin/sh", "-c", "sh -c 'echo plain shell'"]).output == "plain shell\n"
    assert TestCommandWrappers.take_refusals(ctx.folder) == []
  end

  test "a word that is an option's value, or the tests' own argument, makes no call one that runs nothing", ctx do
    for command <- ["swift test --filter list", "swift test --filter=list", "go test ./... -run list", "go test ./... -args -n"] do
      assert %{status: 1, output: ""} = run(ctx, ["/bin/sh", "-c", command]), command
    end
  end

  test "a shell that only checks a script runs none of it", ctx do
    File.mkdir_p!(Path.join(ctx.root, "scripts/ci"))
    executable!(Path.join(ctx.root, "scripts/ci/retry-test.sh"), "echo ran\n")

    each_sh(ctx, ["-n", "-en", "-e -n"], ["--posix -n"], fn started, flags ->
      checked = run(ctx, ["/bin/bash", "-c", "sh #{flags} scripts/ci/retry-test.sh"])
      assert {started, checked} == {started, %{status: 0, output: "", errors: ""}}
    end)

    each_sh(ctx, ["-e", "-e -u"], ["--posix -e"], fn started, flags ->
      command = "sh #{flags} scripts/ci/retry-test.sh -n"
      refused = run(ctx, ["/bin/bash", "-c", command])
      assert {started, refused.status, TestCommandWrappers.take_refusals(ctx.folder)} == {started, 1, [command]}
    end)
  end

  # The system's own python3, which a login shell's profile puts before any wrapper.
  if File.exists?("/usr/bin/python3") do
    test "a login shell of `sh`, whose profile puts the system's programs first, refuses a test command too", ctx do
      # No `-u` or `-e`: they end the shell in a profile that reads an unset variable (as Ubuntu's may, under dash).
      both = ["sh -lc", "sh -l -c", "sh -C -o noglob -lc", "sh -lCo noglob -c", "env sh -lc"]
      of_bash = ["sh --login -c", "sh -C -o pipefail -lc", "sh -lCo pipefail -c"]

      each_sh(ctx, both, of_bash, fn started, start ->
        result = run(ctx, ["/bin/bash", "-c", "#{start} 'python3 -m unittest discover'"])
        assert {started, result.status, TestCommandWrappers.take_refusals(ctx.folder)} == {started, 1, ["python3 -m unittest discover"]}
      end)

      # The command is as it was given: its text, its name, its arguments, its status.
      script = ~s(echo "$0|$1|$2"; # a 'note'\nexit 5)

      each_sh(ctx, ["sh"], [], fn started, sh ->
        given = run(ctx, ["/bin/bash", "-c", ~s(#{sh} -lc "$0" name 'a b' -c), script])
        assert {started, given.output, given.status} == {started, "name|a b|-c\n", 5}
        read = run(ctx, ["/bin/bash", "-c", "echo 'echo a b' | #{sh} -l"])
        assert {started, read.output, read.status} == {started, "a b\n", 0}
      end)
    end

    test "bash and zsh given a socket as their input, as a harness does, refuse it in a login shell", ctx do
      for shell <- ["/bin/bash", "/bin/zsh"], File.exists?(shell) do
        # The child's input is one end of a socket pair.
        harness = "import socket, subprocess, sys; a, b = socket.socketpair(); sys.exit(subprocess.run(sys.argv[1:], stdin=b).returncode)"
        assert run(ctx, ["/usr/bin/python3", "-c", harness, shell, "-lc", "python3 -m unittest"]).status == 1, shell
        assert TestCommandWrappers.take_refusals(ctx.folder) == ["python3 -m unittest"]
      end
    end
  end

  test "a program the manifest names by its path is refused however that path is written, and becomes itself otherwise", ctx do
    File.mkdir_p!(Path.join(ctx.root, "android"))
    File.mkdir_p!(Path.join(ctx.root, "scripts"))
    for path <- ["android/gradlew", "scripts/launcher_test.sh"], do: executable!(Path.join(ctx.root, path), ~s(#!/bin/sh\necho "real $0 $*"\nexit 3\n))
    shells = for [shell | flags] <- shells(), shell != "/bin/sh", do: [shell | flags]

    for shell <- shells do
      for {command, refused} <- [
            {"cd android && ./gradlew test --tests 'A B'", "./gradlew test --tests 'A B'"},
            {"android/gradlew test", "android/gradlew test"},
            {"./android/gradlew -q test", "./android/gradlew -q test"},
            {"(#{ctx.root}/android/gradlew test) | cat; exit 1", "#{ctx.root}/android/gradlew test"},
            {"scripts/launcher_test.sh", "scripts/launcher_test.sh"},
            {"./scripts/launcher_test.sh x", "./scripts/launcher_test.sh x"}
          ] do
        assert %{status: 1, output: "", errors: errors} = run(ctx, shell ++ [command])
        assert errors =~ "run_tests"
        assert TestCommandWrappers.take_refusals(ctx.folder) == [refused]
      end

      # The shell that becomes it may give it its whole path.
      assert %{status: 3, output: output} = run(ctx, shell ++ ["cd android && ./gradlew assemble --info"])
      assert output =~ ~r{^real \S+/gradlew assemble --info$}
    end

    # `sh` has no function of such a name, and goes on without: the program is the real one there.
    assert %{status: 3, output: "real android/gradlew test\n"} = run(ctx, ["/bin/sh", "-c", "android/gradlew test"])
    assert %{status: 3, errors: ""} = run(ctx, ["/bin/bash", "-c", "sh -lc 'android/gradlew test'"])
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
    # `suite` is no system's program, where Linux may have a `go` or a `pytest` of its own.
    File.rm!(Path.join(ctx.bin, "suite"))
    assert run(ctx, ["/bin/bash", "-lc", "command -v suite || echo none"]).output == "none\n"
    # `sh -c` keeps the PATH the session started with: the wrapper itself says so there.
    assert %{status: 127, errors: "suite: command not found\n"} = run(ctx, ["/bin/sh", "-c", "suite build"])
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

  test "a login shell gets the agent's PATH back behind the wrappers, and any other keeps the one it is given", ctx do
    agents = Path.join(ctx.root, "agents")
    File.mkdir_p!(agents)
    # No profile's folders have it, so only the agent's PATH leads to it.
    # One name a call: dash's `command -v` reads only the first.
    executable!(Path.join(agents, "agents-own"), "#!/bin/sh\n")
    path = "#{ctx.bin}:/usr/bin:/bin"

    for [shell, flag] <- shells() do
      command = "SYMPHONY_AGENT_PATH=#{agents}:$PATH #{shell} #{flag} 'for name in agents-own swift; do command -v $name; done'"
      found = run(ctx, ["/bin/bash", "-c", command], path).output |> String.split("\n", trim: true)
      own = if flag == "-lc", do: [Path.join(agents, "agents-own")], else: []
      assert {shell, flag, found} == {shell, flag, own ++ ["#{ctx.folder}/swift/swift"]}
    end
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

  test "a refusal names the tools to call as the run's harness spells them", ctx do
    # Placed for no harness (the setup's), the refusal names each tool as Symphony defines it.
    assert run(ctx, ["/bin/sh", "-c", "suite test"]).errors =~ "Call the run_tests tool with the test files, or with single tests by the names list_tests gives."

    :ok = TestCommandWrappers.place(ctx.folder, @commands, ctx.root, "claude")
    refused = run(ctx, ["/bin/sh", "-c", "suite test"])
    assert refused.status == 1
    assert refused.errors =~ "Call the mcp__symphony__run_tests tool with the test files, or with single tests by the names mcp__symphony__list_tests gives."
  end

  test "no command writes nothing; a folder that cannot be written says why", ctx do
    none = Path.join(ctx.root, "none")
    assert TestCommandWrappers.place(none, [], ctx.root, nil) == :ok
    refute File.exists?(none)
    File.write!(Path.join(ctx.root, "file"), "")
    assert TestCommandWrappers.place(Path.join(ctx.root, "file/under"), @commands, ctx.root, nil) == {:error, "not a directory"}
  end
end
