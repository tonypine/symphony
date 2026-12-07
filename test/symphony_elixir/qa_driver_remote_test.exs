defmodule SymphonyElixir.QaDriverRemoteTest do
  # A fake `ssh` on PATH runs each remote command locally, with HOME and PATH
  # pointing at a fake QA host, so the remote scripts run for real.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.{PathSafety, QaBuild, QaDriver}
  alias SymphonyElixir.QaBuild.Store
  alias SymphonyElixir.QaDriver.{Host, Remote}

  @app "macos/build/Demo.app"
  @symphony_mac "1A2B3C4D-0000-1111-2222-333344445555"
  @env ~w(PATH QA_FAKE_HOME QA_FAKE_BIN QA_FAKE_TRACE QA_FAKE_SSH_MODE QA_FAKE_SSH_OUTPUT QA_FAKE_SSH_STATUS QA_FAKE_AUTH_SOCK QA_FAKE_NO_DESKTOP)

  setup do
    File.mkdir_p!(System.tmp_dir!())
    {:ok, tmp} = PathSafety.canonicalize(System.tmp_dir!())
    root = Path.join(tmp, "qa-remote-#{System.unique_integer([:positive])}")
    bin = Path.join(root, "bin")
    qa_home = Path.join(root, "qa-home")
    File.mkdir_p!(bin)
    File.mkdir_p!(qa_home)

    saved = Map.new(@env, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)

      File.rm_rf(root)
    end)

    install_fakes!(bin)
    System.put_env("PATH", bin <> ":" <> System.get_env("PATH"))
    System.put_env("QA_FAKE_HOME", qa_home)
    System.put_env("QA_FAKE_BIN", Path.join(root, "qa-bin"))
    System.put_env("QA_FAKE_TRACE", Path.join(root, "ssh.trace"))
    Enum.each(~w(QA_FAKE_SSH_MODE QA_FAKE_SSH_OUTPUT QA_FAKE_SSH_STATUS QA_FAKE_AUTH_SOCK QA_FAKE_NO_DESKTOP), &System.delete_env/1)

    %{root: root, qa_home: qa_home, ssh_host: "qa@qa-vm-#{System.unique_integer([:positive])}"}
  end

  defp install_fakes!(bin) do
    qa_bin = Path.join(Path.dirname(bin), "qa-bin")
    File.mkdir_p!(qa_bin)

    write_script!(Path.join(bin, "ssh"), """
    #!/bin/sh
    printf '%s\\n' "$*" >> "$QA_FAKE_TRACE"
    case "${QA_FAKE_SSH_MODE:-run}" in
      fail) echo "ssh: connect to host qa-vm port 22: Connection refused"; exit 255 ;;
      output) printf '%s' "$QA_FAKE_SSH_OUTPUT"; exit "${QA_FAKE_SSH_STATUS:-0}" ;;
      hang) exec sleep 5 ;;
    esac
    for last; do :; done
    # The QA host's hardware UUID: another machine than the Symphony host's (`@symphony_mac`).
    case "$last" in *IOPlatformExpertDevice*) echo '  "IOPlatformUUID" = "99999999-8888-7777-6666-555544443333"'; exit 0 ;; esac
    eval "set -- $last"
    HOME="$QA_FAKE_HOME" XDG_CONFIG_HOME="$QA_FAKE_HOME/.config" SSH_AUTH_SOCK="${QA_FAKE_AUTH_SOCK:-}" PATH="$QA_FAKE_BIN:$PATH" exec sh -c "$3"
    """)

    # QA host tools: swiftc builds a helper that answers like the real one, and
    # only when it is built to run its commands directly over SSH.
    write_script!(Path.join(qa_bin, "swiftc"), """
    #!/bin/sh
    if [ -n "$QA_FAKE_SWIFTC_FAIL" ]; then echo "error: no such module"; exit 1; fi
    while [ $# -gt 0 ]; do
      case "$1" in -o) out=$2; shift ;; -D) defines="$defines $2"; shift ;; esac
      shift
    done
    case "$defines" in *SYMPHONY_QA_SSH*) ;; *) echo "error: not built with SYMPHONY_QA_SSH"; exit 1 ;; esac
    cat > "$out" <<'HELPER'
    #!/bin/sh
    case "$1" in
      permissions) echo '{"accessibility":true,"screen_recording":true}' ;;
      windows) echo '{"windows":[{"id":11,"title":"Settings","layer":0,"onscreen":true,"frame":{"x":0,"y":0,"w":548,"h":420}}]}' ;;
      ax-tree) echo '{"root":{"path":"","role":"AXApplication","children":[{"path":"0","role":"AXWindow","title":"Settings"}]},"nodes":2,"truncated":false}' ;;
      screenshot) printf 'png-from-qa-host' > "$4"; echo '{"ok":true}' ;;
      ax-ping) echo '{"ok":true,"responding":true}' ;;
      hover) echo '{"ok":true,"hovered":{"x":120,"y":200},"settled":true}' ;;
      drag) printf '{"ok":true,"via":"hid","from":"%s","to":"%s","hold_ms":%s,"steps":%s}\\n' "$3" "$4" "$5" "$6" ;;
      scroll) printf '{"ok":true,"scrolled":"%s","amount":"%s","moved":{"x":0,"y":120}}\\n' "$3" "$4" ;;
    esac
    HELPER
    chmod +x "$out"
    """)

    write_script!(Path.join(qa_bin, "plutil"), "#!/bin/sh\nprintf 'Demo\\n'\n")

    # clang and codesign for the appearance library: the library records the source it was built
    # from, so a test can check the real source arrived.
    write_script!(Path.join(qa_bin, "clang"), """
    #!/bin/sh
    if [ -n "$QA_FAKE_CLANG_FAIL" ]; then echo "error: clang failed"; exit 1; fi
    while [ $# -gt 0 ]; do
      case "$1" in -o) out=$2; shift ;; *.m) source=$1 ;; esac
      shift
    done
    { echo "dylib from"; cat "$source"; } > "$out"
    """)

    write_script!(Path.join(qa_bin, "codesign"), "#!/bin/sh\nexit 0\n")

    # The desktop user's session: sudo and launchctl say how they were called, then run the rest
    # as the QA user here; the desktop user's id is 502.
    write_script!(Path.join(qa_bin, "id"), """
    #!/bin/sh
    if [ "$*" != "-u symphony-desktop" ]; then exec /usr/bin/id "$@"; fi
    if [ -n "$QA_FAKE_NO_DESKTOP" ]; then echo "id: symphony-desktop: no such user" >&2; exit 1; fi
    echo 502
    """)

    write_script!(Path.join(qa_bin, "sudo"), """
    #!/bin/sh
    printf 'sudo %s\\n' "$1 $2 $3 $4" >> "$QA_FAKE_TRACE.desktop"
    [ "$1" = -n ] && shift
    [ "$1" = -u ] && shift 2
    exec "$@"
    """)

    write_script!(Path.join(qa_bin, "launchctl"), """
    #!/bin/sh
    printf 'launchctl %s\\n' "$1 $2" >> "$QA_FAKE_TRACE.desktop"
    [ "$1" = asuser ] && shift 2
    exec "$@"
    """)
  end

  defp desktop_trace, do: File.read!(System.get_env("QA_FAKE_TRACE") <> ".desktop")

  defp write_script!(path, body) do
    File.write!(path, body)
    File.chmod!(path, 0o755)
  end

  defp trace, do: File.read!(System.get_env("QA_FAKE_TRACE"))

  @app_script ~s(echo "qa root $SYMPHONY_BAR_QA_ROOT secret ${LINEAR_API_KEY:-none} openrouter $SYMPHONY_QA_OPENROUTER_URL")

  defp git_worktree!(root, app_script \\ @app_script) do
    worktree = Path.join(root, "worktree")
    File.mkdir_p!(worktree)
    {_output, 0} = System.cmd("git", ["init", "--quiet", worktree])
    File.write!(Path.join(worktree, "app.sh"), "#!/bin/sh\n#{app_script}\nexec sleep 30\n")

    File.write!(Path.join(worktree, "build.sh"), """
    #!/bin/sh
    mkdir -p macos/build/Demo.app/Contents/MacOS
    printf '<plist/>' > macos/build/Demo.app/Contents/Info.plist
    cp app.sh macos/build/Demo.app/Contents/MacOS/Demo
    chmod +x macos/build/Demo.app/Contents/MacOS/Demo
    echo "built on $HOME"
    """)

    File.write!(Path.join(worktree, ".gitignore"), "macos/build/\nqa-evidence/\n")
    identity = ["-c", "user.name=QA", "-c", "user.email=qa@example.com"]
    {_output, 0} = System.cmd("git", ["-C", worktree, "add", "."])
    {_output, 0} = System.cmd("git", ["-C", worktree | identity] ++ ["commit", "--quiet", "-m", "init"])
    worktree
  end

  # The QA pre-build, running for real on the fake QA host: the builder `qa_build` asks, with its
  # build made by `SymphonyElixir.QaBuild.Store` through SSH in the worktree's repository. Returns
  # the driver options of the pass of ticket TP-1 on `repo_key`.
  defp start_prebuild!(root, ssh_host, worktree) do
    repo_key = "remote-#{System.unique_integer([:positive])}"
    prepare = fn _operator_home, _canary -> Remote.prepare(ssh_host, Path.join(root, "operator"), Path.join(root, "no-canary")) end
    host = fn worker_host -> Map.put(Remote.host(worker_host), :prepare, prepare) end
    plan = %{worker_host: ssh_host, build: "sh build.sh", app: @app, build_timeout_ms: 60_000}

    start_supervised!(
      {QaBuild,
       plan: fn ^repo_key -> {:ok, plan} end, workspace: fn ^repo_key, "TP-1" -> {:ok, worktree} end, build: fn job, [] -> Store.build(job, host: host, local_uuid: fn -> {:ok, @symphony_mac} end) end}
    )

    [repo_key: repo_key, ticket: %{identifier: "TP-1", issue_id: "issue-1"}]
  end

  describe "QaDriver with a worker_host" do
    test "builds, launches, reads and captures the app on the QA host", %{root: root, qa_home: qa_home, ssh_host: ssh_host} do
      worktree = git_worktree!(root)

      # The fake QA host runs as this user; point the isolation checks elsewhere.
      prepare = fn _operator_home, _canary -> Remote.prepare(ssh_host, Path.join(root, "operator"), Path.join(root, "no-canary")) end

      prebuild = start_prebuild!(root, ssh_host, worktree)

      {:ok, driver} =
        QaDriver.start_link(
          [
            worktree: worktree,
            worker_host: ssh_host,
            local_uuid: fn -> {:ok, @symphony_mac} end,
            playbook: %{kind: "macos_app", build: "sh build.sh", app: @app},
            host: %{prepare: prepare}
          ] ++ prebuild
        )

      %{host_dir: run_dir, scratch_dir: scratch_dir} = GenServer.call(driver, :config)
      {:ok, qa_home} = PathSafety.canonicalize(qa_home)
      assert String.starts_with?(run_dir, Path.join(qa_home, ".symphony-qa/runs/run."))
      assert File.stat!(run_dir).mode |> Bitwise.band(0o777) == 0o700
      assert trace() =~ "-o BatchMode=yes -o LogLevel=ERROR -T #{ssh_host} bash -lc"

      # The pass asks for the build of its HEAD and waits: Symphony builds it in the repository's kept
      # checkout on the QA host, stores the app by tree, and the pass copies that into its run directory.
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
      assert {:ok, %{"exit_status" => 0, "prebuilt" => true, "app" => @app}} = result
      {tree, 0} = System.cmd("git", ["-C", worktree, "rev-parse", "HEAD^{tree}"])
      store = Path.join(qa_home, ".symphony-qa/store/#{prebuild[:repo_key]}")
      assert File.regular?(Path.join([store, "builds", String.trim(tree), "Demo.app/Contents/MacOS/Demo"]))
      assert File.regular?(Path.join([store, "work", @app, "Contents/MacOS/Demo"]))
      refute File.exists?(Path.join(store, "build.pid"))
      refute File.exists?(Path.join(run_dir, "src"))
      refute File.exists?(Path.join(worktree, "macos/build"))

      # Crash reports are read on the QA host; one from before the launch is not this app's.
      reports = Path.join(qa_home, "Library/Logs/DiagnosticReports")
      File.mkdir_p!(reports)
      File.write!(Path.join(reports, "Demo-2026-10-01-090000.ips"), "{}")

      {result, log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert {:ok, %{"pid" => pid, "qa_mode" => true}} = result
      assert log =~ "executable=#{run_dir}/builds/"

      assert {:ok, %{"healthy" => true, "running" => true, "responding" => true, "crash_reports" => []}} =
               QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid})

      for name <- ["Demo-2026-10-06-120000.ips", "DemoHelper-2026-10-06-120000.ips", "Other-2026-10-06-120000.ips"],
          do: File.write!(Path.join(reports, name), "{}")

      assert {:ok, %{"healthy" => false, "crash_reports" => ["Demo-2026-10-06-120000.ips"], "problems" => [problem]}} =
               QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid, "page" => "Settings"})

      assert problem ==
               ~s(New crash report \(page "Settings"\) in ~/Library/Logs/DiagnosticReports on the QA host: Demo-2026-10-06-120000.ips.)

      assert {:ok, %{"root" => %{"children" => [%{"title" => "Settings"}]}}} = QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid})
      assert File.read!(Path.join(run_dir, "helper/symphony-qa-driver.swift")) == Host.helper_source()
      refute File.exists?(Path.join(qa_home, ".symphony-qa/helper"))

      assert {:ok, %{"files" => [%{"path" => "qa-evidence/settings.png", "window_id" => 11}]}} =
               QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "settings"})

      assert File.read!(Path.join(worktree, "qa-evidence/settings.png")) == "png-from-qa-host"
      refute File.exists?(Path.join(run_dir, "window-11.png"))

      assert {:ok, %{"quit" => true, "output" => app_output}} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      assert app_output =~ "qa root #{run_dir}/app-root secret none openrouter http://127.0.0.1:"

      # The app's SSH session forwards the URL's port on the QA host back to the stub.
      [_line, remote_port] = Regex.run(~r{openrouter http://127\.0\.0\.1:(\d+)/api}, app_output)
      %{stub: %{port: stub_port}} = :sys.get_state(driver)
      assert trace() =~ "-R 127.0.0.1:#{remote_port}:127.0.0.1:#{stub_port} -o BatchMode=yes -o LogLevel=ERROR -o ExitOnForwardFailure=yes -T"

      # A fixture the agent wrote on the Symphony host becomes a file the QA user opens.
      fixture = Path.join(worktree, "qa-evidence/qa-config/symphony.yml")
      File.mkdir_p!(Path.dirname(fixture))
      File.write!(fixture, "repos: []\n")
      assert {:ok, %{"path" => remote_path}} = QaDriver.call_tool(driver, "qa_put_file", %{"local_path" => "qa-evidence/qa-config/symphony.yml"})
      assert remote_path == Path.join(run_dir, "files/symphony.yml")
      assert {:ok, {"repos: []\n", 0}} = Remote.cmd(ssh_host, "/bin/sh", ["-c", ~s(test -f "$1" && cat "$1"), "sh", remote_path], [])

      QaDriver.stop(driver)
      refute File.exists?(run_dir)
      refute File.exists?(scratch_dir)
    end

    # On the fake QA host `localhost` is this host, so the forwards are only
    # traced; the app still reaches the stub the way it does on a QA VM, at
    # `http://localhost:<port>` for a port from QA_HOST_PORTS.
    test "forwards the host ports for the pass, so the app reaches a stub on this host at localhost", %{root: root, ssh_host: ssh_host} do
      prepare = fn _operator_home, _canary -> Remote.prepare(ssh_host, Path.join(root, "operator"), Path.join(root, "no-canary")) end
      worktree = Path.join(root, "worktree")
      File.mkdir_p!(worktree)

      prebuild = start_prebuild!(root, ssh_host, worktree)

      {{:ok, driver}, log} =
        with_log(fn ->
          QaDriver.start_link(
            [
              worktree: worktree,
              worker_host: ssh_host,
              local_uuid: fn -> {:ok, @symphony_mac} end,
              playbook: %{build: "sh build.sh", app: @app},
              host: %{prepare: prepare}
            ] ++ prebuild
          )
        end)

      assert {:ok, [port | _rest] = ports} = QaDriver.host_ports(driver)
      assert log =~ "QA driver forwards host ports=#{Enum.join(ports, ",")} to the QA host"

      forwards = Enum.map_join(ports, " ", &"-R #{&1}:127.0.0.1:#{&1}")

      assert trace() =~
               "#{forwards} -o BatchMode=yes -o LogLevel=ERROR -o ExitOnForwardFailure=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=3 -T #{ssh_host}"

      stub = serve_stub(port, ~s({"jobs":[{"title":"QA stub job"}]}))
      git_worktree!(root, "curl -s --noproxy '*' --max-time 5 http://localhost:#{port}/api/jobs; echo")
      {{:ok, %{"exit_status" => 0}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
      {{:ok, %{"pid" => pid}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)

      assert_receive {:stub_request, ^stub, "GET /api/jobs HTTP/1.1"}, 5_000
      wait_until(fn -> Enum.any?(:sys.get_state(driver).apps, fn {_pid, app} -> app.output =~ "QA stub job" end) end)
      assert {:ok, %{"output" => output}} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      assert output =~ ~s({"jobs":[{"title":"QA stub job"}]})

      # The tunnel's session ends with the pass.
      {:os_pid, ssh_pid} = Port.info(:sys.get_state(driver).tunnel, :os_pid)
      QaDriver.stop(driver)
      wait_until(fn -> elem(System.cmd("kill", ["-0", "#{ssh_pid}"], stderr_to_stdout: true), 1) != 0 end)
    end

    test "copies api_fixtures into the run directory and launches the app on the copy", %{root: root, ssh_host: ssh_host} do
      fixtures = Path.join(root, "worktree/macos/Tests/Fixtures/director-app/running/api/v1")
      File.mkdir_p!(fixtures)
      File.write!(Path.join(fixtures, "overview.json"), ~s({"running":2}))
      log_request = ~s(mkdir -p "$SYMPHONY_BAR_QA_ROOT"; echo '{"method":"POST","path":"/api/v1/refresh"}' >> "$SYMPHONY_BAR_QA_ROOT/api-requests.jsonl")
      worktree = git_worktree!(root, ~s(#{log_request}; echo "fixtures $SYMPHONY_BAR_QA_API_FIXTURES"; cat "$SYMPHONY_BAR_QA_API_FIXTURES/api/v1/overview.json"; echo))
      prepare = fn _operator_home, _canary -> Remote.prepare(ssh_host, Path.join(root, "operator"), Path.join(root, "no-canary")) end

      {:ok, driver} =
        QaDriver.start_link(
          [
            worktree: worktree,
            worker_host: ssh_host,
            local_uuid: fn -> {:ok, @symphony_mac} end,
            playbook: %{build: "sh build.sh", app: @app},
            host: %{prepare: prepare}
          ] ++ start_prebuild!(root, ssh_host, worktree)
        )

      %{host_dir: run_dir} = GenServer.call(driver, :config)
      {{:ok, %{"exit_status" => 0}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)

      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => "macos/Tests/Fixtures/director-app/running"}) end)
      assert {:ok, %{"pid" => pid, "api_fixtures" => copy}} = result
      assert String.starts_with?(copy, run_dir <> "/api-fixtures-")
      assert File.read!(Path.join(copy, "api/v1/overview.json")) == ~s({"running":2})

      wait_until(fn -> Enum.any?(:sys.get_state(driver).apps, fn {_pid, app} -> app.output =~ ~s({"running":2}) end) end)
      assert {:ok, %{"output" => output}} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      assert output =~ "fixtures #{copy}\n"

      # The app's request log is read back from its QA root on the QA host, and taken away.
      assert QaDriver.call_tool(driver, "qa_api_requests", %{}) ==
               {:ok, %{"requests" => [%{"method" => "POST", "path" => "/api/v1/refresh"}], "dropped" => 0, "root" => 1}}

      assert QaDriver.call_tool(driver, "qa_api_requests", %{}) == {:ok, %{"requests" => [], "dropped" => 0, "root" => 1}}

      QaDriver.stop(driver)
      refute File.exists?(run_dir)
    end

    test "gives each fresh_root launch its own QA root on the QA host, where the app records its own first run", %{root: root, ssh_host: ssh_host} do
      # Stands in for the app's first-run record (settings.plist) and its request log.
      first_run = ~S"""
      if [ -f "$SYMPHONY_BAR_QA_ROOT/settings.plist" ]; then echo "settings seen in $SYMPHONY_BAR_QA_ROOT"; else echo recorded > "$SYMPHONY_BAR_QA_ROOT/settings.plist"; echo "first run in $SYMPHONY_BAR_QA_ROOT"; fi
      echo "{\"root\":\"$SYMPHONY_BAR_QA_ROOT\"}" >> "$SYMPHONY_BAR_QA_ROOT/api-requests.jsonl"
      """

      worktree = git_worktree!(root, first_run)
      prepare = fn _operator_home, _canary -> Remote.prepare(ssh_host, Path.join(root, "operator"), Path.join(root, "no-canary")) end
      opts = [worktree: worktree, worker_host: ssh_host, playbook: %{build: "sh build.sh", app: @app}, host: %{prepare: prepare}]
      {:ok, driver} = QaDriver.start_link(opts ++ start_prebuild!(root, ssh_host, worktree))
      %{host_dir: run_dir} = GenServer.call(driver, :config)
      {{:ok, %{"exit_status" => 0}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)

      launch_and_quit = fn args ->
        {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", args) end)
        assert {:ok, %{"pid" => pid, "root" => number}} = result
        wait_until(fn -> Enum.any?(:sys.get_state(driver).apps, fn {app_pid, app} -> app_pid == pid and app.output =~ " in " end) end)
        assert {:ok, %{"output" => output}} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
        {number, String.trim(output)}
      end

      assert launch_and_quit.(%{}) == {1, "first run in #{run_dir}/app-root"}
      assert launch_and_quit.(%{"fresh_root" => true}) == {2, "first run in #{run_dir}/qa-root-2"}
      assert launch_and_quit.(%{"fresh_root" => true}) == {3, "first run in #{run_dir}/qa-root-3"}
      assert launch_and_quit.(%{"root" => 2}) == {2, "settings seen in #{run_dir}/qa-root-2"}

      # Each root's request log holds only its own apps' requests.
      root_two = %{"root" => "#{run_dir}/qa-root-2"}
      assert QaDriver.call_tool(driver, "qa_api_requests", %{}) == {:ok, %{"requests" => [root_two, root_two], "dropped" => 0, "root" => 2}}

      assert QaDriver.call_tool(driver, "qa_api_requests", %{"root" => 3}) ==
               {:ok, %{"requests" => [%{"root" => "#{run_dir}/qa-root-3"}], "dropped" => 0, "root" => 3}}

      assert QaDriver.call_tool(driver, "qa_api_requests", %{"root" => 1}) ==
               {:ok, %{"requests" => [%{"root" => "#{run_dir}/app-root"}], "dropped" => 0, "root" => 1}}

      QaDriver.stop(driver)
      refute File.exists?(run_dir)
    end

    test "drags, waits and checks the app on the QA host, and crops and measures its pictures here", %{root: root, ssh_host: ssh_host} do
      worktree = git_worktree!(root)
      prepare = fn _operator_home, _canary -> Remote.prepare(ssh_host, Path.join(root, "operator"), Path.join(root, "no-canary")) end
      test = self()
      sleep = fn ms -> send(test, {:slept, ms}) && :ok end
      opts = [worktree: worktree, worker_host: ssh_host, local_uuid: fn -> {:ok, @symphony_mac} end]
      opts = opts ++ [playbook: %{build: "sh build.sh", app: @app}, host: %{prepare: prepare}, sleep: sleep]
      {:ok, driver} = QaDriver.start_link(opts ++ start_prebuild!(root, ssh_host, worktree))
      %{host_dir: run_dir} = GenServer.call(driver, :config)
      {{:ok, %{"exit_status" => 0}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
      {{:ok, %{"pid" => pid}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)

      # The helper on the QA host makes the drag, over SSH.
      assert QaDriver.call_tool(driver, "qa_drag", %{"pid" => pid, "from" => %{"path" => "0.2"}, "to" => %{"x" => 300, "y" => 40}, "steps" => 12}) ==
               {:ok, %{"ok" => true, "via" => "hid", "from" => "0.2", "to" => "300,40", "hold_ms" => 150, "steps" => 12}}

      assert trace() =~ "drag"

      # The wait is Symphony's; the check reads the QA host's crash reports and pings the app there.
      assert {:ok, %{"healthy" => true, "responding" => true, "waited_seconds" => 30}} =
               QaDriver.call_tool(driver, "qa_wait_check", %{"pid" => pid, "seconds" => 30, "page" => "Home"})

      assert_received {:slept, 30_000}

      # A picture the pass saved is on this host, so the crop and the measure never reach the QA host.
      black_box = fn x, y -> if x in 4..9 and y in 2..7, do: <<0, 0, 0, 255>>, else: <<255, 255, 255, 255>> end
      rgba = for y <- 0..9, x <- 0..19, into: <<>>, do: black_box.(x, y)
      File.mkdir_p!(Path.join(worktree, "qa-evidence"))
      File.write!(Path.join(worktree, "qa-evidence/home.png"), QaDriver.Picture.encode(20, 10, rgba, 2))
      traced = trace()

      assert {:ok, %{"path" => "qa-evidence/home-crop.png", "scale" => 4}} =
               QaDriver.call_tool(driver, "qa_crop", %{"path" => "qa-evidence/home.png", "name" => "home-crop", "x" => 2, "y" => 1, "width" => 3, "height" => 3})

      edges = [%{"x" => 0, "y" => 0, "width" => 10, "height" => 5, "side" => "left"}, %{"x" => 0, "y" => 0, "width" => 10, "height" => 5, "side" => "left"}]
      assert {:ok, %{"aligned" => true, "offset" => 0.0}} = QaDriver.call_tool(driver, "qa_measure", %{"path" => "home.png", "edges" => edges})
      assert trace() == traced

      {:ok, _quit} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      QaDriver.stop(driver)
      refute File.exists?(run_dir)
    end

    test "reads the app's element report on the QA host: lists, scrolls to and measures named elements, and the state after a wait",
         %{root: root, ssh_host: ssh_host} do
      worktree = git_worktree!(root)
      prepare = fn _operator_home, _canary -> Remote.prepare(ssh_host, Path.join(root, "operator"), Path.join(root, "no-canary")) end
      test = self()

      sleep = fn ms ->
        send(test, {:slept, ms})
        Process.get(:report_after_sleep, fn -> :ok end).()
        :ok
      end

      opts = [worktree: worktree, worker_host: ssh_host, local_uuid: fn -> {:ok, @symphony_mac} end]
      opts = opts ++ [playbook: %{build: "sh build.sh", app: @app}, host: %{prepare: prepare}, sleep: sleep]
      {:ok, driver} = QaDriver.start_link(opts ++ start_prebuild!(root, ssh_host, worktree))
      %{host_dir: run_dir} = GenServer.call(driver, :config)
      {{:ok, %{"exit_status" => 0}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
      {{:ok, %{"pid" => pid}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)

      # The app writes its report into its QA root on the QA host, as QA mode does.
      report_file = Path.join([run_dir, "app-root", "elements", "#{pid}.json"])
      window = %{"number" => 7, "title" => "Symphony", "frame" => %{"x" => 0, "y" => 25, "w" => 1000, "h" => 500}, "key" => true}

      write_report = fn elements ->
        state = %{"page" => "overview", "page_title" => "Home", "ticket" => nil, "selected" => [], "focused" => ["recently-done-head"]}
        report = %{"version" => 1, "at" => "2026-11-25T15:00:00Z", "pid" => pid, "windows" => [window], "state" => state, "elements" => elements, "names" => []}
        File.mkdir_p!(Path.dirname(report_file))
        File.write!(report_file, Jason.encode!(report))
      end

      row = fn name, y, visible ->
        frame = %{"x" => 100, "y" => y, "w" => 800, "h" => 32}
        %{"name" => name, "frame" => frame, "visible" => visible, "window" => 7, "parts" => %{}}
      end

      assert {:error, {:qa_tool, "qa_elements_missing", _message}} = QaDriver.call_tool(driver, "qa_elements", %{"pid" => pid})

      write_report.([row.("recently-done-head", 100, true), row.("done-row-TP-1", 900, false)])
      assert {:ok, %{"count" => 2, "state" => %{"focused" => ["recently-done-head"]}}} = QaDriver.call_tool(driver, "qa_elements", %{"pid" => pid})
      # The copy read over SSH is taken away; the app's own report stays.
      assert File.exists?(report_file)
      assert Path.wildcard(Path.join(run_dir, "elements-*.json")) == []

      Process.put(:report_after_sleep, fn -> write_report.([row.("recently-done-head", -20, false), row.("done-row-TP-1", 140, true)]) end)
      assert {:ok, %{"name" => "done-row-TP-1", "scrolls" => 1}} = QaDriver.call_tool(driver, "qa_scroll_to", %{"pid" => pid, "name" => "done-row-TP-1"})
      assert trace() =~ "scroll"
      assert_received {:slept, 400}

      assert {:ok, %{"gap" => %{"y" => 128.0}, "aligned" => ["center_x", "left", "right"]}} =
               QaDriver.call_tool(driver, "qa_measure_elements", %{"pid" => pid, "a" => "recently-done-head", "b" => "done-row-TP-1"})

      assert {:ok, %{"healthy" => true, "app_state" => %{"page" => "overview", "focused" => ["recently-done-head"]}}} =
               QaDriver.call_tool(driver, "qa_wait_check", %{"pid" => pid, "seconds" => 5})

      {:ok, _quit} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      QaDriver.stop(driver)
      refute File.exists?(run_dir)
    end

    # TP-1678: qa_hover returns the cursor the app reports in its QA root on the QA host.
    test "hovers on the QA host and returns the cursor the app reports there", %{root: root, ssh_host: ssh_host} do
      worktree = git_worktree!(root)
      prepare = fn _operator_home, _canary -> Remote.prepare(ssh_host, Path.join(root, "operator"), Path.join(root, "no-canary")) end
      opts = [worktree: worktree, worker_host: ssh_host, local_uuid: fn -> {:ok, @symphony_mac} end]
      opts = opts ++ [playbook: %{build: "sh build.sh", app: @app}, host: %{prepare: prepare}, sleep: fn _ms -> :ok end]
      {:ok, driver} = QaDriver.start_link(opts ++ start_prebuild!(root, ssh_host, worktree))
      %{host_dir: run_dir} = GenServer.call(driver, :config)
      {{:ok, %{"exit_status" => 0}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
      {{:ok, %{"pid" => pid}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)

      assert {:ok, %{"cursor" => nil, "cursor_source" => "no_report"}} = QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "x" => 120, "y" => 200})

      # The app writes its cursor report into its QA root on the QA host, as QA mode does.
      report_file = Path.join([run_dir, "app-root", "cursor", "#{pid}.json"])
      recorded = %{"cursor" => "i_beam", "element" => "settings-row-name", "frame" => %{"x" => 100, "y" => 190, "w" => 300, "h" => 24}}
      report = %{"version" => 1, "at" => "2026-11-25T17:00:00Z", "pid" => pid, "pointer" => %{"x" => 120, "y" => 200}, "cursor" => "i_beam"}
      File.mkdir_p!(Path.dirname(report_file))
      File.write!(report_file, Jason.encode!(Map.merge(report, %{"element" => "settings-row-name", "source" => "recorded", "recorded" => recorded})))

      assert {:ok, %{"hovered" => %{"x" => 120}, "cursor" => "i_beam", "cursor_element" => "settings-row-name", "cursor_source" => "recorded", "cursor_settled" => true}} =
               QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "x" => 120, "y" => 200})

      assert trace() =~ "hover"
      # The copy read over SSH is taken away; the app's own report stays.
      assert File.exists?(report_file)
      assert Path.wildcard(Path.join(run_dir, "cursor-*.json")) == []

      {:ok, _quit} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      QaDriver.stop(driver)
    end

    test "refuses a QA host that runs as the operator", %{root: root, ssh_host: ssh_host} do
      worktree = Path.join(root, "worktree")
      File.mkdir_p!(worktree)

      # The fake QA host runs as this user, so it can read Symphony's canary.
      prepare = fn _operator_home, canary -> Remote.prepare(ssh_host, Path.join(root, "operator"), canary) end

      {{:ok, driver}, log} =
        with_log(fn ->
          QaDriver.start_link(
            worktree: worktree,
            worker_host: ssh_host,
            local_uuid: fn -> {:ok, @symphony_mac} end,
            playbook: %{build: "make", app: @app},
            host: %{prepare: prepare}
          )
        end)

      assert log =~ "QA driver refused worker_host=#{ssh_host}"
      assert {:error, {:qa_tool, "qa_worker_unsafe", message}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert message =~ "can read Symphony's private state, so it runs as the operator"
      assert message =~ "verdict `blocked`"
      QaDriver.stop(driver)
    end
  end

  describe "prepare/3" do
    test "creates a private run directory on a clean QA host", %{root: root, ssh_host: ssh_host} do
      %{prepare: prepare} = Remote.host(ssh_host)
      assert {:ok, dir} = prepare.(Path.join(root, "operator"), Path.join(root, "no-canary"))
      assert File.dir?(Path.join(dir, "app-root"))
      assert File.dir?(Path.join(dir, "builds"))
      assert File.stat!(dir).mode |> Bitwise.band(0o777) == 0o700

      Remote.cleanup(ssh_host, dir)
      refute File.exists?(dir)
    end

    test "lists every way the QA host could reach credentials", %{root: root, qa_home: qa_home, ssh_host: ssh_host} do
      operator = Path.join(root, "operator")
      File.mkdir_p!(Path.join(operator, ".ssh"))
      File.mkdir_p!(Path.join(operator, ".config/gh"))
      File.write!(Path.join(operator, ".config/gh/hosts.yml"), "token")
      File.mkdir_p!(Path.join(operator, "Library/Keychains"))
      File.write!(Path.join(operator, "Library/Keychains/login.keychain-db"), "")
      canary = Path.join(root, "canary")
      File.write!(canary, "")

      File.mkdir_p!(Path.join(qa_home, ".ssh"))
      File.write!(Path.join(qa_home, ".ssh/id_ed25519"), "key")
      File.write!(Path.join(qa_home, ".ssh/id_ed25519.pub"), "pub")
      File.mkdir_p!(Path.join(qa_home, ".config/gh"))
      File.write!(Path.join(qa_home, ".config/gh/hosts.yml"), "token")
      File.write!(Path.join(qa_home, ".gitconfig"), "[credential]\n\thelper = store\n")
      System.put_env("QA_FAKE_AUTH_SOCK", "/tmp/agent.sock")

      assert {:error, {:unsafe, problems}} = Remote.prepare(ssh_host, operator, canary)

      assert problems ==
               "can open the operator's ~/.ssh; can read the operator's ~/.config/gh/hosts.yml; " <>
                 "can read the operator's login Keychain; can read Symphony's private state, so it runs as the operator; " <>
                 "has a private key ~/.ssh/id_ed25519; has GitHub CLI credentials in ~/.config/gh; " <>
                 "has a global git credential helper; has a forwarded SSH agent"

      refute File.exists?(Path.join(qa_home, ".symphony-qa"))
    end

    test "skips the operator paths when the QA host shares the operator's home path", %{root: root, qa_home: qa_home, ssh_host: ssh_host} do
      File.mkdir_p!(Path.join(qa_home, ".ssh"))
      File.write!(Path.join(qa_home, ".ssh/authorized_keys"), "pub")
      assert {:ok, _dir} = Remote.prepare(ssh_host, qa_home, Path.join(root, "no-canary"))
    end

    test "reports an unreachable or misbehaving host", %{root: root, ssh_host: ssh_host} do
      System.put_env("QA_FAKE_SSH_MODE", "fail")
      assert {:error, {:unreachable, message}} = Remote.prepare(ssh_host, root, root)
      assert message =~ "status 255"
      assert message =~ "Connection refused"

      System.put_env("QA_FAKE_SSH_MODE", "output")
      System.put_env("QA_FAKE_SSH_OUTPUT", "symphony-qa-dir:/etc\n")
      assert {:error, {:unreachable, _message}} = Remote.prepare(ssh_host, root, root)

      System.put_env("QA_FAKE_SSH_OUTPUT", String.duplicate("x", 600) <> "end")
      System.put_env("QA_FAKE_SSH_STATUS", "1")
      assert {:error, {:unreachable, "ssh exited with status 1: …" <> rest}} = Remote.prepare(ssh_host, root, root)
      assert byte_size(rest) == 500
      assert String.ends_with?(rest, "end")

      System.put_env("PATH", Path.join(root, "empty"))
      assert {:error, {:unreachable, ":ssh_not_found"}} = Remote.prepare(ssh_host, root, root)
    end
  end

  describe "host functions" do
    test "cmd runs in a directory with quoted arguments", %{root: root, ssh_host: ssh_host} do
      dir = Path.join(root, "work dir")
      File.mkdir_p!(dir)
      %{cmd: cmd} = Remote.host(ssh_host)

      assert {:ok, {output, 0}} = cmd.("/bin/sh", ["-c", ~s(pwd; printf '%s|' "$@"), "sh", "it's", "a b", "$HOME"], cd: dir, timeout_ms: 5_000)
      assert output =~ "work dir\nit's|a b|$HOME|"

      assert {:ok, {_output, 125}} = cmd.("/bin/true", [], cd: Path.join(root, "missing"), timeout_ms: 5_000)
      assert {:ok, {"ok\n", 0}} = cmd.("/bin/sh", ["-c", "echo ok"], [])
    end

    test "call_helper runs the driver in the desktop user's GUI session, as that user; cmd runs as the QA user", %{root: root, ssh_host: ssh_host} do
      %{call_helper: call_helper, cmd: cmd} = Remote.host(ssh_host)

      assert {:ok, {"a b|\n", 0}} = call_helper.("/bin/sh", ["-c", ~s(printf '%s|' "$@"; echo), "sh", "a b"], cd: root, timeout_ms: 5_000)
      session = "sudo -n launchctl asuser 502\nlaunchctl asuser 502\nsudo -n -u symphony-desktop /bin/sh\n"
      assert desktop_trace() == session

      assert {:ok, {"ok\n", 0}} = cmd.("/bin/sh", ["-c", "echo ok"], [])
      assert desktop_trace() == session

      # A QA host without the desktop user runs nothing.
      System.put_env("QA_FAKE_NO_DESKTOP", "1")
      assert {:ok, {_output, 125}} = call_helper.("/bin/echo", ["never"], timeout_ms: 5_000)
      assert desktop_trace() == session
    end

    test "cmd adds only the remote env to the command's environment", %{ssh_host: ssh_host} do
      %{cmd: cmd} = Remote.host(ssh_host)
      opts = [env: [{~c"LOCAL_ONLY", ~c"secret"}], remote_env: [{"QA_HOST_PORTS", "50001,50002,50003"}], timeout_ms: 5_000]

      assert {:ok, {"50001,50002,50003|\n", 0}} = cmd.("/bin/sh", ["-c", ~s(echo "$QA_HOST_PORTS|$LOCAL_ONLY")], opts)
    end

    test "ship unpacks a tar into a fresh directory", %{root: root, ssh_host: ssh_host} do
      source = Path.join(root, "source")
      File.mkdir_p!(Path.join(source, "lib"))
      File.write!(Path.join(source, "lib/app.swift"), "print(1)")
      tar = Path.join(root, "src.tar")
      {_output, 0} = System.cmd("tar", ["-c", "-f", tar, "-C", source, "lib"])
      dest = Path.join(root, "remote-src")
      File.mkdir_p!(dest)
      File.write!(Path.join(dest, "stale"), "old")

      assert :ok = Remote.ship(ssh_host, tar, dest)
      assert File.read!(Path.join(dest, "lib/app.swift")) == "print(1)"
      refute File.exists?(Path.join(dest, "stale"))

      File.write!(tar, "not a tar")
      assert {:error, "exit " <> _rest} = Remote.ship(ssh_host, tar, dest)

      System.put_env("PATH", Path.join(root, "empty"))
      assert {:error, ":ssh_not_found"} = Remote.ship(ssh_host, tar, dest)
    end

    test "put writes a file into the run directory's files/ and replaces an earlier copy", %{root: root, ssh_host: ssh_host} do
      {:ok, dir} = Remote.prepare(ssh_host, Path.join(root, "operator"), Path.join(root, "no-canary"))
      file = Path.join(root, "fixture")
      bytes = :crypto.strong_rand_bytes(100_000)
      File.write!(file, bytes)

      assert {:ok, path} = Remote.put(ssh_host, file, dir, "symphony.yml")
      assert path == Path.join(dir, "files/symphony.yml")
      assert File.read!(path) == bytes
      assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600

      File.write!(file, "v2")
      %{put: put} = Remote.host(ssh_host)
      assert {:ok, ^path} = put.(file, dir, "symphony.yml")
      assert File.read!(path) == "v2"
      assert File.ls!(Path.join(dir, "files")) == ["symphony.yml"]

      assert {:error, "/tmp/elsewhere/files/a is not a file in a run directory"} = Remote.put(ssh_host, file, "/tmp/elsewhere", "a")
      assert {:error, _message} = Remote.put(ssh_host, file, dir, "../escape")

      # The local shell's status for a failed redirect differs: 1 in bash, 2 in dash.
      assert {:error, "exit " <> rest} = Remote.put(ssh_host, Path.join(root, "missing"), dir, "missing.yml")
      assert rest =~ "No such file"
      refute File.exists?(Path.join(dir, "files/missing.yml"))

      File.mkdir_p!(Path.join(dir, "files/taken"))
      File.write!(Path.join(dir, "files/taken/x"), "")
      assert {:error, "exit 1: " <> _rest} = Remote.put(ssh_host, file, dir, "taken")
      assert File.ls!(Path.join(dir, "files")) |> Enum.sort() == ["symphony.yml", "taken"]

      System.put_env("QA_FAKE_SSH_MODE", "output")
      System.put_env("QA_FAKE_SSH_OUTPUT", "nothing useful\n")
      assert {:error, "the QA host did not confirm the copy"} = Remote.put(ssh_host, file, dir, "a.yml")

      System.put_env("PATH", Path.join(root, "empty"))
      assert {:error, ":ssh_not_found"} = Remote.put(ssh_host, file, dir, "a.yml")
    end

    test "helper compiles into each run directory and reports failures", %{root: root, ssh_host: ssh_host} do
      %{prepare: prepare, helper: helper} = Remote.host(ssh_host)
      {:ok, dir} = prepare.(Path.join(root, "operator"), Path.join(root, "no-canary"))
      {:ok, other_dir} = prepare.(Path.join(root, "operator"), Path.join(root, "no-canary"))

      assert {:ok, path} = helper.(dir)
      assert path == Path.join(dir, "helper/symphony-qa-driver")
      assert File.regular?(path)
      assert {:ok, other_path} = Remote.helper(ssh_host, other_dir)
      assert other_path == Path.join(other_dir, "helper/symphony-qa-driver")

      # A build that replaced one pass's helper does not reach another pass.
      File.write!(path, "#!/bin/sh\necho forged\n")
      assert {:ok, ^path} = Remote.helper(ssh_host, dir)
      refute File.read!(other_path) =~ "forged"

      assert {:error, {:not_a_run_dir, "/tmp/elsewhere"}} = Remote.helper(ssh_host, "/tmp/elsewhere")

      System.put_env("QA_FAKE_SWIFTC_FAIL", "1")
      on_exit(fn -> System.delete_env("QA_FAKE_SWIFTC_FAIL") end)
      File.rm!(other_path)
      assert {:error, {:swiftc_failed, 1, output}} = Remote.helper(ssh_host, other_dir)
      assert output =~ "no such module"

      System.put_env("QA_FAKE_SSH_MODE", "output")
      System.put_env("QA_FAKE_SSH_OUTPUT", "nothing useful\n")
      assert {:error, {:swiftc_failed, 0, "nothing useful\n"}} = Remote.helper(ssh_host, dir)

      System.put_env("PATH", "/nonexistent")
      assert {:error, :ssh_not_found} = Remote.helper(ssh_host, dir)
    end

    test "appearance_library builds into each run directory and reports failures", %{root: root, ssh_host: ssh_host} do
      %{prepare: prepare, appearance_library: library} = Remote.host(ssh_host)
      {:ok, dir} = prepare.(Path.join(root, "operator"), Path.join(root, "no-canary"))
      {:ok, other_dir} = prepare.(Path.join(root, "operator"), Path.join(root, "no-canary"))

      assert {:ok, path} = library.(dir)
      assert path == Path.join(dir, "appearance/symphony-qa-appearance.dylib")
      {source, _build} = Host.appearance_source()
      assert File.read!(path) == "dylib from\n" <> source

      # Built once per pass: a later launch reuses it.
      File.write!(path, "built earlier")
      assert {:ok, ^path} = Remote.appearance_library(ssh_host, dir)
      assert File.read!(path) == "built earlier"

      assert {:error, {:not_a_run_dir, "/tmp/elsewhere"}} = Remote.appearance_library(ssh_host, "/tmp/elsewhere")

      System.put_env("QA_FAKE_CLANG_FAIL", "1")
      on_exit(fn -> System.delete_env("QA_FAKE_CLANG_FAIL") end)
      assert {:error, {:appearance_build_failed, 1, output}} = Remote.appearance_library(ssh_host, other_dir)
      assert output =~ "clang failed"
      assert File.ls!(Path.join(other_dir, "appearance")) |> Enum.sort() == ["build-appearance.sh", "symphony-qa-appearance.m"]

      System.put_env("QA_FAKE_SSH_MODE", "output")
      System.put_env("QA_FAKE_SSH_OUTPUT", "nothing useful\n")
      assert {:error, {:appearance_build_failed, 0, "nothing useful\n"}} = Remote.appearance_library(ssh_host, dir)

      System.put_env("PATH", "/nonexistent")
      assert {:error, :ssh_not_found} = Remote.appearance_library(ssh_host, dir)
    end

    test "read copies a regular file back and removes it", %{root: root, ssh_host: ssh_host} do
      file = Path.join(root, "shot.png")
      bytes = :crypto.strong_rand_bytes(5_000)
      File.write!(file, bytes)

      assert {:ok, ^bytes} = Remote.read(ssh_host, file)
      refute File.exists?(file)
      assert {:error, :unreadable} = Remote.read(ssh_host, file)

      File.ln_s!(Path.join(root, "qa-home"), file)
      assert {:error, :unreadable} = Remote.read(ssh_host, file)
      refute File.exists?(file)

      System.put_env("PATH", Path.join(root, "empty"))
      assert {:error, :ssh_not_found} = Remote.read(ssh_host, file)
    end

    test "launch returns the app's PID and its output; kill stops it", %{root: root, ssh_host: ssh_host} do
      app = Path.join(root, "app.sh")
      write_script!(app, "#!/bin/sh\necho \"root=$SYMPHONY_BAR_QA_ROOT unset=${DROPPED:-none} args=$*\"\nexec sleep 30\n")

      env = [{"SYMPHONY_BAR_QA_ROOT", root}, {~c"DROPPED", false}]
      assert {:ok, port, pid} = Remote.launch(ssh_host, app, cd: root, env: env, args: ["-NSRequiresAquaSystemAppearance", "YES"])
      assert_receive {^port, {:data, data}}, 5_000
      assert data =~ "root=#{root} unset=none args=-NSRequiresAquaSystemAppearance YES"

      assert :ok = Remote.kill(ssh_host, pid)
      assert_receive {^port, {:exit_status, _status}}, 5_000
      assert :ok = Remote.kill(ssh_host, pid)

      # The app runs in the desktop user's GUI session, and is stopped as that user.
      assert desktop_trace() ==
               "sudo -n launchctl asuser 502\nlaunchctl asuser 502\nsudo -n -u symphony-desktop /bin/sh\n" <>
                 "sudo -n -u symphony-desktop /bin/sh\nsudo -n -u symphony-desktop /bin/sh\n"

      assert {:ok, port, _pid} = Remote.launch(ssh_host, "/bin/echo", cd: root, args: ["release", "pair with spaces"])
      assert collect_port_data(port, "") == "release pair with spaces\n"
    end

    test "launch reports a host that exits or never answers", %{root: root, ssh_host: ssh_host} do
      assert {:error, message} = Remote.launch(ssh_host, "/bin/true", cd: Path.join(root, "missing"))
      assert message =~ "status 125"

      System.put_env("QA_FAKE_SSH_MODE", "output")
      System.put_env("QA_FAKE_SSH_OUTPUT", "banner\nsymphony-qa-pid:4242\n")
      assert {:ok, port, 4242} = Remote.launch(ssh_host, "/bin/true", [])
      assert_receive {^port, {:exit_status, 0}}, 5_000

      System.put_env("QA_FAKE_SSH_MODE", "hang")
      assert {:error, :timeout} = Remote.launch(ssh_host, "/bin/true", timeout_ms: 200)

      System.put_env("PATH", Path.join(root, "empty"))
      assert {:error, :ssh_not_found} = Remote.launch(ssh_host, "/bin/true", [])
    end

    test "tunnel reports a port the QA host refuses, a failed session and a host that never answers", %{root: root, ssh_host: ssh_host} do
      System.put_env("QA_FAKE_SSH_MODE", "output")
      System.put_env("QA_FAKE_SSH_OUTPUT", "Error: remote port forwarding failed for listen port 50001\n")
      System.put_env("QA_FAKE_SSH_STATUS", "255")

      assert {:error, {:port_taken, "ssh exited with status 255: Error: remote port forwarding failed for listen port 50001"}} =
               Remote.tunnel(ssh_host, [50_001])

      System.put_env("QA_FAKE_SSH_MODE", "fail")
      assert {:error, {:failed, message}} = Remote.tunnel(ssh_host, [50_001])
      assert message =~ "status 255: ssh: connect to host qa-vm port 22: Connection refused"

      System.put_env("QA_FAKE_SSH_MODE", "hang")
      assert {:error, {:failed, "the QA host did not open the forwards within 200 ms"}} = Remote.tunnel(ssh_host, [50_001], timeout_ms: 200)

      System.put_env("PATH", Path.join(root, "empty"))
      assert {:error, {:failed, ":ssh_not_found"}} = Remote.tunnel(ssh_host, [50_001])
    end

    test "hold_desktop holds the desktop lock the host agent's desktop jobs take, until its port closes", %{root: root, ssh_host: ssh_host} do
      lock = Path.join(root, "symphony-desktop.lock")
      assert {:ok, held} = Remote.hold_desktop(ssh_host, lock_file: lock)
      assert File.read!(lock) =~ "pid="

      # A second holder (a desktop job's) waits; here past its wait, so it is refused and says why.
      assert {:error, message} = Remote.hold_desktop(ssh_host, lock_file: lock, wait_minutes: 0.01)
      assert message =~ "the QA host's desktop lock was not taken (exit 75)"
      assert message =~ "Desktop busy"

      # Free again once the first session ends: the next holder waits out the moment that takes.
      Port.close(held)
      assert {:ok, again} = Remote.hold_desktop(ssh_host, lock_file: lock, wait_minutes: 0.1)
      Port.close(again)
    end

    test "hold_desktop reports a failed session, a host that never answers and no ssh", %{root: root, ssh_host: ssh_host} do
      System.put_env("QA_FAKE_SSH_MODE", "fail")
      %{hold_desktop: hold} = Remote.host(ssh_host)
      assert {:error, message} = hold.()
      assert message =~ "(exit 255): ssh: connect to host qa-vm port 22: Connection refused"

      System.put_env("QA_FAKE_SSH_MODE", "hang")
      assert {:error, "the QA host's desktop lock was not taken within 200 ms"} = Remote.hold_desktop(ssh_host, timeout_ms: 200)

      System.put_env("PATH", Path.join(root, "empty"))
      assert {:error, ":ssh_not_found"} = Remote.hold_desktop(ssh_host)
    end

    test "cleanup removes only run directories", %{root: root, ssh_host: ssh_host} do
      assert :ok = Remote.cleanup(ssh_host, root)
      assert File.dir?(root)
    end
  end

  # A one-request HTTP server on 127.0.0.1:`port`, standing in for the stub a
  # QA agent serves; it reports the request line to the test.
  defp serve_stub(port, body) do
    test = self()
    ref = make_ref()
    {:ok, listen} = :gen_tcp.listen(port, [:binary, ip: {127, 0, 0, 1}, active: false, packet: :line])

    stub =
      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listen, 10_000)
        {:ok, line} = :gen_tcp.recv(socket, 0, 5_000)
        send(test, {:stub_request, ref, String.trim(line)})
        :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}")
        :gen_tcp.close(socket)
        :gen_tcp.close(listen)
      end)

    on_exit(fn -> Process.exit(stub, :kill) end)
    ref
  end

  defp wait_until(fun, attempts \\ 200) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition never held")
      true -> Process.sleep(25) && wait_until(fun, attempts - 1)
    end
  end

  defp collect_port_data(port, acc) do
    receive do
      {^port, {:data, data}} -> collect_port_data(port, acc <> data)
      {^port, {:exit_status, _status}} -> acc
    after
      5_000 -> acc
    end
  end
end
