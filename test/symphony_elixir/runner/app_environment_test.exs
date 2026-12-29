defmodule SymphonyElixir.Runner.AppEnvironmentTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.FreePort
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.App
  alias SymphonyElixir.Runner.AppEnvironment
  alias SymphonyElixir.Runner.PortHolder

  setup do
    root = Path.join(System.tmp_dir!(), "app-environment-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(root) end)
    %{workspace: workspace, logs: Path.join(root, "evidence"), options: [workspace: workspace, log_directory: Path.join(root, "evidence"), ready_timeout_ms: 2_000, added_runtimes: %{}]}
  end

  defp product(name, app, platform \\ :web), do: %Product{name: name, kind: :frontend, platform: platform, app: app}
  defp step(run, extra \\ %{}), do: Map.merge(%{"run" => run, "source" => "test"}, extra)

  test "starts each product in order: prepare, start in the background, ready; the app gets app.env and its secrets only", context do
    System.put_env("APP_ENVIRONMENT_TEST_LEAK", "leaked")
    previous_bundle = System.get_env("HEX_CACERTS_PATH")
    System.put_env("HEX_CACERTS_PATH", "/etc/ssl/cert.pem")
    previous_gopath = System.get_env("GOPATH")
    System.put_env("GOPATH", "/home/sandbox/go")

    on_exit(fn ->
      System.delete_env("APP_ENVIRONMENT_TEST_LEAK")
      if previous_bundle, do: System.put_env("HEX_CACERTS_PATH", previous_bundle), else: System.delete_env("HEX_CACERTS_PATH")
      if previous_gopath, do: System.put_env("GOPATH", previous_gopath), else: System.delete_env("GOPATH")
    end)

    server = product("Server", %App{prepare: [step("echo prepared > order")], start: step("echo server >> order"), env: %{"MODE" => "fixture"}})

    app =
      product("App", %App{
        prepare: [step("env > ../app.env", %{"dir" => "sub", "env" => %{"STEP" => "one"}})],
        start: step("echo started; echo token=$APP_TOKEN; sleep 30"),
        foreground: true,
        ready: "test -f order",
        env: %{"API" => "http://127.0.0.1:1"},
        secrets: ["APP_TOKEN"]
      })

    File.mkdir_p!(Path.join(context.workspace, "sub"))
    secrets = fn "APP_TOKEN" -> "secret-value" end

    assert {:ok, environment} = AppEnvironment.start([server, app, product("Library", nil)], context.options ++ [secrets: secrets])
    assert File.read!(Path.join(context.workspace, "order")) == "prepared\nserver\n"

    variables = context.workspace |> Path.join("app.env") |> File.read!() |> String.split("\n", trim: true) |> Map.new(&List.to_tuple(String.split(&1, "=", parts: 2)))
    assert variables["API"] == "http://127.0.0.1:1"
    assert variables["APP_TOKEN"] == "secret-value"
    assert variables["STEP"] == "one"
    refute Map.has_key?(variables, "APP_ENVIRONMENT_TEST_LEAK")
    # The CA bundle the host agent names reaches the app's commands.
    assert variables["HEX_CACERTS_PATH"] == "/etc/ssl/cert.pem"
    # So do the tools' homes the runner set (`ToolHomes`), out of the host's read-only runtime cache.
    assert variables["GOPATH"] == "/home/sandbox/go"
    refute Map.has_key?(variables, "MODE")

    assert [%{product: "Server", state: :running}, %{product: "App", state: :running}] = AppEnvironment.health(environment)
    assert {"App", "started"} in AppEnvironment.log_lines(environment, 10)
    # The app printed its secret: what leaves the module has it redacted.
    assert {"App", "token=[redacted]"} in AppEnvironment.log_lines(environment, 10)
    assert AppEnvironment.log_contents(environment, "App") == "started\ntoken=[redacted]\n"
    assert AppEnvironment.log_contents(environment, "Library") == ""

    assert :ok = AppEnvironment.stop(environment)
  end

  test "a desktop app's environment runs in the sandbox too: its prepare, its start and its ready check", context do
    desktop =
      product("Symphony.app", %App{prepare: [step("touch prepared")], start: step("touch started; sleep 30"), foreground: true, ready: "test -f started", env: %{"A" => "b"}}, :macos)

    assert {:ok, environment} = AppEnvironment.start([desktop], context.options)
    assert [%{product: "Symphony.app", state: :running}] = AppEnvironment.health(environment)
    assert Enum.sort(File.ls!(context.workspace)) == ["prepared", "started"]
    assert AppEnvironment.desktop_app?(desktop)
    AppEnvironment.stop(environment)
  end

  test "a stop ends the app's whole process group: a server a script left in the background no longer holds its port", context do
    {:ok, listener} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listener)
    :gen_tcp.close(listener)
    url = "http://127.0.0.1:#{port}/"
    serve = "sh -c 'python3 -m http.server #{port} --bind 127.0.0.1 > /dev/null 2>&1 & echo $! > server.pid; wait'"
    server = product("Server", %App{start: step(serve), foreground: true, ready: url})

    assert {:ok, environment} = AppEnvironment.start([server], Keyword.put(context.options, :ready_timeout_ms, 10_000))
    server_pid = context.workspace |> Path.join("server.pid") |> File.read!() |> String.trim()
    assert {_output, 0} = System.cmd("kill", ["-0", server_pid], stderr_to_stdout: true)

    AppEnvironment.stop(environment)
    refute match?({_output, 0}, System.cmd("kill", ["-0", server_pid], stderr_to_stdout: true))
    assert {:error, _refused} = Req.get(url, retry: false)

    # Started again, its ready check answers from the new server, not a stale one.
    assert {:ok, environment} = AppEnvironment.start([server], Keyword.put(context.options, :ready_timeout_ms, 10_000))
    refute File.read!(Path.join(context.workspace, "server.pid")) |> String.trim() == server_pid
    AppEnvironment.stop(environment)
  end

  test "a group that ignores TERM is killed after the grace period", context do
    stubborn = product("Stubborn", %App{start: step("trap '' TERM; echo $$ > stubborn.pid; sleep 300"), foreground: true, ready: "test -f stubborn.pid"})
    assert {:ok, environment} = AppEnvironment.start([stubborn], context.options)
    pid = context.workspace |> Path.join("stubborn.pid") |> File.read!() |> String.trim()

    {elapsed, :ok} = :timer.tc(fn -> AppEnvironment.stop(environment) end, :millisecond)
    assert elapsed >= 2_000
    refute match?({_output, 0}, System.cmd("kill", ["-0", pid], stderr_to_stdout: true))
  end

  test "an app's secret is redacted from the error that names its failure", context do
    leaky = product("Leaky", %App{start: step("echo key=$KEY; exit 5"), foreground: true, ready: "false", secrets: ["KEY"]})
    assert {:error, "Leaky: exited with status 5 before `false` answered: key=[redac"} = AppEnvironment.start([leaky], context.options ++ [secrets: fn "KEY" -> "s3cr3t" end])
  end

  test "a failing prepare, a missing secret and a start that exits stop the start, naming why", context do
    # A prepare step builds the change's own code: its failure is the change's build failure.
    assert {:error, {:build_failed, "Broken", %{command: "echo oops; exit 3", exit_status: 3, output: "oops\n"}}} =
             AppEnvironment.start([product("Broken", %App{prepare: [step("echo oops; exit 3")]})], context.options)

    assert {:error, {:build_failed, "Leaky", %{output: "key=[redac\n"}}} =
             AppEnvironment.start([product("Leaky", %App{prepare: [step("echo key=$KEY; exit 1")], secrets: ["KEY"]})], context.options ++ [secrets: fn "KEY" -> "s3cr3t" end])

    assert {:error, {:missing_secrets, "Secretive", ["TOKEN"]}} =
             AppEnvironment.start([product("Secretive", %App{secrets: ["TOKEN"]})], context.options)

    assert {:error, "Quitter: start `exit 4` exited with status 4: "} = AppEnvironment.start([product("Quitter", %App{start: step("exit 4")})], context.options)

    assert {:error, "Crasher: exited with status 5 before `false` answered: dying"} =
             AppEnvironment.start([product("Crasher", %App{start: step("echo dying; exit 5"), foreground: true, ready: "false"})], context.options)
  end

  test "a part that dies says its own last lines, never what its build or a part before it printed", context do
    # A build prints more than an error carries, as a site's list of routes does.
    routes = step("i=0; while [ $i -lt 400 ]; do echo route-$i /some/page/of/the/site; i=$((i+1)); done")
    api = &product("api", %App{prepare: [routes], start: step(&1), foreground: true, ready: "false"})
    options = Keyword.put(context.options, :ready_timeout_ms, 5_000)

    assert {:error, "api: exited with status 1 before `false` answered: connect ECONNREFUSED 127.0.0.1:6379"} =
             AppEnvironment.start([api.("echo connect ECONNREFUSED 127.0.0.1:6379 >&2; exit 1")], options)

    assert {:error, "api: exited with status 1 before `false` answered: it printed nothing"} = AppEnvironment.start([api.("exit 1")], options)

    # Of a long output, its end; and one still going at the bound says what it printed so far.
    assert {:error, "api: exited with status 1 before `false` answered: …" <> tail} = AppEnvironment.start([api.(routes["run"] <> "; echo the reason; exit 1")], options)
    assert String.ends_with?(tail, "route-399 /some/page/of/the/site\nthe reason")

    assert {:error, "api: was not ready: `false` did not answer within 1000 ms: waiting for redis"} =
             AppEnvironment.start([api.("echo waiting for redis; sleep 30")], Keyword.put(options, :ready_timeout_ms, 1_000))

    # So do a build's steps, each its own.
    broken = product("site", %App{prepare: [routes, step("echo no such module; exit 2")]})
    assert {:error, {:build_failed, "site", %{output: "no such module\n"}}} = AppEnvironment.start([broken], options)
  end

  test "an app that never gets ready is stopped at the bound, and the products started before it are stopped too", context do
    first = product("First", %App{start: step("sleep 30"), foreground: true, stop: step("echo stopped > first-stopped")})
    never = product("Never", %App{start: step("sleep 30"), foreground: true, ready: "http://127.0.0.1:1/health"})

    assert {:error, "Never: was not ready: `http://127.0.0.1:1/health` did not answer within 600 ms: it printed nothing"} =
             AppEnvironment.start([first, never], Keyword.put(context.options, :ready_timeout_ms, 600))

    assert File.read!(Path.join(context.workspace, "first-stopped")) == "stopped\n"
  end

  test "a command past its bound is stopped, a prepare step or a start step", context do
    assert {:error, "Slow: prepare `sleep 5` did not end within 100 ms: "} =
             AppEnvironment.start([product("Slow", %App{prepare: [step("sleep 5")]})], Keyword.put(context.options, :command_timeout_ms, 100))

    # A start step past its bound is the environment's fault too, not the change's build.
    assert {:error, "Stuck: start `sleep 5` did not end within 100 ms: "} =
             AppEnvironment.start([product("Stuck", %App{start: step("sleep 5")})], Keyword.put(context.options, :command_timeout_ms, 100))
  end

  test "every prepare step and the start command get the started services' connection variables; app.env and secrets win over them", context do
    service_env = %{"DATABASE_URL" => "postgres://postgres@postgres:5432/postgres", "REDIS_URL" => "redis://redis:6379", "API_KEY" => "from-service"}

    api =
      product("api", %App{
        prepare: [step(~S(test -n "$DATABASE_URL" && echo "$DATABASE_URL" > migrated)), step(~S(echo "$REDIS_URL" > cached))],
        start: step(~S(echo "$DATABASE_URL $API_KEY $TOKEN" > started)),
        env: %{"API_KEY" => "from-app-env"},
        secrets: ["TOKEN", "REDIS_URL"]
      })

    secrets = fn
      "TOKEN" -> "s3cr3t"
      "REDIS_URL" -> "redis://secret:6379"
    end

    assert {:ok, environment} = AppEnvironment.start([api], context.options ++ [secrets: secrets, service_env: service_env])
    read = &(context.workspace |> Path.join(&1) |> File.read!())
    assert read.("migrated") == "postgres://postgres@postgres:5432/postgres\n"
    assert read.("cached") == "redis://secret:6379\n"
    assert read.("started") == "postgres://postgres@postgres:5432/postgres from-app-env s3cr3t\n"
    assert :ok = AppEnvironment.stop(environment)

    checked = step(~S(test "$DATABASE_URL" = "postgres://postgres@postgres:5432/postgres"))
    assert {:ok, 0} = AppEnvironment.run_step(product("Builder", nil), checked, context.options ++ [service_env: service_env])
  end

  test "run_step runs one step with the product's variables and adds what it printed to its log", context do
    builder = product("Builder", %App{env: %{"FLAVOUR" => "release"}})

    assert {:ok, 0} = AppEnvironment.run_step(builder, step("echo built $FLAVOUR"), context.options)
    assert {:exited, 2, "failing\n"} = AppEnvironment.run_step(product("Bare", nil), step("echo failing; exit 2"), context.options)

    leaky = product("Leaky", %App{secrets: ["KEY"]})
    secrets = [secrets: fn "KEY" -> "s3cr3t" end]
    assert {:exited, 1, "key=[redac\n"} = AppEnvironment.run_step(leaky, step("echo key=$KEY; exit 1"), context.options ++ secrets)

    assert AppEnvironment.tail(AppEnvironment.log_path(context.logs, "Builder")) == "built release\n"
    assert AppEnvironment.tail(Path.join(context.logs, "missing.log")) == ""
    assert {:error, "the run holds no value for the secrets KEY"} = AppEnvironment.run_step(product("Keyed", %App{secrets: ["KEY"]}), step("true"), context.options)
  end

  test "the end of a long log is kept for messages", context do
    File.mkdir_p!(context.logs)
    log = Path.join(context.logs, "long.log")
    File.write!(log, String.duplicate("x", 5_000))
    assert "…" <> rest = AppEnvironment.tail(log)
    assert byte_size(rest) == 4_000
  end

  test "an app is polled until its ready command answers", context do
    late = product("Late", %App{start: step("sleep 0.7; touch ready; sleep 30"), foreground: true, ready: "test -f ready"})
    assert {:ok, environment} = AppEnvironment.start([late], context.options)
    assert [%{product: "Late", state: :running}] = AppEnvironment.health(environment)
    AppEnvironment.stop(environment)
  end

  test "a keeper that dies under a command is reported, and stopping a gone keeper is harmless", context do
    File.mkdir_p!(context.logs)
    log = Path.join(context.logs, "dying.log")
    runner = Task.async(fn -> AppEnvironment.Keeper.run([:binary, :exit_status, args: ["-c", "sleep 30"]], log, 10_000) end)
    keeper = find_keeper(runner.pid)
    Process.exit(keeper, :kill)

    assert {:error, "could not run: its process was killed"} = Task.await(runner)
    assert AppEnvironment.Keeper.stop(keeper) == :ok
  end

  test "a command that ended before its pid was read leaves no group to stop" do
    assert AppEnvironment.Keeper.terminate(:normal, %{process_group: nil}) == :ok
  end

  test "a command run for a caller ends when its caller does", context do
    File.mkdir_p!(context.logs)
    runner = spawn(fn -> AppEnvironment.Keeper.run([:binary, :exit_status, args: ["-c", "sleep 30"]], Path.join(context.logs, "orphan.log"), 60_000) end)
    keeper = find_keeper(runner)
    monitor = Process.monitor(keeper)
    Process.exit(runner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^keeper, :normal}, 5_000
  end

  describe "what earlier passes left behind" do
    setup context do
      records = Path.join(Path.dirname(context.workspace), "records")
      options = context.options ++ [records_dir: records, ready_timeout_ms: 10_000, stop_grace_ms: 200]
      %{records: records, options: options}
    end

    test "a start that fails stops the server it started: no process of its group is left and the port binds again", context do
      port = FreePort.pick()
      server = product("Server", %App{start: step(serving(port, "server.pid")), foreground: true, ready: "http://127.0.0.1:#{port}/"})
      broken = product("Broken", %App{prepare: [step("exit 3")]})

      assert {:error, {:build_failed, "Broken", _build}} = AppEnvironment.start([server, broken], context.options)
      pid = read_pid(context, "server.pid")
      refute alive?(pid)
      assert binds?(port)
      assert record_files(context) == []
    end

    test "a server whose runner was killed before it could stop it is stopped by the next start, which then binds the port", context do
      port = FreePort.pick()
      server = product("Server", %App{start: step(serving(port, "server.pid")), foreground: true, ready: "http://127.0.0.1:#{port}/"})
      {holder, keeper} = start_unlinked([server], context.options)
      old = read_pid(context, "server.pid")
      [record] = record_files(context)
      assert %{"pgid" => pgid, "product" => "Server", "owner" => owner} = record |> File.read!() |> Jason.decode!()
      assert to_string(pgid) == old
      assert owner == System.pid()

      # Killed outright: neither its terminate nor its caller's ran, and its server still runs.
      Process.exit(keeper, :kill)
      Process.exit(holder, :kill)
      assert alive?(old)

      assert {:ok, environment} = AppEnvironment.start([server], context.options)
      new = read_pid(context, "server.pid")
      refute new == old
      refute alive?(old)
      assert {:ok, %Req.Response{status: 200}} = Req.get("http://127.0.0.1:#{port}/", retry: false)
      AppEnvironment.stop(environment)
      assert record_files(context) == []
    end

    test "a record whose runner is gone is swept, even a group that ignores TERM; one whose runner lives elsewhere, and an unreadable one, are kept", context do
      File.mkdir_p!(context.records)
      group = start_group("trap '' TERM; echo trapped; sleep 300")
      # TERM sent before the trap stands ends the group at once, and nothing waits for it.
      assert_receive {_port, {:data, "trapped" <> _rest}}, 10_000
      write_record(context, group, %{"owner" => dead_os_pid(), "keeper" => "<0.1.0>"})
      write_record(context, 424_242, %{"owner" => "1", "keeper" => "<0.1.0>"})
      File.write!(Path.join(context.records, "garbage.json"), "not json")
      File.write!(Path.join(context.records, "notes.txt"), "")
      # The runner whose OS pid is 1 is another user's: kill -0 answers EPERM, and it lives.
      signal = fn
        "-0", "1" -> {:error, :eperm}
        signal, target -> AppEnvironment.signal(signal, target)
      end

      assert {:ok, %AppEnvironment{started: []}} = AppEnvironment.start([], context.options ++ [signal: signal])
      refute alive?("-#{group}")
      assert context.records |> File.ls!() |> Enum.sort() == ["424242.json", "garbage.json", "notes.txt"]
    end

    test "a group that refuses the kill keeps its record, and the start answers port_held after one more try", context do
      port = FreePort.pick()
      server = product("Server", %App{start: step(serving(port, "server.pid")), foreground: true, ready: "http://127.0.0.1:#{port}/"})
      {holder, keeper} = start_unlinked([server], context.options)
      old = read_pid(context, "server.pid")
      Process.exit(keeper, :kill)
      Process.exit(holder, :kill)
      on_exit(fn -> AppEnvironment.signal("-KILL", "-#{old}") end)

      refusing = fn
        "-0", target -> AppEnvironment.signal("-0", target)
        _signal, _target -> {:error, :eperm}
      end

      named = %{pid: String.to_integer(old), pgid: String.to_integer(old), user: "sandbox", command: "python3"}
      options = context.options ++ [signal: refusing, port_holder: fn ^port -> {:ok, named} end]

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, {:port_held, "Server", ^port, ^named}} = AppEnvironment.start([server], options)
        end)

      assert log =~ "could not be stopped"
      assert alive?(old)
      assert length(record_files(context)) == 1
    end

    test "a second environment's start leaves the first one's server running, and its record", context do
      first_port = FreePort.pick()
      second_port = FreePort.pick()
      first = product("First", %App{start: step(serving(first_port, "first.pid")), foreground: true, ready: "http://127.0.0.1:#{first_port}/"})
      second = product("Second", %App{start: step(serving(second_port, "second.pid")), foreground: true, ready: "http://127.0.0.1:#{second_port}/"})

      assert {:ok, first_environment} = AppEnvironment.start([first], context.options)
      assert {:ok, second_environment} = AppEnvironment.start([second], context.options)
      assert alive?(read_pid(context, "first.pid"))
      assert length(record_files(context)) == 2

      AppEnvironment.stop(second_environment)
      AppEnvironment.stop(first_environment)
    end

    test "a port held by a process no record names is never touched: the start fails naming the port and its holder", context do
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      server = product("Server", %App{start: step("sleep 30"), foreground: true, ready: "http://localhost:#{port}/"})
      holder = %{pid: 4242, pgid: 4242, user: "someone", command: "nginx"}

      assert {:error, {:port_held, "Server", ^port, ^holder} = held} = AppEnvironment.start([server], context.options ++ [port_holder: fn ^port -> {:ok, holder} end])
      assert AppEnvironment.port_held_text(held) == "Server could not start: port #{port}, which its server needs, is held by nginx, pid 4242, process group 4242, user someone"
      assert {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [])
      :gen_tcp.close(socket)

      # Asked as the host asks (no host agent here on macOS; /proc on Linux), or not named at all:
      # a held port all the same.
      assert {:error, {:port_held, "Server", ^port, _named_or_not}} = AppEnvironment.start([server], context.options)

      assert {:error, {:port_held, "Server", ^port, {:unnamed, :unreachable}} = unnamed} =
               AppEnvironment.start([server], context.options ++ [port_holder: fn _port -> {:error, :unreachable} end])

      assert AppEnvironment.port_held_text(unnamed) =~
               "is held by a process Symphony could not name: the host agent could not be asked (unreachable)"

      # Nothing listening by the time it is asked: the start goes on (and here its ready check fails).
      assert {:error, "Server: was not ready" <> _rest} = AppEnvironment.start([server], context.options ++ [ready_timeout_ms: 600, port_holder: fn _port -> :none end])
      :gen_tcp.close(listener)
    end

    test "a holder the host agent could not name says why: an older agent, a refusal, no socket, an unreadable answer", context do
      # Never accepted: each start's probe stays in its backlog, so the backlog outlasts the starts.
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, backlog: 64)
      {:ok, port} = :inet.port(listener)
      on_exit(fn -> :gen_tcp.close(listener) end)
      server = product("Server", %App{start: step("sleep 30"), foreground: true, ready: "http://localhost:#{port}/"})

      unnamed = fn error ->
        assert {:error, {:port_held, "Server", ^port, {:unnamed, ^error}} = held} =
                 AppEnvironment.start([server], context.options ++ [port_holder: fn ^port -> {:error, error} end])

        text = AppEnvironment.port_held_text(held)
        assert text =~ "Server could not start: port #{port}, which its server needs, is held by a process Symphony could not name: "
        text
      end

      assert unnamed.({:port_holder_refused, 404, ""}) =~
               "the host agent does not answer /run/port-holder (HTTP 404), its build is older than this runner"

      assert unnamed.({:port_holder_refused, 500, "boom"}) =~ "the host agent refused /run/port-holder (HTTP 500)"
      assert unnamed.(:no_agent_socket) =~ "no host agent socket to ask"
      assert unnamed.({:port_holder_unreadable, "x"}) =~ "the host agent's answer could not be read"
      assert unnamed.(:timeout) =~ "the host agent could not be asked (it took longer than its time limit)"

      # Asked of a real host agent's socket, one from before it knew the question: it answers 404.
      socket = Path.join(System.tmp_dir!(), "ae-#{System.unique_integer([:positive])}.sock")
      on_exit(fn -> File.rm(socket) end)
      serve_once(socket, "HTTP/1.1 404 Not Found\r\nContent-Length: 19\r\n\r\n404 page not found\n")

      assert {:error, {:port_held, "Server", ^port, {:unnamed, {:port_holder_refused, 404, "404 page not found"}}} = held} =
               AppEnvironment.start([server], context.options ++ [port_holder: &PortHolder.agent(&1, socket)])

      assert AppEnvironment.port_held_text(held) =~ "(HTTP 404), its build is older than this runner"

      # A holder with no reason at all keeps the plain words.
      assert AppEnvironment.port_held_text({:port_held, "P", 1, nil}) ==
               "P could not start: port 1, which its server needs, is held by a process Symphony could not name"
    end

    test "a port held by a live start of this runner is never stopped: the start names the product that holds it", context do
      port = FreePort.pick()
      server = product("Server", %App{start: step(serving(port, "server.pid")), foreground: true, ready: "http://127.0.0.1:#{port}/"})
      assert {:ok, environment} = AppEnvironment.start([server], context.options)
      pid = read_pid(context, "server.pid")
      holder = %{pid: String.to_integer(pid), pgid: String.to_integer(pid), user: "sandbox", command: "python3"}

      assert {:error, {:port_held, "Server", ^port, %{product: "Server"}} = held} = AppEnvironment.start([server], context.options ++ [port_holder: fn ^port -> {:ok, holder} end])
      assert AppEnvironment.port_held_text(held) =~ "is held by Server's app environment, still running (python3, pid #{pid}"
      assert alive?(pid)
      AppEnvironment.stop(environment)
    end

    test "a record that cannot be written leaves the app running", context do
      File.write!(context.records, "a file, not a folder")
      running = product("Running", %App{start: step("echo $$ > running.pid; sleep 30"), foreground: true, ready: "test -f running.pid"})
      assert {:ok, environment} = AppEnvironment.start([running], context.options)
      assert alive?(read_pid(context, "running.pid"))
      AppEnvironment.stop(environment)
    end

    test "close_owned stops every group this runner still records, its keeper waited for first", context do
      server = product("Server", %App{start: step("echo $$ > server.pid; sleep 300"), foreground: true, ready: "test -f server.pid"})
      {holder, _keeper} = start_unlinked([server], context.options)
      on_exit(fn -> Process.exit(holder, :kill) end)
      live = read_pid(context, "server.pid")
      orphan = start_group("sleep 300")
      write_record(context, orphan, %{"owner" => System.pid(), "keeper" => "not a pid"})
      gone_keeper = spawn(fn -> :ok end)
      gone = start_group("sleep 300")
      write_record(context, gone, %{"owner" => System.pid(), "keeper" => gone_keeper |> :erlang.pid_to_list() |> to_string()})
      other = start_group("sleep 300")
      on_exit(fn -> AppEnvironment.signal("-KILL", "-#{other}") end)
      write_record(context, other, %{"owner" => dead_os_pid(), "keeper" => "<0.1.0>"})

      assert AppEnvironment.close_owned(records_dir: context.records, wait_ms: 100, stop_grace_ms: 200) == :ok
      refute alive?(live)
      refute alive?("-#{orphan}")
      refute alive?("-#{gone}")
      # Another runner's record is the next start's to sweep, not this runner's to close.
      assert alive?("-#{other}")
    end

    test "signal names why kill refused" do
      assert AppEnvironment.signal("-0", dead_os_pid()) == {:error, :esrch}
      # A sandbox in its own pid namespace may own every process it sees, pid 1 included.
      if pid = another_users_pid(), do: assert(AppEnvironment.signal("-0", pid) == {:error, :eperm})
      assert {:error, said} = AppEnvironment.signal("-0", "not-a-pid")
      assert is_binary(said)
    end

    defp another_users_pid do
      {own, 0} = System.cmd("id", ["-u"])
      {listing, 0} = System.cmd("ps", ["-eo", "pid=,uid="])

      Enum.find_value(String.split(listing, "\n", trim: true), fn line ->
        with [pid, uid] <- String.split(line), true <- uid != String.trim(own), do: pid, else: (_mine -> nil)
      end)
    end

    test "the records are kept in the configured folder, else in the home's" do
      assert AppEnvironment.records_dir(records_dir: "/r") == "/r"
      assert AppEnvironment.records_dir([]) == Application.fetch_env!(:symphony_elixir, :app_environment_records_dir)
      assert AppEnvironment.default_records_dir() == Path.join(System.user_home!(), ".symphony/app-environments")
    end
  end

  # The shell's pid is the group's: `exec` makes the server that process.
  defp serving(port, pid_file), do: "echo $$ > #{pid_file}; exec python3 -m http.server #{port} --bind 127.0.0.1 > /dev/null 2>&1"

  defp read_pid(context, name), do: context.workspace |> Path.join(name) |> File.read!() |> String.trim()

  defp alive?(target), do: AppEnvironment.signal("-0", target) == :ok

  defp binds?(port) do
    case :gen_tcp.listen(port, ip: {127, 0, 0, 1}, reuseaddr: true) do
      {:ok, listener} -> :gen_tcp.close(listener) == :ok
      {:error, _reason} -> false
    end
  end

  defp record_files(context) do
    case File.ls(context.records) do
      {:ok, names} -> for name <- names, String.ends_with?(name, ".json"), do: Path.join(context.records, name)
      {:error, _reason} -> []
    end
  end

  defp write_record(context, pgid, fields) do
    record = Map.merge(%{"pgid" => pgid, "product" => "Leftover", "command" => "sleep"}, fields)
    File.mkdir_p!(context.records)
    File.write!(Path.join(context.records, "#{pgid}.json"), Jason.encode!(record))
  end

  # A process group of its own, as a keeper's: an Erlang port's process leads its own session.
  defp start_group(command) do
    port = Port.open({:spawn_executable, "/bin/sh"}, [:binary, args: ["-c", command]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> AppEnvironment.signal("-KILL", "-#{pid}") end)
    pid
  end

  defp dead_os_pid do
    {output, 0} = System.cmd("sh", ["-c", "echo $$"])
    String.trim(output)
  end

  # Starts products from a process of their own, which answers once they are ready and then waits.
  defp start_unlinked(products, options) do
    test = self()

    holder =
      spawn(fn ->
        {:ok, environment} = AppEnvironment.start(products, options)
        send(test, {:started, environment})
        Process.sleep(:infinity)
      end)

    assert_receive {:started, %AppEnvironment{started: [%{keeper: keeper}]}}, 15_000
    {holder, keeper}
  end

  defp find_keeper(owner) do
    Process.list()
    |> Enum.find(fn pid ->
      case Process.info(pid, :dictionary) do
        {:dictionary, dictionary} -> dictionary[:"$initial_call"] == {AppEnvironment.Keeper, :init, 1} and owner in List.wrap(dictionary[:"$ancestors"])
        nil -> false
      end
    end)
    |> case do
      nil ->
        Process.sleep(10)
        find_keeper(owner)

      keeper ->
        keeper
    end
  end

  # A host agent on the unix socket `socket` that answers one request with `answer`.
  defp serve_once(socket, answer) do
    File.rm(socket)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, ifaddr: {:local, socket}, active: false])

    acceptor =
      spawn_link(fn ->
        {:ok, connection} = :gen_tcp.accept(listener)
        {:ok, _request} = :gen_tcp.recv(connection, 0)
        :ok = :gen_tcp.send(connection, answer)
        :gen_tcp.close(connection)
        :gen_tcp.close(listener)
      end)

    :ok = :gen_tcp.controlling_process(listener, acceptor)
  end
end

defmodule SymphonyElixir.Runner.AppEnvironmentProxyTest do
  # Puts the proxy variables in the shared process environment, so it cannot run beside other tests.
  use ExUnit.Case, async: false

  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.App
  alias SymphonyElixir.Runner.AppEnvironment

  test "an app's commands keep the proxy variables, and still lose the run token and the model credential" do
    root = Path.join(System.tmp_dir!(), "app-environment-proxy-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    saved = for name <- ~w(HTTPS_PROXY https_proxy NODE_USE_ENV_PROXY TMPPREFIX SYMPHONY_RUN_TOKEN ANTHROPIC_API_KEY), do: {name, System.get_env(name)}

    on_exit(fn ->
      File.rm_rf(root)
      Enum.each(saved, fn {name, value} -> if value, do: System.put_env(name, value), else: System.delete_env(name) end)
    end)

    System.put_env("HTTPS_PROXY", "http://proxy.test:3128")
    System.put_env("NODE_USE_ENV_PROXY", "1")
    System.put_env("TMPPREFIX", "/tmp/run/zsh")
    System.put_env("https_proxy", "http://user:fake-pass@proxy.test:3128")
    System.put_env("SYMPHONY_RUN_TOKEN", "fake-run-token")
    System.put_env("ANTHROPIC_API_KEY", "fake-model-key")

    app = %Product{name: "App", kind: :frontend, platform: :web, app: %App{prepare: [%{"run" => "env > app.env", "source" => "test"}]}}
    options = [workspace: root, log_directory: Path.join(root, "evidence"), ready_timeout_ms: 2_000]

    assert {:ok, environment} = AppEnvironment.start([app], options)
    variables = root |> Path.join("app.env") |> File.read!() |> String.split("\n", trim: true) |> Map.new(&List.to_tuple(String.split(&1, "=", parts: 2)))

    assert variables["HTTPS_PROXY"] == "http://proxy.test:3128"
    assert variables["NODE_USE_ENV_PROXY"] == "1"
    assert variables["TMPPREFIX"] == "/tmp/run/zsh"
    refute Map.has_key?(variables, "https_proxy")
    refute Map.has_key?(variables, "SYMPHONY_RUN_TOKEN")
    refute Map.has_key?(variables, "ANTHROPIC_API_KEY")
    assert :ok = AppEnvironment.stop(environment)
  end

  test "a DATABASE_URL of the runner's own reaches an app's command only when a started service gives it" do
    root = Path.join(System.tmp_dir!(), "app-environment-service-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    saved = System.get_env("DATABASE_URL")

    on_exit(fn ->
      File.rm_rf(root)
      if saved, do: System.put_env("DATABASE_URL", saved), else: System.delete_env("DATABASE_URL")
    end)

    System.put_env("DATABASE_URL", "postgres://runner@elsewhere/runner")
    app = %Product{name: "App", kind: :backend, platform: :web, app: %App{prepare: [%{"run" => ~S(echo "url=$DATABASE_URL" > app.env), "source" => "test"}]}}
    options = [workspace: root, log_directory: Path.join(root, "evidence"), ready_timeout_ms: 2_000]

    assert {:ok, environment} = AppEnvironment.start([app], options)
    assert File.read!(Path.join(root, "app.env")) == "url=\n"
    assert :ok = AppEnvironment.stop(environment)

    assert {:ok, environment} = AppEnvironment.start([app], options ++ [service_env: %{"DATABASE_URL" => "postgres://postgres@postgres:5432/postgres"}])
    assert File.read!(Path.join(root, "app.env")) == "url=postgres://postgres@postgres:5432/postgres\n"
    assert :ok = AppEnvironment.stop(environment)
  end

  test "a prepare step that names what it leaves is asked of the sandbox's build store, any other runs as written" do
    root = Path.join(System.tmp_dir!(), "app-environment-build-store-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(workspace)
    bin = Path.join(root, "bin")
    File.mkdir_p!(bin)
    asked = Path.join(workspace, "asked")
    File.write!(Path.join(bin, "symphony-build"), "#!/bin/sh\nprintf '%s\\n' \"$PWD\" \"$@\" > '#{asked}'\nwhile [ \"$1\" != -- ]; do shift; done\nshift\nexec \"$@\"\n")
    File.chmod!(Path.join(bin, "symphony-build"), 0o755)
    path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> path)

    on_exit(fn ->
      System.put_env("PATH", path)
      File.rm_rf(root)
    end)

    File.mkdir_p!(Path.join(workspace, "web"))
    build = %{"run" => "pwd > ../built; mkdir -p dist", "source" => "test", "dir" => "web", "artifacts" => ["web/dist"], "env" => %{"MODE" => "test"}}
    app = %App{prepare: [%{"run" => "touch migrated", "source" => "test"}, build], start: %{"run" => "true", "source" => "test"}, ready: "true"}

    assert {:ok, _started} =
             AppEnvironment.start([%Product{name: "Web", kind: :frontend, platform: :web, app: app}], workspace: workspace, log_directory: Path.join(root, "evidence"), ready_timeout_ms: 2_000)

    assert File.exists?(Path.join(workspace, "migrated"))
    assert String.trim(File.read!(Path.join(workspace, "built"))) |> Path.basename() == "web"
    assert ["workspace", "--artifact", "web/dist", "--env", "MODE", "--", "sh", "-c" | _line] = asked |> File.read!() |> String.split("\n") |> List.update_at(0, &Path.basename/1)
  end
end
