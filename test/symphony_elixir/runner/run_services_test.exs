defmodule SymphonyElixir.Runner.RunServicesTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.{AgentEnv, RepoManifest}
  alias SymphonyElixir.RepoManifest.Product
  alias SymphonyElixir.RepoManifest.Product.App
  alias SymphonyElixir.Runner.{ReportBuffer, RunServices, Runtimes}

  # The host agent's services, as the tool asks for them: each call told to the test, refused as the test says.
  defmodule FakeHost do
    def add(socket, services, run_id, timeout_ms \\ nil) do
      send(self(), {:added, socket, services, run_id})
      if timeout_ms, do: send(self(), {:within, timeout_ms})
      Process.get(:refusal, :ok)
    end
  end

  setup do
    root = Path.join(System.tmp_dir!(), "run-services-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    test = self()
    services = [%{"name" => "postgres", "version" => "16"}, %{"name" => "redis", "version" => "7"}]
    manifest = %RepoManifest{version: 6, products: [], raw: %{"services" => services}}
    home = Path.join(root, "home")
    options = [home: home, manifest: manifest, app_services: FakeHost, set_env: &send(test, {:set_env, &1})]
    %{root: root, home: home, options: options}
  end

  defp decode(answer), do: Jason.decode!(answer["output"])

  test "the two tools are named, and only start_service requires a service" do
    assert RunServices.tool_names() == ["services", "start_service"]
    assert [read, start] = RunServices.tool_specs()
    assert {read["name"], read["inputSchema"]["required"]} == {"services", nil}
    assert {start["name"], start["inputSchema"]["required"]} == {"start_service", ["service"]}
  end

  test "services reads the catalogue and what runs, all of it or one, and start_service answers the same of the one it started", %{options: options, home: home, root: root} do
    buffer = :"run_services_buffer_#{System.unique_integer([:positive])}"
    start_supervised!({ReportBuffer, directory: Path.join(root, "buffer"), name: buffer})
    options = Keyword.merge(options, report_buffer: buffer, on_asked: fn -> send(self(), :asked) end)

    postgres = %{
      "service" => "postgres",
      "image" => "postgres:16",
      "declared" => true,
      "running" => false,
      "host" => "postgres",
      "port" => 5432,
      "env" => %{"DATABASE_URL" => "postgres://postgres@postgres:5432/postgres"},
      "tests_env" => %{"DATABASE_URL" => "postgres://postgres@postgres:5432/tests"}
    }

    redis = %{
      "service" => "redis",
      "image" => "redis:7",
      "declared" => true,
      "running" => false,
      "host" => "redis",
      "port" => 6379,
      "env" => %{"REDIS_URL" => "redis://redis:6379"},
      "tests_env" => %{"REDIS_URL" => "redis://redis:6379/1"}
    }

    assert %{"success" => true} = answer = RunServices.call("services", nil, "run-1", nil, options)
    assert decode(answer) == %{"services" => [postgres, redis]}
    assert decode(RunServices.call("services", nil, "run-1", %{"service" => "redis"}, options)) == redis
    # One the manifest does not declare reads as it would start.
    nats = decode(RunServices.call("services", nil, "run-1", %{"service" => "nats"}, options))
    assert %{"service" => "nats", "image" => "nats:latest", "declared" => false, "running" => false, "port" => 4222} = nats
    # The tests have no place of their own on it.
    refute Map.has_key?(nats, "tests_env")

    # A declared service starts as the manifest declares it, and answers what services answers of it.
    started = decode(RunServices.call("start_service", "/agent.sock", "run-1", %{"service" => "redis"}, options))
    assert started == %{redis | "running" => true}
    assert_received :asked
    assert_received {:added, "/agent.sock", [%{name: "redis", image: "redis:7", env: %{}, port: 6379}], "run-1"}
    assert_received {:set_env, %{"REDIS_URL" => "redis://redis:6379"}}
    assert File.read!(Runtimes.env_file(home)) =~ "REDIS_URL='redis://redis:6379'"
    assert decode(RunServices.call("services", nil, "run-1", %{"service" => "redis"}, options)) == started

    # One the manifest does not declare starts too, and the answer says to declare it.
    mailpit = decode(RunServices.call("start_service", "/agent.sock", "run-1", %{"service" => "axllent/mailpit", "version" => "v1"}, options))

    assert %{
             "service" => "mailpit",
             "image" => "axllent/mailpit:v1",
             "declared" => false,
             "running" => true,
             "port" => nil,
             "env" => %{},
             "next" => "When the repository will keep needing this service, declare it" <> _rest
           } = mailpit

    assert decode(RunServices.call("services", nil, "run-1", %{}, options)) == %{"services" => [postgres, started, Map.delete(mailpit, "next")]}

    # Asked again, a running service answers the same, and is recorded once more only by the ledger's own rule.
    assert decode(RunServices.call("start_service", "/agent.sock", "run-1", %{"service" => "redis"}, options)) == started
    assert [%{service: %{name: "redis", port: 6379}, by: "agent"}, %{service: kept, by: "agent"}] = RunServices.running(home)
    assert kept.name == "mailpit"
    refute Map.has_key?(kept, :port)

    assert [{"redis", "redis:7", "agent"}, {"mailpit", "axllent/mailpit:v1", "agent"}, {"redis", "redis:7", "agent"}] =
             for(%{"type" => "service.started", "payload" => p} <- ReportBuffer.journal(buffer), do: {p["service"], p["image"], p["by"]})
  end

  test "a service the change declares in the workspace's manifest is read and starts as it is declared", %{options: options, root: root} do
    manifest = fn services -> "version: 7\nstatus: empty\nservices:\n" <> services end
    entry = fn name, version -> "  - {name: #{name}, version: \"#{version}\", required_by: [{stage: tests}], source: compose.yml}\n" end
    {:ok, started} = RepoManifest.parse(manifest.(entry.("redis", "7")))
    workspace = Path.join(root, "workspace")
    options = Keyword.merge(options, manifest: started, workspace: workspace)
    image = fn -> decode(RunServices.call("services", nil, "run-1", %{"service" => "nats"}, options)) |> Map.take(["image", "declared"]) end

    # With no manifest there, the run's own is the catalogue.
    assert image.() == %{"image" => "nats:latest", "declared" => false}
    File.mkdir_p!(Path.join(workspace, ".symphony"))
    File.write!(Path.join(workspace, ".symphony/manifest.yml"), manifest.(entry.("redis", "7") <> entry.("nats", "2.10")))
    assert image.() == %{"image" => "nats:2.10", "declared" => true}
    assert %{"success" => true} = RunServices.call("start_service", "/agent.sock", "run-1", %{"service" => "nats"}, options)
    assert_received {:added, "/agent.sock", [%{name: "nats", image: "nats:2.10"}], "run-1"}
    assert [%{service: %{name: "nats"}, by: "agent"}] = RunServices.listed(options)
  end

  test "the services started for a run before its walk become its list, in place of an earlier run's", %{options: options, home: home} do
    assert RunServices.running(home) == []
    postgres = %{name: "postgres", image: "postgres:16", env: %{"POSTGRES_HOST_AUTH_METHOD" => "trust"}, port: 5432}

    assert RunServices.provisioned([%{service: postgres, by: "manifest"}], options) == :ok
    assert RunServices.running(home) == [%{service: postgres, by: "manifest"}]
    assert_received {:set_env, %{"DATABASE_URL" => "postgres://postgres@postgres:5432/postgres"}}
    assert %{"declared" => true, "running" => true} = decode(RunServices.call("services", nil, "run-1", %{"service" => "postgres"}, options))

    # The next run has none: its list and its shell's variables are empty, and nothing is written twice.
    assert RunServices.provisioned([], options) == :ok
    assert RunServices.running(home) == []
    assert File.read!(Runtimes.env_file(home)) == Runtimes.env_script(%{}, %{})
    list = Path.join(home, ".config/symphony/services.json")
    File.rm!(list)
    assert RunServices.provisioned([], options) == :ok
    refute File.exists?(list)

    File.write!(list, "not a list")
    assert RunServices.running(home) == []
  end

  test "file-storage runs on the image Symphony pins and gives the agent the variables of a deploy", %{options: options, home: home} do
    answer = decode(RunServices.call("start_service", "/agent.sock", "run-1", %{"service" => "file-storage"}, options))
    assert %{"service" => "file-storage", "image" => "versity/versitygw:v1.12.0@sha256:" <> _digest, "port" => 7070, "running" => true, "env" => env} = answer
    names = ~w(FILE_STORAGE_ACCESS_KEY_ID_FILE FILE_STORAGE_BUCKET FILE_STORAGE_ENDPOINT FILE_STORAGE_REGION FILE_STORAGE_SECRET_ACCESS_KEY_FILE)
    assert env |> Map.keys() |> Enum.sort() == names
    # The same ones reach the agent's shell, and the server is reached straight.
    assert %{"NO_PROXY" => hosts} = variables = Runtimes.variables(home)
    assert Map.take(variables, names) == env
    assert "file-storage" in String.split(hosts, ",")
  end

  test "the services a spec attaches to its run are read as the host agent takes them" do
    spec = %{
      "services" => [
        %{"name" => "redis", "image" => "redis:7", "env" => %{}, "port" => 6379},
        %{"name" => "queue", "image" => "acme/queue:1", "env" => "none"},
        %{"name" => "nameless"},
        "junk"
      ]
    }

    redis = %{name: "redis", image: "redis:7", env: %{}, port: 6379}
    assert RunServices.attached(spec) == [redis, %{name: "queue", image: "acme/queue:1", env: %{}}]
    assert RunServices.attached(%{}) == []
  end

  describe "start_for_tests/6" do
    setup %{options: options, root: root} do
      buffer = :"run_services_buffer_#{System.unique_integer([:positive])}"
      start_supervised!({ReportBuffer, directory: Path.join(root, "buffer"), name: buffer})
      services = for {name, version} <- [{"postgres", "16"}, {"redis", "7"}], do: %{"name" => name, "version" => version, "required_by" => [%{"stage" => "tests"}]}
      manifest = %RepoManifest{version: 7, products: [], raw: %{"services" => services}}
      %{options: Keyword.merge(options, manifest: manifest, report_buffer: buffer, on_asked: fn -> send(self(), :asked) end), buffer: buffer, manifest: manifest}
    end

    test "starts what the runner needs once, for the run, and answers the tests' variables each time", %{options: options, buffer: buffer} do
      url = "postgres://postgres@postgres:5432/tests"
      assert RunServices.start_for_tests("/agent.sock", "run-1", %{"services" => ["postgres"]}, ["a_test.exs"], 5_000, options) == {:ok, %{"DATABASE_URL" => url}}
      assert_received :asked
      assert_received {:added, "/agent.sock", [%{name: "postgres", image: "postgres:16"}], "run-1"}
      assert_received {:within, timeout_ms} when timeout_ms in 1..5_000
      # The agent's own commands read the app's.
      assert_received {:set_env, %{"DATABASE_URL" => "postgres://postgres@postgres:5432/postgres"}}

      # A runner that names none needs both: only the other one is started.
      both = %{"DATABASE_URL" => url, "REDIS_URL" => "redis://redis:6379/1"}
      assert {:ok, ^both} = RunServices.start_for_tests("/agent.sock", "run-1", %{}, [], 5_000, options)
      assert_received {:added, "/agent.sock", [%{name: "redis"}], "run-1"}
      refute_received {:added, _socket, _services, _run_id}
      recorded = for %{"type" => "service.started", "payload" => payload} <- ReportBuffer.journal(buffer), do: {payload["service"], payload["by"]}
      assert recorded == [{"postgres", "manifest"}, {"redis", "manifest"}]

      # One that needs none is not left with the app's variables, which its command has from the runner.
      assert RunServices.start_for_tests("/agent.sock", "run-1", %{"services" => []}, [], 5_000, options) == {:ok, both}
      refute_received {:added, _socket, _services, _run_id}
    end

    test "tests on a server the run's app filled first read their own database, and the app still reads its own", %{options: options, manifest: manifest} do
      api = %Product{name: "api", kind: :backend, platform: :web, app: %App{services: ["postgres"]}}
      manifest = %{manifest | products: [api]}
      app = %{"DATABASE_URL" => "postgres://postgres@postgres:5432/postgres"}

      assert RunServices.start_for_app("/agent.sock", "run-1", manifest, "api", options) == {:ok, app}
      assert_received {:added, _socket, [%{name: "postgres", env: %{"POSTGRES_DB" => "tests"}}], _run_id}

      assert RunServices.start_for_tests("/agent.sock", "run-1", %{"services" => ["postgres"]}, [], 5_000, options) ==
               {:ok, %{"DATABASE_URL" => "postgres://postgres@postgres:5432/tests"}}

      refute_received {:added, _socket, _services, _run_id}
      assert RunServices.start_for_app("/agent.sock", "run-1", manifest, "api", options) == {:ok, app}
    end

    test "starts the ones the workspace's manifest adds to the runner too, though the run began with another manifest", %{options: options, root: root} do
      manifest = fn services ->
        """
        version: 7
        status: empty
        toolchain:
          host: linux
          tests:
            - {name: api, test_files: ["a/*.ts"], run: vitest run, tool: vitest, services: [#{services}], source: package.json}
        services:
          - {name: postgres, version: "16", required_by: [{stage: tests}], source: compose.yml}
          - {name: redis, version: "7", required_by: [{stage: tests}], source: compose.yml}
        """
      end

      {:ok, started_with} = RepoManifest.parse(manifest.("postgres"))
      File.mkdir_p!(Path.join(root, ".symphony"))
      File.write!(Path.join(root, ".symphony/manifest.yml"), manifest.("postgres, redis"))
      [runner] = started_with.raw["toolchain"]["tests"]
      options = Keyword.merge(options, manifest: started_with, workspace: root)

      assert {:ok, %{"DATABASE_URL" => _postgres, "REDIS_URL" => _redis}} = RunServices.start_for_tests("/agent.sock", "run-1", runner, ["a/a.ts"], 5_000, options)
    end

    test "names the service that did not start with its own error, and starts none after it", %{options: options, home: home} do
      Process.put(:refusal, {:error, {:refused, 503, "postgres exited:\n  no space left"}})
      assert {:error, reason} = RunServices.start_for_tests("/agent.sock", "run-1", %{}, [], 5_000, options)
      assert reason == "the service postgres, which these tests need, did not start, so none of them ran: postgres exited: no space left"
      assert_received {:added, _socket, [%{name: "postgres"}], _run_id}
      refute_received {:added, _socket, _services, _run_id}
      assert RunServices.running(home) == []
    end
  end

  describe "start_for_app/5" do
    setup %{options: options, root: root} do
      buffer = :"run_services_buffer_#{System.unique_integer([:positive])}"
      start_supervised!({ReportBuffer, directory: Path.join(root, "buffer"), name: buffer})
      api = %Product{name: "api", kind: :backend, platform: :web, app: %App{services: ["postgres", "redis"]}}
      site = %Product{name: "site", kind: :frontend, platform: :web, app: %App{needs: ["api"]}}
      docs = %Product{name: "docs", kind: :frontend, platform: :web, app: %App{}}
      manifest = %{options[:manifest] | products: [site, api, docs]}
      %{options: Keyword.merge(options, report_buffer: buffer, on_asked: fn -> send(self(), :asked) end), buffer: buffer, manifest: manifest}
    end

    test "starts what the app and the ones it connects to need and lacks, and answers the variables of all the run has",
         %{options: options, buffer: buffer, manifest: manifest} do
      database = %{"DATABASE_URL" => "postgres://postgres@postgres:5432/postgres"}
      both = Map.put(database, "REDIS_URL", "redis://redis:6379")

      # An app that needs none starts none.
      assert RunServices.start_for_app("/agent.sock", "run-1", manifest, "docs", options) == {:ok, %{}}
      refute_received :asked

      # One the agent started is left as it is.
      assert %{"success" => true} = RunServices.call("start_service", "/agent.sock", "run-1", %{"service" => "postgres"}, options)
      assert_received {:added, _socket, [%{name: "postgres"}], _run_id}
      assert RunServices.start_for_app("/agent.sock", "run-1", manifest, "site", options) == {:ok, both}
      assert_received {:added, "/agent.sock", [%{name: "redis", image: "redis:7"}], "run-1"}
      assert_received {:set_env, %{"DATABASE_URL" => _postgres, "REDIS_URL" => _redis}}

      assert RunServices.start_for_app("/agent.sock", "run-1", manifest, "site", options) == {:ok, both}
      assert RunServices.start_for_app("/agent.sock", "run-1", manifest, "docs", options) == {:ok, both}
      refute_received {:added, _socket, _services, _run_id}
      recorded = for %{"type" => "service.started", "payload" => payload} <- ReportBuffer.journal(buffer), do: {payload["service"], payload["by"]}
      assert recorded == [{"postgres", "agent"}, {"redis", "manifest"}]
    end

    test "names the service that did not start, the app and why", %{options: options, manifest: manifest} do
      Process.put(:refusal, {:error, {:refused, 502, "app service postgres (postgres:16) was not ready\nwithin 3m0s"}})

      assert RunServices.start_for_app("/agent.sock", "run-1", manifest, "site", options) ==
               {:error, "the service postgres, which the app of site needs, did not start, so site was not started: app service postgres (postgres:16) was not ready within 3m0s"}
    end
  end

  test "a service that cannot start says why, each cause with its own code", %{options: options} do
    code = fn arguments -> RunServices.call("start_service", nil, "run-1", arguments, options) |> then(&{&1["success"], decode(&1)["error"]["code"], decode(&1)["error"]["detail"]}) end

    assert {false, "invalid_service", "\"\" names no service" <> _rest} = code.(nil)
    assert {false, "invalid_service", "sqlite is a file" <> _rest} = code.(%{"service" => "sqlite"})
    refute_received {:added, _socket, _services, _run}
    assert %{"success" => false} = RunServices.call("services", nil, "run-1", %{"service" => "sqlite"}, options)

    Process.put(:refusal, {:error, {:refused, 501, "app.services need a Linux host"}})
    assert {false, "no_container_runtime", detail} = code.(%{"service" => "redis"})
    assert detail =~ "This run's host starts no service containers: app.services need a Linux host. Services run on Linux hosts"
    Process.put(:refusal, {:error, {:refused, 422, "pull access denied for nosuch"}})
    assert {false, "image_unavailable", detail} = code.(%{"service" => "nosuch"})
    assert detail =~ "The host could not get the image: pull access denied for nosuch."
    Process.put(:refusal, {:error, {:refused, 400, "\"x\" is not a port"}})
    assert {false, "invalid_service", "\"x\" is not a port"} = code.(%{"service" => "redis"})
    Process.put(:refusal, {:error, {:refused, 502, "app service redis (redis:7) was not ready within 3m0s"}})
    assert {false, "service_not_started", "app service redis (redis:7) was not ready within 3m0s"} = code.(%{"service" => "redis"})
    Process.put(:refusal, {:error, {:not_ready, "app service file-storage started, but its bucket files could not be created (403): AccessDenied"}})
    assert {false, "service_not_started", "app service file-storage started, but its bucket files" <> _rest} = code.(%{"service" => "file-storage"})
    Process.put(:refusal, {:error, {:unreachable, "this sandbox has no host agent socket"}})
    assert {false, "host_agent_unreachable", "The host agent could not be asked: this sandbox has no host agent socket"} = code.(%{"service" => "redis"})

    assert RunServices.running(options[:home]) == []
    refute_received {:set_env, _variables}
  end

  test "a running service's name is reached straight, not by the sandbox's proxy, beside what already was", %{options: options, home: home} do
    saved = System.get_env("NO_PROXY")
    on_exit(fn -> if saved, do: System.put_env("NO_PROXY", saved), else: System.delete_env("NO_PROXY") end)
    System.put_env("NO_PROXY", "localhost,[::1]")

    for name <- ["minio", "mailpit"], do: assert(%{"success" => true} = RunServices.call("start_service", nil, "run-1", %{"service" => name}, options))
    hosts = "localhost,[::1],minio,mailpit"
    assert_received {:set_env, %{"NO_PROXY" => ^hosts, "no_proxy" => ^hosts}}
    assert Runtimes.variables(home)["NO_PROXY"] == hosts
    # What a client reads to find a service is no list of hosts.
    assert RunServices.variables(RunServices.listed(options)) == %{}
  end

  test "the variables are set in the runner's own environment, which its commands inherit, and a list that cannot be kept is logged", %{options: options, root: root} do
    on_exit(fn ->
      for name <- ~w(NATS_URL NO_PROXY no_proxy), do: System.delete_env(name)
      :persistent_term.erase(AgentEnv)
    end)

    File.write!(Path.join(root, "blocked"), "")
    options = options |> Keyword.delete(:set_env) |> Keyword.put(:home, Path.join(root, "blocked"))

    log = capture_log(fn -> assert %{"success" => true} = RunServices.call("start_service", nil, "run-1", %{"service" => "nats"}, options) end)
    assert log =~ "could not keep its run's services"
    assert System.get_env("NATS_URL") == "nats://nats:4222"
    assert {~c"NATS_URL", ~c"nats://nats:4222"} in AgentEnv.build()
  end
end
