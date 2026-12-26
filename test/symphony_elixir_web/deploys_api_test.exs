defmodule SymphonyElixirWeb.DeploysApiTest do
  # A deploy and an adoption over HTTP, as the Mac app or a person's command asks for them
  # (SymphonyElixirWeb.InfrastructureController) and as the Go agent carries them out
  # (SymphonyElixirWeb.AgentChannelController). `deploy_manifest.json` is what the agent's own tests decode.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 3, post: 3, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.{ControlToken, DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{CommandStream, Deploy, Host, Store}
  alias SymphonyElixir.RemoteRuns.RepoClone

  @endpoint SymphonyElixirWeb.Endpoint
  @contract Path.expand("../support/fixtures/host_agent/deploy_manifest.json", __DIR__)

  setup {Req.Test, :set_req_test_to_shared}

  setup do
    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
    world = DeployWorld.start()
    Map.put(world, :path, "/api/v1/control/infrastructure/environments/#{world.environment_id}")
  end

  defp control_token do
    case :persistent_term.get(SymphonyElixirWeb.Plugs.BearerToken, :unresolved) do
      :unresolved -> ControlToken.current()
      token -> token
    end
  end

  defp request(token), do: build_conn() |> put_req_header("authorization", "Bearer " <> token) |> put_req_header("content-type", "application/json")
  defp asked(path, params \\ %{}), do: control_token() |> request() |> get(path, params)
  defp told(path, body), do: control_token() |> request() |> post(path, Jason.encode!(body))
  defp agent_get(world, path, params \\ %{}), do: world.credential |> request() |> get(path, params)
  defp agent_post(world, path, body), do: world.credential |> request() |> post(path, Jason.encode!(body))

  defp environment! do
    %{"environments" => [environment]} = build_conn() |> get("/api/v1/infrastructure/environments", %{}) |> json_response(200)
    environment
  end

  test "a plan, a deploy and its progress are read and started with the control token only", world do
    assert build_conn() |> get(world.path <> "/plan", %{}) |> json_response(401)
    assert build_conn() |> put_req_header("content-type", "application/json") |> post(world.path <> "/deploy", "{}") |> json_response(401)
    assert %{"live" => nil, "deploy" => nil, "health" => %{}} = environment!()

    %{"plan" => plan} = asked(world.path <> "/plan") |> json_response(200)
    assert %{"address" => "shop.example.com", "title" => "First version", "migration" => "bin/migrate up", "changes" => [_ | _]} = plan
    refute Map.has_key?(plan, "app")

    assert %{"error" => %{"message" => "There is no commit nope.", "problems" => [%{"message" => "There is no commit nope.", "fix" => nil}]}} =
             asked(world.path <> "/plan", %{commit: "nope"}) |> json_response(422)

    assert %{"error" => %{"code" => "invalid_field"}} = told(world.path <> "/deploy", %{commit: 7}) |> json_response(422)

    %{"deploy" => deploy} = told(world.path <> "/deploy", %{commit: plan["commit"], by: "tony"}) |> json_response(200)
    assert %{"state" => "running", "started_by" => "tony", "address" => "shop.example.com", "steps" => [%{"title" => "Make the host reachable", "state" => "current"} | _rest]} = deploy
    assert environment!()["deploy"]["id"] == deploy["id"]

    DeployWorld.commit!(world.upstream, "Other")
    assert %{"error" => %{"code" => "deploy_running"}} = told(world.path <> "/deploy", %{}) |> json_response(409)

    DeployWorld.finish!(world, DeployWorld.deploy(deploy["id"]))
    assert %{"live" => %{"id" => id, "state" => "live", "commit" => commit}, "status" => "live"} = environment!()
    assert {id, commit} == {deploy["id"], plan["commit"]}
  end

  # `test/fixtures/api/infrastructure_deploy_plan.json` is what the Mac app's own tests decode.
  test "a plan is what the Mac app reads: the live version, the commits in between without the new one's, the new migrations", world do
    manifest = String.replace(DeployWorld.manifest(), "command: [bin/migrate, up]", ~s(command: [bin/migrate, up], files: "db/*.sql"))
    first = DeployWorld.commit!(world.upstream, manifest, "Orders can be exported")
    DeployWorld.finish!(world, DeployWorld.start!(world))
    for title <- ["Show the number of an order", "Sort orders by date"], do: DeployWorld.commit!(world.upstream, manifest, title)
    File.mkdir_p!(Path.join(world.upstream, "db"))
    File.write!(Path.join(world.upstream, "db/0002_reviews.sql"), "")
    second = DeployWorld.commit!(world.upstream, manifest, "Buyers can leave a review")
    %{"plan" => plan} = asked(world.path <> "/plan") |> json_response(200)

    named =
      for {commit, name} <- [{first, "1"}, {second, "2"}], image <- ["shop-api", "shop-site"], reduce: Jason.encode!(plan) do
        json ->
          "sha256:" <> digest = image |> DeployWorld.digest(commit) |> String.split("@") |> List.last()
          made = String.duplicate(name <> if(image == "shop-api", do: "a", else: "b"), 32)
          json |> String.replace(digest, made) |> String.replace(String.slice(digest, 0, 12), String.slice(made, 0, 12)) |> String.replace(commit, String.duplicate(name, 40))
      end

    ids = [{plan["live"]["id"], "dep_live"}, {plan["revision_id"], "enr_plan"}, {plan["host_id"], "hst_pc"}]
    named = Enum.reduce(ids, named, fn {id, name}, json -> String.replace(json, id, name) end)
    others = for %{"commit" => commit} <- plan["commits"], commit not in [first, second], do: commit
    named = String.replace(named, others, String.duplicate("c", 40))
    named = String.replace(named, ~r/"committed_at":"[^"]+"/, ~s("committed_at":"2026-12-16T10:00:00Z"))
    if path = System.get_env("WRITE_PLAN"), do: File.write!(path, Jason.encode!(Jason.decode!(named), pretty: true) <> "\n")
    assert Jason.decode!(named) == "../fixtures/api/infrastructure_deploy_plan.json" |> Path.expand(__DIR__) |> File.read!() |> Jason.decode!()
  end

  test "a deploy asked with another revision or live deploy than there is starts nothing: the plan is to be read again", world do
    path = world.path <> "/deploy"
    %{"plan" => %{"commit" => commit, "revision_id" => revision_id, "live" => nil}} = asked(world.path <> "/plan") |> json_response(200)
    planned = %{commit: commit, revision_id: revision_id, live_id: nil}
    assert %{"error" => %{"code" => "invalid_field"}} = told(path, %{planned | revision_id: 7}) |> json_response(422)
    DeployWorld.save!(world, %{services: %{"site" => %{"memory_mb" => 1024}}})

    assert %{"error" => %{"code" => "plan_outdated", "message" => "production's settings or its live version changed since this plan was read: read the plan again."}} =
             told(path, planned) |> json_response(409)

    assert environment!()["deploy"] == nil
    %{"plan" => %{"revision_id" => saved}} = asked(world.path <> "/plan") |> json_response(200)
    %{"deploy" => %{"id" => id}} = told(path, %{planned | revision_id: saved}) |> json_response(200)
    # The same press again is the same deploy; once it is live, the plan it was pressed on is an old one.
    assert %{"deploy" => %{"id" => ^id}} = told(path, %{planned | revision_id: saved}) |> json_response(200)
    DeployWorld.finish!(world, DeployWorld.deploy(id))
    assert %{"error" => %{"code" => "plan_outdated"}} = told(path, %{planned | revision_id: saved}) |> json_response(409)
    # A caller that says only the commit is asked nothing more; what changes while it is planned is still refused.
    save = fn -> DeployWorld.save!(world, %{rollout: %{"health_path" => "/well"}}) end
    DeployWorld.change(world, &Map.put(&1, :before, {"/zones", save}))
    assert %{"error" => %{"code" => "plan_outdated"}} = told(path, %{commit: commit}) |> json_response(409)
    assert %{"deploy" => %{"commit" => ^commit}} = told(path, %{commit: commit}) |> json_response(200)
  end

  test "an undo its host is late with is said, and ended through the control token", world do
    DeployWorld.finish!(world, DeployWorld.start!(world))
    assert %{"undo_late" => false} = environment!()
    assert %{"error" => %{"code" => "no_undo_to_end"}} = told(world.path <> "/undo/end", %{by: "tony"}) |> json_response(409)

    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    late = %{stage: "undo_migrations", trouble: "pc has not undone the migrations.", plan: Map.put(live.plan, "undo", %{"files" => ["0001_a.sql"]})}
    {:ok, _deploy, []} = Store.write(fn -> with {:ok, deploy} <- Store.update(Deploy, live.id, late, DateTime.utc_now()), do: {:ok, deploy, []} end)
    assert %{"undo_late" => true} = environment!()
    assert %{"environment" => %{"undo_late" => false}} = told(world.path <> "/undo/end", %{by: "tony"}) |> json_response(200)
  end

  test "a live environment says when its host is silent, one not deployed yet too", world do
    heard = fn at ->
      {:ok, _host, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, world.host.id, %{last_reported_at: at}, DateTime.utc_now()), do: {:ok, host, []} end)
    end

    long_ago = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()
    heard.(long_ago)
    assert %{"host_silent" => true, "live" => nil} = environment!()
    heard.(DateTime.to_iso8601(DateTime.utc_now()))
    DeployWorld.finish!(world, DeployWorld.start!(world))
    assert %{"host_silent" => false} = environment!()
    heard.(long_ago)
    assert %{"host_silent" => true, "host_silence" => silence, "live" => %{"state" => "live"}} = environment!()
    # The page says it in the words a deploy there is refused with.
    refused = Infrastructure.plan_deploy(world.environment_id, nil, false)
    assert {:error, {:cannot_deploy, [%{message: ^silence}]}} = refused
    heard.(DateTime.to_iso8601(DateTime.utc_now()))
    assert %{"host_silence" => nil} = environment!()
  end

  test "the agent is given the deploy in the contract's shape, pulls with its credential and is refused another's", world do
    DeployWorld.commit!(world.upstream, DeployWorld.file_storage_manifest(), "With files")
    deploy = DeployWorld.start!(world)
    DeployWorld.advance(deploy)
    manifest = agent_get(world, "/agent/manifest") |> json_response(200)
    assert settled(manifest, deploy, world) == @contract |> File.read!() |> Jason.decode!()

    for %{"secrets" => secrets} <- manifest["projects"] ++ Enum.map(manifest["deploys"], & &1["project"]), %{"name" => name} <- secrets do
      assert %{"value" => value} = agent_get(world, "/agent/secrets", %{name: name}) |> json_response(200)
      refute Jason.encode!(manifest) =~ value
    end

    assert %{"username" => "puller", "set_at" => set_at} = agent_get(world, "/agent/image_pull_credential", %{deploy_id: deploy.id}) |> json_response(200)
    assert %{"error" => %{"code" => "not_found"}} = agent_get(world, "/agent/image_pull_credential", %{deploy_id: "dep_none"}) |> json_response(404)
    assert %{"error" => %{"code" => "not_found"}} = agent_post(world, "/agent/image_pull_credential/refused", %{deploy_id: "dep_none", set_at: set_at}) |> json_response(404)
    assert %{"refused" => true} = agent_post(world, "/agent/image_pull_credential/refused", %{deploy_id: deploy.id, set_at: set_at}) |> json_response(200)

    report = %{"status" => "live", "services" => %{}, "machine" => %{}, "carries_deploys" => true, "deploys" => [DeployWorld.said(deploy, "running")]}
    assert agent_post(world, "/agent/report", report) |> json_response(200)
    assert Enum.any?(DeployWorld.deploy(deploy.id).steps, &(&1["name"] == "pull"))
  end

  # What differs each time, as the contract's file writes it.
  defp settled(manifest, deploy, world) do
    suffix = deploy.id |> String.slice(-10, 10) |> String.downcase()

    manifest
    |> Jason.encode!()
    |> String.replace(deploy.id, "dep_contract")
    |> String.replace(suffix, "contract00")
    |> String.replace(world.host.id, "hst_contract")
    |> String.replace(~r/(shop-\w+@sha256:)[0-9a-f]{64}/, "\\g{1}" <> String.duplicate("0", 64))
    |> Jason.decode!()
    |> Map.put("id", "hmf_contract")
  end

  test "a move is read, started as it was read, stopped, and its old copy removed only by the site's name", world do
    to = DeployWorld.host!("sites-1")
    for host <- [world.host, to], do: DeployWorld.report!(host, %{"moves_sites" => true})
    assert %{"error" => %{"code" => "cannot_move", "message" => "shop production is not live: deploy it first."}} = asked(world.path <> "/move", %{host_id: to.id}) |> json_response(422)
    DeployWorld.finish!(world, DeployWorld.start!(world))
    DeployWorld.report!(world.host, %{"moves_sites" => true})

    assert build_conn() |> get(world.path <> "/move", %{host_id: to.id}) |> json_response(401)
    assert asked(world.path <> "/move") |> json_response(422)

    assert %{"move" => %{"digest" => digest, "blocked" => [], "steps" => [_ | _], "data" => [%{"service" => "postgres", "bytes" => nil} | _]}} =
             asked(world.path <> "/move", %{host_id: to.id}) |> json_response(200)

    assert told(world.path <> "/move", %{host_id: to.id, confirmed: "another"}) |> json_response(422)
    assert told(world.path <> "/move", %{host_id: to.id, confirmed: digest, by: "Tony"}) |> json_response(200) == %{"ok" => true}

    assert %{"move" => %{"id" => id, "state" => "running", "from" => "pc", "to" => "sites-1", "can_stop" => true}} = environment!()
    assert told("/api/v1/control/infrastructure/moves/#{id}/stop", %{by: "Tony"}) |> json_response(200) == %{"ok" => true}
    assert environment!()["move"]["can_stop"] == false
    remove = "/api/v1/control/infrastructure/moves/#{id}/remove_old_copy"
    assert told(remove, %{}) |> json_response(422)
    assert %{"error" => %{"code" => "cannot_move"}} = told(remove, %{confirmed: "shop production"}) |> json_response(422)
    assert told("/api/v1/control/infrastructure/moves/mov_none/stop", %{}) |> json_response(404)
  end

  test "a host says which sites are live on it, with their memory and how much their data held", world do
    sites = fn -> build_conn() |> get("/api/v1/infrastructure/hosts", %{}) |> json_response(200) |> Map.fetch!("hosts") |> Enum.find(&(&1["id"] == world.host.id)) |> Map.fetch!("sites") end
    assert sites.() == []
    DeployWorld.finish!(world, DeployWorld.start!(world))
    assert [%{"name" => "shop production", "memory_mb" => memory, "data_bytes" => nil}] = sites.()
    assert memory > 1024
    DeployWorld.report!(world.host, %{"data_bytes" => %{"shop-production" => 4096, "another" => "x"}})
    assert [%{"data_bytes" => 4096}] = sites.()
  end

  test "file storage is set up and shown with its size limit, and what its volume holds", world do
    DeployWorld.commit!(world.upstream, DeployWorld.file_storage_manifest(), "With files")

    services = fn ->
      %{"services" => services} = build_conn() |> get("/api/v1/infrastructure/environments/#{world.environment_id}", %{}) |> json_response(200)
      services
    end

    sized = %{services: %{"site" => %{}, "file-storage" => %{"storage_limit_mb" => 5120}}}
    :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")
    draft = world |> DeployWorld.draft("production") |> Map.merge(sized)
    assert %{"check" => %{"running" => ["api", "file-storage", "postgres", "redis", "site"]}} = told("/api/v1/control/infrastructure/environments/check", draft) |> json_response(200)
    DeployWorld.save!(world, sized)
    # Saved and not deployed: no volume has a limit yet.
    assert %{"kind" => "file_storage", "storage_limit_mb" => nil} = Enum.find(services.(), &(&1["name"] == "file-storage"))
    DeployWorld.finish!(world, DeployWorld.start!(world))
    %{"setup" => setup} = asked("/api/v1/control/infrastructure/environments/setup", %{repository_id: "shop", environment_id: world.environment_id}) |> json_response(200)
    assert %{"kind" => "file_storage", "stack" => ["VersityGW"], "storage_limit_mb" => 5120, "on" => true} = Enum.find(setup["services"], &(&1["name"] == "file-storage"))
    assert %{"storage_limit_mb" => nil} = Enum.find(setup["services"], &(&1["name"] == "postgres"))
    assert setup["storage_limit_steps"] == [5120, 10_240, 20_480, 51_200, 102_400]

    # What is saved holds from the next deploy on: the page shows the limit there is.
    DeployWorld.save!(world, %{services: %{"site" => %{}, "file-storage" => %{"storage_limit_mb" => 20_480}}})
    DeployWorld.report!(world.host, %{"usage" => %{"storage_mb" => %{"shop-production/file-storage" => 1229}}})
    services = services.()
    assert %{"kind" => "file_storage", "storage_mb" => 1229, "storage_limit_mb" => 5120} = Enum.find(services, &(&1["name"] == "file-storage"))
    assert %{"storage_limit_mb" => nil} = Enum.find(services, &(&1["name"] == "postgres"))
  end

  test "an adoption is read, then confirmed, through the host's answers", world do
    path = world.path <> "/adoption"
    assert build_conn() |> get(path, %{project: "by-hand"}) |> json_response(401)
    assert %{"error" => %{"code" => "missing_field"}} = asked(path) |> json_response(422)
    assert %{"error" => %{"message" => "The host is not connected."}} = asked(path, %{project: "by-hand"}) |> json_response(422)

    DeployWorld.change(
      world,
      &%{
        &1
        | records: %{"rec7" => %{"name" => DeployWorld.hostname(), "type" => "CNAME", "content" => "tunhand.cfargotunnel.com"}},
          ingress: %{"tunhand" => [%{"hostname" => DeployWorld.hostname(), "service" => "http://site:3000"}, %{"service" => "http_status:404"}]}
      }
    )

    DeployWorld.listen(world.host)
    reading = answered(world, fn -> asked(path, %{project: "by-hand"}) end)
    assert %{"adoption" => %{"blocked" => [], "digest" => digest, "adopts" => [_ | _], "changes" => [_ | _], "stays" => [_ | _]}} = json_response(reading, 200)
    assert DeployWorld.host(world).tunnel == nil

    refused = answered(world, fn -> told(path, %{project: "by-hand", confirmed: "other"}) end)
    assert %{"error" => %{"code" => "cannot_adopt"}} = json_response(refused, 422)
    taken = answered(world, fn -> told(path, %{project: "by-hand", confirmed: digest, by: "tony"}) end)
    assert %{"deploy" => %{"id" => id, "kind" => "adopted", "state" => "running", "steps" => [], "trouble" => nil}} = json_response(taken, 200)
    assert %{"status" => "applying", "live" => nil, "deploy" => nil, "adoption" => "running"} = environment!()
    assert answered(world, fn -> DeployWorld.advance(%{id: id}) end) == :ended
    assert %{"status" => "live", "live" => live, "deploy" => nil, "adoption" => nil} = environment!()
    assert %{"kind" => "adopted", "commit" => nil, "title" => nil, "steps" => [], "migration" => nil, "images" => [_ | _] = images} = live
    refute Enum.any?(images, &(&1["digest"] =~ "@"))
    # An image a person started by its name has no digest to say.
    %{"plan" => plan} = asked(world.path <> "/plan") |> json_response(200)
    assert %{"from" => "site"} = Enum.find(plan["changes"], &(&1["what"] == "site"))
    # Nobody knows which commit it is of, so neither what is in between nor which migrations it ran.
    assert %{"live" => %{"commit" => nil, "title" => nil, "memory_mb" => _was}, "commits" => [], "migrations" => nil} = plan
    assert %{"from" => nil, "to" => "bin/migrate up"} = Enum.find(plan["changes"], &(&1["what"] == "migration"))
    assert {:ok, "marker"} = Infrastructure.application_secret_value("shop/production/REDIS_PASSWORD")
    assert %{"error" => %{"code" => "not_found"}} = agent_post(world, "/agent/readings/hrd_none", %{projects: []}) |> json_response(404)
  end

  # Runs `ask` while the agent answers the host's readings through its route.
  defp answered(world, ask) do
    task = Task.async(ask)
    answer_until(world, task)
  end

  defp answer_until(world, task) do
    passwords = %{postgres: "marker", redis: "marker"}

    receive do
      {CommandStream, :command, %{type: "host.read_projects"} = command} -> reply(world, command, %{projects: projects()})
      {CommandStream, :command, %{type: "host.read_passwords"} = command} -> reply(world, command, %{passwords: passwords})
    after
      20 -> :ok
    end

    case Task.yield(task, 0) do
      {:ok, conn} -> conn
      nil -> answer_until(world, task)
    end
  end

  defp reply(world, command, answer), do: assert(%{"taken" => true} = agent_post(world, "/agent/readings/#{command.request_id}", answer) |> json_response(200))

  defp projects do
    running = %{state: "running", folder: "/opt/shop"}
    container = fn service, image, secrets -> Map.merge(running, %{service: service, image: image, secrets: secrets}) end

    data =
      for {service, image} <- [{"postgres", "postgres:17-alpine"}, {"redis", "redis:7-alpine"}],
          do: Map.merge(container.(service, image, [service <> "_password"]), %{health: "healthy", check: "ok", networks: ["shop-production_default"]})

    [
      %{name: "shop-production", containers: data},
      %{name: "by-hand", containers: [container.("site", "site", []), container.("cloudflared", "cloudflare/cloudflared:1", [])]}
    ]
  end
end
