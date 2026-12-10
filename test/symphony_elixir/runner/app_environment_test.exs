defmodule SymphonyElixir.Runner.AppEnvironmentTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.App
  alias SymphonyElixir.Runner.AppEnvironment

  setup do
    root = Path.join(System.tmp_dir!(), "app-environment-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(root) end)
    %{workspace: workspace, logs: Path.join(root, "evidence"), options: [workspace: workspace, log_directory: Path.join(root, "evidence"), ready_timeout_ms: 2_000]}
  end

  defp product(name, app, platform \\ :web), do: %Product{name: name, kind: :frontend, path: ".", platform: platform, app: app}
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
    assert {:error, "Leaky: exited with status 5 before `false` answered: key=[redacted]\n"} = AppEnvironment.start([leaky], context.options ++ [secrets: fn "KEY" -> "s3cr3t" end])
  end

  test "a failing prepare, a missing secret and a start that exits stop the start, naming why", context do
    # A prepare step builds the change's own code: its failure is the change's build failure.
    assert {:error, {:build_failed, "Broken", %{command: "echo oops; exit 3", exit_status: 3, output: "oops\n"}}} =
             AppEnvironment.start([product("Broken", %App{prepare: [step("echo oops; exit 3")]})], context.options)

    assert {:error, {:build_failed, "Leaky", %{output: "key=[redacted]\n"}}} =
             AppEnvironment.start([product("Leaky", %App{prepare: [step("echo key=$KEY; exit 1")], secrets: ["KEY"]})], context.options ++ [secrets: fn "KEY" -> "s3cr3t" end])

    assert {:error, {:missing_secrets, "Secretive", ["TOKEN"]}} =
             AppEnvironment.start([product("Secretive", %App{secrets: ["TOKEN"]})], context.options)

    assert {:error, "Quitter: start `exit 4` exited with status 4: "} = AppEnvironment.start([product("Quitter", %App{start: step("exit 4")})], context.options)

    assert {:error, "Crasher: exited with status 5 before `false` answered: dying\n"} =
             AppEnvironment.start([product("Crasher", %App{start: step("echo dying; exit 5"), foreground: true, ready: "false"})], context.options)
  end

  test "an app that never gets ready is stopped at the bound, and the products started before it are stopped too", context do
    first = product("First", %App{start: step("sleep 30"), foreground: true, stop: step("echo stopped > first-stopped")})
    never = product("Never", %App{start: step("sleep 30"), foreground: true, ready: "http://127.0.0.1:1/health"})

    assert {:error, "Never: was not ready: `http://127.0.0.1:1/health` did not answer within 600 ms"} =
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

  test "run_step runs one step with the product's variables and adds what it printed to its log", context do
    builder = product("Builder", %App{env: %{"FLAVOUR" => "release"}})

    assert {:ok, 0} = AppEnvironment.run_step(builder, step("echo built $FLAVOUR"), context.options)
    assert {:exited, 2, "failing\n"} = AppEnvironment.run_step(product("Bare", nil), step("echo failing; exit 2"), context.options)

    leaky = product("Leaky", %App{secrets: ["KEY"]})
    secrets = [secrets: fn "KEY" -> "s3cr3t" end]
    assert {:exited, 1, "key=[redacted]\n"} = AppEnvironment.run_step(leaky, step("echo key=$KEY; exit 1"), context.options ++ secrets)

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

    assert {:error, "could not run: :killed"} = Task.await(runner)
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

    saved = for name <- ~w(HTTPS_PROXY https_proxy SYMPHONY_RUN_TOKEN ANTHROPIC_API_KEY), do: {name, System.get_env(name)}

    on_exit(fn ->
      File.rm_rf(root)
      Enum.each(saved, fn {name, value} -> if value, do: System.put_env(name, value), else: System.delete_env(name) end)
    end)

    System.put_env("HTTPS_PROXY", "http://proxy.test:3128")
    System.put_env("https_proxy", "http://user:fake-pass@proxy.test:3128")
    System.put_env("SYMPHONY_RUN_TOKEN", "fake-run-token")
    System.put_env("ANTHROPIC_API_KEY", "fake-model-key")

    app = %Product{name: "App", kind: :frontend, path: ".", platform: :web, app: %App{prepare: [%{"run" => "env > app.env", "source" => "test"}]}}
    options = [workspace: root, log_directory: Path.join(root, "evidence"), ready_timeout_ms: 2_000]

    assert {:ok, environment} = AppEnvironment.start([app], options)
    variables = root |> Path.join("app.env") |> File.read!() |> String.split("\n", trim: true) |> Map.new(&List.to_tuple(String.split(&1, "=", parts: 2)))

    assert variables["HTTPS_PROXY"] == "http://proxy.test:3128"
    refute Map.has_key?(variables, "https_proxy")
    refute Map.has_key?(variables, "SYMPHONY_RUN_TOKEN")
    refute Map.has_key?(variables, "ANTHROPIC_API_KEY")
    assert :ok = AppEnvironment.stop(environment)
  end
end
