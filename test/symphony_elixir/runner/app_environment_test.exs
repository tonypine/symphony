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
    on_exit(fn -> System.delete_env("APP_ENVIRONMENT_TEST_LEAK") end)

    server = product("Server", %App{prepare: [step("echo prepared > order")], start: step("echo server >> order"), env: %{"MODE" => "fixture"}})

    app =
      product("App", %App{
        prepare: [step("env > ../app.env", %{"dir" => "sub", "env" => %{"STEP" => "one"}})],
        start: step("echo started; sleep 30"),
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
    refute Map.has_key?(variables, "MODE")

    assert [%{product: "Server", state: :running}, %{product: "App", state: :running}] = AppEnvironment.health(environment)
    assert {"App", "started"} in AppEnvironment.log_lines(environment, 10)

    assert :ok = AppEnvironment.stop(environment)
  end

  test "a desktop app gets nothing in the sandbox: no command runs and nothing is written", context do
    desktop = product("Symphony.app", %App{prepare: [step("touch prepared")], start: step("touch started"), env: %{"A" => "b"}}, :macos)

    assert {:ok, environment} = AppEnvironment.start([desktop], context.options)
    assert AppEnvironment.health(environment) == []
    assert File.ls!(context.workspace) == []
    refute File.exists?(context.logs)
    assert AppEnvironment.desktop_app?(desktop)
  end

  test "a failing prepare, a missing secret and a start that exits stop the start, naming why", context do
    assert {:error, "Broken: prepare `echo oops; exit 3` exited with status 3: oops\n"} =
             AppEnvironment.start([product("Broken", %App{prepare: [step("echo oops; exit 3")]})], context.options)

    assert {:error, "Secretive: the run holds no value for the secrets TOKEN"} =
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

  test "a command past its bound is stopped", context do
    assert {:error, "Slow: prepare `sleep 5` did not end within 100 ms: "} =
             AppEnvironment.start([product("Slow", %App{prepare: [step("sleep 5")]})], Keyword.put(context.options, :command_timeout_ms, 100))
  end

  test "run_step runs one step with the product's variables and adds what it printed to its log", context do
    builder = product("Builder", %App{env: %{"FLAVOUR" => "release"}})

    assert {:ok, 0} = AppEnvironment.run_step(builder, step("echo built $FLAVOUR"), context.options)
    assert {:ok, 2} = AppEnvironment.run_step(product("Bare", nil), step("exit 2"), context.options)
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
