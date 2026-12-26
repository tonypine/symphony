defmodule SymphonyElixir.Infrastructure.AdoptionTest do
  # Taking over a site a person put up by hand, shaped as such a one is: its data in a project named as
  # Symphony names an environment's, its app in another beside the connector of the tunnel its address is on.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}

  alias SymphonyElixir.Infrastructure.{
    AddressKeeper,
    Adoption,
    CommandStream,
    Deploy,
    DeployRunner,
    Deploys,
    Environment,
    Host,
    HostReading,
    Store
  }

  @app "shop-by-hand"
  @data "shop-production"
  @hostname DeployWorld.hostname()
  @passwords %{"postgres" => "postgres-marker", "redis" => "redis-marker"}

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  setup world do
    DeployWorld.change(
      world,
      &%{
        &1
        | tunnels: %{"tunhand" => "by-hand"},
          records: %{"rec7" => %{"name" => @hostname, "type" => "CNAME", "content" => "tunhand.cfargotunnel.com", "proxied" => true, "ttl" => 1, "comment" => "mine"}},
          ingress: %{"tunhand" => [%{"hostname" => @hostname, "service" => "http://site:3000"}, %{"service" => "http_status:404"}]}
      }
    )

    facts = start_supervised!({Agent, fn -> %{projects: facts(), passwords: @passwords} end}, id: :facts)
    host_id = world.host.id
    test = self()
    start_supervised!({Task, fn -> agent(host_id, facts, test) end})
    assert_receive :connected
    Map.put(world, :facts, facts)
  end

  # The host's agent: it answers each reading from `facts`.
  defp agent(host_id, facts, test) do
    {:ok, _waiting} = CommandStream.connect(host_id, nil)
    send(test, :connected)
    answer(host_id, facts, test)
  end

  defp answer(host_id, facts, test) do
    receive do
      {CommandStream, :command, %{type: "host.read_projects", projects: names} = command} ->
        known = Agent.get(facts, & &1.projects)
        HostReading.answer(host_id, command.request_id, %{"projects" => if(is_list(known), do: known, else: for(name <- names, do: known[name] || %{"name" => name}))})

      {CommandStream, :command, %{type: "host.read_passwords", project: @data, secrets: secrets} = command} ->
        for {service, file} <- secrets, do: ^file = "#{service}_password"
        HostReading.answer(host_id, command.request_id, Agent.get(facts, & &1.passwords) |> answered())

      {CommandStream, :command, %{type: "environments.changed"}} ->
        send(test, :told)
    end

    answer(host_id, facts, test)
  end

  defp answered({:error, error}), do: %{"error" => error}
  defp answered(passwords), do: %{"passwords" => passwords}

  defp container(service, image, attrs \\ %{}) do
    Map.merge(%{"name" => "#{service}-1", "service" => service, "image" => image, "state" => "running", "folder" => "/opt/shop/app", "started_at" => "2026-12-16T10:00:00Z"}, attrs)
  end

  defp facts do
    data = %{"folder" => "/opt/shop/data", "health" => "healthy", "networks" => ["shop-production_default"], "check" => "ok"}

    %{
      @data => %{
        "name" => @data,
        "containers" => [
          container("postgres", "postgres:17-alpine", Map.merge(data, %{"secrets" => ["postgres_password"], "memory_mb" => 2048})),
          container("redis", "redis:7-alpine", Map.put(data, "secrets", ["redis_password"]))
        ],
        "volumes" => ["shop-production_postgres_data", "shop-production_redis_data"]
      },
      @app => %{
        "name" => @app,
        "containers" => [
          container("api", "ghcr.io/acme/shop-api@sha256:#{String.duplicate("a", 64)}", %{"health" => "healthy"}),
          container("cloudflared", "cloudflare/cloudflared:2026.12.0"),
          container("migrate", "ghcr.io/acme/shop-api@sha256:#{String.duplicate("a", 64)}", %{"state" => "exited"}),
          container("site", "ghcr.io/acme/shop-site@sha256:#{String.duplicate("b", 64)}")
        ]
      }
    }
  end

  defp read!(world) do
    {:ok, reading} = Adoption.read(world.environment_id, @app)
    reading
  end

  defp claim(world, digest \\ nil), do: Adoption.adopt(world.environment_id, @app, %{confirmed: digest || read!(world).digest, by: "tony"})

  # Claimed and carried out, as the runner would.
  defp adopt(world, digest \\ nil) do
    with {:ok, %{state: "running"} = deploy} <- claim(world, digest) do
      :ended = DeployWorld.advance(deploy)
      {:ok, DeployWorld.deploy(deploy.id)}
    end
  end

  defp secrets, do: Store.read(fn -> for(%{kind: "application_secret", name: name} <- Store.all(Infrastructure.Secret), do: name) end) |> Enum.sort()

  defp service!(world, project, service, attrs),
    do: change_facts(world, [project, "containers"], Enum.map(containers(world, project), &if(&1["service"] == service, do: Map.merge(&1, attrs), else: &1)))

  defp change_facts(world, path, value), do: Agent.update(world.facts, &put_in(&1, [:projects | path], value))
  defp containers(world, project), do: Agent.get(world.facts, & &1.projects[project]["containers"])
  defp without(world, project, service), do: change_facts(world, [project, "containers"], Enum.reject(containers(world, project), &(&1["service"] == service)))

  defp blocked(world) do
    reading = read!(world)
    assert adopt(world, reading.digest) == {:error, {:cannot_adopt, reading.blocked}}
    reading.blocked
  end

  defp rows(world),
    do: {DeployWorld.environment(world), DeployWorld.host(world), Store.read(fn -> Store.all(Deploy) end), Store.read(fn -> Store.all(Infrastructure.Secret) end), Infrastructure.events()}

  test "a reading says what would be taken over and changed, and changes nothing", world do
    {rows, outside} = {rows(world), DeployWorld.outside(world)}
    reading = read!(world)

    assert reading.blocked == []

    assert reading.adopts == [
             "postgres in shop-production (postgres:17-alpine, healthy)",
             "redis in shop-production (redis:7-alpine, healthy)",
             "volume shop-production_postgres_data",
             "volume shop-production_redis_data",
             "api in shop-by-hand (ghcr.io/acme/shop-api@aaaaaaaaaaaa, healthy)",
             "cloudflared in shop-by-hand (cloudflare/cloudflared:2026.12.0, running)",
             "site in shop-by-hand (ghcr.io/acme/shop-site@bbbbbbbbbbbb, running)",
             "tunnel tunhand",
             "DNS record shop.example.com, to the tunnel tunhand"
           ]

    assert reading.changes == [
             "shop/production/POSTGRES_PASSWORD and shop/production/REDIS_PASSWORD are copied from the host's files to Symphony's secrets.",
             "The token of the tunnel tunhand is copied from Cloudflare to Symphony's secrets.",
             "cloudflared and site of shop-by-hand join the network symphony_edge, and Symphony's own connector starts beside them.",
             ~s(The comment of the DNS record shop.example.com becomes "Symphony: shop/production". It points where it did.),
             # postgres' own limit, and for what has none what Symphony gives a data service.
             "3456 MB of pc's memory are kept for it, so fewer tickets run there at once.",
             "At the first deploy, the tunnel tunhand sends shop.example.com to the new version. Its rules for other names, and its last one for every name without a rule, stay as they are then.",
             "Once the first deploy is live, the containers and networks of shop-by-hand are removed."
           ]

    assert reading.stays == ["No container of shop-production is restarted or made again.", "Every volume, and every file in /opt/shop/data and /opt/shop/app."]

    assert rows(world) == rows
    after_reading = DeployWorld.outside(world)
    assert Map.delete(after_reading, :calls) == Map.delete(outside, :calls)
    assert Enum.all?(after_reading.calls -- outside.calls, &(elem(&1, 0) == "GET"))
    refute_received :told
    # A restart in between is no change of what is taken over.
    change_facts(world, [@app, "containers"], Enum.map(containers(world, @app), &Map.put(&1, "started_at", "2026-12-17T10:00:00Z")))
    assert read!(world).digest == reading.digest
  end

  test "taken over, its data keeps its passwords and its place, and the first deploy replaces the app by hand", world do
    assert {:ok, %{kind: "adopted", state: "live", started_by: "tony"} = adopted} = adopt(world)
    assert_receive :told

    assert DeployWorld.host(world).tunnel == %{"id" => "tunhand", "account_id" => "a1", "domain_provider_account_id" => world.account.id}
    assert %{"rec7" => %{"content" => "tunhand.cfargotunnel.com", "comment" => "Symphony: shop/production", "proxied" => true, "ttl" => 1}} = DeployWorld.outside(world).records
    assert {:ok, "postgres-marker"} = Infrastructure.application_secret_value("shop/production/POSTGRES_PASSWORD")
    assert {:ok, "redis-marker"} = Infrastructure.application_secret_value("shop/production/REDIS_PASSWORD")
    assert %{status: "live", applied_revision_id: applied} = DeployWorld.environment(world)
    assert applied == world.revision.id

    {:ok, manifest} = Infrastructure.manifest_for_host(world.host.id)
    # Symphony's connector, what the data may use, and what the app will once Symphony deploys it.
    assert manifest.reserved_memory_mb == 256 + 2432 + 1024
    # No project of Symphony's takes the data's name: an `up` of it would make its containers again.
    assert Enum.map(manifest.projects, & &1["name"]) == ["symphony_edge"]

    assert [%{"project" => @app, "remove" => false} = app, %{"project" => @data, "folder" => "/opt/shop/data", "services" => ["postgres", "redis"], "remove" => false}] =
             Enum.sort_by(manifest.adopted, &(&1["project"] != @app))

    assert app["services"] == ["api", "site", "cloudflared"]
    assert app["joins"] == [%{"service" => "site", "network" => "symphony_edge", "alias" => "site"}, %{"service" => "cloudflared", "network" => "symphony_edge"}]

    said = inspect({manifest, Infrastructure.events(), adopted, rows(world)}, limit: :infinity, printable_limit: :infinity)
    refute said =~ "postgres-marker" or said =~ "redis-marker" or said =~ "token-of-tunhand"
    assert Enum.any?(Infrastructure.events(), &(&1.type == "infrastructure.environment_adopted" and &1.payload.project == @app))

    DeployWorld.report!(world.host, %{"services" => %{"#{@app}/site" => "running", "#{@data}/postgres" => "healthy"}, "adopted" => [%{"project" => @app, "state" => "kept"}]})
    [view] = Infrastructure.environments("shop")
    assert Deploys.health(view.environment, view.live, view.host) == %{"site" => "running", "postgres" => "healthy"}

    {:ok, plan} = Infrastructure.plan_deploy(world.environment_id)
    assert %{"what" => "site", "from" => "bbbbbbbbbbbb"} = Enum.find(plan["changes"], &(&1["what"] == "site"))
    refute Enum.any?(plan["changes"], &(&1["what"] in ["postgres", "address"]))

    deploy = DeployWorld.start!(world)
    assert deploy.plan["data_project"] == nil and deploy.plan["app"]["data"] == @data
    assert DeployWorld.advance(deploy) == :wait
    assert DeployWorld.outside(world).tunnels == %{"tunhand" => "by-hand"}
    {:ok, manifest} = Infrastructure.manifest_for_host(world.host.id)
    assert Enum.all?(manifest.adopted, &(&1["remove"] == false))
    {:ok, "postgres://app:postgres-marker@postgres:5432/app"} = Infrastructure.agent_secret(world.host.id, "shop/production/DATABASE_URL")

    DeployWorld.finish!(world, deploy)
    assert DeployWorld.deploy(adopted.id).state == "replaced"
    assert DeployWorld.records(world) == %{@hostname => "tunhand.cfargotunnel.com"}
    {:ok, manifest} = Infrastructure.manifest_for_host(world.host.id)
    assert Map.new(manifest.adopted, &{&1["project"], &1["remove"]}) == %{@app => true, @data => false}
    # The connector a person made goes only while Symphony's own is healthy.
    assert Map.new(manifest.adopted, &{&1["project"], &1["connector"]}) == %{@app => Infrastructure.Compose.connector(), @data => nil}

    # Once its agent removed the app, it is in no manifest, whatever the host says later.
    DeployWorld.report!(world.host, %{"adopted" => [%{"project" => @app, "state" => "removed"}]})
    assert DeployWorld.deploy(adopted.id).state == "removed"
    {:ok, manifest} = Infrastructure.manifest_for_host(world.host.id)
    assert Enum.map(manifest.adopted, & &1["project"]) == [@data]
  end

  test "the first deploy failing at the address leaves the app by hand serving, as it did", world do
    {:ok, adopted} = adopt(world)
    deploy = DeployWorld.start!(world)
    DeployWorld.advance(deploy)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    DeployWorld.advance(deploy)
    assert DeployWorld.advance(deploy, DateTime.add(DateTime.utc_now(), 601)) == :ended
    assert DeployWorld.deploy(adopted.id).state == "live"
    assert DeployWorld.advance(DeployWorld.deploy(deploy.id)) == :ended
    assert [%{"service" => "http_status:204"}, %{"hostname" => @hostname, "service" => "http://site:3000"}, _none] = DeployWorld.outside(world).ingress["tunhand"]
    assert DeployWorld.records(world) == %{@hostname => "tunhand.cfargotunnel.com"}
  end

  test "an app by hand whose container lost its name on Symphony's network is said, and the address is not sent to it", world do
    {:ok, adopted} = adopt(world)
    reported = fn aliases -> %{"adopted" => [%{"project" => @app, "state" => "kept", "aliases" => aliases}]} end
    upstreams = fn -> for(%{"service" => "http://" <> _ = service} <- DeployWorld.outside(world).ingress["tunhand"], do: service) end
    DeployWorld.report!(world.host, reported.(%{"site" => false}))

    lost =
      "shop-by-hand: site is on the network symphony_edge without its name site there, so Symphony's connector can't reach it. " <>
        "Symphony leaves it, as connecting it again cuts it off for a moment: disconnect it from that network and connect it with --alias site."

    assert %{status: "live", cause: ^lost} = DeployWorld.environment(world)
    assert %{state: "live", trouble: ^lost} = DeployWorld.deploy(adopted.id)

    deploy = DeployWorld.start!(world)
    DeployWorld.advance(deploy)
    DeployWorld.report!(world.host, Map.put(reported.(%{"site" => false}), "deploys", [DeployWorld.said(deploy, "started")]))
    DeployWorld.change(world, &%{&1 | down: true})
    later = fn seconds -> DateTime.add(DateTime.utc_now(), seconds) end
    assert DeployWorld.advance(deploy, later.(0)) == :wait
    assert DeployWorld.advance(deploy, later.(601)) == :wait
    assert upstreams.() == [deploy.plan["public"]["upstream"]]
    assert %{stage: "undo", trouble: "The address is not put back yet: site of shop-by-hand has no name" <> _} = DeployWorld.deploy(deploy.id)

    DeployWorld.report!(world.host, reported.(%{"site" => true}))
    assert DeployWorld.deploy(adopted.id).trouble == nil
    assert DeployWorld.advance(deploy, later.(610)) == :ended
    assert upstreams.() == ["http://site:3000"]

    # A check doesn't move it to a name that is not there either.
    DeployWorld.report!(world.host, reported.(%{"site" => false}))
    DeployWorld.change(world, &put_in(&1, [:ingress, "tunhand"], [%{"hostname" => @hostname, "service" => "http://gone:3000"}, %{"service" => "http_status:404"}]))
    AddressKeeper.keep(world.host.id, later.(700))
    assert upstreams.() == ["http://gone:3000"]
    assert DeployWorld.environment(world).cause =~ lost
  end

  test "an address that was back, and a late write moved off an app by hand that lost its name, is not said to be back", world do
    {:ok, _adopted} = adopt(world)
    reported = fn named? -> %{"adopted" => [%{"project" => @app, "state" => "kept", "aliases" => %{"site" => named?}}]} end
    later = fn seconds -> DateTime.add(DateTime.utc_now(), seconds) end
    rules = "/accounts/a1/cfd_tunnel/tunhand/configurations"
    DeployWorld.report!(world.host, reported.(true))
    deploy = DeployWorld.start!(world)
    DeployWorld.advance(deploy)
    DeployWorld.report!(world.host, Map.put(reported.(true), "deploys", [DeployWorld.said(deploy, "started")]))
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(deploy, later.(0)) == :wait
    DeployWorld.lose(world, "PUT", rules, :late)
    assert DeployWorld.advance(deploy, later.(601)) == :wait
    assert DeployWorld.advance(deploy, later.(610)) == :wait
    assert %{stage: "undo", address: %{"back" => true}} = DeployWorld.deploy(deploy.id)

    DeployWorld.change(world, &put_in(&1, [:ingress, "tunhand"], [%{"hostname" => @hostname, "service" => deploy.plan["public"]["upstream"]}]))
    DeployWorld.report!(world.host, reported.(false))
    assert DeployWorld.advance(deploy, later.(615)) == :wait
    assert %{address: address, trouble: "The address is not put back yet: site of shop-by-hand has no name" <> _} = DeployWorld.deploy(deploy.id)
    refute address["back"]
  end

  test "a version that was taken down and has the address, as a late switch left it, loses it when Symphony starts", world do
    {:ok, adopted} = adopt(world)
    failed = DeployWorld.start!(world)
    DeployWorld.advance(failed)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(failed, "started")]})
    DeployWorld.refuse(world, "PUT", "/accounts/a1/cfd_tunnel/tunhand/configurations", 403)
    DeployWorld.advance(failed)
    DeployWorld.refuse(world, "PUT", "/accounts/a1/cfd_tunnel/tunhand/configurations", nil)
    assert DeployWorld.advance(failed, DateTime.add(DateTime.utc_now(), 10)) == :ended

    # As a Symphony that knew nothing of late writes left it: its rows have no word of one.
    gone = failed.plan["public"]["upstream"]
    DeployWorld.change(world, &put_in(&1, [:ingress, "tunhand"], [%{"hostname" => @hostname, "service" => gone}, %{"service" => "http_status:404"}]))
    {:ok, _before, []} = Store.write(fn -> {:ok, for(%{id: id} = row <- Store.all(Deploy), do: :mnesia.write({Deploy.table(), id, Map.delete(row, :address_check)})), []} end)
    {:ok, _before, []} = Store.write(fn -> {:ok, for(%{id: id} = row <- Store.all(Host), do: :mnesia.write({Host.table(), id, Map.delete(row, :unanswered_write_at)})), []} end)

    start_supervised!({DeployRunner, name: __MODULE__.Runner})
    eventually(fn -> is_map(Map.get(DeployWorld.deploy(adopted.id), :address_check)) end)
    assert [%{"service" => "http_status:204"}, %{"hostname" => @hostname, "service" => "http://site:3000"}, %{"service" => "http_status:404"}] = DeployWorld.outside(world).ingress["tunhand"]
    assert DeployWorld.records(world) == %{@hostname => "tunhand.cfargotunnel.com"}
    assert DeployWorld.environment(world).cause =~ "the tunnel sent shop.example.com to #{gone}, which is not what Symphony set: Symphony put it back."
    DeployWorld.finish!(world, DeployWorld.start!(world))
    assert %{status: "live", cause: nil} = DeployWorld.environment(world)
  end

  test "what its person has at Cloudflare stays theirs until the first deploy comes to the switch", world do
    {:ok, _adopted} = adopt(world)
    theirs = [%{"hostname" => @hostname, "service" => "http://site:3001"}, %{"service" => "http_status:404"}]
    DeployWorld.change(world, &(&1 |> put_in([:ingress, "tunhand"], theirs) |> put_in([:records, "rec7", "content"], "elsewhere.cfargotunnel.com")))
    DeployWorld.change(world, &put_in(&1, [:ingress, "elsewhere"], theirs))
    AddressKeeper.keep(world.host.id, DateTime.utc_now())
    assert DeployWorld.outside(world).ingress["tunhand"] == theirs
    assert DeployWorld.records(world) == %{@hostname => "elsewhere.cfargotunnel.com"}
    assert %{status: "live", cause: nil} = DeployWorld.environment(world)
  end

  test "what changed since it was read is not taken over", world do
    %{digest: digest} = read!(world)
    change_facts(world, [@app, "containers"], [container("site", "ghcr.io/acme/shop-site@sha256:#{String.duplicate("c", 64)}") | Enum.reject(containers(world, @app), &(&1["service"] == "site"))])
    assert {:error, {:cannot_adopt, ["What is there changed since it was read: read it again."]} = reason} = adopt(world, digest)
    assert Infrastructure.refusal_message(reason) =~ "read it again"
    assert DeployWorld.host(world).tunnel == nil
  end

  test "each thing in the way is said, and none is taken over", world do
    without(world, @data, "redis")
    assert blocked(world) == ["redis does not run in shop-production with its password in the file /run/secrets/redis_password."]
    change_facts(world, [@data, "containers"], [])
    assert hd(blocked(world)) == "There is no project shop-production on pc."
    change_facts(world, [@data], facts()[@data])

    without(world, @app, "cloudflared")
    assert blocked(world) == ["shop-by-hand runs no connector of the tunnel."]
    without(world, @app, "site")
    assert "The tunnel sends shop.example.com to site, which shop-by-hand does not run." in blocked(world)
    change_facts(world, [@app, "containers"], [])
    assert "Nothing of the project shop-by-hand runs on pc." in blocked(world)
    change_facts(world, [@app], facts()[@app])

    change_facts(world, [@app, "containers"], [container("worker", "w", %{"folder" => "/elsewhere"}) | containers(world, @app)])
    assert blocked(world) == ["The containers of shop-by-hand were not started from one folder."]
    change_facts(world, [@app], facts()[@app])
    change_facts(world, [@data, "containers"], Enum.map(containers(world, @data), &Map.delete(&1, "folder")))
    assert blocked(world) == ["The containers of shop-production were not started from one folder."]
    change_facts(world, [@data], facts()[@data])

    DeployWorld.change(world, &put_in(&1, [:ingress, "tunhand"], [%{"hostname" => @hostname, "service" => "http://site:3000"}, %{"hostname" => "other.example.com", "service" => "http://x"}]))
    assert blocked(world) == ["The tunnel also serves other.example.com, which Symphony would cut off."]
    DeployWorld.change(world, &put_in(&1, [:ingress, "tunhand"], nil))
    assert blocked(world) == ["The tunnel has no rule that sends shop.example.com to a service over HTTP."]
    DeployWorld.change(world, &put_in(&1, [:ingress, "tunhand"], [%{"hostname" => @hostname, "service" => "http://site:3000"}, %{"service" => "http_status:404"}]))

    set_host!(world, %{tunnel: %{"id" => "tunother", "account_id" => "a2"}})
    assert blocked(world) == ["pc has a tunnel in another Cloudflare account."]
    set_host!(world, %{tunnel: nil})
    DeployWorld.save_unchecked!(world, %{services: ["site"]})
    assert blocked(world) == ["The environment has no data service on."]
  end

  test "an app whose project holds data is not taken over: its removal would take the data", world do
    alone = {:error, {:cannot_adopt, ["shop-production holds the site's data: taking over its app there would remove the database. The app must be in a project of its own."]}}
    assert Adoption.read(world.environment_id, @data) == alone
    assert Adoption.adopt(world.environment_id, @data, %{confirmed: "any", by: "tony"}) == alone

    change_facts(world, [@app, "containers"], [container("postgres", "postgres:17", %{"state" => "exited"}) | containers(world, @app)])
    assert blocked(world) == ["shop-by-hand holds data too (postgres), which would be removed with it."]
    change_facts(world, [@app], facts()[@app])
    change_facts(world, [@app, "containers"], [container("cache", "docker.io/library/redis:7@sha256:#{String.duplicate("d", 64)}") | containers(world, @app)])
    assert blocked(world) == ["shop-by-hand holds data too (cache), which would be removed with it."]
  end

  test "a tunnel with more than one plain rule and the catch-all is not taken over: the first deploy would lose the rest", world do
    plain = %{"hostname" => @hostname, "service" => "http://site:3000"}
    none = %{"service" => "http_status:404"}
    lost = ["The tunnel has rules or settings Symphony would not keep: it must have one rule for shop.example.com, with a service only, and the one for everything else."]

    for rules <- [
          [Map.put(plain, "path", "^/api"), none],
          [Map.put(plain, "originRequest", %{"httpHostHeader" => "x"}), none],
          [plain, %{"service" => "http://other:80"}],
          [plain, %{"path" => "^/x", "service" => "http://other:80"}, none],
          [%{"path" => "^/x", "service" => "http://other:80"}, plain, none],
          [plain]
        ] do
      DeployWorld.change(world, &put_in(&1, [:ingress, "tunhand"], rules))
      assert blocked(world) == lost
    end

    DeployWorld.change(world, &put_in(&1, [:ingress, "tunhand"], [Map.put(plain, "originRequest", %{}), none]))
    DeployWorld.change(world, &Map.put(&1, :settings, %{"originRequest" => %{"connectTimeout" => 5}}))
    assert blocked(world) == lost
    DeployWorld.change(world, &Map.put(&1, :settings, %{"warp-routing" => %{"enabled" => true}}))
    assert blocked(world) == lost
    DeployWorld.change(world, &Map.put(&1, :settings, %{"warp-routing" => %{"enabled" => false}, "originRequest" => %{}}))
    assert read!(world).blocked == []
  end

  test "the data is what a deploy needs, or is not taken over: its health, its network and what its password opens", world do
    service!(world, @data, "postgres", %{"health" => nil, "networks" => ["mine"], "check" => ~s(FATAL: database "app" does not exist)})

    assert blocked(world) == [
             "postgres in shop-production is not healthy by a health check of its own, which every deploy waits for.",
             "postgres is not on the network shop-production_default, where a deploy reaches it.",
             ~s(postgres does not open with its password for the user app and the database app, as a deploy connects: FATAL: database "app" does not exist.)
           ]

    change_facts(world, [@data], facts()[@data])
    service!(world, @data, "redis", %{"check" => nil})
    assert blocked(world) == ["redis does not open with its password for the default user, as a deploy connects: the host did not say."]
  end

  test "asked four times at once it is one adoption, and nothing else starts on the host meanwhile", world do
    digest = read!(world).digest
    answers = 1..4 |> Enum.map(fn _nth -> Task.async(fn -> claim(world, digest) end) end) |> Task.await_many(30_000)
    assert [{:ok, %{id: id, state: "running", stage: "adopt"} = deploy}] = Enum.uniq_by(answers, fn {:ok, deploy} -> deploy.id end)
    assert [%{id: ^id}] = Store.read(fn -> Store.all(Deploy) end)

    assert %{status: "applying", steps: nil} = DeployWorld.environment(world)
    assert refusal(world, "other") == "The environment is being taken over already."
    assert {:error, {:deploy_running, _sentence}} = Deploys.start(world.environment_id, %{commit: nil, by: nil})
    # Nothing of it is the host's yet.
    assert {:ok, %{adopted: [], projects: []}} = Infrastructure.manifest_for_host(world.host.id)
    assert [%{id: ^id}] = Deploys.unfinished()
    assert DeployWorld.advance(deploy) == :ended
    assert length(for event <- Infrastructure.events(), event.type == "infrastructure.environment_adopted", do: event) == 1
    assert refusal(world, digest) == "The environment is deployed already."
  end

  test "another environment's deploy on the host is waited for, and one that begins before the write too", world do
    other = DeployWorld.another_site!(world, "other")
    deploy = DeployWorld.start!(other)
    assert refusal(world) == "shop other is being deployed on this host."
    {:ok, _deploy, []} = Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, deploy.id, %{state: "failed", stage: nil}, DateTime.utc_now()), do: {:ok, deploy, []}) end)

    test = self()
    %{digest: digest, blocked: []} = read!(world)
    DeployWorld.change(world, &Map.put(&1, :before, {"/accounts/a1/cfd_tunnel/tunhand/configurations", fn -> send(test, {:held, self()}) && receive(do: (:go -> :ok)) end}))
    asked = Task.async(fn -> claim(world, digest) end)
    assert_receive {:held, held}, 5_000
    DeployWorld.start!(other)
    send(held, :go)
    assert Task.await(asked) == {:error, {:cannot_adopt, ["shop other is being deployed on this host."]}}
  end

  test "what changes between the check and the write is not claimed", world do
    %{digest: digest} = read!(world)
    test = self()
    # The last thing read before the write; the environment is saved again while it is answered.
    DeployWorld.change(world, &Map.put(&1, :before, {"/accounts/a1/cfd_tunnel/tunhand/configurations", fn -> send(test, {:held, self()}) && receive(do: (:go -> :ok)) end}))
    asked = Task.async(fn -> claim(world, digest) end)
    assert_receive {:held, held}, 5_000
    DeployWorld.save_unchecked!(world, %{services: ["site", "postgres"]})
    send(held, :go)
    assert Task.await(asked) == {:error, {:cannot_adopt, ["What is there changed since it was read: read it again."]}}
    assert Store.read(fn -> Store.all(Deploy) end) == []
  end

  test "a removal that starts between the check and the write is not taken over, and no password is kept", world do
    %{digest: digest} = read!(world)
    test = self()
    DeployWorld.change(world, &Map.put(&1, :before, {"/accounts/a1/cfd_tunnel/tunhand/configurations", fn -> send(test, {:held, self()}) && receive(do: (:go -> :ok)) end}))
    asked = Task.async(fn -> claim(world, digest) end)
    assert_receive {:held, held}, 5_000
    removing = %{removal: %{"state" => "running", "attempt" => 1, "steps" => []}}
    {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(Environment, world.environment_id, removing, DateTime.utc_now()), do: {:ok, row, []}) end)
    send(held, :go)
    assert Task.await(asked) == {:error, {:environment_removing, "production is being removed."}}
    assert Store.read(fn -> Store.all(Deploy) end) == []
    refute Enum.any?(secrets(), &String.ends_with?(&1, "_PASSWORD"))
  end

  test "cut short at any step, it goes on from its row to the same end", world do
    {:ok, deploy} = claim(world)
    claimed = DeployWorld.outside(world)

    # After the record was marked, and before Symphony wrote that it is live: the same again.
    assert DeployWorld.advance(deploy) == :ended
    after_first = DeployWorld.outside(world)

    {:ok, _deploy, []} =
      Store.write(fn ->
        {:ok, _environment} = Store.update(Environment, world.environment_id, %{adopted_data: nil}, DateTime.utc_now())
        {:ok, _host} = Store.update(Host, world.host.id, %{tunnel: nil}, DateTime.utc_now())
        with {:ok, deploy} <- Store.update(Deploy, deploy.id, %{state: "running", stage: "adopt"}, DateTime.utc_now()), do: {:ok, deploy, []}
      end)

    assert DeployWorld.advance(deploy) == :ended
    assert %{state: "live"} = DeployWorld.deploy(deploy.id)
    assert DeployWorld.host(world).tunnel["id"] == "tunhand"
    assert DeployWorld.environment(world).adopted_data["project"] == @data
    assert DeployWorld.outside(world).records == after_first.records
    # The record was marked once.
    assert Enum.count(DeployWorld.outside(world).calls -- claimed.calls, &(elem(&1, 0) == "PATCH")) == 1
    assert secrets() -- ["@symphony/image-pull:ghcr.io"] == ["@symphony/tunnel:#{world.host.id}", "shop/production/POSTGRES_PASSWORD", "shop/production/REDIS_PASSWORD"]
  end

  test "refused halfway it has failed with its cause, changed nothing that serves, and can be asked for again", world do
    DeployWorld.refuse(world, "PATCH", "/zones/z1/dns_records/rec7", 403)
    assert {:ok, %{state: "failed", cause: cause}} = adopt(world)
    assert cause =~ "403"
    assert %{status: "failed", cause: ^cause, adopted_data: nil} = DeployWorld.environment(world)
    assert [%{adoption: "failed", deploy: nil, live: nil}] = Infrastructure.environments("shop")
    assert DeployWorld.host(world).tunnel == nil
    assert Enum.any?(Infrastructure.events(), &(&1.type == "infrastructure.deploy_trouble" and &1.payload.cause == cause))
    DeployWorld.refuse(world, "PATCH", "/zones/z1/dns_records/rec7", nil)

    # The passwords are there by now, and reading says they are replaced.
    assert "The shop/production/POSTGRES_PASSWORD Symphony already holds is replaced by the host's." in read!(world).changes
    {:ok, deploy} = claim(world)
    # Marked as Symphony's already or not, one that points elsewhere by now is not what was read.
    DeployWorld.change(world, &update_in(&1, [:records, "rec7"], fn record -> Map.merge(record, %{"content" => "elsewhere.cfargotunnel.com", "comment" => "Symphony: shop/production"}) end))
    assert DeployWorld.advance(deploy) == :ended
    assert DeployWorld.deploy(deploy.id).cause == "The DNS record shop.example.com changed since it was read."
    assert DeployWorld.records(world) == %{@hostname => "elsewhere.cfargotunnel.com"}
    DeployWorld.change(world, &put_in(&1, [:records, "rec7", "content"], "tunhand.cfargotunnel.com"))

    # No answer is no refusal: it is tried again.
    DeployWorld.change(world, &put_in(&1, [:records, "rec7", "comment"], "mine"))
    {:ok, deploy} = claim(world)
    DeployWorld.lose(world, "PATCH", "/zones/z1/dns_records/rec7", :never)
    assert DeployWorld.advance(deploy) == :wait
    assert DeployWorld.advance(deploy, DateTime.add(DateTime.utc_now(), 5)) == :ended
    assert %{state: "live"} = DeployWorld.deploy(deploy.id)
    {:ok, _undone, []} = Store.write(fn -> {Store.delete(Deploy, deploy.id), :undone, []} end)

    {:ok, deploy} = claim(world)
    Infrastructure.Secrets.Store.delete(world.account.credential_secret_id)
    assert DeployWorld.advance(deploy) == :ended
    assert %{state: "failed", cause: cause} = DeployWorld.deploy(deploy.id)
    assert is_binary(cause)
  end

  test "a deploy pressed before it, which the host refuses, does not stand in its way; nor does the tunnel that one made", world do
    DeployWorld.change(world, &put_in(&1, [:records, "rec7", "comment"], "Symphony: shop/production"))
    early = DeployWorld.start!(world)
    assert DeployWorld.advance(early) == :wait
    own = DeployWorld.host(world).tunnel["id"]
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(early, "failed", %{"error" => "shop-production: containers the agent did not start have this project's name"})]})
    assert DeployWorld.advance(early) == :ended

    reading = read!(world)
    assert reading.blocked == []
    assert "At the first deploy, shop.example.com moves to #{own}, the tunnel pc has. tunhand stays at Cloudflare with nothing connected to it." in reading.changes
    refute Enum.any?(reading.changes, &(&1 =~ "token"))
    refute "tunnel tunhand" in reading.adopts
    {:ok, %{state: "live"}} = adopt(world)
    assert DeployWorld.host(world).tunnel["id"] == own
    assert DeployWorld.records(world) == %{@hostname => "tunhand.cfargotunnel.com"}
    assert {:ok, "postgres-marker"} = Infrastructure.application_secret_value("shop/production/POSTGRES_PASSWORD")

    # A first deploy that fails at the address leaves the app by hand answering, through its own tunnel again.
    failed = DeployWorld.start!(world)
    DeployWorld.advance(failed)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(failed, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    DeployWorld.advance(failed)
    assert DeployWorld.records(world) == %{@hostname => own <> ".cfargotunnel.com"}
    assert DeployWorld.advance(failed, DateTime.add(DateTime.utc_now(), 601)) == :ended
    DeployWorld.change(world, &%{&1 | down: false})
    assert DeployWorld.records(world) == %{@hostname => "tunhand.cfargotunnel.com"}
    assert %{"proxied" => true, "ttl" => 1, "comment" => "Symphony: shop/production"} = DeployWorld.outside(world).records["rec7"]

    # So does one whose switch Cloudflare made and did not answer.
    cut = DeployWorld.start!(world)
    DeployWorld.advance(cut)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(cut, "started")]})
    made = fn -> DeployWorld.change(world, &put_in(&1, [:records, "rec7", "content"], own <> ".cfargotunnel.com")) end
    DeployWorld.change(world, &Map.put(&1, :before, {"/accounts/a1/cfd_tunnel/#{own}/configurations", made}))
    DeployWorld.refuse(world, "PATCH", "/zones/z1/dns_records/rec7", 400)
    assert DeployWorld.advance(cut) == :wait
    assert DeployWorld.records(world) == %{@hostname => own <> ".cfargotunnel.com"}
    DeployWorld.refuse(world, "PATCH", "/zones/z1/dns_records/rec7", nil)
    assert DeployWorld.advance(cut, DateTime.add(DateTime.utc_now(), 10)) == :ended
    assert DeployWorld.records(world) == %{@hostname => "tunhand.cfargotunnel.com"}
    assert %{"hostname" => @hostname, "service" => "http://site:3000"} = Enum.at(DeployWorld.outside(world).ingress[own], 1)

    # One whose way back is refused, then one that goes live: what fails after it goes back to that one's tunnel.
    stuck = DeployWorld.start!(world)
    DeployWorld.advance(stuck)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(stuck, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    DeployWorld.advance(stuck)
    DeployWorld.refuse(world, "PATCH", "/zones/z1/dns_records/rec7", 400)
    assert DeployWorld.advance(stuck, DateTime.add(DateTime.utc_now(), 601)) == :wait
    DeployWorld.refuse(world, "PATCH", "/zones/z1/dns_records/rec7", nil)
    DeployWorld.change(world, &%{&1 | down: false})

    DeployWorld.finish!(world, DeployWorld.start!(world))
    assert DeployWorld.records(world) == %{@hostname => own <> ".cfargotunnel.com"}

    DeployWorld.commit!(world.upstream, "Broken")
    later = DeployWorld.start!(world)
    DeployWorld.advance(later)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(later, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    DeployWorld.advance(later)
    assert DeployWorld.advance(later, DateTime.add(DateTime.utc_now(), 601)) == :ended
    assert DeployWorld.records(world) == %{@hostname => own <> ".cfargotunnel.com"}
  end

  test "an app by hand the host can't remove, or data it can't keep, is said on the environment until it can", world do
    {:ok, adopted} = adopt(world)
    DeployWorld.finish!(world, DeployWorld.start!(world))
    assert %{status: "live", cause: nil} = DeployWorld.environment(world)

    kept = %{"project" => @data, "state" => "kept"}
    for _pass <- 1..2, do: DeployWorld.report!(world.host, %{"adopted" => [%{"project" => @app, "state" => "failed", "error" => "site: no such signal."}, kept]})
    assert %{status: "live", cause: "The old copy of the site could not be removed: site: no such signal."} = DeployWorld.environment(world)
    assert %{state: "replaced", trouble: "The old copy of the site could not be removed: site: no such signal."} = DeployWorld.deploy(adopted.id)

    assert [%{payload: %{cause: "The old copy of the site could not be removed: site: no such signal.", deploy_state: "replaced"}}] =
             Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.deploy_trouble"))

    DeployWorld.report!(world.host, %{"adopted" => [%{"project" => @app, "state" => "removed"}, kept]})
    assert %{status: "live", cause: nil} = DeployWorld.environment(world)
    DeployWorld.report!(world.host, %{"adopted" => [%{"project" => @data, "state" => "failed"}]})
    assert DeployWorld.environment(world).cause == "The data that was taken over could not be started: the host gave no reason."
    DeployWorld.report!(world.host, %{"adopted" => [kept]})
    assert DeployWorld.environment(world).cause == nil
  end

  test "a data service switched on that was not taken over is not deployed: nothing runs it", world do
    without(world, @data, "redis")
    DeployWorld.save_unchecked!(world, %{services: ["site", "api", "postgres"]})
    manifest = String.replace(DeployWorld.manifest(), "[postgres, redis]", "[postgres]")
    DeployWorld.commit!(world.upstream, manifest, "Without redis")
    {:ok, _adopted} = adopt(world)
    DeployWorld.commit!(world.upstream, DeployWorld.manifest(), "With redis again")

    assert Deploys.plan(world.environment_id) ==
             {:error, {:cannot_deploy, [%{message: "The app needs redis, and shop-production, the data that was taken over, has none.", fix: nil}]}}
  end

  test "a site by hand is taken over with its database and Redis only: file storage is no part of it, and no deploy adds it", world do
    DeployWorld.commit!(world.upstream, DeployWorld.file_storage_manifest(), "With files")
    DeployWorld.save_unchecked!(world, %{services: ["site", "api", "postgres", "redis", "file-storage"]})
    refute inspect(read!(world)) =~ "file-storage"
    {:ok, _adopted} = adopt(world)

    assert Deploys.plan(world.environment_id) ==
             {:error, {:cannot_deploy, [%{message: "The app needs file-storage, and shop-production, the data that was taken over, has none.", fix: nil}]}}
  end

  defp set_host!(world, changes) do
    {:ok, _host, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, world.host.id, changes, DateTime.utc_now()), do: {:ok, host, []}) end)
  end

  defp refusal(world, digest \\ "any") do
    assert {:error, {:cannot_adopt, [sentence]}} = Adoption.read(world.environment_id, @app)
    assert claim(world, digest) == {:error, {:cannot_adopt, [sentence]}}
    sentence
  end

  test "an address that is not on a tunnel, or that Cloudflare does not say", world do
    DeployWorld.change(world, &put_in(&1, [:records, "rec7", "content"], "elsewhere.example"))
    assert refusal(world) == "shop.example.com points at elsewhere.example, not at a Cloudflare tunnel."
    DeployWorld.change(world, &%{&1 | records: %{}})
    assert refusal(world) == "shop.example.com has no CNAME to a Cloudflare tunnel."
    DeployWorld.refuse(world, "GET", "/zones/z1/dns_records", 403)
    assert refusal(world) =~ "403"
    Infrastructure.Secrets.Store.delete(world.account.credential_secret_id)
    assert is_binary(refusal(world))
    DeployWorld.save_unchecked!(world, %{services: ["site", "postgres", "redis"], addresses: %{}})
    assert refusal(world) == "The environment must have one address, the site's."
  end

  test "a host that is too old, answers otherwise or is away", world do
    change_facts(world, [], [%{"name" => "x"}])
    assert refusal(world) == "The host's answer could not be read."
    stop_supervised!(Task)
    assert refusal(world) == "The host is not connected."
    set_host!(world, %{last_report: %{}})
    assert refusal(world) == "The agent on pc is too old to take a project over: it updates itself within minutes."
    set_host!(world, %{})
    :ok = Store.write(fn -> {Store.delete(Host, world.host.id), []} |> then(fn {:ok, events} -> {:ok, :deleted, events} end) end) |> elem(0) |> then(fn :ok -> :ok end)
    assert refusal(world) == "The environment's host is gone: choose another."
  end

  test "one under way waits for a host that is away, as after a restart of Symphony, and not for ever", world do
    {:ok, deploy} = claim(world)
    stop_supervised!(Task)
    for minutes <- [0, 9], do: assert(DeployWorld.advance(deploy, DateTime.add(DateTime.utc_now(), minutes * 60)) == :wait)
    assert %{state: "running"} = DeployWorld.deploy(deploy.id)
    {facts, host_id, test} = {world.facts, world.host.id, self()}
    start_supervised!({Task, fn -> agent(host_id, facts, test) end})
    assert_receive :connected
    assert DeployWorld.advance(deploy) == :ended
    assert %{state: "live"} = DeployWorld.deploy(deploy.id)
  end

  test "a host that stays away gives the adoption up with its cause", world do
    {:ok, deploy} = claim(world)
    stop_supervised!(Task)
    assert DeployWorld.advance(deploy, DateTime.add(DateTime.utc_now(), 601)) == :ended
    assert %{state: "failed", cause: "The host is not connected."} = DeployWorld.deploy(deploy.id)
  end

  test "an environment that is unknown or deployed already", world do
    assert Adoption.read("env_none", @app) == {:error, {:not_found, "env_none"}}
    {:ok, _adopted} = adopt(world)
    assert refusal(world) == "The environment is deployed already."
  end

  test "a password or a token that does not come stops it before anything that serves is touched", world do
    digest = read!(world).digest
    before = DeployWorld.outside(world).records
    Agent.update(world.facts, &%{&1 | passwords: {:error, "no file"}})
    assert world |> adopt(digest) |> gave_up() == "The host could not read it: no file."
    Agent.update(world.facts, &%{&1 | passwords: %{"postgres" => "x"}})
    assert world |> adopt(digest) |> gave_up() == "The host did not give every password."
    Agent.update(world.facts, &%{&1 | passwords: @passwords})
    DeployWorld.refuse(world, "GET", "/accounts/a1/cfd_tunnel/tunhand/token", 403)
    assert world |> adopt(digest) |> gave_up() =~ "403"
    assert DeployWorld.outside(world).records == before
    assert DeployWorld.host(world).tunnel == nil

    DeployWorld.refuse(world, "GET", "/accounts/a1/cfd_tunnel/tunhand/token", nil)
    on_exit(fn -> :mnesia.change_table_access_mode(Infrastructure.Secret.table(), :read_write) end)
    {:atomic, :ok} = :mnesia.change_table_access_mode(Infrastructure.Secret.table(), :read_only)
    assert world |> adopt(digest) |> gave_up() |> is_binary()
    assert DeployWorld.outside(world).records == before
  end

  defp gave_up({:ok, %{state: "failed", cause: cause}}), do: cause
end
