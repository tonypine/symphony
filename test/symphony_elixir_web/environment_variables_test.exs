defmodule SymphonyElixirWeb.EnvironmentVariablesTest do
  # The variables an environment's services are given, through the API: listed, set before the first deploy, handed to
  # the host's agent as files, and set again while a version is live, which starts again only the services
  # that read them.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, get: 3, post: 3, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.{ControlToken, DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{CommandStream, Compose, Deploy, Environment}
  alias SymphonyElixir.Infrastructure.{EnvironmentVariables, Host, HostManifest, Secret, Store}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault
  alias SymphonyElixir.RemoteRuns.RepoClone

  @endpoint SymphonyElixirWeb.Endpoint
  @value "a-marker-value-0123"

  setup {Req.Test, :set_req_test_to_shared}

  setup do
    config = :symphony_elixir |> Application.get_env(@endpoint, []) |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))
    Application.put_env(:symphony_elixir, @endpoint, config)
    start_supervised!({@endpoint, []})
    world = DeployWorld.start()

    api = "needs: [postgres, redis], secrets: {SETUP_SECRET: {min_length: 16}}, address_env: {PUBLIC_ORIGIN: {service: site, value: origin}}}"
    push!(world, String.replace(DeployWorld.manifest(), "needs: [postgres, redis]}", api), "The api needs a secret")
    world
  end

  defp push!(world, manifest, title) do
    commit = DeployWorld.commit!(world.upstream, manifest, title)
    :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")
    commit
  end

  defp control do
    token = with :unresolved <- :persistent_term.get(SymphonyElixirWeb.Plugs.BearerToken, :unresolved), do: ControlToken.current()
    build_conn() |> put_req_header("authorization", "Bearer " <> token) |> put_req_header("content-type", "application/json")
  end

  defp set(world, name, value, status \\ 200) do
    "/api/v1/control/infrastructure/environments/#{world.environment_id}/variables"
    |> then(&post(control(), &1, Jason.encode!(%{name: name, value: value})))
    |> json_response(status)
  end

  defp refused(world, name, value, status) do
    %{"error" => %{"message" => message}} = set(world, name, value, status)
    refute message =~ value
    message
  end

  defp page(world), do: build_conn() |> get("/api/v1/infrastructure/environments/#{world.environment_id}") |> json_response(200)
  defp set_by_person(world), do: page(world)["variables"]["set_by_person"]

  defp missing do
    %{"environments" => [environment]} = build_conn() |> get("/api/v1/infrastructure/environments") |> json_response(200)
    environment["missing_variables"]
  end

  defp agent_reads(world, path, params \\ %{}), do: build_conn() |> put_req_header("authorization", "Bearer " <> world.credential) |> get(path, params) |> json_response(200)

  # The labels of the live version's containers, by service, as its host is told.
  defp labels(manifest, deploy) do
    given = Enum.find(manifest["deploys"], &(&1["id"] == deploy.id))
    services = Jason.decode!(given["project"]["files"]["compose.yml"])["services"]
    for service <- ~w(api site), into: %{}, do: {service, services[Compose.app_service(service, deploy.id)]["labels"]}
  end

  defp newest(clone), do: "git" |> System.cmd(["-C", clone, "rev-parse", "origin/main"]) |> elem(0) |> String.trim()
  defp secret_rows, do: Store.read(fn -> Enum.filter(Store.all(Secret), &(&1.name == "shop/production/variables/SETUP_SECRET")) end)

  defp problems(world, commit) do
    {:error, {:cannot_deploy, problems}} = Infrastructure.start_deploy(world.environment_id, %{commit: commit, by: "tony"})
    problems
  end

  defp start!(world, commit) do
    {:ok, deploy} = Infrastructure.start_deploy(world.environment_id, %{commit: commit, by: "tony"})
    deploy
  end

  defp change!(entity, id, changes) do
    {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(entity, id, changes, DateTime.utc_now()), do: {:ok, row, []}) end)
  end

  test "set, then deployed, then set again while live", world do
    assert missing() == ["SETUP_SECRET"]

    assert page(world)["variables"] == %{
             "set_by_person" => [%{"name" => "SETUP_SECRET", "services" => ["api"], "min_length" => 16, "set_at" => nil, "restarts" => [], "restarting" => false}],
             "given" => [
               %{"name" => "PUBLIC_ORIGIN", "services" => ["api"], "value" => "https://shop.example.com", "secret" => false, "from" => "address"},
               %{"name" => "API_URL", "services" => ["site"], "value" => "http://api:3001", "secret" => false, "from" => "manifest"},
               %{"name" => "DATABASE_URL", "services" => ["api"], "value" => nil, "secret" => true, "from" => "postgres"},
               %{"name" => "REDIS_URL", "services" => ["api"], "value" => nil, "secret" => true, "from" => "redis"}
             ]
           }

    refused = Infrastructure.start_deploy(world.environment_id, %{commit: nil, by: "tony"})
    assert {:error, {:cannot_deploy, [%{variable: "SETUP_SECRET"}]}} = refused

    assert set(world, "SETUP_SECRET", @value) == %{"set" => "SETUP_SECRET"}
    assert missing() == []
    assert [%{"set_at" => first, "restarts" => [], "restarting" => false}] = set_by_person(world)
    label = fn names -> Store.read(fn -> EnvironmentVariables.labels(DeployWorld.environment(world), names) end) end
    assert label.(["SETUP_SECRET", "NOT_SET"]) == %{"symphony.variables_set_at" => first}
    assert label.(["NOT_SET"]) == %{}
    refute Jason.encode!(page(world)) =~ @value

    deploy = DeployWorld.start!(world)
    # A value is not changed under a deploy that hands it over.
    assert refused(world, "SETUP_SECRET", @value, 409) =~ "is being deployed"
    live = DeployWorld.finish!(world, deploy)

    manifest = agent_reads(world, "/agent/manifest")
    assert %{"value" => @value} = agent_reads(world, "/agent/secrets", %{name: "shop/production/variables/SETUP_SECRET"})
    refute Jason.encode!(manifest) =~ @value
    assert labels(manifest, live) == %{"api" => %{"symphony.variables_set_at" => first}, "site" => nil}
    applied = %{"host_manifest_id" => manifest["id"], "deploys" => [DeployWorld.said(live, "started")]}
    DeployWorld.report!(world.host, applied)
    assert [%{"restarts" => ["api"], "restarting" => false}] = set_by_person(world)

    # Set again: the host is told at once, and only the api's container is another.
    :ok = CommandStream.withdraw(world.host.id, "environments.changed")
    assert DeployWorld.listen(world.host) == []
    assert set(world, "SETUP_SECRET", @value <> "-again")
    assert_receive {CommandStream, :command, %{type: "environments.changed"}}
    assert [%{"set_at" => second, "restarting" => true}] = set_by_person(world)
    assert second > first
    changed = agent_reads(world, "/agent/manifest")
    assert changed["id"] != manifest["id"]
    assert labels(changed, live) == %{"api" => %{"symphony.variables_set_at" => second}, "site" => nil}
    assert %{"value" => @value <> "-again"} = agent_reads(world, "/agent/secrets", %{name: "shop/production/variables/SETUP_SECRET"})

    DeployWorld.report!(world.host, %{applied | "host_manifest_id" => changed["id"]} |> Map.put("status", "applying"))
    assert [%{"restarting" => true}] = set_by_person(world)
    api = "#{live.plan["app"]["project"]["name"]}/#{Compose.app_service("api", live.id)}"
    DeployWorld.report!(world.host, %{applied | "host_manifest_id" => changed["id"]} |> Map.put("services", %{api => "starting"}))
    assert [%{"restarting" => true}] = set_by_person(world)
    DeployWorld.report!(world.host, %{applied | "host_manifest_id" => changed["id"]} |> Map.put("services", %{api => "healthy"}))
    assert [%{"restarting" => false}] = set_by_person(world)

    # Another's service that is starting, or an agent that just started, is no restart of the api.
    healthy = Map.put(applied, "host_manifest_id", changed["id"])
    DeployWorld.report!(world.host, Map.merge(healthy, %{"status" => "applying", "services" => %{api => "healthy", "other/web" => "starting"}}))
    assert [%{"restarting" => false}] = set_by_person(world)
    DeployWorld.report!(world.host, Map.merge(healthy, %{"host_manifest_id" => nil, "status" => "applying", "services" => %{}}))
    assert [%{"restarting" => false}] = set_by_person(world)

    # Nor is it changed while the live version's host undoes migrations.
    change!(Deploy, live.id, %{stage: "undo_migrations", plan: Map.put(live.plan, "undo", %{"files" => []})})
    assert refused(world, "SETUP_SECRET", @value, 409) == "The migrations of production are being undone."
    change!(Deploy, live.id, %{stage: live.stage, plan: live.plan})

    # A host nobody hears from says nothing of a restart.
    assert set(world, "SETUP_SECRET", @value)
    assert [%{"restarting" => true}] = set_by_person(world)
    change!(Host, world.host.id, %{last_reported_at: DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()})
    assert [%{"restarting" => false}] = set_by_person(world)
  end

  test "a version live since before variables is told nothing new, and its host's manifest stays the one it has", world do
    push!(world, DeployWorld.manifest(), "Without a secret")
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    change!(Deploy, live.id, %{plan: Map.delete(live.plan, "variables")})
    before = agent_reads(world, "/agent/manifest")
    push!(world, String.replace(DeployWorld.manifest(), "needs: [postgres, redis]}", "needs: [postgres, redis], secrets: {SETUP_SECRET: {}}}"), "With one")
    assert set(world, "SETUP_SECRET", "x")
    assert agent_reads(world, "/agent/manifest") == before
    assert [%{"restarts" => [], "restarting" => false, "min_length" => 1}] = set_by_person(world)
    assert Store.read(fn -> length(Store.where(HostManifest, :host_id, world.host.id)) end) > 0
  end

  test "a secret only the live version reads is still set, and one only an older version reads is not", world do
    with_secret = world.root |> Path.join("clone") |> newest()
    push!(world, DeployWorld.manifest(), "No secret any more")
    assert set_by_person(world) == []

    # Nobody set it, and nobody can: the version that needs it is behind.
    assert [%{message: "SETUP_SECRET is not set. The newest version no longer reads it: deploy that one.", fix: nil}] = problems(world, with_secret)
    {:ok, _secret} = Infrastructure.put_secret("application_secret", "shop/production/variables/SETUP_SECRET", @value)
    live = DeployWorld.finish!(world, start!(world, with_secret))

    assert [%{"name" => "SETUP_SECRET", "services" => ["api"], "min_length" => 1, "restarts" => ["api"]}] = set_by_person(world)
    before = labels(agent_reads(world, "/agent/manifest"), live)
    assert set(world, "SETUP_SECRET", "another")
    assert labels(agent_reads(world, "/agent/manifest"), live) != before
  end

  test "a value shorter than a version asks for, or that can't be read, keeps it from being deployed", world do
    assert set(world, "SETUP_SECRET", @value)
    longer = String.replace(DeployWorld.manifest(), "needs: [postgres, redis]}", "needs: [postgres, redis], secrets: {SETUP_SECRET: {min_length: 64}}}")
    newest = push!(world, longer, "A longer secret")
    assert [%{message: "SETUP_SECRET needs 64 characters or more.", fix: "variables", variable: "SETUP_SECRET"}] = problems(world, newest)

    [%{id: secret_id}] = secret_rows()
    :ok = Vault.delete(secret_id)
    assert [%{message: "The value of SETUP_SECRET can't be read: set it again.", fix: "variables"}] = problems(world, newest)
  end

  test "values set at once make one secret, and one refused as it is written changes nothing", world do
    1..4 |> Enum.map(fn _n -> Task.async(fn -> Infrastructure.set_environment_variable(world.environment_id, "SETUP_SECRET", @value) end) end) |> Enum.each(&assert(Task.await(&1) == :ok))
    assert [%{id: secret_id, name: name}] = secret_rows()

    assert Infrastructure.put_application_secret(name, "too late", fn -> {:error, :going} end) == {:error, :going}
    assert Vault.fetch(secret_id) == {:ok, @value}
    assert {:error, {:invalid_secret_name, "none"}} = Infrastructure.put_application_secret("none", "x", fn -> :ok end)
  end

  test "a value that does not fit, a name the manifest has not, and an environment that is not there or is going are refused", world do
    assert refused(world, "SETUP_SECRET", "short-value", 422) == "SETUP_SECRET needs 16 characters or more."
    assert refused(world, "OTHER_KEY", @value, 422) == "shop's .symphony/manifest.yml names no secret OTHER_KEY."
    assert refused(world, "SETUP_SECRET", String.duplicate("y", 32_769), 422) == "SETUP_SECRET is longer than a secret can be."
    assert refused(world, "SETUP_SECRET", @value <> "\0", 422) == "SETUP_SECRET has characters a secret can't have."
    assert %{"error" => %{"code" => "missing_field"}} = set(world, "SETUP_SECRET", "", 422)
    assert %{"error" => %{"code" => "not_found"}} = set(%{environment_id: "env_none"}, "SETUP_SECRET", @value, 404)
    assert set_by_person(world) |> hd() |> Map.fetch!("set_at") == nil

    change!(Environment, world.environment_id, %{removal: %{"state" => "running", "steps" => []}})
    assert refused(world, "SETUP_SECRET", @value, 409) == "production is being removed."
    change!(Environment, world.environment_id, %{removal: nil})

    push!(world, nil, "No manifest")
    assert refused(world, "SETUP_SECRET", @value, 422) == "shop has no .symphony/manifest.yml."
    assert missing() == nil
    assert page(world)["variables"] == %{"set_by_person" => [], "given" => []}
    assert EnvironmentVariables.missing(DeployWorld.environment(world), []) == []
  end

  test "what file storage gives is shown: where it is as it is, its keys as secrets", world do
    DeployWorld.commit!(world.upstream, DeployWorld.file_storage_manifest(), "With files")
    :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")

    assert for(%{"from" => "file-storage"} = given <- page(world)["variables"]["given"], do: {given["name"], given["value"], given["secret"], given["services"]}) == [
             {"FILE_STORAGE_ACCESS_KEY_ID", nil, true, ["api"]},
             {"FILE_STORAGE_BUCKET", "files", false, ["api"]},
             {"FILE_STORAGE_ENDPOINT", "http://file-storage:7070", false, ["api"]},
             {"FILE_STORAGE_REGION", "us-east-1", false, ["api"]},
             {"FILE_STORAGE_SECRET_ACCESS_KEY", nil, true, ["api"]}
           ]
  end

  test "a web app with no address yet gives a variable with no value", world do
    DeployWorld.save_unchecked!(world, %{services: ["site", "api"], addresses: %{}})
    assert %{"value" => nil, "secret" => false, "from" => "address"} = hd(page(world)["variables"]["given"])
  end
end
