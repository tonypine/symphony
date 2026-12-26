defmodule SymphonyElixir.AgentPythonTest do
  # The download is a `Req.Test` stand-in for GitHub's releases; the archives hold a `python3` that is
  # a shell script, whose digests the test pins in place of the real ones. Pillow's wheel is any bytes: the
  # stand-in `python3` is only asked to install it.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{AgentEnv, AgentPython, ClaudeCode, Codex, Opencode}

  @works "#!/bin/sh\nexit 0\n"

  setup do
    # A folder whose name a shell would split, were it not quoted.
    root = Path.join(System.tmp_dir!(), "agent's python #{System.unique_integer([:positive])}")
    home = Path.join(root, "home")
    File.mkdir_p!(home)
    on_exit(fn -> File.rm_rf(root) end)
    {version, release} = AgentPython.pinned()
    {pillow, _python, _digests} = AgentPython.pillow()
    %{root: root, home: home, folder: Path.join(root, "python-#{version}+#{release}+pillow-#{pillow}")}
  end

  defp bin(ctx), do: Path.join(ctx.folder, "python/bin")

  defp archive(python) do
    path = Path.join(System.tmp_dir!(), "agent-python-#{System.unique_integer([:positive])}.tgz")
    {:ok, tar} = :erl_tar.open(String.to_charlist(path), [:write, :compressed])
    script = path <> ".sh"
    File.write!(script, python)
    File.chmod!(script, 0o755)
    :ok = :erl_tar.add(tar, String.to_charlist(script), ~c"python/bin/python3", [])
    :ok = :erl_tar.close(tar)
    body = File.read!(path)
    Enum.each([path, script], &File.rm!/1)
    body
  end

  # `install/1`'s options with GitHub answering `answer`, and PyPI `:pillow`: each asked path is told to the test.
  defp opts(ctx, answer, changes \\ []) do
    pillow = Keyword.get(changes, :pillow, "a wheel")
    test = self()
    stub = {:agent_python, System.unique_integer([:positive])}

    Req.Test.stub(stub, fn conn ->
      send(test, {:downloaded, conn.request_path})

      respond(conn, if(conn.request_path =~ "/pillow/", do: pillow, else: answer))
    end)

    digest = if(is_binary(answer), do: sha256(answer), else: "")
    wheels = %{"test" => {"some_tag", Keyword.get(changes, :pillow_digest, sha256("a wheel"))}}
    archives = %{"test" => {"some-target", Keyword.get(changes, :digest, digest)}}
    [root: ctx.root, platform: "test", archives: archives, wheels: wheels, req_options: [plug: {Req.Test, stub}]]
  end

  defp respond(conn, {:status, status}), do: Plug.Conn.send_resp(conn, status, "")
  defp respond(conn, :unreachable), do: Req.Test.transport_error(conn, :econnrefused)
  defp respond(conn, body), do: Plug.Conn.send_resp(conn, 200, body)

  defp sha256(body), do: :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)

  test "the pinned Python is downloaded once with Pillow, checked, and takes the place of another version or one without it", ctx do
    {version, release} = AgentPython.pinned()
    {pillow, python, _digests} = AgentPython.pillow()
    old = Path.join(ctx.root, "python-#{version}+#{release}")
    File.mkdir_p!(old)
    records_install = "#!/bin/sh\ncase \"$*\" in *' install '*) for last; do :; done; cp \"$last\" \"$(dirname \"$0\")/installed\";; esac\n"

    assert AgentPython.install(opts(ctx, archive(records_install))) == {:ok, ctx.folder}
    assert_received {:downloaded, path}
    assert URI.decode(path) == "/astral-sh/python-build-standalone/releases/download/#{release}/cpython-#{version}+#{release}-some-target-install_only_stripped.tar.gz"
    assert_received {:downloaded, wheel}
    assert wheel == "/packages/#{python}/p/pillow/pillow-#{pillow}-#{python}-#{python}-some_tag.whl"
    assert File.read!(Path.join(bin(ctx), "installed")) == "a wheel"
    assert Path.wildcard(Path.join(ctx.folder, "*.whl")) == []
    assert {"", 0} = System.cmd(Path.join(bin(ctx), "python3"), [])
    refute File.exists?(old)

    assert AgentPython.install(opts(ctx, {:status, 500})) == {:ok, ctx.folder}
    refute_received {:downloaded, _path}
  end

  test "one that no longer works, and a startup file that changed, are put right", ctx do
    for {broken, mode} <- [{"#!/bin/sh\nexit 3\n", 0o755}, {@works, 0o644}] do
      File.mkdir_p!(bin(ctx))
      File.write!(Path.join(bin(ctx), "python3"), broken)
      File.chmod!(Path.join(bin(ctx), "python3"), mode)
      assert {:ok, _folder} = AgentPython.install(opts(ctx, archive(@works)))
      assert_received {:downloaded, _path}
    end

    path_file = Path.join(ctx.folder, "shell/path.sh")
    written = File.read!(path_file)
    File.write!(path_file, "old")
    assert {:ok, _folder} = AgentPython.install(opts(ctx, {:status, 500}))
    assert File.read!(path_file) == written
  end

  test "each failure says why, and nothing is kept", ctx do
    assert AgentPython.install(opts(ctx, "other bytes", digest: "0")) == {:error, "The Python download didn't match its checksum."}
    assert AgentPython.install(opts(ctx, {:status, 404})) == {:error, "Couldn't download Python: GitHub answered 404."}
    assert {:error, "Couldn't download Python: " <> _reason} = AgentPython.install(opts(ctx, :unreachable))
    assert {:error, "Couldn't unpack Python in " <> _reason} = AgentPython.install(opts(ctx, "not a tar"))
    assert AgentPython.install(opts(ctx, archive(@works), pillow: {:status, 404})) == {:error, "Couldn't download Pillow: PyPI answered 404."}
    assert AgentPython.install(opts(ctx, archive(@works), pillow_digest: "0")) == {:error, "The Pillow download didn't match its checksum."}
    assert AgentPython.install(opts(ctx, archive("#!/bin/sh\necho no; exit 3\n"))) == {:error, "Couldn't install Pillow: its python3 exits 3: no."}
    no_pictures = "#!/bin/sh\ncase \"$*\" in *PIL*) echo no; exit 3;; esac\n"
    assert AgentPython.install(opts(ctx, archive(no_pictures))) == {:error, "The Python download doesn't work here: its python3 exits 3: no."}
    assert Path.wildcard(Path.join(ctx.root, "python-*")) == []
    assert AgentPython.install(root: ctx.root, platform: "windows-amd64") == {:error, "Symphony has no Python for this machine (windows-amd64)."}
  end

  test "a folder it can't write is said", ctx do
    File.write!(ctx.folder <> ".partial", "")
    File.chmod!(ctx.root, 0o500)
    result = AgentPython.install(opts(ctx, archive(@works)))
    File.chmod!(ctx.root, 0o700)
    assert {:error, "Couldn't unpack Python in " <> _reason} = result

    File.rm!(ctx.folder <> ".partial")
    install!(ctx)
    File.rm_rf!(Path.join(ctx.folder, "shell"))
    File.write!(Path.join(ctx.folder, "shell"), "a file where the folder goes")
    assert {:error, "Couldn't write " <> _reason} = AgentPython.install(opts(ctx, {:status, 500}))
  end

  test "a Python that can't be moved into place is said", ctx do
    # `replace` removes what stands there; a folder that lets nothing go keeps it.
    kept = Path.join(ctx.folder, "kept")
    File.mkdir_p!(kept)
    File.write!(Path.join(kept, "file"), "")
    File.chmod!(kept, 0o500)
    result = AgentPython.install(opts(ctx, archive(@works)))
    File.chmod!(kept, 0o700)
    assert {:error, "Couldn't keep Python in " <> _reason} = result
  end

  test "a session whose Python can't be installed starts without it, and the log says why", ctx do
    log = capture_log(fn -> assert AgentPython.prepare_session_env(opts(ctx, {:status, 404})) == %{} end)
    assert log =~ "agent_python.unavailable"
    assert log =~ "GitHub answered 404"
    assert AgentPython.prepare_session_env(false) == %{}
    assert AgentPython.prefix_command("run", %{}) == "run"
  end

  # The python3 `argv` finds in a session's shell, over `path`, the PATH its harness gives it.
  defp python_found(ctx, argv, path) do
    env = opts(ctx, {:status, 500}) |> AgentPython.prepare_session_env() |> Map.merge(%{"HOME" => ctx.home, "PATH" => path})
    inherited = for {name, _value} <- System.get_env(), do: {name, nil}
    {output, _status} = System.cmd(hd(argv), tl(argv), env: inherited ++ Map.to_list(env))
    String.trim(output)
  end

  defp install!(ctx), do: {:ok, _folder} = AgentPython.install(opts(ctx, archive(@works)))

  test "every shell a harness starts finds it first; one given another Python keeps that", ctx do
    install!(ctx)
    own = Path.join(bin(ctx), "python3")
    # A profile of the user's own that puts its programs first, as Homebrew's line does.
    other = Path.join(ctx.home, "bin")
    File.mkdir_p!(other)
    File.write!(Path.join(other, "python3"), @works)
    File.chmod!(Path.join(other, "python3"), 0o755)
    for name <- [".bash_profile", ".zprofile"], do: File.write!(Path.join(ctx.home, name), ~s(PATH="$HOME/bin:$PATH"\n))

    path = "#{bin(ctx)}:/usr/bin:/bin"

    for shell <- ["/bin/bash", "/bin/zsh"], File.exists?(shell) do
      for option <- ["-c", "-lc"] do
        assert {shell, option, python_found(ctx, [shell, option, "command -v python3"], path)} == {shell, option, own}
      end

      # As in `mise exec python@3.12 -- bash -c …`, or in a virtual environment.
      assert python_found(ctx, [shell, "-c", "command -v python3"], "#{other}:#{path}") == Path.join(other, "python3")
      # Claude Code reads its file before each command, wherever its own shell put the folder.
      assert python_found(ctx, [shell, "-c", ~s(. "$CLAUDE_ENV_FILE"; command -v python3)], "#{other}:/usr/bin:/bin") == own
    end

    prefixed = AgentPython.prefix_command("command -v python3", AgentPython.prepare_session_env(opts(ctx, {:status, 500})))
    assert python_found(ctx, ["/bin/sh", "-lc", prefixed], path) == own
  end

  # A harness's stand-in: writes the python3 it finds on its PATH and in a login shell it starts, then `rest`.
  defp fake_harness!(ctx, rest) do
    fake = Path.join(ctx.root, "fake-harness")
    File.write!(fake, "#!/bin/sh\n{ command -v python3; /bin/bash -lc 'command -v python3'; } >\"$HOME/found\"\n#{rest}\n")
    File.chmod!(fake, 0o755)
    fake
  end

  defp session_python(ctx, module, kind, rest, start_opts \\ []) do
    install!(ctx)
    previous = Application.get_env(:symphony_elixir, :agent_python)
    Application.put_env(:symphony_elixir, :agent_python, opts(ctx, {:status, 500}))
    on_exit(fn -> Application.put_env(:symphony_elixir, :agent_python, previous) end)

    # The workflow's command is a shell line: the stand-in is reached by a link with a plain name.
    links = Path.join(System.tmp_dir!(), "agent-python-#{System.unique_integer([:positive])}")
    workspace = Path.join(links, "workspaces/MT-PY")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(links) end)
    command = Path.join(links, "harness")
    File.ln_s!(fake_harness!(ctx, rest), command)
    command = if kind == "codex", do: command <> " app-server", else: command
    workflow = [workspace_root: Path.dirname(workspace), agent_kind: kind, agent_command: command]
    write_workflow_file!(Workflow.workflow_file_path(), workflow)

    issue = %Issue{id: "issue-py", identifier: "MT-PY", title: "Python", state: "In Progress"}
    {:ok, session} = module.start_session(workspace, [issue: issue, extra_env: %{"HOME" => ctx.home}] ++ start_opts)
    assert {:ok, _result} = module.run_turn(session, "go", issue, [])
    module.stop_session(session)
    ctx.home |> Path.join("found") |> File.read!() |> String.split("\n", trim: true)
  end

  @claude_turn """
  echo '{"type":"system","subtype":"init","session_id":"s","cwd":"/tmp","tools":[],"mcp_servers":[],"model":"m","permissionMode":"default","apiKeySource":"env"}'
  echo '{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"Done.","session_id":"s","usage":{"input_tokens":1,"output_tokens":1}}'
  """

  test "a local Claude session has it, and one in a host's sandbox or with no shell does not", ctx do
    own = Path.join(bin(ctx), "python3")
    assert session_python(ctx, ClaudeCode.AppServer, "claude", @claude_turn) == [own, own]

    for other <- [[sandbox: :host_provided], [builtin_tools: false]] do
      refute own in session_python(ctx, ClaudeCode.AppServer, "claude", @claude_turn, other)
    end
  end

  test "a local Codex session has it", ctx do
    own = Path.join(bin(ctx), "python3")

    turn = """
    read -r line; echo '{"id":1,"result":{}}'
    read -r line; read -r line; echo '{"id":2,"result":{"thread":{"id":"t"}}}'
    read -r line; echo '{"id":3,"result":{"turn":{"id":"u","status":"inProgress","items":[]}}}'
    echo '{"method":"turn/completed"}'
    """

    assert session_python(ctx, Codex.AppServer, "codex", turn) == [own, own]
  end

  test "an OpenCode session has it", ctx do
    sandbox = Path.join(ctx.home, "sandbox")
    File.write!(sandbox, "#!/bin/sh\nshift 2\nexec \"$@\"\n")
    File.chmod!(sandbox, 0o755)
    Application.put_env(:symphony_elixir, :opencode_sandbox_opts, os_type: {:unix, :darwin}, executable: sandbox)
    previous_key = System.get_env("OPENCODE_API_KEY")
    System.put_env("OPENCODE_API_KEY", "oc-test-key")

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :opencode_sandbox_opts)
      restore_env("OPENCODE_API_KEY", previous_key)
    end)

    own = Path.join(bin(ctx), "python3")

    turn =
      ~s(cat >/dev/null; echo '{"type":"step_finish","sessionID":"s","part":{"type":"step-finish","reason":"stop","tokens":{"input":1,"output":1,"reasoning":0,"cache":{"read":0,"write":0}}}}')

    assert session_python(ctx, Opencode.AppServer, "opencode", turn) == [own, own]
  end

  test "Symphony's own environment, which its commands run with, never has it", ctx do
    install!(ctx)
    _env = AgentPython.prepare_session_env(opts(ctx, {:status, 500}))
    names = for {name, value} <- AgentEnv.build(), value != false, do: to_string(name)
    refute "CLAUDE_ENV_FILE" in names or "BASH_ENV" in names or "ZDOTDIR" in names
    refute System.get_env("PATH") =~ ctx.folder
  end

  test "it is where an agent's sandbox may read" do
    root = AgentPython.default_root()
    denied = Enum.map(SymphonyElixir.AgentSandboxConfig.deny_read_paths(), &Path.expand/1) ++ SymphonyElixir.AgentSandboxConfig.state_secret_paths()
    refute Enum.any?(denied, &String.starts_with?(root <> "/", &1 <> "/"))
  end

  test "it is the run image's and a Mac VM's Python, with the same Pillow" do
    {version, release} = AgentPython.pinned()
    digests = AgentPython.digests()
    {pillow, pillow_python, wheels} = AgentPython.pillow()
    for pinned <- [digests, wheels], do: assert(pinned |> Map.keys() |> Enum.sort() == ~w(darwin-amd64 darwin-arm64 linux-amd64 linux-arm64))
    assert [_whole, major, minor] = Regex.run(~r/^(\d+)\.(\d+)\./, version)
    assert pillow_python == "cp#{major}#{minor}"
    repository = Path.expand("../..", __DIR__)

    image = File.read!(Path.join(repository, "images/run/Dockerfile"))

    for {name, value} <- [VERSION: version, RELEASE: release, SHA256_AMD64: digests["linux-amd64"], SHA256_ARM64: digests["linux-arm64"]],
        do: assert(image =~ "ARG PYTHON_#{name}=#{value}\n")

    for {name, value} <- [VERSION: pillow, PYTHON: pillow_python, SHA256_AMD64: wheels["linux-amd64"], SHA256_ARM64: wheels["linux-arm64"]],
        do: assert(image =~ "ARG PILLOW_#{name}=#{value}\n")

    mac = File.read!(Path.join(repository, "host_agent/internal/sandbox/macuser/vmsetup.go"))
    for {name, value} <- [Version: version, Release: release, Digest: digests["darwin-arm64"]], do: assert(mac =~ ~r/agentPython#{name}\s+= "#{value}"/)
    for {name, value} <- [Version: pillow, Python: pillow_python, Digest: wheels["darwin-arm64"]], do: assert(mac =~ ~r/agentPillow#{name}\s+= "#{value}"/)
  end
end
