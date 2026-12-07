defmodule SymphonyElixir.QaDriverTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.{AgentEnv, Artifacts, Config, Paths, PathSafety, QaDriver, RunStore, TicketEvents}
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.QaDriver.{DevServerLease, Host, Picture, ReleasePair}

  @app "macos/build/Demo.app"
  # The first line of the release pair's build script, which unlocks the keychain and runs make.
  @pair_build "# Symphony QA release pair build"
  @helper "/fake/symphony-qa-driver"
  @appearance_library "/fake/symphony-qa-appearance.dylib"
  # The `IOPlatformUUID`s of the Symphony Mac and of the QA VM.
  @symphony_mac "1A2B3C4D-0000-1111-2222-333344445555"
  @qa_vm "99999999-8888-7777-6666-555544443333"

  # Stands in for the QA agent's gh stub: it sends the test each call's form
  # fields and answers `api` calls with the default branch, anything else with a
  # 404.
  defmodule GhStub do
    @behaviour Plug

    import Plug.Conn

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, test: test) do
      {:ok, body, conn} = read_body(conn)
      fields = body |> URI.query_decoder() |> Enum.to_list()
      args = for {"arg", arg} <- fields, do: arg
      send(test, {:gh_call, :proplists.get_value("argc", fields), args})

      case args do
        ["api" | _rest] -> send_resp(conn, 200, "main\n")
        _other -> send_resp(conn, 404, "gh stub: no answer for #{Enum.join(args, " ")}\n")
      end
    end
  end

  setup do
    File.mkdir_p!(System.tmp_dir!())
    {:ok, tmp} = PathSafety.canonicalize(System.tmp_dir!())
    root = Path.join(tmp, "qa-driver-test-#{System.unique_integer([:positive])}")
    worktree = Path.join(root, "worktree")
    File.mkdir_p!(worktree)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root, worktree: worktree}
  end

  # A fake QA VM. Its run directory is a real temporary directory, so what the
  # driver copies there (the shipped worktree, bundles, fixtures, checkouts,
  # captures) can be read back: the build writes the bundle, the bundle script
  # copies it into `builds/`, plutil names its executable, the helper answers
  # from `helper_replies` (through `cmd`, so tests see every helper call as a
  # `{:cmd, @helper, args, opts}` message), and its screenshot command writes
  # the file it is given. `ioreg` names another machine than this one.
  defp host(overrides \\ %{}) do
    test = self()
    replies = replies(overrides)

    cmd = fn
      "/usr/sbin/ioreg", _args, _opts ->
        Map.get(overrides, :ioreg, ioreg(@qa_vm))

      executable, args, opts ->
        send(test, {:cmd, executable, args, opts})
        Map.get(overrides, :cmd, &default_cmd(&1, &2, &3, replies)).(executable, args, opts)
    end

    %{
      cmd: cmd,
      call_helper: cmd,
      launch:
        Map.get(overrides, :launch, fn executable, opts ->
          port = Port.open({:spawn, "cat"}, [:binary])
          pid = System.unique_integer([:positive]) + 100_000
          send(test, {:launched, executable, opts, port, pid})
          {:ok, port, pid}
        end),
      kill: fn pid -> send(test, {:killed, pid}) && :ok end,
      helper: Map.get(overrides, :helper, fn _dir -> {:ok, @helper} end),
      appearance_library:
        Map.get(overrides, :appearance_library, fn _dir ->
          send(test, :appearance_library)
          {:ok, @appearance_library}
        end),
      read: &take_file/1,
      prepare: fn _operator_home, _canary -> {:ok, run_dir!()} end,
      ship: &unpack/2,
      put: &put_copy/3,
      tunnel: fn _ports -> open_tunnel() end,
      hold_desktop: fn -> {:ok, nil} end,
      cleanup: fn dir -> File.rm_rf!(dir) && :ok end
    }
  end

  defp run_dir! do
    dir = Path.join(System.tmp_dir!(), "qa-run-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "app-root"))
    File.mkdir_p!(Path.join(dir, "builds"))
    {:ok, dir} = PathSafety.canonicalize(dir)
    dir
  end

  # As `Remote.read/2`: a regular file, removed once read.
  defp take_file(path) do
    with {:ok, %File.Stat{type: :regular}} <- File.lstat(path),
         {:ok, bytes} <- File.read(path) do
      File.rm!(path)
      {:ok, bytes}
    else
      _other -> {:error, :unreadable}
    end
  end

  # As `Remote.ship/3`: the tar unpacked into a fresh directory. A faked
  # `git archive` writes no tar, which ships an empty tree.
  defp unpack(tar, dest) do
    File.rm_rf!(dest)
    File.mkdir_p!(dest)
    if File.exists?(tar), do: :ok = :erl_tar.extract(String.to_charlist(tar), cwd: String.to_charlist(dest))
    :ok
  end

  defp put_copy(local, dir, name) do
    dest = Path.join([dir, "files", name])
    File.mkdir_p!(Path.dirname(dest))
    File.cp!(local, dest)
    {:ok, dest}
  end

  # Stands in for the tunnel's SSH session: it prints a line as `ssh` may, then
  # runs until its stdin closes, or exits when the test writes a line to it.
  defp open_tunnel, do: {:ok, Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", "exec 2>/dev/null; echo warning; read line; exit 3"]])}

  defp replies(overrides) do
    Map.merge(
      %{
        "permissions" => {~s({"accessibility":true,"screen_recording":true}), 0},
        "windows" =>
          {Jason.encode!(%{
             windows: [
               %{id: 11, title: "Settings", layer: 0, onscreen: true, frame: %{x: 0, y: 0, w: 548, h: 88}},
               %{id: 12, title: "", layer: 25, onscreen: true, frame: %{x: 0, y: 0, w: 24, h: 24}},
               %{id: 13, title: "Hidden", layer: 0, onscreen: false, frame: %{x: 0, y: 0, w: 400, h: 300}}
             ]
           }), 0},
        "ax-tree" => {~s({"root":{"path":"","role":"AXApplication"},"nodes":1,"truncated":false}), 0},
        "ax-press" => {~s({"ok":true,"element":{"path":"0.1","role":"AXButton"}}), 0},
        "ax-set-value" => {~s({"ok":true,"element":{"path":"0.2","role":"AXTextField"}}), 0},
        "ax-select" => {~s({"ok":true,"selected":true,"element":{"path":"0.3.1","role":"AXRow","selected":true}}), 0},
        "click" => {~s({"ok":true,"clicked":{"x":120,"y":200},"clicks":1,"element":{"path":"0.4","role":"AXButton"}}), 0},
        "hover" => {~s({"ok":true,"hovered":{"x":120,"y":200},"settled":true,"under_pointer":{"role":"AXRow"}}), 0},
        "context-menu" => {~s({"ok":true,"clicked":{"x":120,"y":200},"menu":{"path":"2","role":"AXMenu","items":[{"path":"2.0","role":"AXMenuItem","title":"Pause"}]},"window_id":31}), 0},
        "scroll" => {~s({"ok":true,"scrolled":{"x":300,"y":200},"via":"pid","edge":"bottom","at_edge":true,"visible":{"count":16,"last":{"role":"AXRow","text":"Run 120"}}}), 0},
        "key" => {~s({"ok":true,"key":"return","modifiers":[],"window":{"role":"AXWindow"},"focused":{"role":"AXOutline"}}), 0},
        "drag" => {~s({"ok":true,"via":"hid","from":{"x":120,"y":200},"to":{"x":120,"y":340},"hold_ms":150,"steps":30,"settled":true,"changed":true,"under_pointer":{"role":"AXRow"}}), 0}
      },
      Map.get(overrides, :helper_replies, %{})
    )
  end

  defp default_cmd("/bin/sh", ["-c", build], opts, _replies) do
    if build =~ "fail", do: {:ok, {"error: build failed\n", 65}}, else: write_bundle(opts[:cd])
  end

  defp default_cmd("/usr/bin/plutil", _args, _opts, _replies), do: {:ok, {"Demo\n", 0}}

  # The crash report listing: none unless a test's `crash_reports` replies say so.
  defp default_cmd("/bin/sh", ["-c", _script, "sh", "Demo"], _opts, replies), do: Map.get(replies, "crash_reports", {:ok, {"", 0}})

  defp default_cmd("/bin/mv", ["-f", from, to], _opts, _replies) do
    case File.rename(from, to) do
      :ok -> {:ok, {"", 0}}
      {:error, _reason} -> {:ok, {"mv: No such file or directory\n", 1}}
    end
  end

  defp default_cmd("/bin/mkdir", [path], _opts, _replies) do
    case File.mkdir(path) do
      :ok -> {:ok, {"", 0}}
      {:error, _reason} -> {:ok, {"mkdir: #{path}: File exists\n", 1}}
    end
  end

  defp default_cmd("/bin/rm", ["-f", path], _opts, _replies) do
    File.rm(path)
    {:ok, {"", 0}}
  end

  # The scripts that work in the run directory (the fake gh, a checkout, the
  # status-menu request) run for real; the bundle copy and the release pair's
  # clone are played, since they need macOS tools or a real git bundle.
  defp default_cmd("/bin/sh", ["-c", script, "sh", _dir | rest] = args, opts, _replies) do
    cond do
      script =~ "symphony-qa-app:" -> copy_built_bundle(args)
      script =~ "symphony-qa-pair-src:" -> clone_pair_source(rest, args)
      true -> Host.cmd("/bin/sh", args, opts)
    end
  end

  defp default_cmd(@helper, ["screenshot" | _rest] = args, _opts, _replies) do
    File.write!(List.last(args), "png")
    {:ok, {~s({"ok":true}), 0}}
  end

  defp default_cmd(@helper, [command | _rest], _opts, replies) do
    case Map.fetch!(replies, command) do
      {:error, _reason} = error -> error
      result -> {:ok, result}
    end
  end

  defp copy_built_bundle(["-c", _script, "sh", build_dir, app, dest]) do
    bundle = Path.join(build_dir, app)

    if File.dir?(bundle) do
      File.mkdir_p!(dest)
      File.cp_r!(bundle, Path.join(dest, Path.basename(app)))
      {:ok, {"symphony-qa-app:#{dest}/#{Path.basename(app)}/Contents/MacOS/#{Path.basename(app, ".app")}\n", 0}}
    else
      {:ok, {"#{app} is not a directory; run qa_build and check its output\n", 1}}
    end
  end

  # The fake `git bundle` (`clean_git/2`) holds the worktree's path; the clone copies it.
  defp clone_pair_source([dest], ["-c", _script, "sh", bundle_dir, dest]) do
    worktree = File.read!(Path.join(bundle_dir, "head.bundle"))
    File.rm_rf!(dest)
    File.cp_r!(worktree, dest)
    File.rm_rf!(bundle_dir)
    {:ok, {"symphony-qa-pair-src:#{dest}\n", 0}}
  end

  # Runs the app here as the QA host would, with this environment plus the launch's.
  defp launch_here(executable, opts) do
    env = for {name, value} <- opts[:env], do: {String.to_charlist(name), String.to_charlist(value)}
    port = Port.open({:spawn_executable, executable}, [:binary, :exit_status, :stderr_to_stdout, cd: opts[:cd], env: env, args: opts[:args]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    {:ok, port, pid}
  end

  defp ioreg(uuid), do: {:ok, {~s(+-o Mac  <class IOPlatformExpertDevice>\n    {\n      "IOPlatformUUID" = "#{uuid}"\n    }\n), 0}}

  defp write_bundle(worktree, contents \\ "binary-v1") do
    macos = Path.join([worktree, @app, "Contents", "MacOS"])
    File.mkdir_p!(macos)
    File.write!(Path.join([worktree, @app, "Contents", "Info.plist"]), "<plist/>")
    File.write!(Path.join(macos, "Demo"), contents)
    {:ok, {"Build complete!\n", 0}}
  end

  # A clean worktree. Its `git bundle` is a file naming the worktree, which the
  # release pair's fake clone copies.
  defp clean_git(["bundle", "create", bundle | _rest], cwd) do
    File.write!(bundle, cwd)
    {"", 0}
  end

  defp clean_git(_args, _cwd), do: {"", 0}

  # The QA pre-build as the QA host would run it, for the driver of the ticket the test names: the
  # playbook's `build` through the fake host's `cmd`, in a kept checkout of its own, and the record
  # it ends with. Each driver gets its own ticket, so its builds use its own host.
  defmodule HostBuilder do
    @moduledoc false
    def fetch(repo_key, head, %{identifier: identifier}, opts) do
      %{cmd: cmd, playbook: playbook, work: work, stored: stored} = Process.get({:qa_test_build, identifier})
      Keyword.fetch!(opts, :heartbeat).()
      send(self(), {:prebuild_fetch, repo_key, head, Keyword.delete(opts, :heartbeat)})
      File.mkdir_p!(work)
      timeout_ms = Map.get(playbook, :build_timeout_ms) || 900_000
      base = %{status: :ready, tree: "tree-of-#{head}"}

      case cmd.("/bin/sh", ["-c", playbook.build], cd: work, remote_env: [], timeout_ms: timeout_ms, output_limit: 8_000) do
        {:ok, {_output, 0}} when is_binary(stored) ->
          Map.put(base, :app, stored)

        {:ok, {_output, 0}} ->
          app = Path.join(work, playbook.app)
          if File.dir?(app), do: Map.put(base, :app, app), else: failed(0, "The build command finished, but it made no app at #{playbook.app}")

        {:ok, {output, status}} ->
          failed(status, output)

        {:error, :timeout} ->
          %{status: :unavailable, reason: "the build did not finish within #{timeout_ms} ms"}

        {:error, reason} ->
          %{status: :unavailable, reason: "the build command could not start: #{inspect(reason)}"}
      end
    end

    defp failed(status, output), do: %{status: :failed, tree: "tree", exit_status: status, output: output}
  end

  # `HostBuilder`, except that the base's commit (`base123`) gets `:qa_gallery_base_record`: one
  # record for every ask, or a list answering each ask in turn, where `:build` is what
  # `HostBuilder` builds. Each ask of the base is sent as `{:base_fetch, opts}`.
  defmodule BaseBuilder do
    @moduledoc false
    def fetch(repo_key, "base123", ticket, opts) do
      send(self(), {:base_fetch, Keyword.delete(opts, :heartbeat)})

      case Process.get(:qa_gallery_base_record) do
        [next | rest] ->
          Process.put(:qa_gallery_base_record, rest)
          if next == :build, do: HostBuilder.fetch(repo_key, "base123", ticket, opts), else: next

        record ->
          record
      end
    end

    def fetch(repo_key, head, ticket, opts), do: HostBuilder.fetch(repo_key, head, ticket, opts)
  end

  # The driver options that make its `qa_build` take what `HostBuilder` builds with `host`. A QA host
  # whose builds the test plays (`stored`) has its app stored at that path there.
  defp builder_opts(host, playbook, stored \\ nil) do
    identifier = "TP-#{System.unique_integer([:positive])}"
    work = Path.join(System.tmp_dir!(), "qa-store-#{System.unique_integer([:positive])}/work")
    Process.put({:qa_test_build, identifier}, %{cmd: host.cmd, playbook: playbook, work: work, stored: stored})
    on_exit(fn -> File.rm_rf(Path.dirname(work)) end)
    [repo_key: "demo", qa_build: HostBuilder, ticket: %{identifier: identifier, issue_id: "issue-#{identifier}"}]
  end

  defp start_driver(worktree, opts \\ []) do
    playbook = Map.merge(%{kind: "macos_app", build: "make app", app: @app}, Keyword.get(opts, :playbook, %{}))
    host = Keyword.get(opts, :host, host())
    defaults = builder_opts(host, playbook)

    {:ok, driver} =
      QaDriver.start_link(
        [
          worktree: worktree,
          playbook: playbook,
          tmp_dir: Keyword.get(opts, :tmp_dir),
          worker_host: "qa@qa-vm",
          host: host,
          local_uuid: fn -> {:ok, @symphony_mac} end,
          git: Keyword.get(opts, :git, &clean_git/2)
        ] ++
          Keyword.merge(defaults, Keyword.take(opts, [:repo_key, :qa_build, :ticket])) ++
          Keyword.take(opts, [:start_stub, :status_menu_poll, :release_pair_timeout_ms, :relaunch_poll_ms, :feed_poll, :log_context, :heartbeat, :sleep])
      )

    on_exit(fn -> QaDriver.stop(driver) end)
    driver
  end

  defp launched_app(worktree, opts \\ []) do
    driver = start_driver(worktree, opts)
    assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
    {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
    assert {:ok, %{"pid" => pid, "qa_mode" => true}} = result
    {driver, pid}
  end

  defp error_code({:error, {:qa_tool, code, _message}}), do: code

  defp env(launch_opts, name) do
    case List.keyfind(launch_opts[:env], name, 0) do
      {^name, value} -> value
      nil -> nil
    end
  end

  defp wait_until(fun, attempts \\ 50) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end

  describe "tools" do
    test "hands out three free host ports and forwards them from the QA host", %{worktree: worktree} do
      driver = start_driver(worktree)
      assert {:ok, [_one, _two, _three] = ports} = QaDriver.host_ports(driver)
      assert length(Enum.uniq(ports)) == 3
      assert %{tunnel: tunnel} = :sys.get_state(driver)
      assert is_port(tunnel)
      assert QaDriver.host_ports(nil) == {:ok, []}
    end

    test "takes the QA host's desktop lock with the VM and gives it back when the pass ends, or says it stayed busy", %{worktree: worktree} do
      test = self()

      hold = fn ->
        desktop = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", "exec 2>/dev/null; read line; exit 3"]])
        send(test, {:desktop, desktop})
        {:ok, desktop}
      end

      driver = start_driver(worktree, host: Map.put(host(), :hold_desktop, hold))
      assert :ok = QaDriver.take_vm(driver, ticket: "TP-1")
      assert_received {:desktop, desktop}
      # Taken once a pass: a second ask keeps the one held.
      assert :ok = QaDriver.take_vm(driver, ticket: "TP-1")
      refute_received {:desktop, _again}
      QaDriver.stop(driver)
      assert Port.info(desktop) == nil

      # A lock session that ends during the pass is dropped, not given back twice.
      driver = start_driver(worktree, host: Map.put(host(), :hold_desktop, hold))
      assert :ok = QaDriver.take_vm(driver, ticket: "TP-1")
      assert_received {:desktop, desktop}

      assert capture_log(fn ->
               Port.command(desktop, "end\n")
               wait_until(fn -> :sys.get_state(driver).desktop == nil end)
             end) =~ "lost the QA host's desktop lock status=3"

      QaDriver.stop(driver)

      busy = fn -> {:error, "Desktop busy for 30 min"} end
      driver = start_driver(worktree, host: Map.put(host(), :hold_desktop, busy))
      assert {:error, {:qa_host_desktop_busy, "Desktop busy for 30 min"}} = QaDriver.take_vm(driver, ticket: "TP-1")
    end

    test "lists the qa tools and needs a driver" do
      assert "qa_build" in QaDriver.tools()
      assert "qa_ax_set_value" in QaDriver.tools()
      assert "qa_put_file" in QaDriver.tools()
      assert "qa_gallery" in QaDriver.tools()
      assert "qa_gallery_open" in QaDriver.tools()
      for tool <- ~w(qa_drag qa_crop qa_measure qa_wait_check), do: assert(tool in QaDriver.tools())
      assert error_code(QaDriver.call_tool(nil, "qa_build", %{})) == "qa_driver_unavailable"
    end

    test "builds, launches in QA mode, drives and quits only the launched app", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)

      %{scratch_dir: scratch_dir, host_dir: host_dir} = GenServer.call(driver, :config)
      assert_received {:prebuild_fetch, "demo", "", _opts}

      {:ok, state_root} = PathSafety.canonicalize(Paths.state_root())
      assert String.starts_with?(scratch_dir, Path.join(state_root, "qa-driver/runs") <> "/")
      assert File.stat!(scratch_dir).mode |> Bitwise.band(0o777) == 0o700

      assert_received {:launched, executable, launch_opts, _port, ^pid}
      assert String.starts_with?(executable, Path.join(host_dir, "builds") <> "/")
      assert String.ends_with?(executable, "/Demo.app/Contents/MacOS/Demo")
      qa_root = launch_opts[:cd]
      assert qa_root == Path.join(host_dir, "app-root")
      assert env(launch_opts, "SYMPHONY_BAR_QA_ROOT") == qa_root

      assert {:ok, %{"root" => %{"role" => "AXApplication"}}} =
               QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid, "role" => "AXTextField", "max_depth" => 5, "max_nodes" => 50})

      assert_received {:cmd, @helper, ["ax-tree", pid_arg, "5", "50", "AXTextField", ""], _opts}
      assert pid_arg == Integer.to_string(pid)

      assert {:ok, %{"root" => _root}} = QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid, "text" => ""})
      assert_received {:cmd, @helper, ["ax-tree", _pid, "12", "300", "", ""], _opts}

      assert {:ok, %{"ok" => true}} = QaDriver.call_tool(driver, "qa_ax_press", %{"pid" => pid, "path" => "0.1"})
      assert_received {:cmd, @helper, ["ax-press", _pid, "0.1", "AXPress"], _opts}

      assert {:ok, %{"ok" => true}} = QaDriver.call_tool(driver, "qa_ax_press", %{"pid" => pid, "path" => "0", "action" => "AXRaise"})
      assert_received {:cmd, @helper, ["ax-press", _pid, "0", "AXRaise"], _opts}

      assert {:ok, %{"ok" => true}} = QaDriver.call_tool(driver, "qa_ax_set_value", %{"pid" => pid, "path" => "0.2", "value" => "lin_api_fake"})
      assert_received {:cmd, @helper, ["ax-set-value", _pid, "0.2", "lin_api_fake"], _opts}

      assert {:ok, %{"files" => [%{"path" => "qa-evidence/settings-open.png", "window_id" => 11, "frame" => %{"h" => 88}}]}} =
               QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "settings-open.png"})

      assert File.read!(Path.join(worktree, "qa-evidence/settings-open.png")) == "png"

      assert {:ok, %{"pid" => ^pid, "quit" => true}} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      assert_received {:killed, ^pid}
      assert error_code(QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid})) == "qa_pid_not_launched"

      QaDriver.stop(driver)
      refute File.exists?(scratch_dir)
      refute File.exists?(host_dir)
      assert error_code(QaDriver.call_tool(driver, "qa_build", %{})) == "qa_driver_unavailable"
    end

    test "uses the configured build timeout and the default git", %{worktree: worktree} do
      {_output, 0} = System.cmd("git", ["init", "--quiet", worktree])
      File.mkdir_p!(Path.join(worktree, "qa-evidence"))
      File.write!(Path.join(worktree, "qa-evidence/old.png"), "png")
      File.write!(Path.join(worktree, ".gitignore"), "macos/build/\nqa-evidence/\n")
      {_output, 0} = System.cmd("git", ["-C", worktree, "add", ".gitignore"])
      identity = ["-c", "user.name=QA", "-c", "user.email=qa@example.com"]
      {_output, 0} = System.cmd("git", ["-C", worktree | identity] ++ ["commit", "--quiet", "-m", "init"])

      playbook = %{build: "make app", app: @app, build_timeout_ms: 5_000}
      host = host()
      opts = [worker_host: "qa@qa-vm", host: host, local_uuid: fn -> {:ok, @symphony_mac} end] ++ builder_opts(host, playbook)
      {:ok, driver} = QaDriver.start_link([worktree: worktree, playbook: playbook] ++ opts)

      assert {:ok, %{"exit_status" => 0, "app" => @app}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert_received {:cmd, "/bin/sh", _args, opts}
      assert opts[:timeout_ms] == 5_000

      File.write!(Path.join(worktree, "stray.swift"), "print(1)")
      assert {:error, {:qa_tool, "qa_worktree_modified", message}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert message =~ "stray.swift"
      QaDriver.stop(driver)
    end
  end

  # The QA pre-build as the driver reads it: each `fetch` answers with the next record the test put,
  # after calling the heartbeat once, as a long wait does.
  defmodule Prebuilt do
    @moduledoc false
    def fetch(repo_key, head, ticket, opts) do
      send(self(), {:prebuilt_fetch, repo_key, head, ticket, Keyword.delete(opts, :heartbeat)})
      Keyword.fetch!(opts, :heartbeat).()
      [record | rest] = Process.get(:prebuilt_records)
      Process.put(:prebuilt_records, rest)
      record
    end
  end

  describe "qa_build takes the app Symphony built" do
    @head "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    @tree "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    @ticket %{identifier: "TP-1", issue_id: "issue-1"}

    # A stored build on the QA host: `builds/<tree>/Demo.app`.
    defp stored_app!(root) do
      stored = Path.join([root, "store", "builds", @tree])
      File.mkdir_p!(Path.join(stored, "Demo.app/Contents/MacOS"))
      File.write!(Path.join(stored, "Demo.app/Contents/MacOS/Demo"), "stored-binary")
      Path.join(stored, "Demo.app")
    end

    defp ready_at(app), do: %{status: :ready, tree: @tree, app: app}

    defp head_git(["rev-parse", "--verify", "--quiet", "HEAD"], _cwd), do: {@head <> "\n", 0}
    defp head_git(args, cwd), do: clean_git(args, cwd)

    defp prebuilt_driver(worktree, records, opts \\ []) do
      Process.put(:prebuilt_records, records)
      test = self()

      defaults = [
        qa_build: Prebuilt,
        ticket: @ticket,
        git: &head_git/2,
        heartbeat: fn -> send(test, :heartbeat) end,
        log_context: "issue_id=issue-1 issue_identifier=TP-1"
      ]

      start_driver(worktree, Keyword.merge(defaults, opts))
    end

    test "registers the stored app as the pass's build and builds nothing", %{root: root, worktree: worktree} do
      driver = prebuilt_driver(worktree, [%{status: :ready, tree: @tree, app: stored_app!(root)}])

      {result, log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)

      assert {:ok, %{"exit_status" => 0, "app" => @app, "prebuilt" => true, "output" => output}} = result
      assert output =~ "Symphony built this commit's app on the QA host (tree #{@tree})"
      assert log =~ "QA driver takes the app Symphony builds for this commit issue_id=issue-1 issue_identifier=TP-1 repo_key=demo head_sha=#{@head}"
      assert log =~ "QA driver uses the build Symphony made for the pass issue_id=issue-1 issue_identifier=TP-1 repo_key=demo tree=#{@tree}"
      assert_received {:prebuilt_fetch, "demo", @head, @ticket, [ask_again: true]}
      assert_received :heartbeat
      refute_received {:cmd, "/bin/sh", ["-c", "make app"], _opts}

      # The pass's build is a copy in its run directory, which every later tool reads.
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      assert %{executable: executable} = GenServer.call(driver, :build)
      assert String.starts_with?(executable, Path.join(host_dir, "builds/"))
      assert File.read!(executable) == "stored-binary"
      assert %{built: true} = QaDriver.app_check(driver)

      {launched, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert {:ok, %{"pid" => _pid, "qa_mode" => true}} = launched
      assert_received {:launched, ^executable, _opts, _port, _pid}
    end

    test "a stored app gone from the QA host is built once more, and twice gone is reported", %{root: root, worktree: worktree} do
      gone = Path.join(root, "store/builds/gone/Demo.app")
      stored = stored_app!(root)
      driver = prebuilt_driver(worktree, [ready_at(gone), ready_at(stored)])

      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
      assert {:ok, %{"prebuilt" => true}} = result
      assert_received {:prebuilt_fetch, "demo", @head, @ticket, [ask_again: true]}
      assert_received {:prebuilt_fetch, "demo", @head, @ticket, [rebuild: true]}

      Process.put(:prebuilt_records, [%{status: :ready, tree: @tree, app: gone}, %{status: :ready, tree: @tree, app: gone}])
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
      assert error_code(result) == "qa_app_missing"
      refute_received {:cmd, "/bin/sh", ["-c", "make app"], _opts}
    end

    test "the pass's first qa_build of a commit asks again for a build that could not run, and only the first", %{root: root, worktree: worktree} do
      stored = stored_app!(root)
      unavailable = %{status: :unavailable, tree: @tree, reason: "ssh: connection refused"}

      # The builder answers the pass's first ask with the outcome of a new attempt: the app.
      driver = prebuilt_driver(worktree, [ready_at(stored)])
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
      assert {:ok, %{"prebuilt" => true}} = result
      assert_received {:prebuilt_fetch, "demo", @head, @ticket, [ask_again: true]}

      # A build that is unavailable again fails the pass with the new reason; a second qa_build in
      # the same pass takes the record that attempt left and tries nothing more.
      driver = prebuilt_driver(worktree, [unavailable, unavailable])
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
      assert {:error, {:qa_tool, "qa_build_unavailable", message}} = result
      assert message =~ "ssh: connection refused"
      assert_received {:prebuilt_fetch, "demo", @head, @ticket, [ask_again: true]}
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
      assert error_code(result) == "qa_build_unavailable"
      assert_received {:prebuilt_fetch, "demo", @head, @ticket, []}

      # The next pass, whoever started it, asks again.
      driver = prebuilt_driver(worktree, [ready_at(stored)])
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
      assert {:ok, %{"prebuilt" => true}} = result
      assert_received {:prebuilt_fetch, "demo", @head, @ticket, [ask_again: true]}
    end

    test "a build that failed is the tool's result", %{worktree: worktree} do
      driver = prebuilt_driver(worktree, [%{status: :failed, tree: @tree, exit_status: 65, output: "error: no such module\n"}])

      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)

      assert result == {:ok, %{"exit_status" => 65, "output" => "error: no such module\n"}}
      assert GenServer.call(driver, :build) == nil
      assert error_code(QaDriver.call_tool(driver, "qa_launch_app", %{})) == "qa_not_built"
    end

    test "a build that could not run, or none at all, is qa_build_unavailable, and nothing is built in the pass", %{worktree: worktree} do
      for {records, expected} <- [
            {[%{status: :unavailable, tree: @tree, reason: "ssh: connection refused"}], "could not build this commit's app on the QA host: ssh: connection refused"},
            {[nil], "Symphony has no build of this commit's app"}
          ] do
        driver = prebuilt_driver(worktree, records)
        {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
        assert {:error, {:qa_tool, "qa_build_unavailable", message}} = result
        assert message =~ expected
      end

      # A pass that names no ticket or repository asks for nothing.
      for opts <- [[ticket: nil], [repo_key: nil]] do
        driver = prebuilt_driver(worktree, [], opts)
        assert error_code(QaDriver.call_tool(driver, "qa_build", %{})) == "qa_build_unavailable"
      end

      refute_received {:cmd, "/bin/sh", ["-c", "make app"], _opts}
    end

    test "keeps the worktree checks, and reports a HEAD git can't read", %{root: root, worktree: worktree} do
      dirty = fn
        ["status" | _rest], _cwd -> {" M macos/Sources/App.swift\0", 0}
        args, cwd -> head_git(args, cwd)
      end

      assert error_code(QaDriver.call_tool(prebuilt_driver(worktree, [], git: dirty), "qa_build", %{})) == "qa_worktree_modified"

      no_head = fn
        ["rev-parse" | _rest], _cwd -> {"fatal: bad revision", 128}
        args, cwd -> clean_git(args, cwd)
      end

      driver = prebuilt_driver(worktree, [], git: no_head)
      assert {:error, {:qa_tool, "qa_git_failed", message}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert message == "git rev-parse HEAD failed (exit 128): fatal: bad revision"
      refute_received {:prebuilt_fetch, _repo_key, _head, _ticket, _opts}

      # `git status` answers the first check and fails the next one.
      {:ok, statuses} = Agent.start_link(fn -> 0 end)

      failing = fn
        ["status" | _rest], _cwd -> if Agent.get_and_update(statuses, &{&1, &1 + 1}) == 0, do: {"", 0}, else: {"fatal: index locked", 128}
        args, cwd -> head_git(args, cwd)
      end

      ready = %{status: :ready, tree: @tree, app: stored_app!(root)}

      for record <- [ready, %{status: :failed, tree: @tree, exit_status: 65, output: "error"}] do
        Agent.update(statuses, fn _count -> 0 end)
        driver = prebuilt_driver(worktree, [record], git: failing)
        {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build", %{}) end)
        assert error_code(result) == "qa_git_failed"
      end
    end
  end

  describe "qa_build" do
    test "refuses a modified worktree but ignores qa-evidence", %{worktree: worktree} do
      git = fn _args, _cwd -> {"?? qa-evidence/a.png\0 M macos/Sources/App.swift\0", 0} end
      driver = start_driver(worktree, git: git)

      assert {:error, {:qa_tool, "qa_worktree_modified", message}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert message =~ "macos/Sources/App.swift"
      refute message =~ "a.png"
      refute_received {:cmd, "/bin/sh", _args, _opts}

      evidence_only = start_driver(worktree, git: fn _args, _cwd -> {"?? qa-evidence/a.png\0", 0} end)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(evidence_only, "qa_build", %{})

      broken_git = start_driver(worktree, git: fn _args, _cwd -> {"fatal: not a git repository", 128} end)
      assert error_code(QaDriver.call_tool(broken_git, "qa_build", %{})) == "qa_git_failed"

      long_output = String.duplicate("x", 600) <> "fatal: end"
      noisy_git = start_driver(worktree, git: fn _args, _cwd -> {long_output, 128} end)
      assert {:error, {:qa_tool, "qa_git_failed", message}} = QaDriver.call_tool(noisy_git, "qa_build", %{})
      assert message =~ "git status failed (exit 128): …"
      assert String.ends_with?(message, "fatal: end")
      refute message =~ String.duplicate("x", 600)
    end

    test "refuses gitignored files the agent planted or changed", %{worktree: worktree} do
      {_output, 0} = System.cmd("git", ["init", "--quiet", worktree])
      File.write!(Path.join(worktree, ".gitignore"), "macos/build/\nmacos/.build/\nqa-evidence/\n")
      {_output, 0} = System.cmd("git", ["-C", worktree, "add", ".gitignore"])
      identity = ["-c", "user.name=QA", "-c", "user.email=qa@example.com"]
      {_output, 0} = System.cmd("git", ["-C", worktree | identity] ++ ["commit", "--quiet", "-m", "init"])
      git = fn args, cwd -> System.cmd("git", ["-C", cwd | args], stderr_to_stdout: true) end

      # Something writes ignored outputs into the worktree while the build runs on the QA host.
      build = fn
        "/bin/sh", ["-c", "make app"], opts ->
          write_bundle(worktree)
          write_bundle(opts[:cd])

        executable, args, opts ->
          default_cmd(executable, args, opts, %{})
      end

      # Planted before the first build: the worktree is fresh, so nothing ignored may exist.
      planted = Path.join(worktree, "macos/.build/checkouts/dep/Sources/Dep.swift")
      File.mkdir_p!(Path.dirname(planted))
      File.write!(planted, "evil()")
      File.mkdir_p!(Path.join(worktree, "qa-evidence"))
      File.write!(Path.join(worktree, "qa-evidence/a.png"), "png")
      driver = start_driver(worktree, git: git, host: host(%{cmd: build}))
      assert {:error, {:qa_tool, "qa_worktree_modified", message}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert message =~ "macos/.build/checkouts/dep/Sources/Dep.swift"
      refute_received {:cmd, "/bin/sh", _args, _opts}
      File.rm_rf!(Path.join(worktree, "macos/.build"))

      # The build's own ignored outputs are fine, and a rebuild accepts them.
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      # A file rewritten after the build, even with its size and mtime restored, is refused.
      plist = Path.join(worktree, @app <> "/Contents/Info.plist")
      %File.Stat{mtime: mtime} = File.stat!(plist, time: :posix)
      File.write!(plist, "<plst/>")
      File.touch!(plist, mtime)
      assert {:error, {:qa_tool, "qa_worktree_modified", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{})
      assert message =~ "Info.plist"
      assert error_code(QaDriver.call_tool(driver, "qa_build", %{})) == "qa_worktree_modified"

      # So is a new ignored file.
      File.write!(plist, "<plist/>")
      fresh = start_driver(worktree, git: git, host: host(%{cmd: build}))
      File.rm_rf!(Path.join(worktree, "macos/build"))
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(fresh, "qa_build", %{})
      File.mkdir_p!(Path.dirname(planted))
      File.write!(planted, "evil()")
      assert error_code(QaDriver.call_tool(fresh, "qa_launch_app", %{})) == "qa_worktree_modified"
      assert error_code(QaDriver.call_tool(fresh, "qa_build", %{})) == "qa_worktree_modified"
    end

    test "accepts the folders the QA agent's launch env creates, with or without Gradle", %{root: root} do
      identity = ["-c", "user.name=QA", "-c", "user.email=qa@example.com"]
      git = fn args, cwd -> System.cmd("git", ["-C", cwd | args], stderr_to_stdout: true) end

      for {name, files} <- [plain: [".gitignore"], gradle: [".gitignore", "settings.gradle.kts"]] do
        worktree = Path.join(root, Atom.to_string(name))
        {_output, 0} = System.cmd("git", ["init", "--quiet", worktree])
        Enum.each(files, &File.touch!(Path.join(worktree, &1)))
        File.write!(Path.join(worktree, ".gitignore"), "macos/build/\nqa-evidence/\n")
        {_output, 0} = System.cmd("git", ["-C", worktree, "add" | files])
        {_output, 0} = System.cmd("git", ["-C", worktree | identity] ++ ["commit", "--quiet", "-m", "init"])

        env = AgentEnv.gradle_env(worktree)
        assert Map.has_key?(env, "GRADLE_OPTS") == (name == :gradle)
        assert File.dir?(Path.join(worktree, ".gradle-daemons")) == (name == :gradle)

        driver = start_driver(worktree, git: git)
        assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

        # A daemon the QA agent started registers there after the build.
        File.mkdir_p!(Path.join(worktree, ".gradle-daemons/9.8.0"))
        File.write!(Path.join(worktree, ".gradle-daemons/9.8.0/registry.bin"), "daemons")
        assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      end

      # A change to a tracked file there still counts.
      git = fn _args, _cwd -> {" M .gradle-daemons/tracked.txt\0?? .gradle-daemons/new.txt\0!! .gradle-daemons/.gitignore\0", 0} end
      driver = start_driver(Path.join(root, "plain"), git: git)
      assert {:error, {:qa_tool, "qa_worktree_modified", message}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert message =~ ".gradle-daemons/tracked.txt"
      refute message =~ "new.txt"
      refute message =~ ".gitignore"
    end

    test "reports a failing build and forgets the previous one", %{worktree: worktree} do
      driver = start_driver(worktree)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      failing = start_driver(worktree, playbook: %{build: "make fail"})
      assert {:ok, %{"exit_status" => 65, "output" => "error: build failed\n"}} = QaDriver.call_tool(failing, "qa_build", %{})
      assert error_code(QaDriver.call_tool(failing, "qa_launch_app", %{})) == "qa_not_built"
    end

    test "reports a build that timed out or could not start, and a failed build's long output", %{worktree: worktree} do
      timeout = start_driver(worktree, host: host(%{cmd: fn _exe, _args, _opts -> {:error, :timeout} end}))
      assert {:error, {:qa_tool, "qa_build_unavailable", message}} = QaDriver.call_tool(timeout, "qa_build", %{})
      assert message =~ "the build did not finish within 900000 ms"

      enoent = start_driver(worktree, host: host(%{cmd: fn _exe, _args, _opts -> {:error, :enoent} end}))
      assert error_code(QaDriver.call_tool(enoent, "qa_build", %{})) == "qa_build_unavailable"
      assert error_code(QaDriver.call_tool(enoent, "qa_launch_app", %{})) == "qa_not_built"

      noisy_build = fn "/bin/sh", _args, _opts -> {:ok, {String.duplicate("x", 9_000), 1}} end
      noisy = start_driver(worktree, host: host(%{cmd: noisy_build}))
      assert {:ok, %{"exit_status" => 1, "output" => "…" <> rest}} = QaDriver.call_tool(noisy, "qa_build", %{})
      assert byte_size(rest) == 8_000
    end
  end

  describe "qa_launch_app" do
    test "launches the run directory's copy of what the last build produced", %{worktree: worktree} do
      driver = start_driver(worktree)
      assert error_code(QaDriver.call_tool(driver, "qa_launch_app", %{})) == "qa_not_built"

      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert {:ok, %{"pid" => _pid}} = result
      assert_received {:launched, executable, _opts, _port, _pid}
      assert String.starts_with?(executable, Path.join(host_dir, "builds") <> "/")
      assert File.read!(executable) == "binary-v1"
    end

    test "starts one OpenRouter stub for the pass and points every app at it", %{worktree: worktree} do
      {driver, _pid} = launched_app(worktree)
      assert_received {:launched, _executable, launch_opts, _port, _pid}
      %{stub: %{port: stub_port}} = :sys.get_state(driver)
      # The app's SSH session forwards a loopback port on the QA host back to the stub.
      assert [{"127.0.0.1:" <> remote_port, "127.0.0.1:" <> local_port}] = launch_opts[:reverse_forwards]
      assert local_port == Integer.to_string(stub_port)
      assert env(launch_opts, "SYMPHONY_QA_OPENROUTER_URL") == "http://127.0.0.1:#{remote_port}/api"
      assert Req.get!("http://127.0.0.1:#{stub_port}/api/v1/models", retry: false).status == 200

      {_result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert_received {:launched, _executable, second_opts, _port, _pid}
      assert [{_remote, "127.0.0.1:" <> ^local_port}] = second_opts[:reverse_forwards]

      # A stub that died is started again for the next launch.
      %{stub: %{pid: stub}} = :sys.get_state(driver)
      ref = Process.monitor(stub)
      Process.exit(stub, :kill)
      assert_receive {:DOWN, ^ref, :process, ^stub, :killed}
      wait_until(fn -> :sys.get_state(driver).stub == nil end)

      {_result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert_received {:launched, _executable, third_opts, _port, _pid}
      assert [{_remote, restarted_stub}] = third_opts[:reverse_forwards]
      assert Req.get!("http://#{restarted_stub}/api/v1/models", retry: false).status == 200

      # Stopping the driver stops the stub.
      %{stub: %{pid: restarted}} = :sys.get_state(driver)
      ref = Process.monitor(restarted)
      QaDriver.stop(driver)
      assert_receive {:DOWN, ^ref, :process, ^restarted, _reason}
    end

    test "fails the launch when the OpenRouter stub can't start", %{worktree: worktree} do
      driver = start_driver(worktree, start_stub: fn -> {:error, :eaddrinuse} end)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert {:error, {:qa_tool, "qa_launch_failed", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{})
      assert message =~ "OpenRouter stub"
      assert message =~ ":eaddrinuse"
      refute_received {:launched, _executable, _opts, _port, _pid}
    end

    test "caps running apps and reports launch failures", %{worktree: worktree} do
      driver = start_driver(worktree)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      capture_log(fn ->
        for _index <- 1..3, do: assert({:ok, %{"pid" => _pid}} = QaDriver.call_tool(driver, "qa_launch_app", %{}))
      end)

      assert error_code(QaDriver.call_tool(driver, "qa_launch_app", %{})) == "qa_too_many_apps"

      failing = start_driver(worktree, host: host(%{launch: fn _exe, _opts -> {:error, "exec format error"} end}))
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(failing, "qa_build", %{})
      assert error_code(QaDriver.call_tool(failing, "qa_launch_app", %{})) == "qa_launch_failed"
    end
  end

  describe "qa_launch_app api_fixtures" do
    @fixtures "macos/Tests/Fixtures/director-app/running"

    defp write_fixtures(worktree, files \\ %{"api/v1/overview.json" => ~s({"running":2}), "api/v1/issues.json" => "[]"}) do
      for {relative, contents} <- files do
        path = Path.join([worktree, @fixtures, relative])
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, contents)
      end

      Path.join(worktree, @fixtures)
    end

    defp fixtures_env(launch_opts) do
      case Enum.find(launch_opts[:env], fn {name, _value} -> to_string(name) == "SYMPHONY_BAR_QA_API_FIXTURES" end) do
        {_name, dir} -> to_string(dir)
        nil -> nil
      end
    end

    test "launches the app on a private copy of the directory", %{worktree: worktree} do
      write_fixtures(worktree)
      driver = start_driver(worktree)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      %{host_dir: host_dir} = GenServer.call(driver, :config)

      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => @fixtures}) end)
      assert {:ok, %{"pid" => _pid, "api_fixtures" => copy}} = result
      assert_received {:launched, _executable, launch_opts, _port, _pid}
      assert fixtures_env(launch_opts) == copy
      assert String.starts_with?(copy, host_dir <> "/api-fixtures-")
      assert File.read!(Path.join(copy, "api/v1/overview.json")) == ~s({"running":2})
      assert File.read!(Path.join(copy, "api/v1/issues.json")) == "[]"

      # Each launch gets its own copy; one without the argument gets none.
      {{:ok, %{"api_fixtures" => second}}, _log} =
        with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => @fixtures <> "/"}) end)

      assert second != copy
      {{:ok, payload}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => nil}) end)
      refute Map.has_key?(payload, "api_fixtures")
      assert_received {:launched, _executable, _opts, _port, _pid}
      assert_received {:launched, _executable, no_fixtures, _port, _pid}
      assert fixtures_env(no_fixtures) == nil
    end

    test "ships the shared base beside the directory inside the copy, under _base", %{worktree: worktree} do
      write_fixtures(worktree)
      base = Path.join([worktree, Path.dirname(@fixtures), "_base", "api/v1"])
      File.mkdir_p!(base)
      File.write!(Path.join(base, "inbox.json"), ~s({"items":[]}))
      driver = start_driver(worktree)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      {{:ok, %{"api_fixtures" => copy}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => @fixtures}) end)
      assert File.read!(Path.join(copy, "api/v1/overview.json")) == ~s({"running":2})
      assert File.read!(Path.join(copy, "_base/api/v1/inbox.json")) == ~s({"items":[]})

      # The base launched as a directory of its own is copied as it is, with no base inside it.
      {{:ok, %{"api_fixtures" => alone}}, _log} =
        with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => Path.join(Path.dirname(@fixtures), "_base")}) end)

      assert File.ls!(alone) == ["api"]
    end

    test "refuses a shared base it cannot ship", %{worktree: worktree} do
      write_fixtures(worktree)
      base = Path.join([worktree, Path.dirname(@fixtures), "_base"])
      File.mkdir_p!(base)
      File.ln_s!(Path.join(worktree, @fixtures <> "/api/v1/issues.json"), Path.join(base, "link.json"))
      driver = start_driver(worktree)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert {:error, {:qa_tool, "qa_launch_app_refused", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => @fixtures})
      assert message =~ "symlink"
    end

    test "copies an empty directory", %{worktree: worktree} do
      File.mkdir_p!(Path.join(worktree, @fixtures))
      driver = start_driver(worktree)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      {{:ok, %{"api_fixtures" => copy}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => @fixtures}) end)
      assert File.ls!(copy) == []
    end

    test "refuses bad arguments and directories outside the checkout", %{root: root, worktree: worktree} do
      driver = start_driver(worktree)
      outside = Path.join(root, "outside")
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "secret.json"), "{}")

      for value <- [7, "", "a\0b", outside, String.duplicate("a", 4_097)] do
        assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => value})
        assert message =~ "`api_fixtures`"
      end

      File.mkdir_p!(Path.join(worktree, "fixtures"))
      File.ln_s!(outside, Path.join(worktree, "fixtures/escape"))

      for value <- ["../outside", "fixtures/escape", "fixtures/../../outside", "."] do
        assert {:error, {:qa_tool, "qa_launch_app_refused", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => value})
        assert message =~ "resolves outside the PR checkout"
      end

      File.write!(Path.join(worktree, "fixtures/file.json"), "{}")
      assert {:error, {:qa_tool, "qa_launch_app_refused", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => "fixtures/file.json"})
      assert message =~ "fixtures/file.json is not a directory"

      File.mkdir_p!(Path.join(worktree, ".git/refs"))

      for value <- [".git", ".git/refs"] do
        assert {:error, {:qa_tool, "qa_launch_app_refused", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => value})
        assert message =~ "is in the checkout's .git directory"
      end

      assert {:error, {:qa_tool, "qa_launch_app_refused", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => "fixtures/missing"})
      assert message =~ "fixtures/missing could not be read: :enoent"
      refute_received {:launched, _executable, _opts, _port, _pid}
    end

    test "refuses symlinks, special files, hard links and unreadable entries inside the directory", %{root: root, worktree: worktree} do
      driver = start_driver(worktree)
      outside = Path.join(root, "outside.json")
      File.write!(outside, "{}")

      refusal = fn prepare ->
        File.rm_rf!(Path.join(worktree, @fixtures))
        dir = write_fixtures(worktree)
        prepare.(dir)
        assert {:error, {:qa_tool, "qa_launch_app_refused", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => @fixtures})
        message
      end

      assert refusal.(&File.ln_s!(outside, Path.join(&1, "api/v1/linked.json"))) =~ "#{@fixtures}/api/v1/linked.json is a symlink"
      assert refusal.(&File.ln_s!("issues.json", Path.join(&1, "api/v1/inner.json"))) =~ "api/v1/inner.json is a symlink"

      fifo = fn dir -> {_output, 0} = System.cmd("mkfifo", [Path.join(dir, "api/pipe")]) end
      assert refusal.(fifo) =~ "#{@fixtures}/api/pipe is not a regular file"

      hard_link = fn dir -> File.ln!(Path.join(dir, "api/v1/issues.json"), Path.join(root, "elsewhere.json")) end
      assert refusal.(hard_link) =~ "api/v1/issues.json has other hard links"

      unreadable = fn dir -> File.chmod!(Path.join(dir, "api/v1/issues.json"), 0o000) end
      assert refusal.(unreadable) =~ "api/v1/issues.json could not be read: :eacces"

      # Listable but not searchable: its entries cannot be stat'ed.
      unsearchable = fn dir -> File.chmod!(Path.join(dir, "api/v1"), 0o600) end
      assert refusal.(unsearchable) =~ "api/v1/issues.json could not be read: :eacces"
      File.chmod!(Path.join(worktree, @fixtures <> "/api/v1"), 0o700)

      unlistable = fn dir -> File.chmod!(Path.join(dir, "api/v1"), 0o000) end
      assert refusal.(unlistable) =~ "#{@fixtures}/api/v1 could not be listed: :eacces"
      File.chmod!(Path.join(worktree, @fixtures <> "/api/v1"), 0o700)
      refute_received {:launched, _executable, _opts, _port, _pid}
    end

    test "refuses a directory over 5 MB or 1000 files", %{worktree: worktree} do
      driver = start_driver(worktree)
      chunk = :binary.copy("x", 2_500_000)
      write_fixtures(worktree, %{"a.json" => chunk, "b.json" => chunk})
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      {{:ok, %{"api_fixtures" => copy}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => @fixtures}) end)
      assert File.stat!(Path.join(copy, "b.json")).size == 2_500_000

      write_fixtures(worktree, %{"c.json" => "1"})
      assert {:error, {:qa_tool, "qa_launch_app_refused", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => @fixtures})
      assert message =~ "#{@fixtures} holds over 5000000 bytes"

      File.rm_rf!(Path.join(worktree, @fixtures))
      write_fixtures(worktree, Map.new(1..1_001, &{"f#{&1}.json", ""}))
      assert {:error, {:qa_tool, "qa_launch_app_refused", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => @fixtures})
      assert message =~ "#{@fixtures} holds more than 1000 files"
    end
  end

  describe "launched PIDs" do
    test "every PID tool rejects a PID QA did not launch", %{worktree: worktree} do
      {driver, _pid} = launched_app(worktree)
      stranger = System.pid() |> String.to_integer()

      for {tool, args} <- [
            {"qa_quit_app", %{}},
            {"qa_screenshot", %{"name" => "x"}},
            {"qa_ax_tree", %{}},
            {"qa_ax_press", %{"path" => "0"}},
            {"qa_ax_set_value", %{"path" => "0", "value" => "v"}},
            {"qa_ax_select", %{"path" => "0"}},
            {"qa_click", %{"path" => "0"}},
            {"qa_hover", %{"path" => "0"}},
            {"qa_context_menu", %{"x" => 1, "y" => 1}},
            {"qa_scroll", %{"path" => "0", "edge" => "bottom"}},
            {"qa_key", %{"key" => "return"}}
          ] do
        assert {:error, {:qa_tool, "qa_pid_not_launched", message}} = QaDriver.call_tool(driver, tool, Map.put(args, "pid", stranger))
        assert message =~ "not launched by qa_launch_app"
        assert error_code(QaDriver.call_tool(driver, tool, Map.put(args, "pid", "1"))) == "invalid_arguments"
      end

      refute_received {:killed, ^stranger}
      refute_received {:cmd, @helper, _args, _opts}
    end

    test "an exited app reports its status and output", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)
      assert_received {:launched, _executable, _opts, port, ^pid}

      send(driver, {port, {:data, "Fatal error: crashed\n"}})
      send(driver, {port, {:exit_status, 134}})
      send(driver, {Port.open({:spawn, "cat"}, []), {:data, "unknown port"}})
      send(driver, :unrelated)

      assert {:error, {:qa_tool, "qa_app_exited", message}} = QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid})
      assert message =~ "status 134"
      assert message =~ "Fatal error"

      assert {:ok, %{"exit_status" => 134, "output" => "Fatal error: crashed\n"}} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      refute_received {:killed, ^pid}
    end

    test "stopping the driver quits running apps", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)
      QaDriver.stop(driver)
      assert_receive {:killed, ^pid}
      assert QaDriver.stop(nil) == :ok
      assert QaDriver.stop(driver) == :ok
    end
  end

  describe "accessibility and screenshots" do
    test "a missing grant asks the agent to answer blocked", %{worktree: worktree} do
      replies = %{
        "permissions" => {~s({"accessibility":true,"screen_recording":false}), 0},
        "ax-tree" => {~s({"error":{"code":"accessibility_permission_missing","message":"no"}}), 1}
      }

      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: replies}))

      assert {:error, {:qa_tool, "qa_permission_missing", message}} = QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x"})
      assert message =~ "Screen Recording"
      assert message =~ "Mark the app steps you could not check `blocked` with this reason, finish the other playbooks' steps"
      assert message =~ "then answer with verdict `blocked` and this reason"

      assert {:error, {:qa_tool, "qa_permission_missing", message}} = QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid})
      assert message =~ "Accessibility"
    end

    test "maps helper errors, timeouts and unreadable output", %{worktree: worktree} do
      replies = %{
        "ax-press" => {~s({"error":{"code":"element_not_found","message":"No element at path 0.9"}}), 1},
        "ax-set-value" => {"Segmentation fault", 139},
        "ax-tree" => {"not json", 0},
        "permissions" => {:error, :timeout},
        "windows" => {:error, :eacces}
      }

      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: replies}))

      assert {:error, {:qa_tool, "qa_element_not_found", "No element at path 0.9"}} =
               QaDriver.call_tool(driver, "qa_ax_press", %{"pid" => pid, "path" => "0.9"})

      assert error_code(QaDriver.call_tool(driver, "qa_ax_set_value", %{"pid" => pid, "path" => "0", "value" => "v"})) == "qa_helper_failed"
      assert error_code(QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid})) == "qa_helper_failed"
      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x"})) == "qa_helper_timeout"

      unavailable = host(%{helper: fn _dir -> {:error, :swiftc_not_found} end})
      {driver, pid} = launched_app(worktree, host: unavailable)
      assert {:error, {:qa_tool, "qa_helper_unavailable", message}} = QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid})
      assert message =~ "swiftc_not_found"

      windows_fail = host(%{helper_replies: %{"windows" => {:error, :eacces}}})
      {driver, pid} = launched_app(worktree, host: windows_fail)
      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x"})) == "qa_helper_failed"
    end

    test "caps the tree size and validates tree, press and value arguments", %{worktree: worktree} do
      big = Jason.encode!(%{root: %{path: "", title: String.duplicate("x", 100_001)}})
      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: %{"ax-tree" => {big, 0}}}))

      assert {:error, {:qa_tool, "qa_ax_tree_too_large", message}} = QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid})
      assert message =~ "Narrow it"

      for args <- [%{"role" => String.duplicate("R", 65)}, %{"text" => 5}, %{"max_depth" => 0}, %{"max_nodes" => 1001}] do
        assert error_code(QaDriver.call_tool(driver, "qa_ax_tree", Map.put(args, "pid", pid))) == "invalid_arguments"
      end

      for args <- [%{}, %{"path" => "0..1"}, %{"path" => "a"}, %{"path" => "0", "action" => "AXDelete"}] do
        assert error_code(QaDriver.call_tool(driver, "qa_ax_press", Map.put(args, "pid", pid))) == "invalid_arguments"
      end

      for value <- [nil, 5, "a\0b", String.duplicate("v", 10_001)] do
        assert error_code(QaDriver.call_tool(driver, "qa_ax_set_value", %{"pid" => pid, "path" => "0", "value" => value})) == "invalid_arguments"
      end
    end

    test "selects a table row, clicks an element and presses keys through the helper", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)
      pid_arg = Integer.to_string(pid)

      assert {:ok, %{"selected" => true, "element" => %{"role" => "AXRow"}}} =
               QaDriver.call_tool(driver, "qa_ax_select", %{"pid" => pid, "path" => "0.3.1"})

      assert_received {:cmd, @helper, ["ax-select", ^pid_arg, "0.3.1"], _opts}

      assert {:ok, %{"clicked" => %{"x" => 120}}} = QaDriver.call_tool(driver, "qa_click", %{"pid" => pid, "path" => "0.4"})
      assert_received {:cmd, @helper, ["click", ^pid_arg, "0.4", "1"], _opts}

      assert {:ok, %{"ok" => true}} = QaDriver.call_tool(driver, "qa_click", %{"pid" => pid, "path" => "0.3.1", "clicks" => 2})
      assert_received {:cmd, @helper, ["click", ^pid_arg, "0.3.1", "2"], _opts}

      # A point, such as one outside an open sheet or popover (TP-1474).
      assert {:ok, %{"ok" => true}} = QaDriver.call_tool(driver, "qa_click", %{"pid" => pid, "x" => 40, "y" => -12})
      assert_received {:cmd, @helper, ["click", ^pid_arg, "40,-12", "1"], _opts}

      assert {:ok, %{"focused" => %{"role" => "AXOutline"}}} = QaDriver.call_tool(driver, "qa_key", %{"pid" => pid, "key" => "return"})
      assert_received {:cmd, @helper, ["key", ^pid_arg, "return", ""], _opts}

      assert {:ok, _reply} = QaDriver.call_tool(driver, "qa_key", %{"pid" => pid, "key" => "[", "modifiers" => ["command"]})
      assert_received {:cmd, @helper, ["key", ^pid_arg, "[", "command"], _opts}

      assert {:ok, _reply} = QaDriver.call_tool(driver, "qa_key", %{"pid" => pid, "key" => "\\", "modifiers" => ["shift", "option", "control"]})
      assert_received {:cmd, @helper, ["key", ^pid_arg, "\\", "shift,option,control"], _opts}
    end

    test "validates select, click and key arguments before calling the helper", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)

      for args <- [%{}, %{"path" => "0..1"}, %{"path" => 3}] do
        assert error_code(QaDriver.call_tool(driver, "qa_ax_select", Map.put(args, "pid", pid))) == "invalid_arguments"
        assert error_code(QaDriver.call_tool(driver, "qa_click", Map.put(args, "pid", pid))) == "invalid_arguments"
      end

      for args <- [%{"x" => 1}, %{"path" => "0", "x" => 1, "y" => 1}, %{"x" => "1", "y" => 1}] do
        assert error_code(QaDriver.call_tool(driver, "qa_click", Map.put(args, "pid", pid))) == "invalid_arguments"
      end

      for clicks <- [0, 3, "2"] do
        assert error_code(QaDriver.call_tool(driver, "qa_click", %{"pid" => pid, "path" => "0", "clicks" => clicks})) == "invalid_arguments"
      end

      for key <- [nil, "", "A", "F1", "cmd+q", "ab", 36] do
        assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, "qa_key", %{"pid" => pid, "key" => key})
        assert message =~ "`key` must be one of return, enter"
      end

      for modifiers <- ["command", ["cmd"], ["shift", "shift"], [1]] do
        assert {:error, {:qa_tool, "invalid_arguments", message}} =
                 QaDriver.call_tool(driver, "qa_key", %{"pid" => pid, "key" => "q", "modifiers" => modifiers})

        assert message =~ "`modifiers`"
      end

      for command <- ["ax-select", "click", "key"], do: refute_received({:cmd, @helper, [^command | _rest], _opts})
    end

    test "hovers and opens a context menu at an element or a point through the helper", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)
      pid_arg = Integer.to_string(pid)

      # The app wrote no cursor report: the tool says so, and guesses no cursor.
      assert {:ok, %{"settled" => true, "under_pointer" => %{"role" => "AXRow"}, "cursor" => nil, "cursor_source" => "no_report", "cursor_note" => note}} =
               QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "path" => "0.3.1"})

      assert note =~ "wrote no cursor report"

      assert_received {:cmd, @helper, ["hover", ^pid_arg, "0.3.1"], _opts}

      assert {:ok, %{"hovered" => %{"x" => 120}}} = QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "x" => -40, "y" => 200})
      assert_received {:cmd, @helper, ["hover", ^pid_arg, "-40,200"], _opts}

      assert {:ok, %{"menu" => %{"items" => [%{"path" => "2.0", "title" => "Pause"}]}, "window_id" => 31}} =
               QaDriver.call_tool(driver, "qa_context_menu", %{"pid" => pid, "path" => "0.3.1"})

      assert_received {:cmd, @helper, ["context-menu", ^pid_arg, "0.3.1"], _opts}

      assert {:ok, _reply} = QaDriver.call_tool(driver, "qa_context_menu", %{"pid" => pid, "x" => 0, "y" => 32_768})
      assert_received {:cmd, @helper, ["context-menu", ^pid_arg, "0,32768"], _opts}
    end

    test "validates hover and context menu targets before calling the helper", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)

      bad_targets = [
        %{},
        %{"x" => 1},
        %{"y" => 1},
        %{"path" => "0..1"},
        %{"path" => 3},
        %{"x" => 1.5, "y" => 2},
        %{"x" => 32_769, "y" => 0},
        %{"x" => "1", "y" => 2}
      ]

      for tool <- ["qa_hover", "qa_context_menu"] do
        for args <- bad_targets do
          assert error_code(QaDriver.call_tool(driver, tool, Map.put(args, "pid", pid))) == "invalid_arguments"
        end

        both = %{"pid" => pid, "path" => "0", "x" => 1, "y" => 2}
        assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, tool, both)
        assert message =~ "not both"

        assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, tool, %{"pid" => pid, "x" => 1})
        assert message =~ "both `x` and `y`"
      end

      for command <- ["hover", "context-menu"], do: refute_received({:cmd, @helper, [^command | _rest], _opts})
    end

    test "scrolls the list at an element or a point to an edge or by a delta through the helper", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)
      pid_arg = Integer.to_string(pid)

      assert {:ok, %{"at_edge" => true, "visible" => %{"last" => %{"text" => "Run 120"}}}} =
               QaDriver.call_tool(driver, "qa_scroll", %{"pid" => pid, "path" => "0.3.1", "edge" => "bottom"})

      assert_received {:cmd, @helper, ["scroll", ^pid_arg, "0.3.1", "bottom", "pixel"], _opts}

      assert {:ok, _reply} = QaDriver.call_tool(driver, "qa_scroll", %{"pid" => pid, "x" => 300, "y" => 200, "dy" => -120})
      assert_received {:cmd, @helper, ["scroll", ^pid_arg, "300,200", "0,-120", "pixel"], _opts}

      assert {:ok, _reply} = QaDriver.call_tool(driver, "qa_scroll", %{"pid" => pid, "path" => "0.3", "dx" => 2_000, "unit" => "line"})
      assert_received {:cmd, @helper, ["scroll", ^pid_arg, "0.3", "2000,0", "line"], _opts}

      assert {:ok, _reply} = QaDriver.call_tool(driver, "qa_scroll", %{"pid" => pid, "path" => "0.3", "dx" => 0, "dy" => 20_000, "unit" => "pixel"})
      assert_received {:cmd, @helper, ["scroll", ^pid_arg, "0.3", "0,20000", "pixel"], _opts}
    end

    test "validates the scroll target, edge, delta and unit before calling the helper", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)

      bad = [
        {%{"edge" => "bottom"}, "both `x` and `y`"},
        {%{"path" => "0", "x" => 1, "y" => 1, "edge" => "top"}, "not both"},
        {%{"path" => "0"}, "non-zero `dx` or `dy`"},
        {%{"path" => "0", "dx" => 0, "dy" => 0}, "non-zero `dx` or `dy`"},
        {%{"path" => "0", "edge" => "middle"}, "`edge` must be one of top, bottom, left, right"},
        {%{"path" => "0", "edge" => "bottom", "dy" => 10}, "not both"},
        {%{"path" => "0", "edge" => "bottom", "dx" => 10}, "not both"},
        {%{"path" => "0", "dy" => 1.5}, "`dy` must be an integer"},
        {%{"path" => "0", "dy" => 20_001}, "from -20000 to 20000"},
        {%{"path" => "0", "dx" => -2_001, "unit" => "line"}, "from -2000 to 2000"},
        {%{"path" => "0", "dy" => 10, "unit" => "page"}, "`unit` must be pixel or line"}
      ]

      for {args, message} <- bad do
        assert {:error, {:qa_tool, "invalid_arguments", reason}} = QaDriver.call_tool(driver, "qa_scroll", Map.put(args, "pid", pid))
        assert reason =~ message
      end

      refute_received {:cmd, @helper, ["scroll" | _rest], _opts}
    end

    # TP-1678: the cursor the app reports in its QA root, `cursor/<pid>.json`.
    defp write_cursor!(driver, pid, fields) do
      %{qa_root: qa_root} = GenServer.call(driver, :config)
      report = Map.merge(%{"version" => 1, "at" => "2026-11-25T17:00:00Z", "pid" => pid, "pointer" => %{"x" => 120, "y" => 200}}, fields)
      File.mkdir_p!(Path.join(qa_root, "cursor"))
      File.write!(Path.join([qa_root, "cursor", "#{pid}.json"]), Jason.encode!(report))
    end

    defp recorded(cursor, element), do: %{"cursor" => cursor, "element" => element, "frame" => %{"x" => 100, "y" => 190, "w" => 80, "h" => 24}}

    test "returns the cursor the app recorded at the pointer and the element that set it", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)

      kinds = [{"pointing_hand", "queue-row-TP-1"}, {"i_beam", "settings-row-name"}, {"open_hand", "phases-list"}, {"closed_hand", "phases-list"}, {"resize_left_right", nil}]

      for {kind, element} <- kinds do
        write_cursor!(driver, pid, %{"cursor" => kind, "element" => element, "source" => "recorded", "recorded" => recorded(kind, element), "app_cursor" => kind})

        assert {:ok, %{"hovered" => %{"x" => 120}, "cursor" => ^kind, "cursor_element" => ^element, "cursor_source" => "recorded", "cursor_settled" => true, "app_cursor" => ^kind} = reply} =
                 QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "path" => "0.3.1"})

        assert reply["cursor_note"] =~ "The app set #{kind} here"
        if element, do: assert(reply["cursor_note"] =~ "for #{element}"), else: assert(reply["cursor_note"] =~ "outside any named element")
        refute Map.has_key?(reply, "cursor_recorded")
        refute Map.has_key?(reply, "cursor_unreadable")
      end
    end

    test "returns the arrow, and says no element set one, where nothing set a cursor", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)
      write_cursor!(driver, pid, %{"cursor" => "arrow", "source" => "none", "app_cursor" => "arrow"})

      assert {:ok, %{"cursor" => "arrow", "cursor_element" => nil, "cursor_source" => "none", "cursor_note" => note} = reply} =
               QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "x" => 120, "y" => 200})

      assert note == "No element set a cursor here: the arrow, the system's default."
      refute Map.has_key?(reply, "cursor_unreadable")
    end

    test "marks a cursor set outside the recorded places as such, with what they set there", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)
      write_cursor!(driver, pid, %{"cursor" => "i_beam", "source" => "unrecorded", "recorded" => recorded("pointing_hand", "open-button"), "app_cursor" => "i_beam"})

      assert {:ok, %{"cursor" => "i_beam", "cursor_element" => nil, "cursor_source" => "unrecorded", "cursor_recorded" => %{"cursor" => "pointing_hand", "element" => "open-button"}} = reply} =
               QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "path" => "0.3.1"})

      assert reply["cursor_note"] =~ "set outside the places that record the cursor (they set pointing_hand for open-button here)"
      assert reply["cursor_note"] =~ "That is a finding"

      write_cursor!(driver, pid, %{"cursor" => "resize_up_down", "source" => "unrecorded", "app_cursor" => "resize_up_down"})
      assert {:ok, %{"cursor_source" => "unrecorded", "cursor_recorded" => nil, "cursor_note" => note}} = QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "path" => "0.3.1"})
      assert note =~ "(they set none here)"

      write_cursor!(driver, pid, %{"cursor" => "crosshair", "source" => "unrecorded", "recorded" => recorded("pointing_hand", nil)})
      assert {:ok, %{"cursor_note" => note}} = QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "path" => "0.3.1"})
      assert note =~ "(they set pointing_hand, outside any named element here)"

      write_cursor!(driver, pid, %{"cursor" => "arrow", "source" => "guessed"})
      assert {:ok, %{"cursor_note" => note}} = QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "path" => "0.3.1"})
      assert note =~ ~s(the source "guessed", which this driver does not know)
    end

    test "reads the cursor report again until it is for the point the pointer moved to", %{worktree: worktree} do
      test = self()

      sleep = fn ms ->
        send(test, {:slept, ms})
        Process.get(:cursor_after_sleep, fn -> :ok end).()
        :ok
      end

      {driver, pid} = launched_app(worktree, sleep: sleep)
      write_cursor!(driver, pid, %{"pointer" => %{"x" => 10, "y" => 10}, "cursor" => "arrow", "source" => "none"})

      Process.put(:cursor_after_sleep, fn ->
        write_cursor!(driver, pid, %{"pointer" => %{"x" => 120.4, "y" => 199.6}, "cursor" => "pointing_hand", "element" => "slot-card-1", "source" => "recorded"})
      end)

      assert {:ok, %{"cursor" => "pointing_hand", "cursor_element" => "slot-card-1", "cursor_settled" => true}} =
               QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "path" => "0.3.1"})

      assert_received {:slept, 150}
      refute_received {:slept, _ms}

      # A report that never comes to the point is returned as the app's last word, marked unsettled.
      Process.delete(:cursor_after_sleep)
      write_cursor!(driver, pid, %{"pointer" => %{"x" => 10, "y" => 10}, "cursor" => "arrow", "source" => "none"})
      assert {:ok, %{"cursor" => "arrow", "cursor_settled" => false, "cursor_note" => note}} = QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "path" => "0.3.1"})
      assert note =~ "The app's last report is for the pointer at 10,10, not where it moved"
      for _read <- 1..5, do: assert_received({:slept, 150})
      refute_received {:slept, _ms}

      write_cursor!(driver, pid, %{"pointer" => nil, "cursor" => "arrow", "source" => "none"})

      assert {:ok, %{"cursor_settled" => false, "cursor_note" => "The app's last report says no pointer position. " <> _rest}} =
               QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "path" => "0.3.1"})
    end

    test "says when the app's cursor report cannot be read, and never names a cursor then", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree, sleep: fn _ms -> :ok end)
      %{qa_root: qa_root} = GenServer.call(driver, :config)
      File.mkdir_p!(Path.join(qa_root, "cursor"))

      cases = [{"not json", "not the app's JSON cursor report"}, {~s({"version":2}), "version 2"}, {~s({"version":1,"cursor":"arrow"}), "not the app's JSON cursor report"}]

      for {bytes, why} <- cases do
        File.write!(Path.join([qa_root, "cursor", "#{pid}.json"]), bytes)
        assert {:ok, %{"cursor" => nil, "cursor_source" => "bad_report", "cursor_note" => note}} = QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "path" => "0.3.1"})
        assert note =~ why
      end
    end

    test "opens a context menu with no cursor in the answer", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)
      write_cursor!(driver, pid, %{"cursor" => "pointing_hand", "source" => "recorded"})
      assert {:ok, reply} = QaDriver.call_tool(driver, "qa_context_menu", %{"pid" => pid, "path" => "0.3.1"})
      refute Map.has_key?(reply, "cursor")
      refute Map.has_key?(reply, "cursor_unreadable")
    end

    test "the QA helper no longer compares the system's cursor images" do
      helper = File.read!("priv/qa_driver/symphony-qa-driver.swift")

      for gone <- ~w(namedCursors cursorPrint NamedCursorPrints cursorDistance currentCursor settledCursor addCursor cursor_unreadable currentSystem) do
        refute helper =~ gone, "the helper still has #{gone}"
      end

      refute File.read!("lib/symphony_elixir/qa_driver.ex") =~ "cursor_unreadable"
    end

    test "passes the helper's row, click and key errors on to the agent", %{worktree: worktree} do
      replies = %{
        "ax-select" => {~s({"error":{"code":"not_a_row","message":"The element at 0.1 is not a table or outline row."}}), 1},
        "click" => {~s({"error":{"code":"covered","message":"Another app's window covers the element at 0.4"}}), 1},
        "key" => {~s({"error":{"code":"no_window","message":"The app has no focused window to send the key to."}}), 1},
        "hover" => {~s({"error":{"code":"not_on_screen","message":"Point 5,5 is not on screen"}}), 1},
        "context-menu" => {~s({"error":{"code":"no_menu","message":"No context menu opened at the element at 0.4."}}), 1},
        "scroll" => {~s({"error":{"code":"no_scroll_area","message":"Nothing scrolls at the element at 0.4."}}), 1}
      }

      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: replies}))

      assert {:error, {:qa_tool, "qa_not_a_row", _message}} = QaDriver.call_tool(driver, "qa_ax_select", %{"pid" => pid, "path" => "0.1"})
      assert {:error, {:qa_tool, "qa_covered", _message}} = QaDriver.call_tool(driver, "qa_click", %{"pid" => pid, "path" => "0.4"})
      assert {:error, {:qa_tool, "qa_no_window", _message}} = QaDriver.call_tool(driver, "qa_key", %{"pid" => pid, "key" => "escape"})
      assert {:error, {:qa_tool, "qa_not_on_screen", _message}} = QaDriver.call_tool(driver, "qa_hover", %{"pid" => pid, "x" => 5, "y" => 5})
      assert {:error, {:qa_tool, "qa_no_menu", _message}} = QaDriver.call_tool(driver, "qa_context_menu", %{"pid" => pid, "path" => "0.4"})
      assert {:error, {:qa_tool, "qa_no_scroll_area", _message}} = QaDriver.call_tool(driver, "qa_scroll", %{"pid" => pid, "path" => "0.4", "edge" => "top"})
    end

    test "a qa_screenshot through the agent's tools is on the ticket's record under the running step, and says so (TP-1681)", %{worktree: worktree} do
      windows = %{windows: [%{id: 21, title: "Main", layer: 0, onscreen: true, frame: %{x: 0, y: 0, w: 800, h: 600}}]}
      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: %{"windows" => {Jason.encode!(windows), 0}}}))
      issue_id = "issue-pictures-#{System.unique_integer([:positive])}"
      run_id = "qa-run-#{issue_id}"
      step = %{step_id: "walk_1", title: "Walk step 1", mode: "delegated"}
      # The ticket's record, which this event creates, belongs to the test's configured repository.
      {:ok, started} = TicketEvents.record(Config.repo_key!(), issue_id, "step.started", step, actor: {:agent, run_id, "qa"})

      opts = [
        tool_scope: :qa,
        qa_driver: driver,
        issue: %Issue{id: issue_id, identifier: "TP-9"},
        workspace: worktree,
        run_id: run_id
      ]

      response = DynamicTool.execute("qa_screenshot", %{"pid" => pid, "name" => "home"}, opts)
      assert response["success"]
      assert %{"files" => [%{"path" => "qa-evidence/home.png"}], "recorded" => [recorded]} = Jason.decode!(response["output"])

      assert [event] = RunStore.list_ticket_events(issue_id, types: ["evidence"])
      assert %{"path" => "qa-evidence/home.png", "event_id" => event.id, "artifact_id" => hd(event.artifacts)} == recorded
      assert %{run_id: ^run_id, parent: parent, payload: %{caption: "Screenshot home of Main, taken during the QA step Walk step 1"}} = event
      assert parent == started.id
      assert {:ok, %{label: "home.png"}} = Artifacts.get(hd(event.artifacts))

      # A session with no ticket takes no picture: the helper is never asked for one.
      response = DynamicTool.execute("qa_screenshot", %{"pid" => pid, "name" => "lost"}, Keyword.drop(opts, [:issue]))
      refute response["success"]
      assert %{"error" => %{"code" => "qa_picture_not_recorded"}} = Jason.decode!(response["output"])
      refute File.exists?(Path.join(worktree, "qa-evidence/lost.png"))
    end

    test "captures each on-screen window or one window id into qa-evidence", %{worktree: worktree} do
      windows = %{
        windows: [
          %{id: 21, title: "Main", layer: 0, onscreen: true, frame: %{x: 0, y: 0, w: 800, h: 600}},
          %{id: 22, title: "Settings", layer: 0, onscreen: true, frame: %{x: 0, y: 0, w: 548, h: 400}},
          %{id: 23, title: "Menu", layer: 101, onscreen: true, frame: %{x: 0, y: 0, w: 200, h: 120}},
          %{id: 24, title: "Bad frame", layer: 0, onscreen: true}
        ]
      }

      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: %{"windows" => {Jason.encode!(windows), 0}}}))

      assert {:ok, %{"files" => [%{"path" => "qa-evidence/step-1.png"}, %{"path" => "qa-evidence/step-2.png", "title" => "Settings"}]}} =
               QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "step"})

      assert {:ok, %{"files" => [%{"path" => "qa-evidence/menu.png", "window_id" => 23}]}} =
               QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "menu", "window_id" => 23})

      assert File.read!(Path.join(worktree, "qa-evidence/menu.png")) == "png"

      # A taken name is never replaced, and a planted symlink is never followed.
      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "menu", "window_id" => 23})) == "qa_screenshot_exists"

      outside = Path.join(System.tmp_dir!(), "qa-driver-outside-#{System.unique_integer([:positive])}")
      File.write!(outside, "keep")
      File.ln_s!(outside, Path.join(worktree, "qa-evidence/planted.png"))
      dangling = Path.join(System.tmp_dir!(), "qa-driver-dangling-#{System.unique_integer([:positive])}")
      File.ln_s!(dangling, Path.join(worktree, "qa-evidence/dangling.png"))

      for name <- ["planted", "dangling"] do
        assert {:error, {:qa_tool, "qa_screenshot_exists", message}} =
                 QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => name, "window_id" => 23})

        assert message =~ "new name"
      end

      assert File.read!(outside) == "keep"
      refute File.exists?(dangling)
      File.rm!(outside)

      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x", "window_id" => 99})) == "qa_window_not_found"
      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x", "window_id" => 0})) == "invalid_arguments"

      for name <- [nil, "", "../escape", ".hidden", "a/b", String.duplicate("n", 65)] do
        assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => name})) == "invalid_arguments"
      end
    end

    test "refuses unsafe evidence directories, missing windows and failed captures", %{root: root, worktree: worktree} do
      no_windows = host(%{helper_replies: %{"windows" => {~s({"windows":[]}), 0}}})
      {driver, pid} = launched_app(worktree, host: no_windows)
      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x"})) == "qa_no_window"

      File.mkdir_p!(Path.join(root, "outside"))
      File.ln_s!(Path.join(root, "outside"), Path.join(worktree, "qa-evidence"))
      {driver, pid} = launched_app(worktree)
      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x"})) == "qa_evidence_unsafe"
      assert File.ls!(Path.join(root, "outside")) == []
      File.rm!(Path.join(worktree, "qa-evidence"))

      # Errors, not crashes, when qa-evidence/ cannot be created or written.
      File.chmod!(worktree, 0o500)
      on_exit(fn -> File.chmod(worktree, 0o755) end)
      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x"})) == "qa_evidence_unsafe"
      File.chmod!(worktree, 0o755)

      File.mkdir!(Path.join(worktree, "qa-evidence"))
      File.chmod!(Path.join(worktree, "qa-evidence"), 0o500)
      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x"})) == "qa_screenshot_failed"
      File.chmod!(Path.join(worktree, "qa-evidence"), 0o755)

      failing_capture =
        host(%{
          cmd: fn
            @helper, ["screenshot" | _rest], _opts ->
              {:ok, {~s({"error":{"code":"screenshot_failed","message":"no image"}}), 1}}

            executable, args, opts ->
              default_cmd(executable, args, opts, %{"permissions" => {~s({"screen_recording":true}), 0}, "windows" => {~s({"windows":[{"id":5,"layer":0,"onscreen":true,"frame":{"w":10,"h":10}}]}), 0}})
          end
        })

      {driver, pid} = launched_app(worktree, host: failing_capture)
      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x"})) == "qa_screenshot_failed"
    end

    test "never copies a symlink planted at the screenshot staging path", %{root: root, worktree: worktree} do
      secret = Path.join(root, "secret")
      File.write!(secret, "host secret")

      planting_capture =
        host(%{
          cmd: fn
            @helper, ["screenshot" | _rest] = args, _opts ->
              File.ln_s!(secret, List.last(args))
              {:ok, {~s({"ok":true}), 0}}

            executable, args, opts ->
              default_cmd(executable, args, opts, %{"permissions" => {~s({"screen_recording":true}), 0}, "windows" => {~s({"windows":[{"id":5,"layer":0,"onscreen":true,"frame":{"w":10,"h":10}}]}), 0}})
          end
        })

      {driver, pid} = launched_app(worktree, host: planting_capture)
      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x"})) == "qa_screenshot_failed"
      refute File.exists?(Path.join(worktree, "qa-evidence/x.png"))
      assert File.read!(secret) == "host secret"
    end
  end

  describe "qa_drag, qa_crop, qa_measure and qa_wait_check (TP-1676)" do
    test "drags from one target to another through the helper, as a mouse does", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)
      pid_arg = Integer.to_string(pid)

      assert {:ok, %{"via" => "hid", "changed" => true, "under_pointer" => %{"role" => "AXRow"}}} =
               QaDriver.call_tool(driver, "qa_drag", %{"pid" => pid, "from" => %{"path" => "0.3.1"}, "to" => %{"x" => 120, "y" => 340}})

      assert_received {:cmd, @helper, ["drag", ^pid_arg, "0.3.1", "120,340", "150", "30"], opts}
      assert opts[:timeout_ms] == 30_000

      assert {:ok, _reply} =
               QaDriver.call_tool(driver, "qa_drag", %{
                 "pid" => pid,
                 "from" => %{"x" => -5, "y" => 0},
                 "to" => %{"path" => "0.4"},
                 "hold_ms" => 0,
                 "steps" => 200
               })

      assert_received {:cmd, @helper, ["drag", ^pid_arg, "-5,0", "0.4", "0", "200"], _opts}
    end

    test "checks the drag's arguments before the helper runs", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)
      to = %{"x" => 1, "y" => 2}

      for {args, words} <- [
            {%{"to" => to}, "`from` is required"},
            {%{"from" => "0.1", "to" => to}, "`from` is required"},
            {%{"from" => to}, "`to` is required"},
            {%{"from" => %{"path" => "0", "x" => 1}, "to" => to}, "`from`: Pass an element `path` or a point's `x` and `y`, not both."},
            {%{"from" => to, "to" => %{"x" => 1}}, "`to`: Pass an element `path`"},
            {%{"from" => to, "to" => to, "hold_ms" => 5_001}, "`hold_ms` must be an integer from 0 to 5000"},
            {%{"from" => to, "to" => to, "steps" => 1}, "`steps` must be an integer from 2 to 200"}
          ] do
        assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, "qa_drag", Map.put(args, "pid", pid))
        assert message =~ words
      end

      assert error_code(QaDriver.call_tool(driver, "qa_drag", %{"pid" => 4_242, "from" => to, "to" => to})) == "qa_pid_not_launched"
      refute_received {:cmd, @helper, ["drag" | _rest], _opts}
    end

    test "names what kept the helper from dragging", %{worktree: worktree} do
      covered = {~s({"error":{"code":"covered","message":"Dock covers point 1,2"}}), 1}
      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: %{"drag" => covered}}))
      point = %{"x" => 1, "y" => 2}

      assert {:error, {:qa_tool, "qa_covered", "Dock covers point 1,2"}} = QaDriver.call_tool(driver, "qa_drag", %{"pid" => pid, "from" => point, "to" => point})
    end

    test "waits inside Symphony, then checks the app as qa_check_app does", %{worktree: worktree} do
      test = self()
      sleep = fn ms -> send(test, {:slept, ms}) && :ok end
      ping = %{"ax-ping" => {~s({"ok":true,"responding":true}), 0}}
      {driver, pid} = launched_app(worktree, sleep: sleep, host: host(%{helper_replies: ping}))

      assert {:ok, %{"healthy" => true, "running" => true, "responding" => true, "page" => "Home", "waited_seconds" => 30}} =
               QaDriver.call_tool(driver, "qa_wait_check", %{"pid" => pid, "seconds" => 30, "page" => "Home"})

      assert_received {:slept, 30_000}
      assert_received {:cmd, @helper, ["ax-ping", _pid], _opts}
      assert QaDriver.app_check(driver).checked

      for seconds <- [0, 121, "30", nil] do
        assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, "qa_wait_check", %{"pid" => pid, "seconds" => seconds})
        assert message =~ "`seconds` must be an integer from 1 to 120"
      end

      assert error_code(QaDriver.call_tool(driver, "qa_wait_check", %{"pid" => pid, "seconds" => 5, "page" => 7})) == "invalid_arguments"
      assert error_code(QaDriver.call_tool(driver, "qa_wait_check", %{"seconds" => 5})) == "invalid_arguments"
      assert error_code(QaDriver.call_tool(driver, "qa_wait_check", %{"pid" => 4_242, "seconds" => 5})) == "qa_pid_not_launched"
      refute_received {:slept, _ms}
    end

    # TP-1677: the app's element report, in its QA root on the QA host.
    defp write_elements!(driver, pid, elements, page \\ "overview") do
      %{qa_root: qa_root} = GenServer.call(driver, :config)
      window = %{"number" => 7, "title" => "Symphony", "frame" => %{"x" => 0, "y" => 25, "w" => 1000, "h" => 500}, "key" => true}
      state = %{"page" => page, "page_title" => "Home", "ticket" => nil, "selected" => ["sidebar-home"], "focused" => []}
      report = %{"version" => 1, "at" => "2026-11-25T15:00:00Z", "pid" => pid, "windows" => [window], "state" => state, "elements" => elements, "names" => []}
      File.mkdir_p!(Path.join(qa_root, "elements"))
      File.write!(Path.join([qa_root, "elements", "#{pid}.json"]), Jason.encode!(report))
    end

    defp named(name, y, visible \\ true) do
      title = %{"x" => 180, "y" => y + 8, "w" => 300, "h" => 16}
      frame = %{"x" => 100, "y" => y, "w" => 800, "h" => 32}
      flags = %{"selected" => false, "focused" => false}
      Map.merge(flags, %{"name" => name, "frame" => frame, "visible" => visible, "window" => 7, "parts" => %{"title" => title}})
    end

    test "lists the named elements the app reports, with their parts' frames and its state", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)

      assert {:error, {:qa_tool, "qa_elements_missing", message}} = QaDriver.call_tool(driver, "qa_elements", %{"pid" => pid})
      assert message =~ "The app wrote no element report in its QA root"

      write_elements!(driver, pid, [named("queue-row-TP-1", 100), named("queue-row-TP-2", 700, false), named("sidebar-home", 40)])

      assert {:ok, %{"elements" => elements, "count" => 3, "state" => %{"page" => "overview", "selected" => ["sidebar-home"]}}} =
               QaDriver.call_tool(driver, "qa_elements", %{"pid" => pid})

      assert %{"name" => "queue-row-TP-1", "parts" => %{"title" => %{"x" => 180, "y" => 108}}} = hd(elements)

      assert {:ok, %{"elements" => [%{"name" => "queue-row-TP-1"}]}} =
               QaDriver.call_tool(driver, "qa_elements", %{"pid" => pid, "prefix" => "queue-row-", "visible_only" => true})

      assert error_code(QaDriver.call_tool(driver, "qa_elements", %{"pid" => pid, "visible_only" => "yes"})) == "invalid_arguments"
      assert error_code(QaDriver.call_tool(driver, "qa_elements", %{"pid" => 4_242})) == "qa_pid_not_launched"
      assert error_code(QaDriver.call_tool(driver, "qa_elements", %{})) == "invalid_arguments"
    end

    test "measures between named elements from the frames the app reports, with no picture", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)
      write_elements!(driver, pid, [named("queue-row-TP-1", 100), named("queue-row-TP-2", 140)])

      assert {:ok, %{"aligned" => aligned, "gap" => %{"y" => 8.0}, "offsets" => %{"top" => 40.0}}} =
               QaDriver.call_tool(driver, "qa_measure_elements", %{"pid" => pid, "a" => "queue-row-TP-1", "b" => "queue-row-TP-2"})

      assert aligned == ["center_x", "left", "right"]

      assert {:ok, %{"aligned" => ["center_x", "left", "right"]}} =
               QaDriver.call_tool(driver, "qa_measure_elements", %{"pid" => pid, "a" => "queue-row-TP-1:title", "b" => "queue-row-TP-2:title", "within" => 1})

      assert error_code(QaDriver.call_tool(driver, "qa_measure_elements", %{"pid" => pid, "a" => "queue-row-TP-9", "b" => "queue-row-TP-2"})) == "qa_element_not_found"
      assert error_code(QaDriver.call_tool(driver, "qa_measure_elements", %{"pid" => pid, "a" => "queue-row-TP-1"})) == "invalid_arguments"
      assert error_code(QaDriver.call_tool(driver, "qa_measure_elements", %{"pid" => 4_242, "a" => "a", "b" => "b"})) == "qa_pid_not_launched"
      assert error_code(QaDriver.call_tool(driver, "qa_measure_elements", %{"a" => "a", "b" => "b"})) == "invalid_arguments"
    end

    test "scrolls a named element into view with the helper's scroll, until the app reports it shown", %{worktree: worktree} do
      test = self()
      scrolled = %{"scroll" => {~s({"ok":true,"moved":{"x":0,"y":247}}), 0}}
      # The tool runs in the caller's process: the app reports again while Symphony waits after the scroll.
      sleep = fn ms ->
        send(test, {:slept, ms})
        Process.get(:report_after_sleep, fn -> :ok end).()
        :ok
      end

      {driver, pid} = launched_app(worktree, sleep: sleep, host: host(%{helper_replies: scrolled}))
      write_elements!(driver, pid, [named("done-row-TP-1", 700, false)])
      Process.put(:report_after_sleep, fn -> write_elements!(driver, pid, [named("done-row-TP-1", 300)]) end)

      assert {:ok, %{"name" => "done-row-TP-1", "frame" => %{"y" => 300}, "scrolls" => 1, "state" => %{"page" => "overview"}}} =
               QaDriver.call_tool(driver, "qa_scroll_to", %{"pid" => pid, "name" => "done-row-TP-1"})

      assert_received {:cmd, @helper, ["scroll", _pid, "500,275", "0,247", "pixel"], _opts}
      assert_received {:slept, 400}

      assert error_code(QaDriver.call_tool(driver, "qa_scroll_to", %{"pid" => pid})) == "invalid_arguments"
      assert error_code(QaDriver.call_tool(driver, "qa_scroll_to", %{"pid" => 4_242, "name" => "x"})) == "qa_pid_not_launched"
    end

    test "says which page the app shows, and what is selected, after the wait", %{worktree: worktree} do
      ping = %{"ax-ping" => {~s({"ok":true,"responding":true}), 0}}
      {driver, pid} = launched_app(worktree, sleep: fn _ms -> :ok end, host: host(%{helper_replies: ping}))

      assert {:ok, %{"healthy" => true, "app_state" => nil, "app_state_note" => note}} =
               QaDriver.call_tool(driver, "qa_wait_check", %{"pid" => pid, "seconds" => 2})

      assert note =~ "The app wrote no element report"

      write_elements!(driver, pid, [named("sidebar-home", 40)], "tickets")

      assert {:ok, %{"healthy" => true, "app_state" => %{"page" => "tickets", "selected" => ["sidebar-home"], "at" => "2026-11-25T15:00:00Z"}}} =
               QaDriver.call_tool(driver, "qa_wait_check", %{"pid" => pid, "seconds" => 2})

      assert {:ok, %{"app_state" => %{"page" => "tickets"}}} = QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid})
    end

    test "crops and measures a picture the pass saved, without the QA host", %{worktree: worktree} do
      driver = start_driver(worktree)
      black_box = fn x, y -> if x in 4..9 and y in 2..7, do: <<0, 0, 0, 255>>, else: <<255, 255, 255, 255>> end
      rgba = for y <- 0..9, x <- 0..19, into: <<>>, do: black_box.(x, y)
      File.mkdir_p!(Path.join(worktree, "qa-evidence"))
      File.write!(Path.join(worktree, "qa-evidence/home.png"), QaDriver.Picture.encode(20, 10, rgba, 2))

      assert {:ok, %{"path" => "qa-evidence/home-icon.png", "scale" => 4, "pixels" => %{"w" => 12, "h" => 12}}} =
               QaDriver.call_tool(driver, "qa_crop", %{"path" => "qa-evidence/home.png", "name" => "home-icon", "x" => 2, "y" => 1, "width" => 3, "height" => 3})

      assert File.regular?(Path.join(worktree, "qa-evidence/home-icon.png"))

      edges = [%{"x" => 0, "y" => 0, "width" => 10, "height" => 5, "side" => "left"}, %{"x" => 0, "y" => 0, "width" => 10, "height" => 5, "side" => "right"}]
      measured = QaDriver.call_tool(driver, "qa_measure", %{"path" => "home.png", "edges" => edges})
      assert {:ok, %{"edges" => [%{"at" => 2.0}, %{"at" => 5.0}], "distance" => 3.0}} = measured

      assert error_code(QaDriver.call_tool(driver, "qa_measure", %{"path" => "gone.png", "edges" => edges})) == "qa_picture_missing"
      refute_received {:cmd, @helper, _args, _opts}
    end
  end

  describe "qa_sample" do
    # What `/usr/bin/sample` writes: a thread that is not the main one first,
    # then the main thread stuck in a page's body under the run loop.
    @sample_report """
    Analysis of sampling Demo (pid 4242) every 1 millisecond
    Process:         Demo [4242]

    Call graph:
        2310 Thread_9001
        + 2310 start_wqthread  (in libsystem_pthread.dylib) + 8  [0x18f5a0b74]
        2310 Thread_9000   DispatchQueue_1: com.apple.main-thread  (serial)
        + 2310 start  (in dyld) + 1942  [0x18f1b2b98]
        +   2310 main  (in Demo) + 12  [0x100a8c1f0]
        +     2310 NSApplicationMain  (in AppKit) + 880  [0x18f6b5a2c]
        +       2200 -[NSApplication run]  (in AppKit) + 480  [0x18f6e0a40]
        +       ! 2200 TicketPage.body.getter  (in Demo) + 64  [0x100a9b000]
        +       ! : 2200 AttributeGraph::Graph::update  (in AttributeGraph) + 200  [0x1a0000000]
        +       110 -[NSApplication(NSEvent) _nextEventMatchingEventMask]  (in AppKit) + 1  [0x18f6e1000]

    Total number in stack (recursive counted multiple times):
    """

    # A fake `/usr/bin/sample`: it sends the test its arguments and answers with `reply`,
    # writing `report` to its `-file` first when there is one.
    defp sample_host(reply, report \\ @sample_report) do
      test = self()

      host(%{
        cmd: fn
          "/usr/bin/sample", args, opts ->
            send(test, {:sample, args, opts})
            if report, do: File.write!(List.last(args), report)
            reply

          executable, args, opts ->
            default_cmd(executable, args, opts, replies(%{}))
        end
      })
    end

    test "samples the app on the QA host and returns the main thread's heaviest stack with the report", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree, host: sample_host({:ok, {"Sample analysis of process written to file\n", 0}}))

      assert {:ok, payload} = QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid, "page" => "Ticket TP-1", "seconds" => 5, "name" => "hang.txt"})
      assert_received {:sample, [pid_arg, "5", "-mayDie", "-file", file], opts}
      assert pid_arg == Integer.to_string(pid)
      assert opts[:timeout_ms] > 5_000
      assert String.ends_with?(file, ".txt")
      refute File.exists?(file)

      assert payload["pid"] == pid
      assert payload["page"] == "Ticket TP-1"
      assert payload["seconds"] == 5
      assert payload["file"] == "qa-evidence/hang.txt"
      assert payload["thread"] =~ "com.apple.main-thread"

      assert payload["stack"] == [
               "2310 start  (in dyld) + 1942  [0x18f1b2b98]",
               "2310 main  (in Demo) + 12  [0x100a8c1f0]",
               "2310 NSApplicationMain  (in AppKit) + 880  [0x18f6b5a2c]",
               "2200 -[NSApplication run]  (in AppKit) + 480  [0x18f6e0a40]",
               "2200 TicketPage.body.getter  (in Demo) + 64  [0x100a9b000]",
               "2200 AttributeGraph::Graph::update  (in AttributeGraph) + 200  [0x1a0000000]"
             ]

      assert payload["note"] =~ "linear_attach_file"
      assert File.read!(Path.join(worktree, "qa-evidence/hang.txt")) == @sample_report

      assert {:error, {:qa_tool, "qa_sample_exists", _message}} = QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid, "name" => "hang"})

      assert {:ok, %{"seconds" => 3, "file" => "qa-evidence/sample-" <> _rest, "page" => nil}} = QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid})
      assert_received {:sample, [_pid, "3", "-mayDie", "-file", _file], _opts}
    end

    test "takes the first thread when none is named main, and says when the report has no call graph", %{worktree: worktree} do
      unnamed = String.replace(@sample_report, "DispatchQueue_1: com.apple.main-thread  (serial)", "")
      {driver, pid} = launched_app(worktree, host: sample_host({:ok, {"", 0}}, unnamed))

      assert {:ok, %{"thread" => "2310 Thread_9001", "stack" => ["2310 start_wqthread  (in libsystem_pthread.dylib) + 8  [0x18f5a0b74]"]}} =
               QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid, "name" => "unnamed"})

      {driver, pid} = launched_app(worktree, host: sample_host({:ok, {"", 0}}, "Analysis of sampling Demo\n"))

      assert {:ok, %{"thread" => nil, "stack" => [], "note" => note}} = QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid, "name" => "empty"})
      assert note =~ "qa-evidence/empty.txt"
    end

    test "answers qa_no_app when the app is not launched or gone", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree, host: sample_host({:ok, {"sample cannot examine process 1 because the process does not exist.\n", 255}}, nil))
      stranger = System.pid() |> String.to_integer()

      assert {:error, {:qa_tool, "qa_no_app", message}} = QaDriver.call_tool(driver, "qa_sample", %{"pid" => stranger})
      assert message =~ "not launched by qa_launch_app"
      refute_received {:sample, _args, _opts}

      assert {:error, {:qa_tool, "qa_no_app", message}} = QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid})
      assert message =~ "does not exist"
      assert_received {:sample, _args, _opts}

      assert_received {:launched, _executable, _opts, port, ^pid}
      send(driver, {port, {:exit_status, 134}})

      assert {:error, {:qa_tool, "qa_no_app", message}} = QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid})
      assert message =~ "status 134"
    end

    test "answers qa_no_app when the app exits while sample runs", %{worktree: worktree} do
      test = self()

      exiting =
        host(%{
          cmd: fn
            "/usr/bin/sample", _args, _opts ->
              send(test, :sampling)
              receive do: (:exited -> {:error, :closed})

            executable, args, opts ->
              default_cmd(executable, args, opts, replies(%{}))
          end
        })

      {driver, pid} = launched_app(worktree, host: exiting)
      assert_received {:launched, _executable, _opts, port, ^pid}
      task = Task.async(fn -> QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid}) end)
      assert_receive :sampling
      send(driver, {port, {:exit_status, 0}})
      assert QaDriver.launched_app?(driver)
      send(task.pid, :exited)
      assert {:error, {:qa_tool, "qa_no_app", message}} = Task.await(task)
      assert message =~ "exited with status 0"
    end

    test "fails with qa_sample_failed when sample fails on a running app or its report is unreadable", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree, host: sample_host({:ok, {"sample: permission denied\n", 1}}, nil))
      assert {:error, {:qa_tool, "qa_sample_failed", message}} = QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid})
      assert message =~ "status 1: sample: permission denied"

      {driver, pid} = launched_app(worktree, host: sample_host({:error, :timeout}, nil))
      assert {:error, {:qa_tool, "qa_sample_failed", message}} = QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid})
      assert message =~ ":timeout"

      {driver, pid} = launched_app(worktree, host: sample_host({:ok, {"", 0}}, nil))
      assert {:error, {:qa_tool, "qa_sample_failed", message}} = QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid, "name" => "lost"})
      assert message =~ "could not be read"

      {driver, pid} = launched_app(worktree, host: sample_host({:ok, {"", 0}}))
      File.mkdir_p!(Path.join(worktree, "qa-evidence"))
      File.chmod!(Path.join(worktree, "qa-evidence"), 0o500)
      assert {:error, {:qa_tool, "qa_sample_failed", message}} = QaDriver.call_tool(driver, "qa_sample", %{"pid" => pid, "name" => "denied"})
      assert message =~ "Could not save qa-evidence/denied.txt"
      File.chmod!(Path.join(worktree, "qa-evidence"), 0o755)
    end

    test "refuses bad arguments before sampling", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree, host: sample_host({:ok, {"", 0}}))

      for args <- [%{"seconds" => 0}, %{"seconds" => 11}, %{"seconds" => "5"}, %{"name" => 5}, %{"name" => "../x"}, %{"page" => 5}] do
        assert error_code(QaDriver.call_tool(driver, "qa_sample", Map.put(args, "pid", pid))) == "invalid_arguments"
      end

      assert error_code(QaDriver.call_tool(driver, "qa_sample", %{})) == "invalid_arguments"
      refute_received {:sample, _args, _opts}
    end
  end

  describe "qa_api_requests" do
    defp api_requests(driver), do: QaDriver.call_tool(driver, "qa_api_requests", %{})

    test "returns the requests the app logged under its QA root and takes the log away", %{worktree: worktree} do
      {driver, _pid} = launched_app(worktree)
      %{qa_root: qa_root} = GenServer.call(driver, :config)

      # No log yet: the app answered no POST.
      assert api_requests(driver) == {:ok, %{"requests" => [], "dropped" => 0, "root" => 1}}

      File.mkdir_p!(qa_root)
      log = Path.join(qa_root, "api-requests.jsonl")
      File.write!(log, ~s({"body":{"id":"TP-1"},"method":"POST","path":"/api/v1/refresh"}\nnot json\n))

      assert api_requests(driver) ==
               {:ok, %{"requests" => [%{"body" => %{"id" => "TP-1"}, "method" => "POST", "path" => "/api/v1/refresh"}, "not json"], "dropped" => 0, "root" => 1}}

      refute File.exists?(log)
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      assert Path.wildcard(Path.join(host_dir, "api-requests-*.jsonl")) == []
      assert api_requests(driver) == {:ok, %{"requests" => [], "dropped" => 0, "root" => 1}}

      File.write!(log, Enum.map_join(1..502, &~s({"n":#{&1}}\n)))
      assert {:ok, %{"requests" => [%{"n" => 3} | _rest] = requests, "dropped" => 2}} = api_requests(driver)
      assert length(requests) == 500
    end

    test "returns the reads beside the moves in time order, narrowed by method or path", %{worktree: worktree} do
      {driver, _pid} = launched_app(worktree)
      %{qa_root: qa_root} = GenServer.call(driver, :config)
      File.mkdir_p!(qa_root)
      moves = Path.join(qa_root, "api-requests.jsonl")
      reads = Path.join(qa_root, "api-reads.jsonl")

      pause = %{"at" => "2026-11-20T19:45:05Z", "method" => "POST", "path" => "/api/v1/control/pause"}
      state = fn at -> %{"at" => at, "method" => "GET", "path" => "/api/v1/state", "status" => 200} end
      health = %{"at" => "2026-11-20T19:45:05Z", "method" => "GET", "path" => "/api/v1/health", "status" => 200}

      File.write!(moves, Jason.encode!(pause) <> "\n")

      File.write!(
        reads,
        Enum.map_join([state.("2026-11-20T19:45:00Z"), health, state.("2026-11-20T19:45:10Z")], &(Jason.encode!(&1) <> "\n"))
      )

      # Only the state path: the others stay for a later call.
      assert QaDriver.call_tool(driver, "qa_api_requests", %{"path" => "/api/v1/state"}) ==
               {:ok, %{"requests" => [state.("2026-11-20T19:45:00Z"), state.("2026-11-20T19:45:10Z")], "dropped" => 0, "root" => 1}}

      refute File.exists?(moves)
      refute File.exists?(reads)
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      assert Path.wildcard(Path.join(host_dir, "api-reads-*.jsonl")) == []

      # A newer read the app logged meanwhile joins the held ones, in time order.
      File.write!(reads, Jason.encode!(state.("2026-11-20T19:45:15Z")) <> "\n" <> "not json\n")

      assert QaDriver.call_tool(driver, "qa_api_requests", %{"method" => "post"}) ==
               {:ok, %{"requests" => [pause], "dropped" => 0, "root" => 1}}

      assert QaDriver.call_tool(driver, "qa_api_requests", %{"method" => "GET", "path" => "/api/v1/health"}) ==
               {:ok, %{"requests" => [health], "dropped" => 0, "root" => 1}}

      assert api_requests(driver) == {:ok, %{"requests" => [state.("2026-11-20T19:45:15Z"), "not json"], "dropped" => 0, "root" => 1}}
      assert api_requests(driver) == {:ok, %{"requests" => [], "dropped" => 0, "root" => 1}}

      # An overflow drops the oldest of the matching requests, and counts them.
      File.write!(reads, Enum.map_join(1..503, &(Jason.encode!(%{"n" => &1, "method" => "GET", "path" => "/api/v1/state"}) <> "\n")))
      File.write!(moves, Jason.encode!(pause) <> "\n")

      assert {:ok, %{"requests" => [%{"n" => 4} | _rest] = requests, "dropped" => 3}} =
               QaDriver.call_tool(driver, "qa_api_requests", %{"method" => "GET"})

      assert length(requests) == 500
      assert api_requests(driver) == {:ok, %{"requests" => [pause], "dropped" => 0, "root" => 1}}

      for {key, value} <- [{"method", 1}, {"path", ""}] do
        assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, "qa_api_requests", %{key => value})
        assert message =~ "`#{key}` must be a non-empty string"
      end
    end

    test "keeps the moves it took when the read log cannot be taken", %{worktree: worktree} do
      denied = fn
        "/bin/mv", ["-f", log, _taken] = args, opts ->
          if String.ends_with?(log, "api-reads.jsonl"),
            do: {:ok, {"mv: Permission denied\n", 1}},
            else: default_cmd("/bin/mv", args, opts, %{})

        exe, args, opts ->
          default_cmd(exe, args, opts, %{})
      end

      driver = start_driver(worktree, host: host(%{cmd: denied}))
      %{qa_root: qa_root} = GenServer.call(driver, :config)
      File.mkdir_p!(qa_root)
      File.write!(Path.join(qa_root, "api-requests.jsonl"), ~s({"method":"POST","path":"/api/v1/refresh"}\n))

      assert {:error, {:qa_tool, "qa_api_requests_failed", message}} = api_requests(driver)
      assert message =~ "api-reads.jsonl could not be taken: mv: Permission denied"
      refute File.exists?(Path.join(qa_root, "api-requests.jsonl"))
      assert GenServer.call(driver, {:select_requests, 1, %{}}) == [%{"method" => "POST", "path" => "/api/v1/refresh"}]
    end

    test "reports a log that cannot be read", %{worktree: worktree} do
      driver = start_driver(worktree, host: Map.put(host(), :read, fn _path -> {:error, :unreadable} end))
      %{qa_root: qa_root} = GenServer.call(driver, :config)
      File.mkdir_p!(qa_root)
      File.write!(Path.join(qa_root, "api-requests.jsonl"), "{}\n")

      assert {:error, {:qa_tool, "qa_api_requests_failed", message}} = api_requests(driver)
      assert message =~ "api-requests.jsonl could not be read"
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      assert Path.wildcard(Path.join(host_dir, "api-requests-*.jsonl")) == []
    end

    test "reports a log that cannot be taken aside", %{worktree: worktree} do
      denied = fn
        "/bin/mv", _args, _opts -> {:ok, {"mv: Permission denied\n", 1}}
        exe, args, opts -> default_cmd(exe, args, opts, %{})
      end

      driver = start_driver(worktree, host: host(%{cmd: denied}))
      assert {:error, {:qa_tool, "qa_api_requests_failed", message}} = api_requests(driver)
      assert message =~ "could not be taken: mv: Permission denied"

      down = start_driver(worktree, host: host(%{cmd: fn _exe, _args, _opts -> {:error, :closed} end}))
      assert {:error, {:qa_tool, "qa_api_requests_failed", message}} = api_requests(down)
      assert message =~ "could not be taken: :closed"
    end
  end

  describe "QA roots" do
    defp launch(driver, args) do
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", args) end)
      assert {:ok, %{"pid" => pid}} = result
      assert_received {:launched, _executable, launch_opts, _port, ^pid}
      {result, launch_opts}
    end

    defp built_driver(worktree, opts \\ []) do
      driver = start_driver(worktree, opts)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      driver
    end

    defp qa_root_env(launch_opts) do
      {_name, value} = Enum.find(launch_opts[:env], fn {name, _value} -> name == "SYMPHONY_BAR_QA_ROOT" end)
      to_string(value)
    end

    test "each fresh_root launch gets a new, empty root with no settings shared, and root reuses one", %{worktree: worktree} do
      driver = built_driver(worktree, host: host(%{helper_replies: %{"ax-ping" => {~s({"ok":true,"responding":true}), 0}}}))
      %{host_dir: host_dir, qa_root: first} = GenServer.call(driver, :config)

      # The first launch records its first run in root 1, as the app does.
      {{:ok, %{"root" => 1}}, first_opts} = launch(driver, %{})
      assert first_opts[:cd] == first
      File.write!(Path.join(first, "settings.plist"), "setupFirstRunRecorded")

      {{:ok, %{"pid" => second, "root" => 2}}, second_opts} = launch(driver, %{"fresh_root" => true})
      root_two = Path.join(host_dir, "qa-root-2")
      assert second_opts[:cd] == root_two
      assert qa_root_env(second_opts) == root_two
      assert File.ls!(root_two) == []
      # The second launch records its own first run.
      File.write!(Path.join(root_two, "settings.plist"), "setupFirstRunRecorded")

      {{:ok, %{"root" => 3}}, third_opts} = launch(driver, %{"fresh_root" => true, "root" => nil})
      root_three = Path.join(host_dir, "qa-root-3")
      assert third_opts[:cd] == root_three
      assert qa_root_env(third_opts) == root_three
      assert File.ls!(root_three) == []

      # Both arguments keep the launch's other handling: the stub, the playbook's launch_env.
      assert [{_remote, local}] = second_opts[:reverse_forwards]
      assert [{_remote, ^local}] = third_opts[:reverse_forwards]

      assert {:ok, %{"quit" => true}} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => second})
      {{:ok, %{"pid" => again, "root" => 2}}, again_opts} = launch(driver, %{"root" => 2, "fresh_root" => false})
      assert again_opts[:cd] == root_two
      assert File.read!(Path.join(root_two, "settings.plist")) == "setupFirstRunRecorded"

      assert {:ok, %{"healthy" => true, "root" => 2}} = QaDriver.call_tool(driver, "qa_check_app", %{"pid" => again})
    end

    test "refuses an unknown root, naming the pass's roots, and arguments that don't fit", %{worktree: worktree} do
      driver = built_driver(worktree)
      {{:ok, %{"root" => 2}}, _opts} = launch(driver, %{"fresh_root" => true})

      for root <- [3, 0, "2", false] do
        assert {:error, {:qa_tool, "qa_unknown_root", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"root" => root})
        assert message =~ "QA root #{inspect(root)} is not one of this pass's QA roots (1, 2)"
        assert message =~ "fresh_root: true"
      end

      assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"fresh_root" => true, "root" => 1})
      assert message =~ "not both"
      assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"fresh_root" => "yes"})
      assert message =~ "`fresh_root` must be true or false"
      refute_received {:launched, _executable, _opts, _port, _pid}
      assert %{roots: roots} = :sys.get_state(driver)
      assert Map.keys(roots) == [1, 2]
    end

    test "fails a fresh launch whose root can't be made, and keeps a root whose app failed to start", %{worktree: worktree} do
      driver = built_driver(worktree)
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      File.mkdir!(Path.join(host_dir, "qa-root-2"))

      assert {:error, {:qa_tool, "qa_launch_failed", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"fresh_root" => true})
      assert message =~ "A fresh QA root could not be made on the QA host at #{host_dir}/qa-root-2"
      assert message =~ "File exists"
      refute_received {:launched, _executable, _opts, _port, _pid}

      {:ok, attempts} = Agent.start_link(fn -> 0 end)
      test = self()

      launch = fn executable, opts ->
        if Agent.get_and_update(attempts, &{&1, &1 + 1}) == 0 do
          {:error, "exec format error"}
        else
          port = Port.open({:spawn, "cat"}, [:binary])
          pid = System.unique_integer([:positive]) + 100_000
          send(test, {:launched, executable, opts, port, pid})
          {:ok, port, pid}
        end
      end

      failing = built_driver(worktree, host: host(%{launch: launch}))
      %{host_dir: failing_dir} = GenServer.call(failing, :config)
      assert error_code(QaDriver.call_tool(failing, "qa_launch_app", %{"fresh_root" => true})) == "qa_launch_failed"
      assert File.dir?(Path.join(failing_dir, "qa-root-2"))

      {{:ok, %{"root" => 3}}, opts} = launch(failing, %{"fresh_root" => true})
      assert opts[:cd] == Path.join(failing_dir, "qa-root-3")
      {{:ok, %{"root" => 2}}, opts} = launch(failing, %{"root" => 2})
      assert opts[:cd] == Path.join(failing_dir, "qa-root-2")
    end

    test "qa_api_requests reads only the named root's log, the last launch's by default", %{worktree: worktree} do
      driver = built_driver(worktree)
      %{qa_root: first} = GenServer.call(driver, :config)
      assert QaDriver.call_tool(driver, "qa_api_requests", %{}) == {:ok, %{"requests" => [], "dropped" => 0, "root" => 1}}

      {{:ok, %{"root" => 2}}, opts} = launch(driver, %{"fresh_root" => true})
      File.write!(Path.join(first, "api-requests.jsonl"), ~s({"path":"/api/v1/one"}\n))
      File.write!(Path.join(opts[:cd], "api-requests.jsonl"), ~s({"path":"/api/v1/two"}\n))

      assert QaDriver.call_tool(driver, "qa_api_requests", %{"root" => 1}) ==
               {:ok, %{"requests" => [%{"path" => "/api/v1/one"}], "dropped" => 0, "root" => 1}}

      assert QaDriver.call_tool(driver, "qa_api_requests", %{}) ==
               {:ok, %{"requests" => [%{"path" => "/api/v1/two"}], "dropped" => 0, "root" => 2}}

      assert {:error, {:qa_tool, "qa_unknown_root", message}} = QaDriver.call_tool(driver, "qa_api_requests", %{"root" => 5})
      assert message =~ "(1, 2)"
    end

    test "qa_open_status_menu asks the app in its own root", %{worktree: worktree} do
      driver = built_driver(worktree, host: host(%{cmd: opening_app_cmd(self())}), status_menu_poll: {5, 1})
      {{:ok, %{"pid" => pid, "root" => 2}}, opts} = launch(driver, %{"fresh_root" => true})

      assert {:ok, %{"window_id" => 21}} = QaDriver.call_tool(driver, "qa_open_status_menu", %{"pid" => pid})
      expected = Path.join([opts[:cd], "status-menu", "open-#{pid}"])
      assert_received {:request_taken, ^expected}
    end
  end

  describe "qa_put_file" do
    defp put_file(driver, args), do: QaDriver.call_tool(driver, "qa_put_file", args)

    defp write_fixture!(path, contents \\ "repos: []\n") do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
      path
    end

    test "copies a fixture in qa-evidence or $TMPDIR into the run directory's files/", %{root: root, worktree: worktree} do
      tmp_real = Path.join(root, "tmp-real")
      File.mkdir_p!(tmp_real)
      tmp_link = Path.join(root, "tmp-link")
      File.ln_s!(tmp_real, tmp_link)
      driver = start_driver(worktree, tmp_dir: tmp_link)
      %{host_dir: host_dir} = GenServer.call(driver, :config)

      fixture = write_fixture!(Path.join(worktree, "qa-evidence/qa-config/symphony.yml"))
      copy = Path.join(host_dir, "files/symphony.yml")
      assert {:ok, %{"path" => ^copy, "bytes" => 10}} = put_file(driver, %{"local_path" => "qa-evidence/qa-config/symphony.yml"})
      assert File.read!(copy) == "repos: []\n"
      other = Path.join(host_dir, "files/other.yml")
      assert {:ok, %{"path" => ^other}} = put_file(driver, %{"local_path" => fixture, "remote_name" => "other.yml"})

      write_fixture!(Path.join(tmp_real, "qa/WORKFLOW.md"), "")
      expected = Path.join(host_dir, "files/WORKFLOW.md")
      assert {:ok, %{"path" => ^expected, "bytes" => 0}} = put_file(driver, %{"local_path" => Path.join(tmp_link, "qa/WORKFLOW.md")})
    end

    test "refuses files outside the worktree and $TMPDIR, links, non-regular and oversized files", %{root: root, worktree: worktree} do
      driver = start_driver(worktree)
      outside = write_fixture!(Path.join(root, "outside/secret.yml"))
      evidence = Path.join(worktree, "qa-evidence")
      fixture = write_fixture!(Path.join(evidence, "symphony.yml"))
      File.ln_s!(outside, Path.join(evidence, "link.yml"))
      File.ln_s!(Path.dirname(outside), Path.join(evidence, "outside-dir"))
      File.ln_s!("loop", Path.join(evidence, "loop"))
      File.ln!(fixture, Path.join(evidence, "hard.yml"))
      write_fixture!(Path.join(evidence, "big.yml"), String.duplicate("x", 1_000_001))
      locked = write_fixture!(Path.join(evidence, "locked.yml"))
      File.chmod!(locked, 0o000)

      for {local_path, expected} <- [
            {outside, "is outside the QA worktree and $TMPDIR"},
            {"../outside/secret.yml", "is outside the QA worktree and $TMPDIR"},
            {"qa-evidence/outside-dir/secret.yml", "is outside the QA worktree and $TMPDIR"},
            {"qa-evidence/link.yml", "is a symlink"},
            {"qa-evidence/loop/x.yml", "could not be read: :eloop"},
            {"qa-evidence/missing.yml", "could not be read: :enoent"},
            {"qa-evidence", "is not a regular file"},
            {"qa-evidence/hard.yml", "has other hard links"},
            {"qa-evidence/big.yml", "is over 1000000 bytes"},
            {"qa-evidence/locked.yml", "could not be read: :eacces"}
          ] do
        assert {:error, {:qa_tool, "qa_put_file_refused", message}} = put_file(driver, %{"local_path" => local_path})
        assert message =~ expected, "#{local_path}: #{message}"
      end
    end

    test "refuses bad arguments", %{worktree: worktree} do
      driver = start_driver(worktree)

      for args <- [%{}, %{"local_path" => ""}, %{"local_path" => 7}, %{"local_path" => "a\0b"}] do
        assert {:error, {:qa_tool, "invalid_arguments", message}} = put_file(driver, args)
        assert message =~ "local_path"
      end

      for args <- [
            %{"local_path" => "qa-evidence/a.yml", "remote_name" => "../a.yml"},
            %{"local_path" => "qa-evidence/a.yml", "remote_name" => ".hidden"},
            %{"local_path" => "qa-evidence/a.yml", "remote_name" => 5},
            %{"local_path" => "qa-evidence/my config.yml"}
          ] do
        assert {:error, {:qa_tool, "invalid_arguments", message}} = put_file(driver, args)
        assert message =~ "remote_name"
      end
    end
  end

  describe "app stand-ins" do
    # A git bundle of a repo with `files`, made the way the playbook says.
    defp bundle!(dir, files) do
      repo = Path.join(dir, "repo-#{System.unique_integer([:positive])}")
      File.mkdir_p!(repo)
      for {name, contents} <- files, do: File.write!(Path.join(repo, name), contents)
      git = fn args -> {_output, 0} = System.cmd("git", ["-c", "user.name=QA", "-c", "user.email=qa@example.com" | args], cd: repo, stderr_to_stdout: true) end
      git.(["init", "--quiet", "--initial-branch=main"])
      git.(["add", "."])
      git.(["commit", "--quiet", "-m", "fixture"])
      bundle = repo <> ".bundle"
      git.(["bundle", "create", bundle, "--all"])
      bundle
    end

    defp put_checkout(driver, args), do: QaDriver.call_tool(driver, "qa_put_checkout", args)

    test "the launched app runs Symphony's fake gh, which hands each call to the agent's gh stub", %{root: root, worktree: worktree} do
      app = """
      #!/bin/sh
      "$SYMPHONY_BAR_GH" api repos/acme/widgets --jq .default_branch; echo "first=$?"
      "$SYMPHONY_BAR_GH" pr create --title 'Add WORKFLOW.md' --body 'two
      lines & = %'; echo "second=$?"
      SYMPHONY_QA_GH_URL= "$SYMPHONY_BAR_GH" auth status; echo "third=$?"
      SYMPHONY_QA_GH_URL=http://127.0.0.1:1 "$SYMPHONY_BAR_GH" auth status; echo "fourth=$?"
      """

      build = fn
        "/bin/sh", ["-c", "make app"], opts ->
          write_bundle(opts[:cd], app)
          File.chmod!(Path.join([opts[:cd], @app, "Contents/MacOS/Demo"]), 0o755)
          {:ok, {"", 0}}

        executable, args, opts ->
          default_cmd(executable, args, opts, %{})
      end

      driver = start_driver(worktree, tmp_dir: root, host: host(%{cmd: build, launch: &launch_here/2}))
      {:ok, [port | _rest]} = QaDriver.host_ports(driver)
      start_supervised!({Bandit, plug: {GhStub, test: self()}, ip: {127, 0, 0, 1}, port: port, startup_log: false})

      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"gh_stub_port" => port}) end)
      assert {:ok, %{"pid" => pid}} = result
      wait_until(fn -> :sys.get_state(driver).apps[pid].exit_status != nil end, 1_000)
      assert {:ok, %{"output" => output, "exit_status" => 0}} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})

      assert_received {:gh_call, "4", ["api", "repos/acme/widgets", "--jq", ".default_branch"]}
      assert_received {:gh_call, "6", ["pr", "create", "--title", "Add WORKFLOW.md", "--body", "two\nlines & = %"]}
      assert output =~ "main\nfirst=0\n"
      assert output =~ "gh stub: no answer for pr create --title Add WORKFLOW.md --body two\nlines & = %\nsecond=1\n"
      assert output =~ "SYMPHONY_QA_GH_URL is not set\nthird=1\n"
      assert output =~ "couldn't reach the gh stub at http://127.0.0.1:1\nfourth=1\n"

      %{host_dir: host_dir} = GenServer.call(driver, :config)
      assert File.stat!(Path.join(host_dir, "bin/gh")).mode |> Bitwise.band(0o777) == 0o700
    end

    test "puts a checkout of a bundle and opens the folder picker in it", %{root: root, worktree: worktree} do
      driver = start_driver(worktree, tmp_dir: root)
      bundle = bundle!(root, %{"package.json" => "{}\n"})

      assert {:ok, %{"path" => path, "remote_url" => "https://github.com/acme/widgets.git"}} =
               put_checkout(driver, %{"local_path" => bundle, "remote_url" => "https://github.com/acme/widgets"})

      %{scratch_dir: scratch_dir, host_dir: host_dir} = GenServer.call(driver, :config)
      assert path == Path.join(host_dir, "checkouts/widgets")
      assert File.read!(Path.join(path, "package.json")) == "{}\n"
      assert {"https://github.com/acme/widgets.git\n", 0} = System.cmd("git", ["-C", path, "remote", "get-url", "origin"])
      assert {"origin/main\n", 0} = System.cmd("git", ["-C", path, "symbolic-ref", "--short", "refs/remotes/origin/HEAD"])
      assert File.ls!(scratch_dir) |> Enum.filter(&String.ends_with?(&1, ".bundle")) == []
      assert File.ls!(Path.join(host_dir, "files")) == []

      assert {:ok, %{"path" => other}} =
               put_checkout(driver, %{"local_path" => bundle, "remote_url" => "https://github.com/acme/widgets.git", "remote_name" => "with-workflow"})

      assert other == Path.join(host_dir, "checkouts/with-workflow")

      assert {:error, {:qa_tool, "qa_put_checkout_failed", message}} =
               put_checkout(driver, %{"local_path" => bundle, "remote_url" => "https://github.com/acme/widgets"})

      assert message =~ "already exists; pass another remote_name"

      {:ok, [gh_port, linear_port, feed_port | _rest]} = QaDriver.host_ports(driver)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      args = %{
        "gh_stub_port" => gh_port,
        "linear_stub_port" => linear_port,
        "open_panel_dir" => path,
        "update_feed_port" => feed_port,
        "update_check_interval_seconds" => 30
      }

      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", args) end)
      assert {:ok, %{"pid" => _pid}} = result
      assert_received {:launched, _executable, launch_opts, _port, _pid}
      env = Map.new(launch_opts[:env])
      assert env["SYMPHONY_BAR_GH"] == Path.join(host_dir, "bin/gh")
      assert env["SYMPHONY_QA_GH_URL"] == "http://localhost:#{gh_port}"
      assert env["SYMPHONY_QA_LINEAR_URL"] == "http://localhost:#{linear_port}/graphql"
      assert env["SYMPHONY_BAR_QA_OPEN_PANEL_DIR"] == path
      assert env["SYMPHONY_BAR_UPDATE_URL"] == "http://localhost:#{feed_port}/releases/latest"
      assert env["SYMPHONY_BAR_UPDATE_CHECK_INTERVAL"] == "30"

      # Without stand-in arguments the app gets none of them.
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert {:ok, %{"pid" => _pid}} = result
      assert_received {:launched, _executable, launch_opts, _port, _pid}

      stand_in_names = ~w(SYMPHONY_BAR_GH SYMPHONY_QA_LINEAR_URL SYMPHONY_BAR_QA_OPEN_PANEL_DIR SYMPHONY_BAR_UPDATE_URL SYMPHONY_BAR_UPDATE_CHECK_INTERVAL)

      refute Enum.any?(launch_opts[:env], fn {name, _value} -> name in stand_in_names end)
    end

    test "refuses stand-in arguments it can't honour", %{worktree: worktree} do
      driver = start_driver(worktree)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      {:ok, [port | _rest] = ports} = QaDriver.host_ports(driver)
      unused = Enum.find(40_000..60_000, &(&1 not in ports))

      for {args, expected} <- [
            {%{"gh_stub_port" => unused}, "`gh_stub_port` must be one of QA_HOST_PORTS (#{Enum.join(ports, ", ")})"},
            {%{"gh_stub_port" => "#{port}"}, "`gh_stub_port` must be one of QA_HOST_PORTS"},
            {%{"linear_stub_port" => unused}, "`linear_stub_port` must be one of QA_HOST_PORTS"},
            {%{"update_feed_port" => unused}, "`update_feed_port` must be one of QA_HOST_PORTS"},
            {%{"update_feed_port" => "#{port}"}, "`update_feed_port` must be one of QA_HOST_PORTS"},
            {%{"update_check_interval_seconds" => 0}, "`update_check_interval_seconds` must be a positive whole number of seconds"},
            {%{"update_check_interval_seconds" => -30}, "`update_check_interval_seconds` must be a positive whole number"},
            {%{"update_check_interval_seconds" => 1.5}, "`update_check_interval_seconds` must be a positive whole number"},
            {%{"update_check_interval_seconds" => "30"}, "`update_check_interval_seconds` must be a positive whole number"},
            {%{"open_panel_dir" => "/Users/qa/repo"}, "`open_panel_dir` must be a path qa_put_checkout returned"}
          ] do
        assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, "qa_launch_app", args)
        assert message =~ expected
      end

      refute_received {:launched, _executable, _opts, _port, _pid}

      for reply <- [{:ok, {"mkdir: denied\n", 1}}, {:ok, {"", 0}}, {:error, :timeout}] do
        cmd = fn
          "/bin/sh", ["-c", _script, "sh", _dir, "#!/bin/sh" <> _fake], _opts -> reply
          executable, args, opts -> default_cmd(executable, args, opts, %{})
        end

        driver = start_driver(worktree, host: host(%{cmd: cmd}))
        assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
        {:ok, [port | _rest]} = QaDriver.host_ports(driver)
        assert {:error, {:qa_tool, "qa_launch_failed", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"gh_stub_port" => port})
        assert message =~ "fake gh could not be installed"
      end
    end

    test "refuses a checkout it can't make", %{root: root, worktree: worktree} do
      driver = start_driver(worktree, tmp_dir: root)
      bundle = bundle!(root, %{"README.md" => "hi\n"})
      junk = Path.join(root, "junk.bundle")
      File.write!(junk, "not a bundle")

      for {args, expected} <- [
            {%{"remote_url" => "https://github.com/acme/widgets"}, "`local_path` is required"},
            {%{"local_path" => bundle}, "`remote_url` must be a GitHub repo URL"},
            {%{"local_path" => bundle, "remote_url" => "https://gitlab.com/acme/widgets"}, "`remote_url` must be a GitHub repo URL"},
            {%{"local_path" => bundle, "remote_url" => "https://github.com/acme/widgets/tree/main"}, "`remote_url` must be a GitHub repo URL"},
            {%{"local_path" => bundle, "remote_url" => "https://github.com/acme/widgets", "remote_name" => "../x"}, "`remote_name` must be"}
          ] do
        assert {:error, {:qa_tool, "invalid_arguments", message}} = put_checkout(driver, args)
        assert message =~ expected
      end

      outside = Path.join(Path.dirname(root), "outside-#{System.unique_integer([:positive])}.bundle")
      File.write!(outside, "x")
      on_exit(fn -> File.rm(outside) end)

      assert {:error, {:qa_tool, "qa_put_checkout_refused", message}} =
               put_checkout(driver, %{"local_path" => outside, "remote_url" => "https://github.com/acme/widgets"})

      assert message =~ "is outside the QA worktree and $TMPDIR"

      assert {:error, {:qa_tool, "qa_put_checkout_failed", message}} =
               put_checkout(driver, %{"local_path" => junk, "remote_url" => "https://github.com/acme/widgets"})

      assert message =~ "git could not clone the bundle (exit 1)"
      assert message =~ "git bundle create <file> --all"
      %{scratch_dir: scratch_dir} = GenServer.call(driver, :config)
      refute File.exists?(Path.join(scratch_dir, "checkouts/widgets"))

      for {reply, expected} <- [{{:ok, {"cloned\n", 0}}, "was not confirmed: cloned"}, {{:error, :timeout}, "could not clone the bundle: :timeout"}] do
        cmd = fn
          "/bin/sh", ["-c", _script, "sh", _dir, _bundle, _name, _url], _opts -> reply
          executable, args, opts -> default_cmd(executable, args, opts, %{})
        end

        driver = start_driver(worktree, tmp_dir: root, host: host(%{cmd: cmd}))
        assert {:error, {:qa_tool, "qa_put_checkout_failed", message}} = put_checkout(driver, %{"local_path" => bundle, "remote_url" => "https://github.com/acme/widgets"})
        assert message =~ expected
      end
    end
  end

  describe "qa_launch_app appearance" do
    test "launches the app light or dark, and in the QA target appearance without one", %{worktree: worktree} do
      driver = start_driver(worktree)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      for {args, expected, app_args, library} <- [
            {%{"appearance" => "dark"}, "dark", [], @appearance_library},
            {%{"appearance" => "light"}, "light", ["-NSRequiresAquaSystemAppearance", "YES"], @appearance_library},
            # The playbook's QA target appearance, dark by default, when the call names none.
            {%{}, "dark", [], @appearance_library}
          ] do
        {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", args) end)
        assert {:ok, %{"pid" => pid}} = result
        assert_received {:launched, _executable, launch_opts, _port, ^pid}
        env = Map.new(launch_opts[:env])
        assert env["SYMPHONY_BAR_QA_APPEARANCE"] == expected
        # The library sets any AppKit app's appearance from SYMPHONY_BAR_QA_APPEARANCE.
        assert env["DYLD_INSERT_LIBRARIES"] == library
        assert_received(:appearance_library)
        assert launch_opts[:args] == app_args
        assert {:ok, _quit} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      end
    end

    test "reports an appearance library it cannot build and launches nothing", %{worktree: worktree} do
      failed = fn _dir -> {:error, {:appearance_build_failed, 1, "clang: command not found"}} end
      driver = start_driver(worktree, host: host(%{appearance_library: failed}))
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      assert {:error, {:qa_tool, "qa_appearance_unavailable", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"appearance" => "dark"})
      assert message =~ "draws the app dark"
      assert message =~ "clang: command not found"
      assert message =~ "verdict `blocked`"
      refute_received {:launched, _executable, _opts, _port, _pid}
    end

    test "refuses any other appearance", %{worktree: worktree} do
      driver = start_driver(worktree)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      for appearance <- ["Dark", "sepia", "", 1, ["dark"]] do
        assert {:error, {:qa_tool, "invalid_arguments", "`appearance` must be `light` or `dark`."}} =
                 QaDriver.call_tool(driver, "qa_launch_app", %{"appearance" => appearance})
      end

      refute_received {:launched, _executable, _opts, _port, _pid}
    end
  end

  describe "qa_launch_app page (TP-1664)" do
    test "c4: opens the app on the page or ticket named, and the result says where", %{worktree: worktree} do
      driver = start_driver(worktree)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      for {args, view, ticket, opened} <- [
            {%{"page" => "Tickets"}, "tickets", nil, %{"page" => "Tickets"}},
            {%{"page" => " home "}, "overview", nil, %{"page" => "Home"}},
            {%{"page" => "audit"}, "audit", nil, %{"page" => "Audit"}},
            {%{"ticket" => "tp-12"}, nil, "TP-12", %{"ticket" => "TP-12"}},
            {%{"page" => "Initiatives", "ticket" => "TP-12"}, "initiatives", "TP-12", %{"page" => "Initiatives", "ticket" => "TP-12"}},
            {%{}, nil, nil, %{}}
          ] do
        {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", args) end)
        assert {:ok, %{"pid" => pid} = payload} = result
        assert Map.take(payload, ["page", "ticket"]) == opened
        assert_received {:launched, _executable, launch_opts, _port, ^pid}
        env = Map.new(launch_opts[:env])
        assert env["SYMPHONY_BAR_QA_OPEN_VIEW"] == view
        assert env["SYMPHONY_BAR_QA_OPEN_TICKET"] == ticket
        assert {:ok, _quit} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      end
    end

    test "c4: refuses a page the app does not have, naming its pages, and a ticket that is no identifier", %{worktree: worktree} do
      driver = start_driver(worktree)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      assert {:error, {:qa_tool, "qa_unknown_page", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"page" => "Nowhere"})
      assert message =~ ~s(The app has no page "Nowhere".)
      assert message =~ "`overview` (Home), "
      assert message =~ "`settings` (Settings)."

      assert {:error, {:qa_tool, "qa_unknown_page", _message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"page" => 3})
      assert {:error, {:qa_tool, "invalid_arguments", ticket}} = QaDriver.call_tool(driver, "qa_launch_app", %{"ticket" => "the board"})
      assert ticket =~ "`ticket` must be a ticket identifier"
      refute_received {:launched, _executable, _opts, _port, _pid}
    end

    test "the tool's schema takes a page and a ticket" do
      schema = Enum.find(DynamicTool.tool_specs(:qa), &(&1["name"] == "qa_launch_app"))
      assert %{"page" => %{"type" => "string"}, "ticket" => %{"type" => "string"}} = schema["inputSchema"]["properties"]
    end

    test "running_pids lists the launched apps still running", %{worktree: worktree} do
      assert QaDriver.running_pids(nil) == []
      {driver, pid} = launched_app(worktree)
      assert_received {:launched, _executable, _opts, port, ^pid}
      assert QaDriver.running_pids(driver) == [pid]
      assert QaDriver.launched_pids(driver) == [pid]

      send(driver, {port, {:exit_status, 0}})
      assert QaDriver.running_pids(driver) == []
      assert QaDriver.launched_pids(driver) == [pid]

      QaDriver.stop(driver)
      assert QaDriver.running_pids(driver) == []
    end
  end

  describe "qa_open_status_menu" do
    @menu %{id: 21, title: "", layer: 101, onscreen: true, frame: %{x: 1200, y: 24, w: 260, h: 480}}
    @status_item %{id: 12, title: "", layer: 25, onscreen: true, frame: %{x: 1230, y: 0, w: 24, h: 24}}

    defp windows_reply(windows), do: {:ok, {Jason.encode!(%{windows: windows}), 0}}

    # An app that takes the request the driver writes and opens its menu: the
    # window list shows the menu once the request was taken.
    defp opening_app_cmd(test) do
      fn
        "/bin/sh", ["-c", script, "sh", root, pid], opts when is_binary(pid) ->
          Process.put(:status_menu_request, Path.join([root, "status-menu", "open-" <> pid]))
          default_cmd("/bin/sh", ["-c", script, "sh", root, pid], opts, %{})

        @helper, ["windows", _pid], _opts ->
          request = Process.get(:status_menu_request)

          cond do
            Process.get(:menu_open) ->
              windows_reply([@status_item, @menu])

            request && File.exists?(request) ->
              File.rm!(request)
              send(test, {:request_taken, request})
              Process.put(:menu_open, true)
              windows_reply([@status_item])

            true ->
              windows_reply([@status_item])
          end

        executable, args, opts ->
          default_cmd(executable, args, opts, %{})
      end
    end

    test "asks the app through a request file and returns the menu's window", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree, host: host(%{cmd: opening_app_cmd(self())}), status_menu_poll: {5, 1})
      %{qa_root: qa_root} = GenServer.call(driver, :config)

      assert {:ok, %{"pid" => ^pid, "window_id" => 21, "frame" => %{"x" => 1200, "y" => 24, "w" => 260, "h" => 480}, "note" => note}} =
               QaDriver.call_tool(driver, "qa_open_status_menu", %{"pid" => pid})

      assert note =~ "qa_screenshot"
      assert note =~ "escape"
      expected = Path.join([qa_root, "status-menu", "open-#{pid}"])
      assert_received {:request_taken, ^expected}

      # A menu already open is returned at once.
      assert {:ok, %{"window_id" => 21}} = QaDriver.call_tool(driver, "qa_open_status_menu", %{"pid" => pid})
    end

    test "takes the request back when the menu never opens", %{worktree: worktree} do
      replies = %{"windows" => {Jason.encode!(%{windows: [@status_item, %{@menu | onscreen: false}]}), 0}}
      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: replies}), status_menu_poll: {2, 50})
      %{qa_root: qa_root} = GenServer.call(driver, :config)
      request = Path.join([qa_root, "status-menu", "open-#{pid}"])

      assert {:error, {:qa_tool, "qa_status_menu_not_opened", message}} = QaDriver.call_tool(driver, "qa_open_status_menu", %{"pid" => pid})
      assert message =~ "did not open its status-bar menu within 0.1 s of the request"
      assert message =~ "qa_check_app"

      pid_text = Integer.to_string(pid)
      assert_received {:cmd, "/bin/sh", ["-c", _script, "sh", ^qa_root, ^pid_text], _opts}
      for _attempt <- 1..2, do: assert_received({:cmd, @helper, ["windows", ^pid_text], _opts})
      refute_received {:cmd, @helper, ["windows", _pid], _opts}
      assert_received {:cmd, "/bin/rm", ["-f", ^request], _opts}
      refute File.exists?(request)
    end

    test "fails when the request can't be written or the window list can't be read", %{worktree: worktree} do
      cmd = fn
        "/bin/sh", ["-c", _script, "sh", _root, pid], _opts when is_binary(pid) -> {:ok, {"mkdir: denied\n", 1}}
        executable, args, opts -> default_cmd(executable, args, opts, %{})
      end

      {driver, pid} = launched_app(worktree, host: host(%{cmd: cmd}))
      assert {:error, {:qa_tool, "qa_status_menu_failed", message}} = QaDriver.call_tool(driver, "qa_open_status_menu", %{"pid" => pid})
      assert message =~ "mkdir: denied"
      refute_received {:cmd, @helper, ["windows", _pid], _opts}

      for {reply, code} <- [{{:error, :eacces}, "qa_helper_failed"}, {{"{}", 0}, "qa_helper_failed"}, {{"not json", 0}, "qa_helper_failed"}] do
        {driver, pid} = launched_app(worktree, host: host(%{helper_replies: %{"windows" => reply}}))
        assert error_code(QaDriver.call_tool(driver, "qa_open_status_menu", %{"pid" => pid})) == code
        assert_received {:cmd, "/bin/rm", ["-f", request], _opts}
        assert request =~ "status-menu/open-#{pid}"
      end
    end

    test "only opens the menu of an app the pass launched and that still runs", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree)

      assert error_code(QaDriver.call_tool(driver, "qa_open_status_menu", %{"pid" => pid + 1})) == "qa_pid_not_launched"
      assert error_code(QaDriver.call_tool(driver, "qa_open_status_menu", %{})) == "invalid_arguments"
      assert {:ok, _quit} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      assert error_code(QaDriver.call_tool(driver, "qa_open_status_menu", %{"pid" => pid})) == "qa_pid_not_launched"
      refute_received {:cmd, "/bin/sh", ["-c", _script, "sh", _root, _pid], _opts}
    end
  end

  describe "worker_host" do
    @run_dir "/Users/qa/.symphony-qa/runs/run.abc123"
    # What every launch adds by default: the QA target's dark appearance and the library that draws it.
    @dark_env [{"SYMPHONY_BAR_QA_APPEARANCE", "dark"}, {"DYLD_INSERT_LIBRARIES", @run_dir <> "/appearance/symphony-qa-appearance.dylib"}]
    @stored_app "/Users/qa/.symphony-qa/store/demo/builds/aaaa/Demo.app"

    # A stubbed QA host: the build and bundle script answer without touching the
    # local disk, and `read` returns the capture.
    defp remote_host(overrides \\ %{}) do
      test = self()
      bundle = Map.get(overrides, :bundle, fn dest -> {:ok, {"symphony-qa-app:#{dest}/Demo.app/Contents/MacOS/Demo\n", 0}} end)

      intercept = Map.get(overrides, :intercept, fn _executable, _args, _opts -> :pass end)

      host_cmd = fn
        "/bin/sh", ["-c", "make app"], _opts -> {:ok, {"Build complete!\n", 0}}
        "/bin/sh", ["-c", _script, "sh", _build_dir, "Demo.app", dest], _opts -> bundle.(dest)
        "/bin/sh", ["-c", _script, "sh", @run_dir, _bundle, name, _url], _opts -> {:ok, {"symphony-qa-checkout:#{@run_dir}/checkouts/#{name}\n", 0}}
        "/bin/sh", ["-c", _script, "sh", @run_dir, _fake_gh], _opts -> {:ok, {"symphony-qa-gh:#{@run_dir}/bin/gh\n", 0}}
        @helper, ["screenshot" | _args], _opts -> {:ok, {~s({"ok":true}), 0}}
        executable, args, opts -> default_cmd(executable, args, opts, replies(Map.take(overrides, [:helper_replies])))
      end

      cmd = fn executable, args, opts ->
        case intercept.(executable, args, opts) do
          :pass -> host_cmd.(executable, args, opts)
          result -> result
        end
      end

      Map.merge(host(Map.merge(%{cmd: cmd}, Map.take(overrides, [:ioreg]))), %{
        prepare: fn home, canary ->
          send(test, {:prepare, home, canary, File.stat!(canary).mode})
          Map.get(overrides, :prepare, {:ok, @run_dir})
        end,
        ship: fn tar, dest -> send(test, {:ship, tar, dest}) && Map.get(overrides, :ship, :ok) end,
        read: fn path -> send(test, {:read, path}) && Map.get(overrides, :read, {:ok, "png"}) end,
        put: fn local, dir, name ->
          send(test, {:put, local, File.read!(local), dir, name})
          Map.get(overrides, :put, {:ok, "#{dir}/files/#{name}"})
        end,
        helper: fn dir -> send(test, {:helper, dir}) && {:ok, @helper} end,
        appearance_library: fn dir -> send(test, {:appearance_library, dir}) && {:ok, dir <> "/appearance/symphony-qa-appearance.dylib"} end,
        tunnel: fn ports -> send(test, {:tunnel, ports}) && Map.get(overrides, :tunnel, &open_tunnel/0).() end,
        hold_desktop: fn -> {:ok, nil} end,
        cleanup: fn dir -> send(test, {:cleanup, dir}) && :ok end
      })
    end

    # Answers each tunnel request with the next of `results`.
    defp tunnel_results(results) do
      {:ok, agent} = Agent.start_link(fn -> results end)
      on_exit(fn -> if Process.alive?(agent), do: Agent.stop(agent) end)

      fn -> agent |> Agent.get_and_update(fn [result | rest] -> {result, rest} end) |> tunnel_result() end
    end

    defp tunnel_result(:open), do: open_tunnel()
    defp tunnel_result(error), do: error

    defp remote_driver(worktree, host, git \\ &clean_git/2, opts \\ []) do
      {playbook, opts} = Keyword.pop(opts, :playbook, %{})
      playbook = Map.merge(%{build: "make app", app: @app}, playbook)

      {{:ok, driver}, _log} =
        with_log(fn ->
          QaDriver.start_link(
            [
              worktree: worktree,
              worker_host: "qa@qa-vm",
              playbook: playbook,
              host: host,
              local_uuid: fn -> {:ok, @symphony_mac} end,
              git: git
            ] ++ builder_opts(host, playbook, @stored_app) ++ opts
          )
        end)

      on_exit(fn -> QaDriver.stop(driver) end)
      driver
    end

    test "builds, launches and captures on the QA host", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host())
      %{scratch_dir: scratch_dir} = GenServer.call(driver, :config)

      assert_received {:prepare, home, canary, mode}
      assert home == System.user_home!()
      assert canary == Path.join(scratch_dir, "canary")
      assert Bitwise.band(mode, 0o777) == 0o600

      # The pass copies the stored app into its run directory; nothing is shipped or built.
      assert {:ok, %{"exit_status" => 0, "app" => @app, "prebuilt" => true}} = QaDriver.call_tool(driver, "qa_build", %{})
      refute_received {:ship, _tar, _dest}
      assert_received {:tunnel, _ports}
      stored_dir = Path.dirname(@stored_app)
      assert_received {:cmd, "/bin/sh", ["-c", _script, "sh", ^stored_dir, "Demo.app", bundle_dest], _opts}
      assert String.starts_with?(bundle_dest, @run_dir <> "/builds/")

      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert {:ok, %{"pid" => pid}} = result
      assert_received {:launched, executable, launch_opts, _port, ^pid}
      assert executable == bundle_dest <> "/Demo.app/Contents/MacOS/Demo"
      assert launch_opts[:cd] == @run_dir <> "/app-root"
      # The app's SSH session forwards a loopback port on the QA host back to this pass's stub.
      assert [{"SYMPHONY_BAR_QA_ROOT", qa_root}, {"SYMPHONY_QA_OPENROUTER_URL", stub_url} | @dark_env] = launch_opts[:env]
      assert qa_root == @run_dir <> "/app-root"
      %{stub: %{port: stub_port}} = :sys.get_state(driver)
      assert [{"127.0.0.1:" <> remote_port, local}] = launch_opts[:reverse_forwards]
      assert local == "127.0.0.1:#{stub_port}"
      assert stub_url == "http://127.0.0.1:#{remote_port}/api"
      assert String.to_integer(remote_port) in 20_000..59_999

      assert {:ok, %{"files" => [%{"path" => "qa-evidence/settings.png"}]}} = QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "settings"})
      assert_received {:cmd, @helper, ["screenshot", _pid, "11", capture], _opts}
      assert capture == @run_dir <> "/window-11.png"
      assert_received {:read, ^capture}
      assert File.read!(Path.join(worktree, "qa-evidence/settings.png")) == "png"
      assert_received {:helper, @run_dir}

      assert {:ok, %{"root" => _root}} = QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid})
      refute_received {:helper, _dir}

      QaDriver.stop(driver)
      assert_received {:killed, ^pid}
      assert_received {:cleanup, @run_dir}
      refute File.exists?(scratch_dir)
    end

    test "makes each fresh QA root in the run directory on the QA host", %{worktree: worktree} do
      mkdir = fn
        "/bin/mkdir", [@run_dir <> "/qa-root-3"], _opts -> {:ok, {"mkdir: Permission denied\n", 1}}
        "/bin/mkdir", [_path], _opts -> {:ok, {"", 0}}
        _executable, _args, _opts -> :pass
      end

      driver = remote_driver(worktree, remote_host(%{intercept: mkdir}))
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"fresh_root" => true}) end)
      assert {:ok, %{"pid" => pid, "root" => 2}} = result
      assert_received {:cmd, "/bin/mkdir", [@run_dir <> "/qa-root-2"], _opts}
      assert_received {:launched, _executable, launch_opts, _port, ^pid}
      assert launch_opts[:cd] == @run_dir <> "/qa-root-2"
      assert [{"SYMPHONY_BAR_QA_ROOT", @run_dir <> "/qa-root-2"}, {"SYMPHONY_QA_OPENROUTER_URL", _url} | @dark_env] = launch_opts[:env]

      assert {:error, {:qa_tool, "qa_launch_failed", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"fresh_root" => true})
      assert message =~ "A fresh QA root could not be made on the QA host at #{@run_dir}/qa-root-3"
      assert message =~ "Permission denied"
      assert %{roots: roots} = :sys.get_state(driver)
      assert Map.keys(roots) == [1, 2]
    end

    test "builds the appearance library in the run directory and injects it", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host())
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"appearance" => "dark"}) end)
      assert {:ok, %{"pid" => _pid}} = result
      assert_received {:appearance_library, @run_dir}
      assert_received {:launched, _executable, launch_opts, _port, _pid}
      assert {"SYMPHONY_BAR_QA_APPEARANCE", "dark"} in launch_opts[:env]
      assert {"DYLD_INSERT_LIBRARIES", @run_dir <> "/appearance/symphony-qa-appearance.dylib"} in launch_opts[:env]
      assert launch_opts[:args] == []
      QaDriver.stop(driver)
    end

    test "compiles a fresh helper for each pass", %{worktree: worktree} do
      other_run_dir = "/Users/qa/.symphony-qa/runs/run.def456"

      for run_dir <- [@run_dir, other_run_dir] do
        driver = remote_driver(worktree, remote_host(%{prepare: {:ok, run_dir}}))
        assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
        {{:ok, %{"pid" => pid}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)

        assert {:ok, %{"root" => _root}} = QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid})
        assert_received {:helper, ^run_dir}
        QaDriver.stop(driver)
      end
    end

    test "runs nothing without a QA host, and says to set up the QA VM", %{worktree: worktree} do
      {{:ok, driver}, log} =
        with_log(fn ->
          playbook = %{build: "make app", app: @app}
          QaDriver.start_link(worktree: worktree, playbook: playbook, host: remote_host(), git: &clean_git/2)
        end)

      assert log =~ "QA driver has no worker_host"

      for tool <- ["qa_build", "qa_launch_app", "qa_build_release_pair", "qa_put_file", "qa_screenshot"] do
        assert {:error, {:qa_tool, "qa_worker_missing", message}} = QaDriver.call_tool(driver, tool, %{})
        assert message =~ "No QA VM is set up: `auto_review.worker_host` is unset"
        assert message =~ "never builds or runs a PR's macOS app on its own host"
        assert message =~ "answer with verdict `blocked`"
        assert message =~ "docs/configuration.md#running-qa-in-a-qa-vm"
      end

      assert {:ok, [_one, _two, _three]} = QaDriver.host_ports(driver)
      QaDriver.stop(driver)
      refute_received {:prepare, _home, _canary, _mode}
      refute_received {:tunnel, _ports}
      refute_received {:cmd, _executable, _args, _opts}
      refute_received {:cleanup, _dir}
    end

    test "refuses a QA host that is this Mac before preparing it, and one it can't tell apart", %{worktree: worktree} do
      # Under any name: the hardware matches, whatever case ioreg prints it in.
      driver = remote_driver(worktree, remote_host(%{ioreg: ioreg(String.downcase(@symphony_mac))}))

      for tool <- ["qa_build", "qa_launch_app", "qa_build_release_pair"] do
        assert {:error, {:qa_tool, "qa_worker_same_machine", message}} = QaDriver.call_tool(driver, tool, %{})
        assert message =~ "The QA host qa@qa-vm is this Mac (the same IOPlatformUUID): QA must run in a VM, never on the Symphony host"
        assert message =~ "answer with verdict `blocked`"
        assert message =~ "docs/configuration.md#running-qa-in-a-qa-vm"
      end

      QaDriver.stop(driver)
      refute_received {:prepare, _home, _canary, _mode}
      refute_received {:tunnel, _ports}
      refute_received {:cmd, "/bin/sh", ["-c", "make app"], _opts}
      refute_received {:cleanup, _dir}

      driver = remote_driver(worktree, remote_host(%{ioreg: {:error, :timeout}}))
      assert {:error, {:qa_tool, "qa_worker_unreachable", message}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert message =~ "The QA host qa@qa-vm could not be checked: the hardware UUID of the QA host could not be read: ioreg could not run: :timeout."
      refute_received {:prepare, _home, _canary, _mode}
    end

    test "refuses an unsafe or unreachable QA host", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host(%{prepare: {:error, {:unsafe, "has a private key ~/.ssh/id_ed25519"}}}))

      for tool <- ["qa_build", "qa_launch_app", "qa_screenshot"] do
        assert {:error, {:qa_tool, "qa_worker_unsafe", message}} = QaDriver.call_tool(driver, tool, %{})
        assert message =~ "The QA host qa@qa-vm has a private key ~/.ssh/id_ed25519."
      end

      # The QA agent reads the refusal back to give the pass's block its cause.
      assert {"qa_worker_unsafe", message} = QaDriver.unavailable(driver)
      assert message =~ "The QA host qa@qa-vm has a private key ~/.ssh/id_ed25519."

      QaDriver.stop(driver)
      refute_received {:cleanup, _dir}
      assert QaDriver.unavailable(driver) == nil

      driver = remote_driver(worktree, remote_host(%{prepare: {:error, {:unreachable, "ssh exited with status 255"}}}))
      assert {:error, {:qa_tool, "qa_worker_unreachable", message}} = QaDriver.call_tool(driver, "qa_build", %{})
      assert message =~ "could not be prepared: ssh exited with status 255"
      assert {"qa_worker_unreachable", ^message} = QaDriver.unavailable(driver)

      assert QaDriver.unavailable(remote_driver(worktree, remote_host())) == nil
      assert QaDriver.unavailable(nil) == nil
    end

    test "forwards the host ports from the QA host for the whole pass", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host())
      assert_received {:tunnel, ports}
      assert QaDriver.host_ports(driver) == {:ok, ports}
      assert length(ports) == 3 and length(Enum.uniq(ports)) == 3
      %{tunnel: tunnel} = :sys.get_state(driver)
      assert Port.info(tunnel)

      QaDriver.stop(driver)
      refute Port.info(tunnel)
    end

    test "retries a port the QA host refuses on fresh ports, then reports why the tunnel could not open", %{worktree: worktree} do
      taken = {:error, {:port_taken, "ssh exited with status 255: Error: remote port forwarding failed for listen port 50001"}}
      driver = remote_driver(worktree, remote_host(%{tunnel: tunnel_results([taken, :open])}))
      assert_received {:tunnel, refused}
      assert_received {:tunnel, ports}
      assert refused != ports
      assert QaDriver.host_ports(driver) == {:ok, ports}

      driver = remote_driver(worktree, remote_host(%{tunnel: tunnel_results([taken, taken, taken])}))
      assert {:error, "ssh exited with status 255: Error: remote port forwarding failed" <> _rest} = QaDriver.host_ports(driver)
      for _attempt <- 1..3, do: assert_received({:tunnel, _ports})

      driver = remote_driver(worktree, remote_host(%{tunnel: tunnel_results([{:error, {:failed, "ssh exited with status 255: Connection refused"}}])}))
      assert QaDriver.host_ports(driver) == {:error, "ssh exited with status 255: Connection refused"}
      assert_received {:tunnel, _ports}
      refute_received {:tunnel, _ports}
    end

    test "opens no tunnel to a QA host it refused", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host(%{prepare: {:error, {:unsafe, "has a forwarded SSH agent"}}}))
      assert {:ok, [_one, _two, _three]} = QaDriver.host_ports(driver)
      refute_received {:tunnel, _ports}
    end

    test "reopens a tunnel that closed at the next launch, and fails the launch when it cannot", %{worktree: worktree} do
      failed = {:error, {:failed, "ssh exited with status 255: Connection refused"}}
      driver = remote_driver(worktree, remote_host(%{tunnel: tunnel_results([:open, :open, failed])}))
      assert_received {:tunnel, ports}
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      assert capture_log(fn -> close_tunnel(driver) end) =~ "host-port tunnel closed status=3"
      {{:ok, %{"pid" => _pid}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert_received {:tunnel, ^ports}

      capture_log(fn -> close_tunnel(driver) end)
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert {:error, {:qa_tool, "qa_host_tunnel_failed", message}} = result
      assert message =~ "QA_HOST_PORTS (#{Enum.join(ports, ", ")}) from the QA host closed and could not reopen: ssh exited with status 255: Connection refused."
      assert message =~ "answer with verdict `blocked`"
    end

    test "reports a bundle the QA host cannot use", %{worktree: worktree} do
      for {reply, expected} <- [
            {{:ok, {"macos/build/Demo.app is not a directory\n", 1}}, "macos/build/Demo.app is not a directory"},
            {{:ok, {"copied\n", 0}}, "copied"},
            {{:error, :timeout}, ":timeout"}
          ] do
        driver = remote_driver(worktree, remote_host(%{bundle: fn _dest -> reply end}))
        assert {:error, {:qa_tool, "qa_app_missing", message}} = QaDriver.call_tool(driver, "qa_build", %{})
        assert message =~ "not a usable .app on the QA host: #{expected}"
        assert error_code(QaDriver.call_tool(driver, "qa_launch_app", %{})) == "qa_not_built"
      end
    end

    test "names the QA host's SSH grant when a permission is missing", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host(%{helper_replies: %{"permissions" => {~s({"accessibility":true,"screen_recording":false}), 0}}}))
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      {{:ok, %{"pid" => pid}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)

      assert {:error, {:qa_tool, "qa_permission_missing", message}} = QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "x"})
      assert message =~ "SSH on the QA host has no Screen Recording permission"
      assert message =~ "/usr/libexec/sshd-keygen-wrapper on the QA host"
    end

    test "copies a checked fixture into the run directory", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host())
      %{scratch_dir: scratch_dir} = GenServer.call(driver, :config)
      fixture = Path.join(worktree, "qa-evidence/qa-config/symphony.yml")
      File.mkdir_p!(Path.dirname(fixture))
      File.write!(fixture, "repos: []\n")

      assert {:ok, %{"path" => @run_dir <> "/files/symphony.yml", "bytes" => 10}} =
               QaDriver.call_tool(driver, "qa_put_file", %{"local_path" => "qa-evidence/qa-config/symphony.yml"})

      assert_received {:put, local, "repos: []\n", @run_dir, "symphony.yml"}
      assert String.starts_with?(local, scratch_dir <> "/")
      refute File.exists?(local)

      assert {:ok, %{"path" => @run_dir <> "/files/settings.yml"}} =
               QaDriver.call_tool(driver, "qa_put_file", %{"local_path" => fixture, "remote_name" => "settings.yml"})

      assert_received {:put, _local, _bytes, @run_dir, "settings.yml"}

      driver = remote_driver(worktree, remote_host(%{put: {:error, "exit 1: disk full"}}))
      assert {:error, {:qa_tool, "qa_put_file_failed", message}} = QaDriver.call_tool(driver, "qa_put_file", %{"local_path" => fixture})
      assert message =~ "could not be copied to the QA host: exit 1: disk full"
      assert_received {:put, local, _bytes, @run_dir, "symphony.yml"}
      refute File.exists?(local)

      driver = remote_driver(worktree, remote_host(%{prepare: {:error, {:unsafe, "has a forwarded SSH agent"}}}))
      assert error_code(QaDriver.call_tool(driver, "qa_put_file", %{"local_path" => fixture})) == "qa_worker_unsafe"
      refute_received {:put, _local, _bytes, _dir, _name}
    end

    test "copies the API fixtures into the run directory and points the app at them", %{worktree: worktree} do
      test = self()

      ship = fn tar, dest ->
        if String.contains?(dest, "/api-fixtures-") do
          send(test, {:shipped_fixtures, tar, dest, :erl_tar.extract(String.to_charlist(tar), [:memory])})
        end

        :ok
      end

      dir = Path.join(worktree, "macos/Tests/Fixtures/director-app/running/api/v1")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "overview.json"), ~s({"running":2}))

      driver = remote_driver(worktree, Map.put(remote_host(), :ship, ship))
      %{scratch_dir: scratch_dir} = GenServer.call(driver, :config)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"api_fixtures" => "macos/Tests/Fixtures/director-app/running"}) end)
      assert {:ok, %{"pid" => pid, "api_fixtures" => copy}} = result
      assert_received {:shipped_fixtures, tar, ^copy, {:ok, [{~c"api/v1/overview.json", ~s({"running":2})}]}}
      assert String.starts_with?(copy, @run_dir <> "/api-fixtures-")
      assert String.starts_with?(tar, scratch_dir <> "/")
      refute File.exists?(tar)
      assert_received {:launched, _executable, launch_opts, _port, ^pid}
      assert [{"SYMPHONY_BAR_QA_ROOT", _root}, {"SYMPHONY_QA_OPENROUTER_URL", _url}, {"SYMPHONY_BAR_QA_API_FIXTURES", ^copy} | @dark_env] = launch_opts[:env]

      failing =
        remote_driver(
          worktree,
          Map.put(remote_host(), :ship, fn tar, dest -> if String.contains?(dest, "/api-fixtures-"), do: send(test, {:failed_tar, tar}) && {:error, "exit 1: disk full"}, else: :ok end)
        )

      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(failing, "qa_build", %{})
      assert {:error, {:qa_tool, "qa_launch_failed", message}} = QaDriver.call_tool(failing, "qa_launch_app", %{"api_fixtures" => "macos/Tests/Fixtures/director-app/running"})
      assert message =~ "api_fixtures directory could not be copied to the QA host: exit 1: disk full"
      assert_received {:failed_tar, failed_tar}
      refute File.exists?(failed_tar)
      refute_received {:launched, _executable, _opts, _port, _pid}
    end

    test "puts a checkout and the fake gh on the QA host", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host())
      bundle = Path.join(worktree, "qa-evidence/widgets.bundle")
      File.mkdir_p!(Path.dirname(bundle))
      File.write!(bundle, "bundle bytes")

      assert {:ok, %{"path" => path}} =
               QaDriver.call_tool(driver, "qa_put_checkout", %{"local_path" => "qa-evidence/widgets.bundle", "remote_url" => "https://github.com/acme/widgets"})

      assert path == @run_dir <> "/checkouts/widgets"
      assert_received {:put, local, "bundle bytes", @run_dir, "widgets.bundle"}
      refute File.exists?(local)
      assert_received {:cmd, "/bin/sh", ["-c", _script, "sh", @run_dir, remote_bundle, "widgets", "https://github.com/acme/widgets.git"], _opts}
      assert remote_bundle == @run_dir <> "/files/widgets.bundle"

      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      {:ok, [gh_port, linear_port, feed_port | _rest]} = QaDriver.host_ports(driver)

      args = %{
        "gh_stub_port" => gh_port,
        "linear_stub_port" => linear_port,
        "open_panel_dir" => path,
        "update_feed_port" => feed_port,
        "update_check_interval_seconds" => 30
      }

      {{:ok, %{"pid" => _pid}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", args) end)
      assert_received {:launched, _executable, launch_opts, _port, _pid}

      assert [
               {"SYMPHONY_BAR_QA_ROOT", _qa_root},
               {"SYMPHONY_QA_OPENROUTER_URL", _stub_url},
               {"SYMPHONY_BAR_GH", @run_dir <> "/bin/gh"},
               {"SYMPHONY_QA_GH_URL", gh_url},
               {"SYMPHONY_QA_LINEAR_URL", linear_url},
               {"SYMPHONY_BAR_QA_OPEN_PANEL_DIR", ^path},
               {"SYMPHONY_BAR_UPDATE_URL", feed_url},
               {"SYMPHONY_BAR_UPDATE_CHECK_INTERVAL", "30"} | @dark_env
             ] = launch_opts[:env]

      assert gh_url == "http://localhost:#{gh_port}"
      assert linear_url == "http://localhost:#{linear_port}/graphql"
      assert feed_url == "http://localhost:#{feed_port}/releases/latest"

      driver = remote_driver(worktree, remote_host(%{put: {:error, "exit 1: disk full"}}))

      assert {:error, {:qa_tool, "qa_put_checkout_failed", message}} =
               QaDriver.call_tool(driver, "qa_put_checkout", %{"local_path" => bundle, "remote_url" => "https://github.com/acme/widgets"})

      assert message =~ "The bundle could not be copied to the QA host: exit 1: disk full"
    end

    # The release pair's commands on the QA host, which answer without touching the local disk.
    defp remote_pair(executable, args, _opts) do
      case {executable, args} do
        {"/bin/sh", ["-c", @pair_build <> _rest, "sh", _out, _identity_script | _tools]} -> {:ok, {"release pair built\n", 0}}
        {"/bin/sh", ["-c", script, "sh" | rest]} -> remote_pair_script(script, rest)
        {"/bin/sh", [_script, "--use"]} -> {:ok, {"symphony-qa-signing-identity:#{String.duplicate("AB", 20)}\nsymphony-qa-signing-keychain:/Users/qa/k.keychain-db\n", 0}}
        {"/bin/cat", [_manifest]} -> {:ok, {~s({"n":{"build":90001},"n1":{"build":90002}}), 0}}
        {"/usr/bin/curl", _args} -> {:ok, {"publish\n", 0}}
        {"/bin/ps", _args} -> {:ok, {"", 0}}
        _other -> :pass
      end
    end

    defp remote_pair_script(script, rest) do
      cond do
        script =~ "symphony-qa-pair-src" -> {:ok, {"symphony-qa-pair-src:#{List.last(rest)}\n", 0}}
        script =~ "symphony-qa-feed-server" -> {:ok, {"symphony-qa-feed-server:#{List.last(rest)}/stubs/update_feed.py\n", 0}}
        script =~ "symphony-qa-pair-app" -> {:ok, {"symphony-qa-pair-app:#{List.last(rest)}/Symphony.app\n", 0}}
        script =~ "symphony-qa-relaunch-script" -> {:ok, {"symphony-qa-relaunch-script:#{hd(rest)}/bin/relaunch\n", 0}}
        true -> :pass
      end
    end

    defp bundle_fails(["bundle" | _args], _cwd), do: {"fatal: bad revision HEAD\n", 128}
    defp bundle_fails(args, cwd), do: clean_git(args, cwd)

    defp bundling_git(test) do
      fn
        ["bundle", "create", bundle, "HEAD", "--tags"], _cwd ->
          File.write!(bundle, "git bundle")
          send(test, {:bundled, bundle})
          {"", 0}

        args, cwd ->
          clean_git(args, cwd)
      end
    end

    test "builds the pair from a bundle of HEAD on the QA host and serves its feed there", %{worktree: worktree} do
      test = self()
      host = remote_host(%{intercept: &remote_pair/3})

      host =
        Map.put(host, :ship, fn tar, dest ->
          {:ok, files} = :erl_tar.extract(String.to_charlist(tar), [:memory])
          send(test, {:ship, files, dest})
          :ok
        end)

      driver = remote_driver(worktree, host, bundling_git(test))
      %{scratch_dir: scratch_dir} = GenServer.call(driver, :config)
      src = @run_dir <> "/pair-src"

      assert {:ok, %{"exit_status" => 0, "manifest" => %{"n" => %{"build" => 90_001}}}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      assert_received {:bundled, bundle}
      assert bundle == Path.join(scratch_dir, "pair-bundle/head.bundle")
      refute File.exists?(bundle)
      assert_received {:ship, [{~c"head.bundle", "git bundle"}], dest}
      assert dest == @run_dir <> "/pair-bundle"
      assert_received {:cmd, "/bin/sh", ["-c", _clone, "sh", ^dest, ^src], _opts}
      script = src <> "/scripts/qa/install-test-signing-identity.sh"
      assert_received {:cmd, "/bin/sh", [^script, "--use"], identity_opts}
      assert identity_opts[:cd] == src
      assert_received {:cmd, "/bin/sh", ["-c", _copy, "sh", ^src, feed_dir], _opts}
      assert feed_dir == @run_dir <> "/update-feed"
      assert_received {:cmd, "/bin/sh", ["-c", @pair_build <> _rest, "sh", out, _identity_script | _tools], build_opts}
      assert out == @run_dir <> "/release-pair"
      assert build_opts[:cd] == src
      assert {"SYMPHONY_E2E_SIGNING_IDENTITY", String.duplicate("AB", 20)} in build_opts[:remote_env]
      assert {"SYMPHONY_E2E_KEYCHAIN", "/Users/qa/k.keychain-db"} in build_opts[:remote_env]

      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"release_pair" => true}) end)
      assert {:ok, %{"pid" => pid, "bundle" => bundle}} = result
      assert String.starts_with?(bundle, @run_dir <> "/pair-launches/")
      assert_received {:launched, "/usr/bin/python3", feed_opts, _port, _feed_pid}
      assert feed_opts[:env] == []
      assert [_script, "--dir", @run_dir <> "/release-pair/feed", "--port", port | _rest] = feed_opts[:args]
      assert String.to_integer(port) in 20_000..59_999
      assert_received {:launched, executable, launch_opts, _port, ^pid}
      assert executable == bundle <> "/Contents/MacOS/Demo"
      assert {"SYMPHONY_BAR_UPDATE_URL", "http://127.0.0.1:#{port}/releases/latest"} in launch_opts[:env]
      assert {"SYMPHONY_UPDATE_OPEN", @run_dir <> "/bin/relaunch"} in launch_opts[:env]
      assert {"SYMPHONY_BAR_QA_ROOT", @run_dir <> "/app-root"} in launch_opts[:env]

      QaDriver.stop(driver)
      assert_received {:cmd, "/bin/ps", _args, _opts}
      assert_received {:cleanup, @run_dir}
    end

    @missing {:ok, {"install-test-signing-identity: not installed: there is no keychain\n", 3}}
    @untrusted {:ok, {"install-test-signing-identity: not trusted\n", 4}}
    @log_context "issue_id=issue-1 issue_identifier=TP-1"
    @symphony_installer Path.expand("../../scripts/qa/install-test-signing-identity.sh", __DIR__)

    # The QA host's `--use` answers `uses` in turn, then the identity; `sudo -n
    # true` answers `sudo` and Symphony's installer `install`.
    defp installing_pair(uses, sudo, install \\ {:ok, {"ready\n", 0}}) do
      {:ok, replies} = Agent.start_link(fn -> uses end)

      fn
        "/bin/sh", [_script, "--use"] = args, opts ->
          case Agent.get_and_update(replies, &next_reply/1) do
            :pass -> remote_pair("/bin/sh", args, opts)
            reply -> reply
          end

        "/usr/bin/sudo", ["-n", "true"], _opts ->
          sudo

        "/bin/sh", ["-c", _installer, "sh"], _opts ->
          install

        executable, args, opts ->
          remote_pair(executable, args, opts)
      end
    end

    defp next_reply([reply | rest]), do: {reply, rest}
    defp next_reply([]), do: {:pass, []}

    defp installing_driver(worktree, intercept),
      do: remote_driver(worktree, remote_host(%{intercept: intercept}), bundling_git(self()), log_context: @log_context)

    test "installs a missing or untrusted QA signing identity on a QA host with passwordless sudo, then builds the pair", %{worktree: worktree} do
      # The PR under test may change its own copy of the script; Symphony runs its own.
      pr_copy = Path.join(worktree, "scripts/qa/install-test-signing-identity.sh")
      File.mkdir_p!(Path.dirname(pr_copy))
      File.write!(pr_copy, "#!/bin/sh\necho the PR's copy\n")
      script = @run_dir <> "/pair-src/scripts/qa/install-test-signing-identity.sh"

      for reply <- [@missing, @untrusted] do
        driver = installing_driver(worktree, installing_pair([reply], {:ok, {"", 0}}))
        {result, log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build_release_pair", %{}) end)

        assert {:ok, %{"exit_status" => 0, "manifest" => %{"n" => _n}, "signing_identity_installed" => true, "signing_identity_note" => note}} = result
        assert note =~ "Symphony installed the QA host's QA signing identity this pass"
        assert log =~ "QA driver installed the QA signing identity #{@log_context} worker_host=qa@qa-vm outcome=completed"
        assert_received {:cmd, "/bin/sh", [^script, "--use"], _opts}
        assert_received {:cmd, "/usr/bin/sudo", ["-n", "true"], _opts}
        assert_received {:cmd, "/bin/sh", ["-c", installer, "sh"], install_opts}
        assert installer == File.read!(@symphony_installer)
        assert installer == ReleasePair.installer()
        refute installer == File.read!(pr_copy)
        assert install_opts[:cd] == @run_dir
        assert install_opts[:remote_env] == [{"SYMPHONY_QA_SIGNING_SUDO", "sudo -n"}]
        assert_received {:cmd, "/bin/sh", [^script, "--use"], _opts}
        assert_received {:cmd, "/bin/sh", ["-c", @pair_build <> _rest, "sh", _out, _identity_script | _tools], build_opts}
        assert {"SYMPHONY_E2E_SIGNING_IDENTITY", String.duplicate("AB", 20)} in build_opts[:remote_env]

        # The next pass finds the identity and installs nothing.
        assert {:ok, %{"exit_status" => 0} = again} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
        refute Map.has_key?(again, "signing_identity_installed")
        refute_received {:cmd, "/usr/bin/sudo", _args, _opts}
        refute_received {:cmd, "/bin/sh", ["-c", _installer, "sh"], _opts}
        QaDriver.stop(driver)
      end
    end

    test "leaves the QA signing identity to an operator when sudo on the QA host needs a password", %{worktree: worktree} do
      for {reply, code, text} <- [
            {@missing, "qa_signing_identity_missing", "The QA host has no QA signing identity: install-test-signing-identity: not installed"},
            {@untrusted, "qa_signing_identity_untrusted", "is not trusted for code signing: install-test-signing-identity: not trusted"}
          ],
          sudo <- [{:ok, {"sudo: a password is required\n", 1}}, {:error, :timeout}] do
        driver = installing_driver(worktree, installing_pair([reply], sudo))
        {result, log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build_release_pair", %{}) end)

        assert {:error, {:qa_tool, ^code, message}} = result
        assert message =~ text
        assert message =~ "answer with verdict `blocked`"
        assert message =~ "An operator runs scripts/qa/install-test-signing-identity.sh once on the QA host"
        refute message =~ "Symphony could not install"
        assert log =~ "QA driver left the QA signing identity to an operator #{@log_context} worker_host=qa@qa-vm reason=no_passwordless_sudo"
        assert_received {:cmd, "/usr/bin/sudo", ["-n", "true"], _opts}
        refute_received {:cmd, "/bin/sh", ["-c", _installer, "sh"], _opts}
        refute_received {:cmd, "/bin/sh", ["-c", @pair_build <> _rest, "sh", _out, _identity_script | _tools], _opts}
        QaDriver.stop(driver)
      end
    end

    test "reports an install that fails, or that leaves the identity unusable", %{worktree: worktree} do
      ready = {:ok, {"ready\n", 0}}

      for {uses, install, code, text} <- [
            {[@missing], {:ok, {"install-test-signing-identity: couldn't create the keychain\n", 1}}, "qa_signing_identity_missing",
             "Symphony could not install it on the QA host: exit 1: install-test-signing-identity: couldn't create the keychain."},
            {[@untrusted], {:error, :timeout}, "qa_signing_identity_untrusted", "Symphony could not install it on the QA host: :timeout."},
            {[@missing, @untrusted], ready, "qa_signing_identity_untrusted", "Symphony installed it on the QA host this pass, and the check still fails."},
            {[@untrusted, {:ok, {"sh: no such file\n", 127}}], ready, "qa_signing_identity_check_failed", "The QA signing identity check failed: exit 127"}
          ] do
        driver = installing_driver(worktree, installing_pair(uses, {:ok, {"", 0}}, install))
        {result, log} = with_log(fn -> QaDriver.call_tool(driver, "qa_build_release_pair", %{}) end)

        assert {:error, {:qa_tool, ^code, message}} = result
        assert message =~ text
        assert message =~ "answer with verdict `blocked`"
        outcome = if install == ready, do: "outcome=completed", else: "outcome=failed"
        assert log =~ "#{@log_context} worker_host=qa@qa-vm #{outcome}"
        assert_received {:cmd, "/bin/sh", ["-c", _installer, "sh"], _opts}
        refute_received {:cmd, "/bin/sh", ["-c", @pair_build <> _rest, "sh", _out, _identity_script | _tools], _opts}
        QaDriver.stop(driver)
      end
    end

    test "reports a checkout it can't bundle, copy or clone on the QA host", %{worktree: worktree} do
      test = self()

      for {git, overrides, text} <- [
            {&bundle_fails/2, %{}, "git bundle failed (exit 128)"},
            {fn _args, _cwd -> {"", 0} end, %{}, "could not be packed for the QA host"},
            {bundling_git(test), %{ship: {:error, "exit 1: disk full"}}, "could not be copied to the QA host: exit 1: disk full"},
            {bundling_git(test), %{clone: {:ok, {"fatal: bad bundle\n", 128}}}, "git could not clone the checkout on the QA host: exit 128: fatal: bad bundle"},
            {bundling_git(test), %{clone: {:ok, {"cloned\n", 0}}}, "checkout on the QA host was not confirmed"}
          ] do
        clone = Map.get(overrides, :clone)

        intercept = fn
          "/bin/sh", ["-c", script, "sh" | _rest] = args, opts ->
            if clone && script =~ "symphony-qa-pair-src", do: clone, else: remote_pair("/bin/sh", args, opts)

          executable, args, opts ->
            remote_pair(executable, args, opts)
        end

        driver = remote_driver(worktree, remote_host(Map.merge(%{intercept: intercept}, Map.take(overrides, [:ship]))), git)
        assert {:error, {:qa_tool, code, message}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
        assert code in ["qa_git_failed", "qa_release_pair_failed"]
        assert message =~ text
        refute_received {:cmd, "/bin/sh", [_script, "--use"], _opts}
        QaDriver.stop(driver)
      end
    end

    # Answers the dev server's scripts on the QA host: each sends the test its arguments, and
    # `answers` (keyed by the script's first word that tells them apart) says what it prints.
    defp dev_server_host(answers) do
      test = self()

      intercept = fn
        "/bin/bash", ["-c", script, "sh", @run_dir | args], opts -> dev_server_answer(test, answers, script, args, opts)
        _executable, _args, _opts -> :pass
      end

      remote_host(%{intercept: intercept})
    end

    defp dev_server_answer(test, answers, script, args, opts) do
      case Enum.find(answers, fn {text, _answer} -> String.contains?(script, text) end) do
        {text, answer} ->
          send(test, {:dev_server_script, text, args, opts})
          answer

        nil ->
          :pass
      end
    end

    @healthy_dev_server [
      {"rm -rf \"$dir\"", {:ok, {"symphony-qa-dev-server-dir:#{@run_dir}/dev-server\n", 0}}},
      {"lsof -nP", {:ok, {"symphony-qa-dev-server-port:free\n", 0}}},
      {"case \"$mode\"", {:ok, {"symphony-qa-dev-server-pid:4242\n", 0}}},
      {"end=", {:ok, {"symphony-qa-dev-server:healthy\n", 0}}},
      {"kill -s \"$3\"", {:ok, {"symphony-qa-dev-server:stopped\n", 0}}}
    ]

    defp dev_server_spec do
      %{
        build_cmd: nil,
        start_cmd: "server/scripts/dev-server.sh",
        health_check_url: "http://127.0.0.1:8091/health",
        health_timeout_ms: 5_000,
        stop_signal: "TERM",
        stop_timeout_ms: 1_000,
        port: 8091,
        url: "http://127.0.0.1:8091/",
        ticket: "QA-7"
      }
    end

    # Waits up to 5 seconds for the pass of `issue_id` to queue for a lease.
    defp wait_for_waiting(lease, issue_id, tries \\ 250) do
      cond do
        DevServerLease.waiting(lease, issue_id) -> :ok
        tries > 0 -> Process.sleep(20) && wait_for_waiting(lease, issue_id, tries - 1)
        true -> flunk("#{issue_id} never queued for the lease")
      end
    end

    # A lease manager of the test's own, so no other test's pass waits on its leases.
    defp lease_manager do
      name = :"dev_server_lease_#{System.unique_integer([:positive])}"
      start_supervised!({DevServerLease, name: name})
      name
    end

    test "starts the project's dev server on the QA host and stops it before the run directory goes", %{worktree: worktree} do
      lease = lease_manager()
      opts = [log_context: "issue_id=i1 issue_identifier=QA-7", dev_server_lease: lease]
      driver = remote_driver(worktree, dev_server_host(@healthy_dev_server), &clean_git/2, opts)

      {result, log} = with_log(fn -> QaDriver.start_dev_server(driver, dev_server_spec(), issue_id: "i1") end)
      assert result == {:ok, %{url: "http://127.0.0.1:8091/", port: 8091}}
      assert log =~ "QA dev server started issue_id=i1 issue_identifier=QA-7 worker_host=qa@qa-vm port=8091 pid=4242 lease=qa@qa-vm:8091"
      assert_received {:ship, _tar, dest}
      assert dest == @run_dir <> "/dev-server/src"
      assert_received {:dev_server_script, "rm -rf \"$dir\"", ["QA-7"], _opts}
      assert_received {:dev_server_script, "lsof -nP", ["8091"], _opts}
      assert_received {:dev_server_script, "case \"$mode\"", ["8091", "start", "server/scripts/dev-server.sh"], _opts}
      assert_received {:dev_server_script, "end=", ["http://127.0.0.1:8091/health", "5", "4242"], _opts}

      # The driver holds the port's lease while its server runs: another pass's driver waits for it.
      other = spawn_link(fn -> Process.sleep(:infinity) end)
      waiter = Task.async(fn -> DevServerLease.acquire(lease, {"qa@qa-vm", 8091}, %{pid: other, issue_id: "i2", ticket: "QA-8"}, heartbeat_ms: 60_000) end)
      wait_for_waiting(lease, "i2")

      {_result, log} = with_log(fn -> QaDriver.stop(driver) end)
      assert log =~ "QA dev server stopped issue_id=i1 issue_identifier=QA-7 worker_host=qa@qa-vm port=8091 pid=4242 outcome=:stopped"
      assert_received {:dev_server_script, "kill -s \"$3\"", ["4242", "TERM", "10"], _opts}
      assert_received {:cleanup, @run_dir}
      assert Task.await(waiter) == :ok
    end

    test "a dev server that does not start gives the port's lease back at once", %{worktree: worktree} do
      lease = lease_manager()
      answers = List.keyreplace(@healthy_dev_server, "lsof -nP", 0, {"lsof -nP", {:ok, {"symphony-qa-dev-server-port:busy:777:QA-6\n", 0}}})
      driver = remote_driver(worktree, dev_server_host(answers), &clean_git/2, dev_server_lease: lease)

      assert {:error, {:dev_server_port_busy, 8091, 777, "QA-6"}, ""} = QaDriver.start_dev_server(driver, dev_server_spec())
      refute_received {:dev_server_script, "case \"$mode\"", _args, _opts}

      other = spawn_link(fn -> Process.sleep(:infinity) end)
      assert DevServerLease.acquire(lease, {"qa@qa-vm", 8091}, %{pid: other, issue_id: "i2", ticket: "QA-8"}) == :ok
      QaDriver.stop(driver)
    end

    test "a dev server that fails its health check is stopped and reported with its log", %{worktree: worktree} do
      answers = List.keyreplace(@healthy_dev_server, "end=", 0, {"end=", {:ok, {"symphony-qa-dev-server:timeout\nlistening soon\n", 0}}})
      driver = remote_driver(worktree, dev_server_host(answers))

      assert QaDriver.start_dev_server(driver, dev_server_spec()) == {:error, :health_timeout, "listening soon"}
      assert_received {:dev_server_script, "kill -s \"$3\"", ["4242", "TERM", "10"], _opts}

      QaDriver.stop(driver)
      refute_received {:dev_server_script, "kill -s \"$3\"", _args, _opts}
    end

    test "starts no dev server on a QA host it refused", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host(%{prepare: {:error, {:unsafe, "has a private key ~/.ssh/id_ed25519"}}}))
      assert QaDriver.start_dev_server(driver, dev_server_spec()) == {:ok, nil}
      refute_received {:ship, _tar, _dest}
    end

    test "gives the app the playbook's launch_env after Symphony's own, with the dev server's port", %{worktree: worktree} do
      launch_env = %{"HUB_OWNER_TOKEN" => "abc", "HUB_URL" => "http://127.0.0.1:$SYMPHONY_VERIFICATION_PORT"}
      playbook = %{dev_server_port: 8091, launch_env: launch_env}
      driver = remote_driver(worktree, remote_host(), &clean_git/2, playbook: playbook)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      {{:ok, %{"pid" => pid}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert_received {:launched, _executable, launch_opts, _port, ^pid}

      assert [{"SYMPHONY_BAR_QA_ROOT", _root}, {"SYMPHONY_QA_OPENROUTER_URL", _url} | @dark_env ++ [{"HUB_OWNER_TOKEN", "abc"}, {"HUB_URL", "http://127.0.0.1:8091"}]] =
               launch_opts[:env]
    end

    test "while a live server runs, the app gets its control URL and token unless the launch asks for the fixtures", %{worktree: worktree} do
      host = dev_server_host(@healthy_dev_server)
      driver = remote_driver(worktree, host, &clean_git/2, playbook: %{launch_env: %{"HUB" => "x"}})
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      # No live server yet: the app reads its fixtures, and asking for the live one is refused.
      {{:ok, %{"pid" => first} = payload}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{"environment" => "fixture"}) end)
      refute Map.has_key?(payload, "environment")
      assert {:ok, _quit} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => first})
      assert {:error, {:qa_tool, "qa_live_server_missing", _message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"environment" => "live"})
      assert {:error, {:qa_tool, "invalid_arguments", "`environment` must be `live` or `fixture`."}} = QaDriver.call_tool(driver, "qa_launch_app", %{"environment" => "staging"})

      control = [{"SYMPHONY_BAR_CONTROL_URL", "http://127.0.0.1:8091"}, {"SYMPHONY_BAR_CONTROL_TOKEN", "tok"}]
      spec = Map.merge(dev_server_spec(), %{env: [{"SYMPHONY_QA_CONTROL_TOKEN", "tok"}], launch_env: control})
      {{:ok, _server}, _log} = with_log(fn -> QaDriver.start_dev_server(driver, spec) end)
      assert_received {:dev_server_script, "case \"$mode\"", ["8091", "start", "server/scripts/dev-server.sh", "SYMPHONY_QA_CONTROL_TOKEN=tok"], _opts}

      for {args, environment, env} <- [{%{}, "live", control}, {%{"environment" => "live"}, "live", control}, {%{"environment" => "fixture"}, "fixture", []}] do
        {{:ok, %{"pid" => pid} = payload}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", args) end)
        assert payload["environment"] == environment
        assert_received {:launched, _executable, launch_opts, _port, ^pid}
        assert Enum.drop(launch_opts[:env], 2) == @dark_env ++ [{"HUB", "x"} | env]
        assert {:ok, _quit} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      end

      QaDriver.stop(driver)
    end

    test "refuses to launch an app with a launch_env name Symphony sets itself", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host(), &clean_git/2, playbook: %{launch_env: %{"SYMPHONY_BAR_QA_ROOT" => "/tmp/elsewhere"}})
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      assert {:error, {:qa_tool, "qa_launch_env_refused", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{})
      assert message =~ "SYMPHONY_BAR_QA_ROOT"
      refute_received {:launched, _executable, _opts, _port, _pid}
    end

    test "reports a capture it cannot copy back", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host(%{read: {:error, :unreadable}}))
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      {{:ok, %{"pid" => pid}}, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert error_code(QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => pid, "name" => "settings"})) == "qa_screenshot_failed"
    end

    # A driver whose playbook requires `go` and `pg_ctl`, with the tool check answered by `reply`.
    defp tool_check_driver(worktree, reply, overrides \\ %{}) do
      test = self()

      intercept = fn
        "/bin/sh", ["-c", "for tool in" <> _script, "sh" | tools], opts ->
          send(test, {:tool_check, tools, opts})
          reply

        _executable, _args, _opts ->
          :pass
      end

      {{:ok, driver}, _log} =
        with_log(fn ->
          QaDriver.start_link(
            worktree: worktree,
            worker_host: "qa@qa-vm",
            playbook: %{build: "make app", app: @app, requires: ["go", "pg_ctl"]},
            host: remote_host(Map.put(overrides, :intercept, intercept)),
            git: &clean_git/2
          )
        end)

      on_exit(fn -> QaDriver.stop(driver) end)
      driver
    end

    test "checks the executables the playbook requires on the QA host, in the build's environment", %{worktree: worktree} do
      driver = tool_check_driver(worktree, {:ok, {"symphony-qa-tools:checked\n", 0}})
      assert QaDriver.host_check(driver) == :ok
      assert_received {:prepare, _home, _canary, _mode}
      assert_received {:tool_check, ["go", "pg_ctl"], opts}
      assert opts[:remote_env] == []
      assert is_list(opts[:env])

      driver = tool_check_driver(worktree, {:ok, {"symphony-qa-missing-tool:go\nsymphony-qa-tools:checked\n", 0}})
      assert QaDriver.host_check(driver) == {:error, {:qa_host_missing_tool, ["go"]}}
    end

    test "says when the tool check could not run", %{worktree: worktree} do
      for {reply, expected} <- [
            {{:ok, {"ssh: connect to host qa-vm port 22: Connection refused\n", 255}}, "exit status 255: ssh: connect to host qa-vm"},
            {{:error, :timeout}, ":timeout"},
            {{:ok, {"", 0}}, "no answer: "}
          ] do
        driver = tool_check_driver(worktree, reply)
        assert {:error, {:qa_host_tool_check_failed, reason}} = QaDriver.host_check(driver)
        assert String.starts_with?(reason, expected)
      end
    end

    test "checks no tools on a QA host it refused, or when the playbook requires none", %{worktree: worktree} do
      driver = tool_check_driver(worktree, {:ok, {"symphony-qa-missing-tool:go\n", 0}}, %{prepare: {:error, {:unsafe, "has a private key ~/.ssh/id_ed25519"}}})
      assert QaDriver.host_check(driver) == :ok
      refute_received {:tool_check, _tools, _opts}

      driver = remote_driver(worktree, remote_host())
      assert QaDriver.host_check(driver) == :ok
      refute_received {:cmd, "/bin/sh", ["-c", "for tool in" <> _script, "sh" | _tools], _opts}
      assert QaDriver.host_check(nil) == :ok
    end
  end

  describe "release pair" do
    @sha "0123456789ABCDEF0123456789ABCDEF01234567"
    @keychain "/Users/qa/Library/Keychains/symphony-qa-signing.keychain-db"
    @identity_output "symphony-qa-signing-identity:#{@sha}\nsymphony-qa-signing-keychain:#{@keychain}\n"
    @manifest %{
      "commit" => "abc",
      "signing_identity" => @sha,
      "n" => %{"version" => "0.0.1.90001", "build" => 90_001, "app" => "N/Symphony.app"},
      "n1" => %{"version" => "0.0.1.90002", "build" => 90_002, "tag" => "v0.0.1.90002-release-pair", "feed" => "feed"}
    }

    setup %{worktree: worktree} do
      stubs = Path.join(worktree, "test/support/stubs")
      File.mkdir_p!(stubs)
      for file <- ~w(__init__.py _server.py update_feed.py), do: File.write!(Path.join(stubs, file), "# #{file}\n")
      {:ok, mode} = Agent.start_link(fn -> "publish" end)
      %{feed_mode: mode}
    end

    # What `make -C macos release-pair` lays out under its RELEASE_PAIR_OUT.
    defp write_pair(out, manifest \\ Jason.encode!(@manifest)) do
      macos = Path.join(out, "N/Symphony.app/Contents/MacOS")
      File.mkdir_p!(macos)
      File.write!(Path.join(out, "N/Symphony.app/Contents/Info.plist"), "<plist/>")
      File.write!(Path.join(macos, "Demo"), "release-n")
      File.mkdir_p!(Path.join(out, "feed"))
      File.write!(Path.join(out, "feed/version.json"), ~s({"version":"0.0.1.90002","build":90002}))
      File.write!(Path.join(out, "manifest.json"), manifest)
      {:ok, {"release pair in #{out}\n", 0}}
    end

    # The pair's commands: the identity check, the build, the feed (its mode
    # lives in the `mode` agent), the bundle's versions and the process list.
    # The driver's own scripts run for real. `intercept` answers first unless it
    # returns `:pass`.
    defp pair_cmd(mode, opts) do
      pair = %{
        identity: Keyword.get(opts, :identity, {:ok, {@identity_output, 0}}),
        build: Keyword.get(opts, :build, &write_pair/1),
        ps: Keyword.get(opts, :ps, {:ok, {"", 0}}),
        mode: mode
      }

      intercept = Keyword.get(opts, :intercept, fn _executable, _args, _opts -> :pass end)

      fn executable, args, cmd_opts ->
        case intercept.(executable, args, cmd_opts) do
          :pass -> pair_default(executable, args, cmd_opts, pair)
          result -> result
        end
      end
    end

    defp pair_default("/bin/sh", [_script, "--use"], _opts, pair), do: pair.identity
    defp pair_default("/bin/sh", ["-c", @pair_build <> _rest, "sh", out, _identity_script | _tools], _opts, pair), do: pair.build.(out)
    defp pair_default("/usr/bin/curl", args, _opts, pair), do: feed_reply(pair.mode, args)

    # `ditto` is macOS-only; the copy of N runs for real with `cp -R` so the tests run on Linux CI.
    defp pair_default("/bin/sh", ["-c", script | args], opts, _pair) do
      if script =~ "ditto ",
        do: Host.cmd("/bin/sh", ["-c", String.replace(script, "ditto ", "cp -R ") | args], opts),
        else: default_cmd("/bin/sh", ["-c", script | args], opts, replies(%{}))
    end

    defp pair_default("/usr/bin/sudo", ["-n", "true"], _opts, _pair), do: {:ok, {"sudo: a password is required\n", 1}}
    defp pair_default("/bin/ps", _args, _opts, pair), do: pair.ps
    defp pair_default("/bin/kill", _args, _opts, _pair), do: {:ok, {"", 0}}
    defp pair_default(executable, args, opts, _pair) when executable in ["/bin/cat", "/usr/bin/tail"], do: Host.cmd(executable, args, opts)
    defp pair_default("/usr/bin/plutil", ["-extract", "CFBundleShortVersionString" | _rest], _opts, _pair), do: {:ok, {"0.0.1.90002\n", 0}}
    defp pair_default("/usr/bin/plutil", ["-extract", "CFBundleVersion" | _rest], _opts, _pair), do: {:ok, {"90002\n", 0}}
    defp pair_default(executable, args, opts, _pair), do: default_cmd(executable, args, opts, replies(%{}))

    # A POST sets the mode it sends; both answer the current mode.
    defp feed_reply(mode, args) do
      case Enum.drop_while(args, &(&1 != "--data")) do
        ["--data", value | _rest] -> Agent.update(mode, fn _old -> value end)
        [] -> :ok
      end

      {:ok, {Agent.get(mode, & &1) <> "\n", 0}}
    end

    defp pair_driver(worktree, mode, cmd_opts \\ [], driver_opts \\ []) do
      host = host(Map.merge(%{cmd: pair_cmd(mode, cmd_opts)}, Keyword.get(driver_opts, :host, %{})))
      start_driver(worktree, [host: host] ++ Keyword.take(driver_opts, [:git, :release_pair_timeout_ms, :relaunch_poll_ms, :feed_poll]))
    end

    defp built_pair(worktree, mode, cmd_opts \\ [], driver_opts \\ []) do
      driver = pair_driver(worktree, mode, cmd_opts, driver_opts)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      driver
    end

    defp launch_pair(driver, args \\ %{}) do
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", Map.put(args, "release_pair", true)) end)
      result
    end

    defp env_value(launch_opts, name) do
      Enum.find_value(launch_opts[:env], fn
        {key, value} when is_binary(value) and key == name -> value
        {key, value} when is_list(value) -> if to_string(key) == name, do: to_string(value)
        _other -> nil
      end)
    end

    # What the app's update helper does once it installed an update: run the
    # relaunch stand-in it was given with the bundle to start.
    defp ask_relaunch(launch_opts, bundle) do
      relaunch = env_value(launch_opts, "SYMPHONY_UPDATE_OPEN")
      {"", 0} = System.cmd("/bin/sh", [relaunch, bundle], env: [{"SYMPHONY_BAR_QA_ROOT", env_value(launch_opts, "SYMPHONY_BAR_QA_ROOT")}])
    end

    test "builds the pair with the QA signing identity where the app runs and returns its manifest", %{worktree: worktree, feed_mode: mode} do
      driver = pair_driver(worktree, mode)
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      source = Path.join(host_dir, "pair-src")

      assert {:ok, %{"exit_status" => 0, "manifest" => @manifest, "output" => output, "note" => note}} =
               QaDriver.call_tool(driver, "qa_build_release_pair", %{})

      assert output =~ "release pair in #{host_dir}/release-pair"
      assert note =~ "release_pair: true"
      script = Path.join(source, "scripts/qa/install-test-signing-identity.sh")
      assert_received {:cmd, "/bin/sh", [^script, "--use"], identity_opts}
      assert identity_opts[:cd] == source
      assert_received {:cmd, "/bin/sh", ["-c", @pair_build <> _rest, "sh", out, _identity_script | _tools], build_opts}
      assert out == Path.join(host_dir, "release-pair")
      assert build_opts[:cd] == source
      assert build_opts[:timeout_ms] == 1_800_000
      assert env_value(build_opts, "SYMPHONY_E2E_SIGNING_IDENTITY") == @sha
      assert env_value(build_opts, "SYMPHONY_E2E_KEYCHAIN") == @keychain
      refute env_value(build_opts, "SYMPHONY_E2E_TRUST_CERT")
      assert File.read!(Path.join(host_dir, "update-feed/stubs/update_feed.py")) == "# update_feed.py\n"
      assert %{pair: %{manifest: @manifest}} = :sys.get_state(driver)

      # The plain build still builds and launches beside the pair.
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert {:ok, %{"pid" => _pid}} = result
    end

    defp write_executable(path, body) do
      File.write!(path, "#!/bin/sh\n" <> body)
      File.chmod!(path, 0o755)
    end

    # On a QA VM a keychain unlocked over one SSH connection stays locked for the next (TP-1437).
    test "unlocks the signing keychain and builds the pair in the same command on the QA host", %{worktree: worktree, feed_mode: mode} do
      driver = pair_driver(worktree, mode)
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      identity_script = Path.join(host_dir, "pair-src/scripts/qa/install-test-signing-identity.sh")

      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      assert_received {:cmd, "/bin/sh", ["-c", @pair_build <> _rest = script, "sh", out, ^identity_script | tools], _opts}
      assert tools == ReleasePair.tools()
      assert "minisign" in tools and "jq" in tools
      {unlock, _length} = :binary.match(script, ~s("$identity_script" --use))
      {make, _length} = :binary.match(script, "make -C macos release-pair")
      assert unlock < make

      # The script itself, with stand-ins for the tools, the identity script and make.
      dir = Path.join(System.tmp_dir!(), "pair-build-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)
      unlock_log = Path.join(dir, "unlocked")
      fake_identity = Path.join(dir, "identity.sh")
      File.mkdir_p!(dir)

      File.write!(fake_identity, ~S"""
      if [ -n "$UNLOCK_FAILS" ]; then echo "install-test-signing-identity: not installed"; exit 3; fi
      echo unlocked > "$UNLOCK_LOG"
      echo symphony-qa-signing-identity:0123
      """)

      bin_dir = fn name, present ->
        bin = Path.join(dir, name)
        File.mkdir_p!(bin)
        for tool <- present, do: write_executable(Path.join(bin, tool), "exit 0\n")

        write_executable(Path.join(bin, "make"), ~S"""
        if [ -f "$UNLOCK_LOG" ]; then echo "make $* after the unlock"; else echo "make $* before any unlock"; exit 1; fi
        """)

        bin
      end

      run = fn bin, env ->
        File.rm_rf!(unlock_log)
        System.cmd("/bin/sh", ["-c", script, "sh", out, fake_identity | tools], env: [{"PATH", bin}, {"UNLOCK_LOG", unlock_log} | env], stderr_to_stdout: true)
      end

      assert run.(bin_dir.("all", tools), []) == {"make -C macos release-pair RELEASE_PAIR_OUT=#{out} after the unlock\n", 0}
      assert run.(bin_dir.("all", tools), [{"UNLOCK_FAILS", "1"}]) == {"install-test-signing-identity: not installed\n", 3}

      assert run.(bin_dir.("partial", tools -- ["minisign", "jq", "make"]), []) ==
               {"symphony-qa-pair-missing-tool:minisign\nsymphony-qa-pair-missing-tool:jq\n", 69}

      refute File.exists?(unlock_log)
    end

    test "reports a tool the pair's build needs, missing on the QA host, as a broken QA environment", %{worktree: worktree, feed_mode: mode} do
      missing = {:ok, {"symphony-qa-pair-missing-tool:minisign\nsymphony-qa-pair-missing-tool:jq\n", 69}}
      driver = pair_driver(worktree, mode, build: fn _out -> missing end)
      assert QaDriver.environment_fault(driver) == nil

      assert {:error, {:qa_tool, "qa_host_missing_tool", message}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      assert message =~ "The QA host has no `minisign`, `jq` on the build's PATH, which the release pair's build needs"
      assert message =~ "answer with verdict `blocked`"
      assert QaDriver.environment_fault(driver) == {:qa_host_missing_tool, ["minisign", "jq"]}
      assert error_code(launch_pair(driver)) == "qa_release_pair_not_built"

      # An exit status 69 that names no tool is the build's own failure.
      driver = pair_driver(worktree, mode, build: fn _out -> {:ok, {"make: *** [app] Error 69\n", 69}} end)
      assert {:ok, %{"exit_status" => 69}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      assert QaDriver.environment_fault(driver) == nil

      QaDriver.stop(driver)
      assert QaDriver.environment_fault(driver) == nil
    end

    test "refuses to build without a trusted QA signing identity", %{worktree: worktree, feed_mode: mode} do
      for {reply, code, text} <- [
            {{:ok, {"install-test-signing-identity: not installed: there is no keychain\n", 3}}, "qa_signing_identity_missing", "no QA signing identity"},
            {{:ok, {"install-test-signing-identity: not trusted\n", 4}}, "qa_signing_identity_untrusted", "not trusted for code signing"},
            {{:ok, {"symphony-qa-signing-identity:nope\n", 0}}, "qa_signing_identity_check_failed", "printed no identity"},
            {{:ok, {"sh: no such file\n", 127}}, "qa_signing_identity_check_failed", "exit 127"},
            {{:error, :timeout}, "qa_signing_identity_check_failed", ":timeout"}
          ] do
        driver = pair_driver(worktree, mode, identity: reply)
        assert {:error, {:qa_tool, ^code, message}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
        assert message =~ text
        assert message =~ "answer with verdict `blocked`"
        assert message =~ "scripts/qa/install-test-signing-identity.sh once on the QA host"
        refute_received {:cmd, "/bin/sh", ["-c", @pair_build <> _rest, "sh", _out, _identity_script | _tools], _opts}
        refute_received {:cmd, "/bin/sh", ["-c", _installer, "sh"], _opts}
        assert error_code(launch_pair(driver)) == "qa_release_pair_not_built"
        QaDriver.stop(driver)
      end

      driver = pair_driver(worktree, mode, identity: {:ok, {String.duplicate("x", 600) <> "\n", 3}})
      assert {:error, {:qa_tool, "qa_signing_identity_missing", message}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      assert message =~ "identity: …" <> String.duplicate("x", 499)
    end

    test "reports a failing build, a timeout and a missing manifest, and forgets the pair", %{worktree: worktree, feed_mode: mode} do
      driver = pair_driver(worktree, mode, build: fn _out -> {:ok, {"error: make release failed\n", 2}} end)
      assert {:ok, %{"exit_status" => 2, "output" => "error: make release failed\n"} = result} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      refute Map.has_key?(result, "manifest")
      assert error_code(launch_pair(driver)) == "qa_release_pair_not_built"

      driver = pair_driver(worktree, mode, [build: fn _out -> {:error, :timeout} end], release_pair_timeout_ms: 5_000)
      assert {:error, {:qa_tool, "qa_release_pair_timeout", message}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      assert message =~ "within 5000 ms"
      assert error_code(launch_pair(driver)) == "qa_release_pair_not_built"

      driver = pair_driver(worktree, mode, build: fn _out -> {:error, :enoent} end)
      assert {:error, {:qa_tool, "qa_release_pair_failed", message}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      assert message =~ "could not start: :enoent"

      for manifest <- ["not json", ~s({"n":{}})] do
        driver = pair_driver(worktree, mode, build: &write_pair(&1, manifest))
        assert {:error, {:qa_tool, "qa_release_pair_failed", message}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
        assert message =~ "manifest.json could not be read"
        assert error_code(launch_pair(driver)) == "qa_release_pair_not_built"
      end

      driver = pair_driver(worktree, mode, build: fn _out -> {:ok, {"built nothing\n", 0}} end)
      assert {:error, {:qa_tool, "qa_release_pair_failed", message}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      assert message =~ "manifest.json could not be read: exit 1"
    end

    test "refuses a modified worktree and a checkout without the update feed's code", %{worktree: worktree, feed_mode: mode} do
      dirty = pair_driver(worktree, mode, [], git: fn _args, _cwd -> {" M macos/Sources/App.swift\0", 0} end)
      assert {:error, {:qa_tool, "qa_worktree_modified", message}} = QaDriver.call_tool(dirty, "qa_build_release_pair", %{})
      assert message =~ "macos/Sources/App.swift"
      refute_received {:cmd, "/bin/sh", [_script, "--use"], _opts}

      unconfirmed = fn
        "/bin/sh", ["-c", script, "sh" | _rest], _opts -> if script =~ "symphony-qa-feed-server", do: {:ok, {"", 0}}, else: :pass
        _executable, _args, _opts -> :pass
      end

      driver = pair_driver(worktree, mode, intercept: unconfirmed)
      assert {:error, {:qa_tool, "qa_release_pair_failed", message}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      assert message =~ "update feed's code could not be copied"

      File.rm!(Path.join(worktree, "test/support/stubs/_server.py"))
      driver = pair_driver(worktree, mode)
      assert {:error, {:qa_tool, "qa_release_pair_failed", message}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      assert message =~ "_server.py is not a regular file"
      refute_received {:cmd, "/bin/sh", ["-c", @pair_build <> _rest, "sh", _out, _identity_script | _tools], _opts}
    end

    test "launches N from a fresh copy beside the pair's feed and drives the app its update helper relaunches", %{worktree: worktree, feed_mode: mode} do
      driver = built_pair(worktree, mode, [], relaunch_poll_ms: 10)
      %{scratch_dir: scratch_dir, host_dir: host_dir, qa_root: qa_root} = GenServer.call(driver, :config)

      assert {:ok, %{"pid" => pid, "qa_mode" => true, "release_pair" => true, "bundle" => bundle, "note" => note}} =
               launch_pair(driver, %{"update_check_interval_seconds" => 5, "appearance" => "dark"})

      assert note =~ "qa_relaunched_app"
      assert String.starts_with?(bundle, Path.join(host_dir, "pair-launches") <> "/")
      assert File.read!(Path.join(bundle, "Contents/MacOS/Demo")) == "release-n"

      assert_received {:launched, "/usr/bin/python3", feed_opts, _feed_port, feed_pid}
      assert feed_opts[:cd] == Path.join(host_dir, "update-feed")
      assert [script, "--dir", feed_dir, "--port", port, "--log", log] = feed_opts[:args]
      assert script == Path.join(host_dir, "update-feed/stubs/update_feed.py")
      assert feed_dir == Path.join(host_dir, "release-pair/feed")
      assert log == Path.join(host_dir, "update-feed/feed.log")
      assert_received {:cmd, "/usr/bin/curl", ["-sS", "-f", "--max-time", "1", ready_url], _opts}
      assert ready_url == "http://127.0.0.1:#{port}/_feed/mode"

      assert_received {:launched, executable, launch_opts, _port, ^pid}
      assert executable == Path.join(bundle, "Contents/MacOS/Demo")
      assert env_value(launch_opts, "SYMPHONY_BAR_QA_ROOT") == qa_root
      assert env_value(launch_opts, "SYMPHONY_BAR_UPDATE_URL") == "http://127.0.0.1:#{port}/releases/latest"
      assert env_value(launch_opts, "SYMPHONY_BAR_UPDATE_CHECK_INTERVAL") == "5"
      assert env_value(launch_opts, "SYMPHONY_BAR_QA_APPEARANCE") == "dark"
      assert env_value(launch_opts, "SYMPHONY_UPDATE_OPEN") == Path.join(host_dir, "bin/relaunch")

      # A second launch gets its own copy of N and the same feed.
      assert {:ok, %{"pid" => second, "bundle" => other_bundle}} = launch_pair(driver)
      assert other_bundle != bundle
      refute_received {:launched, "/usr/bin/python3", _opts, _port, _pid}
      assert {:ok, %{"quit" => true}} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => second})

      # N installed N+1 in its copy and asks for it to start again.
      ask_relaunch(launch_opts, bundle)

      assert {:ok, %{"pid" => relaunched, "qa_mode" => true, "bundle" => ^bundle, "version" => "0.0.1.90002", "build" => "90002", "note" => note}} =
               QaDriver.call_tool(driver, "qa_relaunched_app", %{"wait_seconds" => 5})

      assert note =~ "rolled back to"
      assert_received {:launched, ^executable, relaunch_opts, _port, ^relaunched}
      assert env_value(relaunch_opts, "SYMPHONY_BAR_UPDATE_URL") == "http://127.0.0.1:#{port}/releases/latest"
      assert env_value(relaunch_opts, "SYMPHONY_BAR_QA_APPEARANCE") == "dark"

      assert {:ok, %{"files" => [%{"path" => "qa-evidence/after-update.png"}]}} =
               QaDriver.call_tool(driver, "qa_screenshot", %{"pid" => relaunched, "name" => "after-update"})

      # Nothing more to start; a request for a bundle no launch made is refused.
      assert {:error, {:qa_tool, "qa_no_relaunch", message}} = QaDriver.call_tool(driver, "qa_relaunched_app", %{"wait_seconds" => 1})
      assert message =~ "within 1 s"
      ask_relaunch(launch_opts, "/Applications/Symphony.app")
      assert {:error, {:qa_tool, "qa_relaunch_unknown", message}} = QaDriver.call_tool(driver, "qa_relaunched_app", %{})
      assert message =~ "/Applications/Symphony.app"

      # The feed: its mode, switched, and the app's requests without the driver's own.
      File.write!(log, [
        ~s({"method":"GET","path":"/releases/latest","status":200}\n),
        ~s({"method":"GET","path":"/_feed/mode","status":200}\n),
        "not json\n",
        ~s({"method":"GET","path":"/Symphony-0.0.1.90002.zip","status":200}\n)
      ])

      assert {:ok, %{"mode" => "publish", "url" => url, "requests" => [%{"path" => "/releases/latest"}, %{"path" => "/Symphony-0.0.1.90002.zip"}]}} =
               QaDriver.call_tool(driver, "qa_update_feed", %{})

      assert url == "http://127.0.0.1:#{port}/releases/latest"
      assert {:ok, %{"mode" => "none"}} = QaDriver.call_tool(driver, "qa_update_feed", %{"mode" => "none"})
      assert_received {:cmd, "/usr/bin/curl", ["-sS", "-f", "--max-time", "5", "-X", "POST", "--data", "none", _url], _opts}

      # Stopping the pass stops the feed and anything left under its directory.
      QaDriver.stop(driver)
      assert_received {:killed, ^feed_pid}
      assert_received {:killed, ^relaunched}
      assert_received {:cmd, "/bin/ps", ["-axww", "-o", "pid=,command="], _opts}
      refute File.exists?(host_dir)
      refute File.exists?(scratch_dir)
    end

    test "relaunches the app a fresh-root launch's update helper asks for in that root", %{worktree: worktree, feed_mode: mode} do
      driver = built_pair(worktree, mode, [], relaunch_poll_ms: 10)
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      assert {:ok, %{"pid" => _first}} = launch_pair(driver)
      assert {:ok, %{"pid" => pid, "root" => 2, "bundle" => bundle}} = launch_pair(driver, %{"fresh_root" => true})
      assert_received {:launched, _executable, launch_opts, _port, ^pid}
      root_two = Path.join(host_dir, "qa-root-2")
      assert env_value(launch_opts, "SYMPHONY_BAR_QA_ROOT") == root_two

      ask_relaunch(launch_opts, bundle)
      assert File.ls!(Path.join(root_two, "relaunch")) != []

      assert {:ok, %{"pid" => relaunched, "root" => 2, "bundle" => ^bundle}} =
               with_log(fn -> QaDriver.call_tool(driver, "qa_relaunched_app", %{"wait_seconds" => 5}) end) |> elem(0)

      assert_received {:launched, _executable, relaunch_opts, _port, ^relaunched}
      assert relaunch_opts[:cd] == root_two
      assert env_value(relaunch_opts, "SYMPHONY_BAR_QA_ROOT") == root_two
      assert File.ls!(Path.join(root_two, "relaunch")) == []
    end

    test "stops what a pass left under its directory", %{worktree: worktree, feed_mode: mode} do
      ps = fn host_dir ->
        {:ok,
         {"  123 /usr/bin/python3 #{host_dir}/update-feed/stubs/update_feed.py\n 456 /bin/sh #{host_dir}/app-root/updates/update-helper.sh 1 a b c\n 789 /Applications/Symphony.app/Contents/MacOS/SymphonyBar\n",
          0}}
      end

      {:ok, holder} = Agent.start_link(fn -> nil end)

      intercept = fn
        "/bin/ps", _args, _opts -> ps.(Agent.get(holder, & &1))
        _executable, _args, _opts -> :pass
      end

      driver = built_pair(worktree, mode, intercept: intercept)
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      Agent.update(holder, fn _old -> host_dir end)
      assert {:ok, %{"pid" => _pid}} = launch_pair(driver)

      QaDriver.stop(driver)
      assert_received {:cmd, "/bin/ps", _args, _opts}
      assert_received {:cmd, "/bin/kill", ["-TERM", "123", "456"], _opts}

      # A pass that launched no pair leaves the process list alone.
      driver = built_pair(worktree, mode)
      QaDriver.stop(driver)
      refute_received {:cmd, "/bin/ps", _args, _opts}

      # A process list it can't read stops nothing.
      driver = built_pair(worktree, mode, ps: {:error, :timeout})
      assert {:ok, %{"pid" => _pid}} = launch_pair(driver)
      QaDriver.stop(driver)
      assert_received {:cmd, "/bin/ps", _args, _opts}
      refute_received {:cmd, "/bin/kill", _args, _opts}
    end

    test "refuses release-pair arguments it can't honour", %{worktree: worktree, feed_mode: mode} do
      driver = pair_driver(worktree, mode)
      assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{"release_pair" => "yes"})
      assert message =~ "`release_pair` must be true or false"
      assert error_code(launch_pair(driver)) == "qa_release_pair_not_built"
      assert error_code(QaDriver.call_tool(driver, "qa_relaunched_app", %{})) == "qa_release_pair_not_launched"
      assert error_code(QaDriver.call_tool(driver, "qa_update_feed", %{})) == "qa_update_feed_not_running"

      {:ok, [port | _ports]} = QaDriver.host_ports(driver)
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build_release_pair", %{})
      assert {:error, {:qa_tool, "invalid_arguments", message}} = launch_pair(driver, %{"update_feed_port" => port})
      assert message =~ "serves the pair's own feed"
      assert error_code(launch_pair(driver, %{"gh_stub_port" => 1})) == "invalid_arguments"
      refute_received {:launched, _executable, _opts, _port, _pid}

      assert {:ok, %{"pid" => _pid}} = launch_pair(driver)
      assert error_code(QaDriver.call_tool(driver, "qa_relaunched_app", %{"wait_seconds" => 0})) == "invalid_arguments"
      assert error_code(QaDriver.call_tool(driver, "qa_relaunched_app", %{"wait_seconds" => 301})) == "invalid_arguments"

      for bad <- ["off", 5] do
        assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, "qa_update_feed", %{"mode" => bad})
        assert message =~ "publish, none, forbidden"
      end

      # `release_pair: false` is the plain launch.
      assert error_code(QaDriver.call_tool(driver, "qa_launch_app", %{"release_pair" => false})) == "qa_not_built"
    end

    test "retries a feed that exits or never answers, and fails the launch when it can't start", %{worktree: worktree, feed_mode: mode} do
      test = self()
      {:ok, starts} = Agent.start_link(fn -> [:exits, :cat] end)

      launch = fn
        "/usr/bin/python3", opts ->
          send(test, {:feed_start, opts[:args]})

          case Agent.get_and_update(starts, fn [next | rest] -> {next, rest ++ [:cat]} end) do
            :exits ->
              port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", "echo 'OSError: [Errno 48] Address already in use'; exit 2"]])
              # The exit reaches the driver before the readiness check.
              receive do
                {^port, {:exit_status, _status}} = exited -> send(self(), exited)
              end

              {:ok, port, 90_001}

            :cat ->
              {:ok, Port.open({:spawn, "cat"}, [:binary, :exit_status]), 90_002}
          end

        executable, opts ->
          port = Port.open({:spawn, "cat"}, [:binary])
          pid = System.unique_integer([:positive]) + 100_000
          send(test, {:launched, executable, opts, port, pid})
          {:ok, port, pid}
      end

      driver = built_pair(worktree, mode, [], host: %{launch: launch})
      assert {:ok, %{"pid" => _pid}} = launch_pair(driver)
      assert_received {:feed_start, [_script, "--dir", _dir, "--port", _first | _rest]}
      assert_received {:feed_start, [_script, "--dir", _dir, "--port", _second | _rest]}
      assert_received {:killed, 90_001}
      assert %{feed: %{os_pid: 90_002}} = :sys.get_state(driver)

      # A feed that exits later is started again by the next launch.
      %{feed: %{port: feed_port}} = :sys.get_state(driver)

      log =
        capture_log(fn ->
          send(driver, {feed_port, {:exit_status, 0}})
          wait_until(fn -> :sys.get_state(driver).feed == nil end)
        end)

      assert log =~ "update feed exited status=0"
      assert error_code(QaDriver.call_tool(driver, "qa_update_feed", %{})) == "qa_update_feed_not_running"
      assert {:ok, %{"pid" => _pid}} = launch_pair(driver)
      assert_received {:feed_start, _args}

      # A feed that never answers.
      silent = fn
        "/usr/bin/curl", _args, _opts -> {:ok, {"curl: (7) Failed to connect", 7}}
        _executable, _args, _opts -> :pass
      end

      driver = built_pair(worktree, mode, [intercept: silent], feed_poll: {2, 1})
      assert {:error, {:qa_tool, "qa_update_feed_failed", message}} = launch_pair(driver)
      assert message =~ "never answered on port"
      assert message =~ "Failed to connect"

      for _attempt <- 1..3, do: assert_received({:launched, "/usr/bin/python3", _opts, _port, _pid})
      refute_received {:launched, "/usr/bin/python3", _opts, _port, _pid}

      unlaunchable = fn
        "/usr/bin/python3", _opts -> {:error, :enoent}
        executable, opts -> launch.(executable, opts)
      end

      driver = built_pair(worktree, mode, [], host: %{launch: unlaunchable})
      assert {:error, {:qa_tool, "qa_update_feed_failed", message}} = launch_pair(driver)
      assert message =~ "could not start: :enoent"
    end

    test "refuses a release N whose CFBundleExecutable it can't read or use", %{worktree: worktree, feed_mode: mode} do
      for reply <- [{:ok, {"../Demo\n", 0}}, {:ok, {"\n", 0}}, {:ok, {"..", 0}}, {:ok, {"", 1}}, {:error, :timeout}] do
        plutil = fn
          "/usr/bin/plutil", ["-extract", "CFBundleExecutable" | _rest], _opts -> reply
          _executable, _args, _opts -> :pass
        end

        driver = built_pair(worktree, mode, intercept: plutil)
        assert {:error, {:qa_tool, "qa_app_missing", message}} = launch_pair(driver)
        assert message =~ "CFBundleExecutable"
        refute_received {:launched, _executable, _opts, _port, _pid}
        QaDriver.stop(driver)
      end
    end

    test "reports a copy, relaunch stand-in, request or feed call that fails", %{worktree: worktree, feed_mode: mode} do
      driver = built_pair(worktree, mode)
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      File.rm_rf!(Path.join(host_dir, "release-pair/N"))
      assert {:error, {:qa_tool, "qa_launch_failed", message}} = launch_pair(driver)
      assert message =~ "holds no N/Symphony.app"

      driver = built_pair(worktree, mode)
      %{host_dir: host_dir} = GenServer.call(driver, :config)
      File.write!(Path.join(host_dir, "bin"), "")
      assert {:error, {:qa_tool, "qa_launch_failed", message}} = launch_pair(driver)
      assert message =~ "relaunch stand-in could not be installed"

      unconfirmed = fn
        "/bin/sh", ["-c", script, "sh" | _rest], _opts -> if script =~ "symphony-qa-pair-app", do: {:ok, {"copied\n", 0}}, else: :pass
        _executable, _args, _opts -> :pass
      end

      driver = built_pair(worktree, mode, intercept: unconfirmed)
      assert {:error, {:qa_tool, "qa_launch_failed", message}} = launch_pair(driver)
      assert message =~ "copy of release N was not confirmed"

      unreadable = fn
        "/bin/sh", ["-c", script, "sh" | _rest], _opts -> if script =~ "symphony-qa-relaunch:", do: {:error, :timeout}, else: :pass
        "/usr/bin/tail", _args, _opts -> {:ok, {"tail: feed.log: Permission denied\n", 1}}
        _executable, _args, _opts -> :pass
      end

      driver = built_pair(worktree, mode, intercept: unreadable)
      assert {:ok, %{"pid" => _pid}} = launch_pair(driver)
      assert {:error, {:qa_tool, "qa_relaunch_failed", message}} = QaDriver.call_tool(driver, "qa_relaunched_app", %{})
      assert message =~ ":timeout"
      assert {:error, {:qa_tool, "qa_update_feed_failed", message}} = QaDriver.call_tool(driver, "qa_update_feed", %{})
      assert message =~ "request log could not be read: tail: feed.log: Permission denied"

      down = fn
        "/usr/bin/curl", ["-sS", "-f", "--max-time", "5", "-X" | _rest], _opts -> {:ok, {"curl: (22) The requested URL returned error: 400", 22}}
        "/usr/bin/tail", _args, _opts -> {:error, :timeout}
        "/usr/bin/plutil", ["-extract", "CFBundleVersion" | _rest], _opts -> {:error, :timeout}
        _executable, _args, _opts -> :pass
      end

      driver = built_pair(worktree, mode, [intercept: down], relaunch_poll_ms: 10)
      assert {:ok, %{"pid" => pid, "bundle" => bundle}} = launch_pair(driver)
      assert_received {:launched, _executable, launch_opts, _port, ^pid}
      assert {:error, {:qa_tool, "qa_update_feed_failed", message}} = QaDriver.call_tool(driver, "qa_update_feed", %{"mode" => "forbidden"})
      assert message =~ "did not answer: exit 22"
      assert {:error, {:qa_tool, "qa_update_feed_failed", message}} = QaDriver.call_tool(driver, "qa_update_feed", %{})
      assert message =~ "request log could not be read: :timeout"
      ask_relaunch(launch_opts, bundle)
      assert {:ok, %{"version" => "0.0.1.90002", "build" => nil}} = QaDriver.call_tool(driver, "qa_relaunched_app", %{})

      # A feed that has answered nothing has no log yet.
      driver = built_pair(worktree, mode)
      assert {:ok, %{"pid" => _pid}} = launch_pair(driver)
      assert {:ok, %{"mode" => "publish", "requests" => []}} = QaDriver.call_tool(driver, "qa_update_feed", %{})
    end
  end

  describe "Component Gallery" do
    @gallery_fixtures "macos/Tests/Fixtures/gallery"
    @gallery_entries %{
      "entries" => [
        %{"id" => "button", "title" => "Button", "kind" => "component", "variations" => ["button-primary"], "follow_width" => [], "files" => ["Button.swift"]},
        %{"id" => "home", "title" => "Home", "kind" => "screen", "variations" => ["home-empty", "home-busy"], "follow_width" => ["home-busy"], "files" => ["Home.swift"]}
      ],
      "widths" => %{"laptop" => 1440, "desktop" => 2560},
      "foundation" => ["Tokens.swift"]
    }

    # A QA VM whose built bundle carries the gallery (unless `present: false`): `--entries`
    # answers as the gallery does, `--shot` writes the pictures it prints, and `--shot-all` writes
    # `opts[:drawn]`'s pictures, the change's first and its base's next (`{name, png}` each). The
    # comparison's `cmp` runs here, for real.
    defp gallery_host(opts) do
      host(%{
        cmd: fn
          "/bin/test", ["-x", _gallery], _opts ->
            {:ok, {"", if(Keyword.get(opts, :present, true), do: 0, else: 1)}}

          "/usr/bin/grep", ["-q", "-a", "-F", "--", "--shot-all", _gallery], _opts ->
            {:ok, {"", 0}}

          "/bin/sh", ["-c", script | _rest] = args, cmd_opts ->
            if script =~ "cmp -s",
              do: {:ok, System.cmd("/bin/sh", args)},
              else: default_cmd("/bin/sh", args, cmd_opts, replies(%{}))

          executable, ["--shot-all" | _rest] = args, _opts ->
            true = String.ends_with?(executable, "/Contents/Helpers/SymphonyGallery")
            [drawn | rest] = Process.get(:qa_gallery_draws, Keyword.get(opts, :drawn, []))
            Process.put(:qa_gallery_draws, rest)
            out = List.last(args)
            File.mkdir_p!(out)
            for {name, png} <- drawn, do: File.write!(Path.join(out, name), png)
            {:ok, {Enum.map_join(drawn, "", fn {name, _png} -> Path.join(out, name) <> "\n" end), 0}}

          executable, args, cmd_opts ->
            if String.ends_with?(executable, "/Contents/Helpers/SymphonyGallery") do
              gallery_reply(args)
            else
              default_cmd(executable, args, cmd_opts, replies(%{}))
            end
        end
      })
    end

    defp gallery_reply(["--entries"]), do: {:ok, {Jason.encode!(@gallery_entries), 0}}
    defp gallery_reply(["--shot", "ghost" | _rest]), do: {:ok, {"No entry is named ghost. The entries: button, home\n", 2}}

    defp gallery_reply(["--shot", entry | rest]) do
      out = List.last(rest)
      File.mkdir_p!(out)

      appearances =
        case Enum.drop_while(rest, &(&1 != "--appearance")) do
          ["--appearance", appearance | _rest] -> [appearance]
          [] -> ~w(light dark)
        end

      pictures =
        for appearance <- appearances do
          picture = Path.join(out, "#{entry}-1-#{appearance}.png")
          File.write!(picture, "png #{appearance}")
          picture
        end

      {:ok, {Enum.join(pictures, "\n") <> "\n", 0}}
    end

    # The git of a change whose base is commit `base123`.
    defp base_git(status \\ 0) do
      fn
        ["merge-base", "origin/main", "HEAD"], _cwd -> if(status == 0, do: {"base123\n", 0}, else: {"fatal: Not a valid object name origin/main\n", status})
        args, cwd -> clean_git(args, cwd)
      end
    end

    defp built_gallery(worktree, opts \\ []) do
      driver = start_driver(worktree, [host: gallery_host(opts), git: Keyword.get(opts, :git, &clean_git/2)] ++ Keyword.take(opts, [:qa_build]))
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      driver
    end

    test "lists the entries", %{worktree: worktree} do
      driver = built_gallery(worktree)
      %{host_dir: host_dir} = GenServer.call(driver, :config)

      assert {:ok, payload} = QaDriver.call_tool(driver, "qa_gallery", %{})
      assert payload == %{"entries" => @gallery_entries["entries"], "widths" => %{"laptop" => 1440, "desktop" => 2560}}

      assert_received {:cmd, gallery, ["--entries"], _opts}
      assert Path.dirname(gallery) |> String.starts_with?(Path.join(host_dir, "builds"))
      assert String.ends_with?(gallery, "Demo.app/Contents/Helpers/SymphonyGallery")
    end

    test "gallery_changes/1 draws the change's gallery and its base's and keeps the pictures that changed", %{worktree: worktree} do
      black = Picture.encode(2, 2, :binary.copy(<<0, 0, 0, 255>>, 4), 2)
      grey = Picture.encode(2, 2, :binary.copy(<<9, 9, 9, 255>>, 4), 2)
      change = [{"button-1-dark.png", grey}, {"home-busy-desktop-dark.png", black}, {"badge-1-dark.png", black}]
      base = [{"button-1-dark.png", black}, {"home-busy-desktop-dark.png", black}, {"old-1-dark.png", black}]
      driver = built_gallery(worktree, git: base_git(), drawn: [change, base])
      %{host_dir: host_dir} = GenServer.call(driver, :config)

      assert {:ok, changes} = QaDriver.gallery_changes(driver)

      assert changes == %{
               "base" => "base123",
               "appearance" => "dark",
               "width" => 2560,
               "changed" => ["button-1-dark.png"],
               "new" => ["badge-1-dark.png"],
               "removed" => ["old-1-dark.png"],
               "same" => ["home-busy-desktop-dark.png"],
               "files" => ["qa-evidence/button-1-dark.png", "qa-evidence/badge-1-dark.png"]
             }

      assert File.read!(Path.join(worktree, "qa-evidence/button-1-dark.png")) == grey
      assert File.read!(Path.join(worktree, "qa-evidence/badge-1-dark.png")) == black
      refute File.exists?(Path.join(worktree, "qa-evidence/home-busy-desktop-dark.png"))

      # The base's build is asked for as the head's was, by the commit; each gallery draws once, at the QA target.
      assert_received {:prebuild_fetch, "demo", "base123", []}
      assert_received {:cmd, change_gallery, ["--shot-all", "--width", "2560", "--appearance", "dark", "--out", change_out], _opts}
      assert_received {:cmd, base_gallery, ["--shot-all", "--width", "2560", "--appearance", "dark", "--out", base_out], _opts}
      assert change_gallery != base_gallery
      assert Path.dirname(change_out) == host_dir and Path.dirname(base_out) == host_dir
      refute_received {:cmd, _gallery, ["--shot" | _rest], _opts}
    end

    test "gallery_changes/1 builds the base once more when its stored app is gone from the QA host", %{worktree: worktree} do
      black = Picture.encode(2, 2, :binary.copy(<<0, 0, 0, 255>>, 4), 2)
      grey = Picture.encode(2, 2, :binary.copy(<<9, 9, 9, 255>>, 4), 2)
      change = [{"button-1-dark.png", grey}, {"home-busy-desktop-dark.png", black}, {"badge-1-dark.png", black}]
      base = [{"button-1-dark.png", black}, {"home-busy-desktop-dark.png", black}, {"old-1-dark.png", black}]
      # The store pruned the base's tree, but its record still says ready.
      pruned = Path.join(System.tmp_dir!(), "qa-store-pruned-#{System.unique_integer([:positive])}/Symphony.app")
      Process.put(:qa_gallery_base_record, [%{status: :ready, tree: "base-tree", app: pruned}, :build])
      driver = built_gallery(worktree, git: base_git(), qa_build: BaseBuilder, drawn: [change, base])

      assert {:ok, changes} = QaDriver.gallery_changes(driver)
      assert changes["base"] == "base123"
      assert changes["changed"] == ["button-1-dark.png"]
      assert changes["new"] == ["badge-1-dark.png"]
      assert changes["removed"] == ["old-1-dark.png"]
      assert changes["same"] == ["home-busy-desktop-dark.png"]

      # The first ask takes the stored record, the second builds the base again.
      assert_received {:base_fetch, []}
      assert_received {:base_fetch, [rebuild: true]}
      refute_received {:base_fetch, _opts}
      assert_received {:cmd, change_gallery, ["--shot-all" | _rest], _opts}
      assert_received {:cmd, base_gallery, ["--shot-all" | _rest], _opts}
      assert change_gallery != base_gallery

      # A base whose app is still unusable once built again fails the step, naming the base and the
      # stored path it checked, and draws no gallery.
      Process.put(:qa_gallery_base_record, %{status: :ready, tree: "base-tree", app: pruned})
      driver = built_gallery(worktree, git: base_git(), qa_build: BaseBuilder)
      assert {:error, {:qa_tool, "qa_gallery_no_base", message}} = QaDriver.gallery_changes(driver)
      assert message =~ "The base's app (commit base123) has no build to draw its Component Gallery with: its app is still not usable after it was built again"
      assert message =~ "The stored app bundle #{pruned} is not a usable .app on the QA host: Symphony.app is not a directory"
      assert_received {:base_fetch, []}
      assert_received {:base_fetch, [rebuild: true]}
      refute_received {:base_fetch, _opts}
      refute_received {:cmd, _gallery, ["--shot-all" | _rest], _opts}
    end

    test "gallery_changes/1 fails with its reason, never with every entry to judge", %{worktree: worktree} do
      driver = built_gallery(worktree, git: base_git(128))
      assert {:error, {:qa_tool, "qa_gallery_no_base", message}} = QaDriver.gallery_changes(driver)
      assert message =~ "The base of the change (the merge-base of HEAD with origin/main) could not be read: git exited 128: fatal: Not a valid object name"

      for {record, why} <- [
            {%{status: :failed, exit_status: 2, output: "boom"}, "it failed to build (exit 2)"},
            {%{status: :unavailable, reason: "the QA host was unreachable"}, "it could not be built: the QA host was unreachable"},
            {nil, "Symphony has no build of it"}
          ] do
        Process.put(:qa_gallery_base_record, record)
        driver = built_gallery(worktree, git: base_git(), qa_build: BaseBuilder)
        assert {:error, {:qa_tool, "qa_gallery_no_base", message}} = QaDriver.gallery_changes(driver)
        assert message == "The base's app (commit base123) has no build to draw its Component Gallery with: #{why}."
      end

      driver = start_driver(worktree, host: gallery_host([]))
      assert {:error, {:qa_tool, "qa_not_built", _message}} = QaDriver.gallery_changes(driver)

      assert {:error, {:qa_tool, "qa_driver_unavailable", _message}} = QaDriver.gallery_changes(nil)
      QaDriver.stop(driver)
      assert {:error, {:qa_tool, "qa_driver_unavailable", "The QA driver for this pass has stopped."}} = QaDriver.gallery_changes(driver)
    end

    test "gallery_changes/1 answers a QA host the driver refused with its refusal", %{worktree: worktree} do
      driver = remote_driver(worktree, remote_host(%{prepare: {:error, {:unsafe, "has a private key ~/.ssh/id_ed25519"}}}))
      assert {:error, {:qa_tool, "qa_worker_unsafe", _message}} = QaDriver.gallery_changes(driver)
      QaDriver.stop(driver)
    end

    test "draws an entry into qa-evidence/ under the gallery's file names", %{worktree: worktree} do
      driver = built_gallery(worktree)
      %{host_dir: host_dir} = GenServer.call(driver, :config)

      # The QA target by default: dark, at its window's width; light only on request.
      assert {:ok, %{"files" => [%{"path" => "qa-evidence/button-1-dark.png"}]}} = QaDriver.call_tool(driver, "qa_gallery", %{"entry" => "button"})
      assert File.read!(Path.join(worktree, "qa-evidence/button-1-dark.png")) == "png dark"
      assert_received {:cmd, _gallery, ["--shot", "button", "--width", "2560", "--appearance", "dark", "--out", out], _opts}
      assert Path.dirname(out) == host_dir
      assert File.ls!(out) == []
      refute File.exists?(Path.join(worktree, "qa-evidence/button-1-light.png"))

      assert {:ok, %{"files" => [%{"path" => "qa-evidence/button-1-light.png"}]}} =
               QaDriver.call_tool(driver, "qa_gallery", %{"entry" => "button", "width" => "laptop", "appearance" => "light"})

      assert_received {:cmd, _gallery, ["--shot", "button", "--width", "laptop", "--appearance", "light", "--out", _out], _opts}

      assert {:error, {:qa_tool, "invalid_arguments", message}} = QaDriver.call_tool(driver, "qa_gallery", %{"entry" => "home"})
      assert message =~ "home-empty, home-busy"
      assert {:error, {:qa_tool, "qa_gallery_failed", message}} = QaDriver.call_tool(driver, "qa_gallery", %{"entry" => "ghost"})
      assert message =~ "exit 2"
      assert message =~ "No entry is named ghost"
      assert error_code(QaDriver.call_tool(driver, "qa_gallery", %{"entry" => "../button"})) == "invalid_arguments"
    end

    test "opens the gallery's window as a launch of the build on the gallery's fixtures", %{worktree: worktree} do
      File.mkdir_p!(Path.join(worktree, @gallery_fixtures))
      File.write!(Path.join([worktree, @gallery_fixtures, "gallery.json"]), "{}")
      driver = built_gallery(worktree)

      for {args, app_args} <- [
            {%{"entry" => "home", "variation" => "home-busy", "width" => "desktop", "appearance" => "dark"}, ["--open", "home", "--variation", "home-busy", "--width", "desktop", "--dark"]},
            {%{"entry" => "button", "appearance" => "light"}, ["-NSRequiresAquaSystemAppearance", "YES", "--open", "button"]},
            {%{"entry" => "button"}, ["--open", "button", "--dark"]}
          ] do
        {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_gallery_open", args) end)
        assert {:ok, %{"pid" => pid, "root" => 1, "api_fixtures" => copy}} = result
        assert File.read!(Path.join(copy, "gallery.json")) == "{}"
        assert_received {:launched, executable, launch_opts, _port, ^pid}
        assert String.ends_with?(executable, "Demo.app/Contents/MacOS/Demo")
        assert launch_opts[:args] == app_args
        # The QA target's appearance, dark, when the call names none.
        assert Map.new(launch_opts[:env])["SYMPHONY_BAR_QA_APPEARANCE"] == Map.get(args, "appearance", "dark")
        assert {:ok, _quit} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      end

      assert error_code(QaDriver.call_tool(driver, "qa_gallery_open", %{})) == "invalid_arguments"
      refute_received {:launched, _executable, _opts, _port, _pid}
    end

    test "needs a build, and a bundle that carries the gallery", %{worktree: worktree} do
      driver = start_driver(worktree, host: gallery_host(present: false))

      for {tool, args} <- [{"qa_gallery", %{}}, {"qa_gallery", %{"entry" => "button"}}, {"qa_gallery_open", %{"entry" => "button"}}] do
        assert error_code(QaDriver.call_tool(driver, tool, args)) == "qa_not_built"
      end

      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})

      for {tool, args} <- [{"qa_gallery", %{}}, {"qa_gallery", %{"entry" => "button"}}, {"qa_gallery_open", %{"entry" => "button"}}] do
        assert {:error, {:qa_tool, "qa_gallery_missing", message}} = QaDriver.call_tool(driver, tool, args)
        assert message =~ "no Component Gallery at Contents/Helpers/SymphonyGallery"
      end

      refute_received {:launched, _executable, _opts, _port, _pid}
    end
  end

  describe "Host" do
    test "the tool check finds an executable on the build's PATH and names a missing one", %{worktree: worktree} do
      driver = start_driver(worktree, playbook: %{requires: ["sh", "symphony-qa-no-such-tool"]}, host: host(%{cmd: &Host.cmd/3}))
      assert QaDriver.host_check(driver) == {:error, {:qa_host_missing_tool, ["symphony-qa-no-such-tool"]}}
    end

    test "runs commands with an output cap and a timeout" do
      assert {:ok, {"hello\n", 0}} = Host.cmd("/bin/echo", ["hello"], timeout_ms: 5_000)
      assert {:ok, {"lo\n", 0}} = Host.cmd("/bin/echo", ["hello"], timeout_ms: 5_000, output_limit: 3)
      assert {:ok, {_output, 3}} = Host.cmd("/bin/sh", ["-c", "exit 3"], cd: System.tmp_dir!(), env: [{~c"QA", ~c"1"}], timeout_ms: 5_000)
      assert {:error, :timeout} = Host.cmd("/bin/sleep", ["5"], timeout_ms: 100)
      assert {:error, _message} = Host.cmd("/nonexistent/qa", [], timeout_ms: 100)
    end

    test "embeds the helper's source, and the appearance library's source and its build script" do
      assert Host.helper_source() =~ "SYMPHONY_QA_SSH"

      {source, build} = Host.appearance_source()
      assert source =~ "SYMPHONY_BAR_QA_APPEARANCE"
      assert source =~ "NSAppearanceNameDarkAqua"
      assert build =~ "clang -dynamiclib"
    end
  end

  describe "the QA target window" do
    defp resized(window, screen, visible) do
      {Jason.encode!(%{ok: true, method: "AXSize", window: window, screen: screen, visible: visible, requested: %{w: 2560, h: 1440}}), 0}
    end

    @wide_screen %{w: 2560, h: 1440}
    @wide_visible %{x: 0, y: 25, w: 2560, h: 1415}

    test "resizes the main window or a given one to the target and remembers the size it reached", %{worktree: worktree} do
      reply = resized(%{x: 0, y: 25, w: 2560, h: 1415}, @wide_screen, @wide_visible)
      assert QaDriver.launched_app?(start_driver(worktree)) == false
      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: %{"ax-resize" => reply}}))
      assert QaDriver.target_resize(driver) == nil
      assert QaDriver.launched_app?(driver)
      assert QaDriver.launched_pids(driver) == [pid]

      assert {:ok, %{"window" => %{"w" => 2560, "h" => 1415}, "screen" => %{"w" => 2560}, "target" => true, "limited" => false, "note" => note}} =
               QaDriver.call_tool(driver, "qa_resize_window", %{"pid" => pid})

      assert note == "The window is 2560×1415 pt on a 2560×1440 pt screen. Run every step at this size unless the step names another."
      assert_received {:cmd, @helper, ["ax-resize", pid_arg, "", "2560", "1440"], _opts}
      assert pid_arg == Integer.to_string(pid)

      assert QaDriver.target_resize(driver) == %{
               window: {2560, 1415},
               screen: {2560, 1440},
               visible: {2560, 1415},
               target: {2560, 1440},
               needed: {2560, 1440},
               limited: false
             }

      # Another size, for a ticket about one, is not the target resize.
      assert {:ok, %{"target" => false} = other} =
               QaDriver.call_tool(driver, "qa_resize_window", %{"pid" => pid, "path" => "1", "width" => 1366, "height" => 768})

      refute Map.has_key?(other, "limited")
      assert_received {:cmd, @helper, ["ax-resize", _pid, "1", "1366", "768"], _opts}
      assert %{target: {2560, 1440}} = QaDriver.target_resize(driver)

      for args <- [%{"width" => 300}, %{"height" => 9000}, %{"path" => "window"}, %{"width" => "2560"}] do
        assert error_code(QaDriver.call_tool(driver, "qa_resize_window", Map.put(args, "pid", pid))) == "invalid_arguments"
      end

      assert error_code(QaDriver.call_tool(driver, "qa_resize_window", %{"pid" => pid + 1})) == "qa_pid_not_launched"

      # The target resize outlives the app it resized.
      assert {:ok, %{"quit" => true}} = QaDriver.call_tool(driver, "qa_quit_app", %{"pid" => pid})
      assert %{limited: false} = QaDriver.target_resize(driver)
      assert QaDriver.launched_app?(driver)
      assert QaDriver.launched_pids(driver) == []
      QaDriver.stop(driver)
      assert QaDriver.launched_pids(driver) == []
      assert QaDriver.launched_pids(nil) == []
      assert QaDriver.target_resize(driver) == nil
      assert QaDriver.target_resize(nil) == nil
      assert QaDriver.launched_app?(driver) == false
      assert QaDriver.launched_app?(nil) == false
      assert QaDriver.app_check(driver) == %{built: false, launched: false, checked: false}
      assert QaDriver.app_check(nil) == %{built: false, launched: false, checked: false}
    end

    test "launches dark and says to resize to the target", %{worktree: worktree} do
      replies = %{
        "ax-resize" => resized(%{x: 0, y: 25, w: 2560, h: 1415}, @wide_screen, @wide_visible),
        "ax-ping" => {~s({"ok":true,"responding":true,"ms":3}), 0}
      }

      driver = start_driver(worktree, host: host(%{helper_replies: replies}))
      assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
      {result, _log} = with_log(fn -> QaDriver.call_tool(driver, "qa_launch_app", %{}) end)
      assert {:ok, %{"pid" => pid, "note" => launch_note}} = result
      assert launch_note =~ "call `qa_resize_window` with no size: it sets the main window to the QA target, 2560×1440 pt"
      assert_received {:launched, _executable, launch_opts, _port, ^pid}
      assert env(launch_opts, "SYMPHONY_BAR_QA_APPEARANCE") == "dark"

      assert {:ok, %{"target" => true}} = QaDriver.call_tool(driver, "qa_resize_window", %{"pid" => pid})
      assert {:ok, %{"window" => %{"w" => 2560, "h" => 1415}}} = QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid, "page" => "Home"})
    end

    test "takes the playbook's target and says when the window fell short of it", %{worktree: worktree} do
      reply = resized(%{x: 0, y: 25, w: 1280, h: 695}, %{w: 1280, h: 720}, %{x: 0, y: 25, w: 1280, h: 695})
      playbook = %{window_size: {1440, 900}, appearance: "light"}
      {driver, pid} = launched_app(worktree, playbook: playbook, host: host(%{helper_replies: %{"ax-resize" => reply}}))
      assert_received {:launched, _executable, launch_opts, _port, ^pid}
      assert env(launch_opts, "SYMPHONY_BAR_QA_APPEARANCE") == "light"

      assert {:ok, %{"limited" => true, "note" => note}} = QaDriver.call_tool(driver, "qa_resize_window", %{"pid" => pid})
      assert_received {:cmd, @helper, ["ax-resize", _pid, "", "1440", "900"], _opts}
      assert note =~ "under the 1440×900 pt QA target"
      assert %{needed: {1440, 900}, limited: true} = QaDriver.target_resize(driver)
    end

    test "says the pass is limited on a screen under 2560×1440 pt", %{worktree: worktree} do
      reply = resized(%{x: 0, y: 25, w: 1920, h: 1175}, %{w: 1920, h: 1200}, %{x: 0, y: 25, w: 1920, h: 1175})
      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: %{"ax-resize" => reply}}))

      assert {:ok, %{"limited" => true, "note" => note}} = QaDriver.call_tool(driver, "qa_resize_window", %{"pid" => pid})
      assert note =~ "The QA screen is 1920×1200 pt with 1920×1175 pt usable, under the 2560×1440 pt QA target"
      assert note =~ "mark it `blocked` as limited"
      target = QaDriver.target_resize(driver)
      assert %{limited: true, screen: {1920, 1200}, window: {1920, 1175}, needed: {2560, 1440}} = target
    end

    test "tells an app that keeps its window small from a small screen", %{worktree: worktree} do
      replies = %{
        "ax-resize" => resized(%{x: 0, y: 25, w: 548, h: 420}, @wide_screen, @wide_visible),
        "ax-ping" => {~s({"ok":true,"responding":true,"ms":3}), 0}
      }

      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: replies}))

      assert {:ok, %{"limited" => false, "note" => note}} = QaDriver.call_tool(driver, "qa_resize_window", %{"pid" => pid})
      assert note =~ "The app kept its window at 548×420 pt, not the 2560×1440 pt asked for, on a 2560×1440 pt screen"

      assert {:ok, %{"healthy" => true, "window" => %{"w" => 548, "h" => 420}, "page" => "Settings", "problems" => []}} =
               QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid, "page" => "Settings"})
    end

    test "refuses a resize reply without the window size", %{worktree: worktree} do
      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: %{"ax-resize" => {~s({"ok":true}), 0}}}))

      assert {:error, {:qa_tool, "qa_helper_failed", message}} = QaDriver.call_tool(driver, "qa_resize_window", %{"pid" => pid})
      assert message =~ "no window size"
      assert QaDriver.target_resize(driver) == nil
    end

    # The QA playbook fixture: a build whose layout crashes once its window is wider than
    # 1200 pt passes at its opening size and fails at the target, named by page and size.
    test "fails a build that crashes in a window wider than 1200 pt, naming the page and size", %{root: root, worktree: worktree} do
      trigger = Path.join(root, "crash-trigger")
      listing = Path.join(root, "crash-reports")
      File.write!(listing, "Demo-2026-10-01-090000.ips\nOther-2026-10-06-120000.ips\n")

      cmd = fn
        "/bin/sh", ["-c", _script, "sh", "Demo"], _opts ->
          {:ok, {File.read!(listing), 0}}

        @helper, ["ax-resize", _pid, _path, width, height], _opts ->
          if String.to_integer(width) > 1200 do
            File.write!(trigger, "")
            File.write!(listing, "Demo-2026-10-06-120000.ips\n", [:append])
          end

          window = %{x: 0, y: 25, w: String.to_integer(width), h: String.to_integer(height)}
          {:ok, resized(window, @wide_screen, @wide_visible)}

        @helper, ["ax-ping", _pid], _opts ->
          {:ok, {~s({"ok":true,"responding":true,"ms":2}), 0}}

        executable, args, opts ->
          default_cmd(executable, args, opts, replies(%{}))
      end

      # The app runs until the resize trips its layout (10 s at most, so a failed test leaves
      # nothing running), then dies like an uncaught exception.
      launch = fn _executable, _opts ->
        script = ~s{i=0; while [ ! -e "$1" ] && [ $i -lt 500 ]; do sleep 0.02; i=$((i + 1)); done; echo "Decide layout: constraint loop"; exit 134}
        port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, :exit_status, args: ["-c", script, "sh", trigger]])
        {:os_pid, os_pid} = Port.info(port, :os_pid)
        {:ok, port, os_pid}
      end

      {driver, pid} = launched_app(worktree, host: host(%{cmd: cmd, launch: launch}))
      assert QaDriver.app_check(driver) == %{built: true, launched: true, checked: false}

      # At the default size the build is healthy.
      assert {:ok, %{"healthy" => true, "running" => true, "responding" => true, "crash_reports" => [], "window" => nil}} =
               QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid, "page" => "Decide"})

      assert QaDriver.app_check(driver) == %{built: true, launched: true, checked: true}

      assert {:ok, %{"window" => %{"w" => 2560, "h" => 1440}}} = QaDriver.call_tool(driver, "qa_resize_window", %{"pid" => pid})
      wait_until(fn -> match?({:ok, %{"running" => false}}, QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid})) end)

      assert {:ok, %{"healthy" => false, "running" => false, "responding" => nil, "crash_reports" => reports, "problems" => [exited, crashed]}} =
               QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid, "page" => "Decide"})

      # The last answer found the app unhealthy, so the pass no longer proves it starts.
      assert %{checked: false} = QaDriver.app_check(driver)

      assert reports == ["Demo-2026-10-06-120000.ips"]
      assert exited =~ ~s[The app exited with status 134 (page "Decide", window 2560×1440 pt). Last output: Decide layout: constraint loop]
      assert crashed == ~s[New crash report (page "Decide", window 2560×1440 pt) in ~/Library/Logs/DiagnosticReports on the QA host: Demo-2026-10-06-120000.ips.]

      # The other tools still refuse the exited app.
      assert error_code(QaDriver.call_tool(driver, "qa_ax_tree", %{"pid" => pid})) == "qa_app_exited"
    end

    test "reports a hung app and passes on other helper failures", %{worktree: worktree} do
      not_responding = {~s({"error":{"code":"app_not_responding","message":"no answer"}}), 1}
      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: %{"ax-ping" => not_responding}}))

      assert {:ok, %{"healthy" => false, "running" => true, "responding" => false, "problems" => [problem]}} =
               QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid, "page" => "Decide"})

      assert problem == ~s[The app did not answer accessibility requests for 10 seconds (page "Decide"): it is hung.]

      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: %{"ax-ping" => {:error, :timeout}}}))
      assert {:ok, %{"responding" => false, "problems" => [hung]}} = QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid})
      assert hung == "The app did not answer accessibility requests for 10 seconds: it is hung."

      no_grant = {~s({"error":{"code":"accessibility_permission_missing","message":"no"}}), 1}
      {driver, pid} = launched_app(worktree, host: host(%{helper_replies: %{"ax-ping" => no_grant}}))
      assert error_code(QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid})) == "qa_permission_missing"

      {driver, pid} = launched_app(worktree, host: host(%{helper: fn _dir -> {:error, :swiftc_not_found} end}))
      assert error_code(QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid})) == "qa_helper_unavailable"

      assert error_code(QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid + 1})) == "qa_pid_not_launched"
      assert error_code(QaDriver.call_tool(driver, "qa_check_app", %{"pid" => pid, "page" => String.duplicate("p", 201)})) == "invalid_arguments"
      assert error_code(QaDriver.call_tool(driver, "qa_check_app", %{})) == "invalid_arguments"
    end

    test "does not launch when the crash reports cannot be listed", %{worktree: worktree} do
      for {reply, detail} <- [{{:ok, {"ls: Operation not permitted", 1}}, "(exit 1): ls: Operation not permitted"}, {{:error, :timeout}, ":timeout"}] do
        driver = start_driver(worktree, host: host(%{helper_replies: %{"crash_reports" => reply}}))
        assert {:ok, %{"exit_status" => 0}} = QaDriver.call_tool(driver, "qa_build", %{})
        assert {:error, {:qa_tool, "qa_crash_reports_failed", message}} = QaDriver.call_tool(driver, "qa_launch_app", %{})
        assert message =~ detail
        refute_received {:launched, _executable, _opts, _port, _pid}
      end
    end
  end

  defp close_tunnel(driver) do
    %{tunnel: tunnel} = :sys.get_state(driver)
    Port.command(tunnel, "close\n")
    wait_until(fn -> :sys.get_state(driver).tunnel == nil end)
  end
end
