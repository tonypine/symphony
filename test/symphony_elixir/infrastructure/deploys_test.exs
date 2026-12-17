defmodule SymphonyElixir.Infrastructure.DeploysTest do
  # A deploy's whole way through stand-ins of everything outside Symphony (`SymphonyElixir.DeployWorld`):
  # each stage, what a failure of it leaves, and what survives a restart, which is all in the row.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{CommandStream, Compose, Deploy, Deploys, Secret, Store}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault

  @hostname DeployWorld.hostname()

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  defp later(seconds), do: DateTime.add(DateTime.utc_now(), seconds)
  defp states(deploy), do: for(step <- Deploys.steps(DeployWorld.deploy(deploy.id)), do: {step["title"], step["state"]})
  defp manifest(world), do: elem(Infrastructure.manifest_for_host(world.host.id), 1)
  defp ingress(world), do: DeployWorld.outside(world).ingress |> Map.values() |> List.first()
  defp services(world), do: for(%{"service" => "http://" <> _ = service} <- ingress(world) || [], do: service)
  defp upstream(deploy), do: deploy.plan["public"]["upstream"]

  defp events(type), do: Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure." <> type))

  test "saving starts nothing; the first deploy makes the tunnel, waits for its host, switches the address and is live once that answers", world do
    assert %{projects: [], deploys: [], networks: []} = manifest(world)
    assert DeployWorld.listen(world.host) == []

    deploy = DeployWorld.start!(world)
    assert %{state: "running", stage: "tunnel", started_by: "tony", kind: "deploy"} = deploy
    # Nothing is on the host before its tunnel is there.
    assert %{projects: [], deploys: []} = manifest(world)

    assert DeployWorld.advance(deploy) == :wait
    assert_receive {CommandStream, :command, %{type: "environments.changed"}}
    assert DeployWorld.host(world).tunnel == %{"id" => "tun1", "account_id" => "a1", "domain_provider_account_id" => world.account.id}
    assert DeployWorld.outside(world).tunnels == %{"tun1" => "symphony-host-#{world.host.id}"}

    given = manifest(world)
    assert Enum.map(given.projects, & &1["name"]) == ["shop-production", "symphony_edge"]
    assert given.networks == ["symphony_edge"]
    assert given.reserved_memory_mb > 0
    assert [%{"id" => id, "data" => "shop-production", "images" => [_api, _site], "migration" => "migrate-" <> _, "project" => %{"name" => "shop-production-" <> _}}] = given.deploys
    assert id == deploy.id
    assert hd(given.deploys)["state"] == "running"
    assert Infrastructure.agent_secret(world.host.id, "@symphony/tunnel:#{world.host.id}") == {:ok, "token-of-tun1"}
    {:ok, password} = Infrastructure.agent_secret(world.host.id, "shop/production/POSTGRES_PASSWORD")
    assert Infrastructure.agent_secret(world.host.id, "shop/production/DATABASE_URL") == {:ok, "postgres://app:#{password}@postgres:5432/app"}
    refute inspect(given, limit: :infinity, printable_limit: :infinity) =~ password
    assert states(deploy) |> Enum.take(2) == [{"Make the host reachable", "done"}, {"Download the new version", "current"}]

    # Nothing was made public yet.
    assert DeployWorld.records(world) == %{}

    DeployWorld.report!(world.host, %{
      "deploys" => [DeployWorld.said(deploy, "running", %{"steps" => [%{"name" => "pull", "state" => "done", "seconds" => 9}, %{"name" => "data", "state" => "running"}]})]
    })

    assert states(deploy) |> Enum.slice(1, 3) == [{"Download the new version", "done"}, {"Connect to the data", "current"}, {"Update the database", "pending"}]
    assert DeployWorld.advance(deploy) == :wait

    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    assert DeployWorld.advance(deploy) == :wait
    assert DeployWorld.records(world) == %{@hostname => "tun1.cfargotunnel.com"}
    assert services(world) == [upstream(deploy)]
    # The address may reach it from here on: the host is never to take it down.
    assert [%{"state" => "started"}] = manifest(world).deploys
    # The tunnel knew the address before any name pointed at it.
    written = for {method, path} when method != "GET" <- DeployWorld.outside(world).calls, do: {method, path |> String.split("/") |> List.last()}
    assert Enum.take(written, -2) == [{"PUT", "configurations"}, {"POST", "dns_records"}]

    # Three answers in a row, and one that fails starts the count again.
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.change(world, &%{&1 | health: 503})
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.change(world, &%{&1 | health: 200})
    assert DeployWorld.advance(deploy) == :wait
    assert DeployWorld.advance(deploy) == :wait
    assert %{state: "running"} = DeployWorld.deploy(deploy.id)
    assert DeployWorld.advance(deploy) == :ended

    assert %{state: "live", cause: nil, migration_output: "1 migration", finished_at: at} = DeployWorld.deploy(deploy.id)
    assert is_binary(at)
    assert Enum.all?(states(deploy), &(elem(&1, 1) == "done"))
    assert %{status: "live", steps: nil, applied_revision_id: applied} = DeployWorld.environment(world)
    assert applied == world.revision.id
    assert Deploys.unfinished() == []
    assert length(events("deploy_started")) == 1
    assert [%{payload: %{state: "live", commit: commit}}] = events("deploy_finished")
    assert commit == deploy.commit
    refute inspect(Infrastructure.events(), limit: :infinity, printable_limit: :infinity) =~ password
  end

  test "the next version runs beside the live one, which serves until the address answers the new one", world do
    first = DeployWorld.start!(world)
    DeployWorld.finish!(world, first)
    commit = DeployWorld.commit!(world.upstream, "Second version")

    {:ok, plan} = Infrastructure.plan_deploy(world.environment_id)
    assert %{"commit" => ^commit, "title" => "Second version"} = plan
    assert [%{"what" => "api", "from" => from, "to" => to}, %{"what" => "site"}, %{"what" => "migration", "to" => "bin/migrate up"}] = plan["changes"]
    assert from != to

    second = DeployWorld.start!(world)
    assert DeployWorld.advance(second) == :wait
    assert Enum.map(manifest(world).deploys, & &1["id"]) == [first.id, second.id]
    assert services(world) == [upstream(first)]

    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")]})
    assert DeployWorld.advance(second) == :wait
    assert services(world) == [upstream(second)]
    for _answer <- 1..2, do: assert(DeployWorld.advance(second) == :wait)
    assert DeployWorld.advance(second) == :ended

    assert %{state: "replaced"} = DeployWorld.deploy(first.id)
    assert Enum.map(manifest(world).deploys, & &1["id"]) == [second.id]
    assert map_size(DeployWorld.outside(world).tunnels) == 1
  end

  test "a failed migration keeps the live version: its step and its own words are on the deploy, and the new one is taken off the host", world do
    first = DeployWorld.start!(world)
    DeployWorld.finish!(world, first)
    DeployWorld.commit!(world.upstream, "Breaks")
    second = DeployWorld.start!(world)
    assert DeployWorld.advance(second) == :wait

    failed = %{
      "steps" => [%{"name" => "pull", "state" => "done"}, %{"name" => "data", "state" => "done"}, %{"name" => "migrate", "state" => "failed", "seconds" => 1}],
      "error" => "the migration ended with status 1",
      "output" => "column does not exist",
      "migration_output" => "column does not exist"
    }

    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "failed", failed)]})
    assert DeployWorld.advance(second) == :ended

    assert %{state: "failed", cause: "the migration ended with status 1", output: "column does not exist"} = DeployWorld.deploy(second.id)
    assert states(second) |> Enum.drop(3) == [{"Update the database", "failed"}, {"Start the new version", "pending"}, {"Send visitors to the new version", "pending"}]
    assert %{status: "failed", cause: "the migration ended with status 1"} = DeployWorld.environment(world)
    assert %{state: "live"} = DeployWorld.deploy(first.id)
    assert Enum.map(manifest(world).deploys, & &1["id"]) == [first.id]
    # The environment's data stays what it was, though the last deploy failed.
    assert "shop-production" in Enum.map(manifest(world).projects, & &1["name"])
    assert services(world) == [upstream(first)]
    assert [%{payload: %{cause: "the migration ended with status 1"}}] = Enum.filter(events("deploy_finished"), &(&1.payload.state == "failed"))
  end

  test "the address is not switched before Symphony's own connector is connected, and then says so", world do
    DeployWorld.change(world, &put_in(&1, [:records, "rec9"], %{"name" => @hostname, "type" => "CNAME", "content" => "elsewhere", "comment" => "Symphony: shop/production"}))
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    unconnected = %{"deploys" => [DeployWorld.said(deploy, "started")], "services" => %{Infrastructure.Compose.connector() => "unhealthy"}}
    DeployWorld.report!(world.host, unconnected)
    for _asked <- 1..5, do: assert(DeployWorld.advance(deploy) == :wait)
    assert %{state: "running", stage: "address"} = DeployWorld.deploy(deploy.id)
    assert DeployWorld.records(world) == %{@hostname => "elsewhere"}
    assert ingress(world) == nil

    # Nothing was switched, so nothing is put back.
    asked = length(DeployWorld.outside(world).calls)
    assert DeployWorld.advance(deploy, later(601)) == :ended
    assert %{state: "failed", stage: nil, cause: cause} = DeployWorld.deploy(deploy.id)
    assert cause == "shop.tp.dev.br was not switched to the new version: the connector on pc has no connection to Cloudflare."
    assert length(DeployWorld.outside(world).calls) == asked
    assert states(deploy) |> List.last() == {"Send visitors to the new version", "failed"}
  end

  test "the new version has its whole time to answer from when the address was switched", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    unconnected = %{"deploys" => [DeployWorld.said(deploy, "started")], "services" => %{}}
    DeployWorld.report!(world.host, unconnected)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{unconnected | "services" => %{Infrastructure.Compose.connector() => "healthy"}})
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(deploy, later(500)) == :wait
    assert DeployWorld.advance(deploy, later(700)) == :wait
    assert %{state: "running"} = DeployWorld.deploy(deploy.id)
    assert DeployWorld.advance(deploy, later(1102)) == :ended
    assert %{state: "failed"} = DeployWorld.deploy(deploy.id)
  end

  test "a connector counts only by what its host read of it since the address step, and since the switch", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    said = &%{"deploys" => [DeployWorld.said(deploy, "started")], "services_age_ms" => &1}
    move = fn -> Deploys.advance(deploy.id, DateTime.utc_now()) end
    DeployWorld.report!(world.host, said.(0))
    {:ok, pending} = CommandStream.connect(world.host.id, nil)
    for %{id: id} <- pending, do: {:ok, _command} = CommandStream.ack(world.host.id, id)
    assert move.() == :again
    assert %{stage: "address"} = DeployWorld.deploy(deploy.id)
    # The host is asked to read its connector again at once, here and at the switch.
    assert_receive {CommandStream, :command, %{type: "environments.changed", id: id}}
    {:ok, _command} = CommandStream.ack(world.host.id, id)

    # Healthy, as it was before: by the report that came earlier, by one that repeats an old reading, by one of an
    # agent that says no time.
    assert move.() == :wait

    for old <- [said.(60_000), Map.delete(said.(0), "services_age_ms")] do
      DeployWorld.report!(world.host, old)
      assert move.() == :wait
    end

    assert ingress(world) == nil
    DeployWorld.report!(world.host, said.(0))
    assert move.() == :again
    assert move.() == :wait
    assert ingress(world) != nil
    assert_receive {CommandStream, :command, %{type: "environments.changed"}}

    # The address answers, and what was read before the switch counts no more.
    assert move.() == :wait
    assert %{address: %{"answers" => 0}} = DeployWorld.deploy(deploy.id)

    for answers <- 1..2 do
      DeployWorld.report!(world.host, said.(0))
      assert move.() == :wait
      assert %{address: %{"answers" => ^answers}} = DeployWorld.deploy(deploy.id)
    end

    # A silent host's word is no word.
    assert Deploys.advance(deploy.id, later(400)) == :wait
    assert %{state: "running", address: %{"answers" => 0}} = DeployWorld.deploy(deploy.id)
    assert Deploys.advance(deploy.id, later(700)) == :again
    assert Deploys.advance(deploy.id, later(700)) == :ended
    assert %{cause: "shop.tp.dev.br does not answer the new version: pc does not answer."} = DeployWorld.deploy(deploy.id)
  end

  test "a host that says no new word of its connector has the deploy fail for it", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    assert Deploys.advance(deploy.id, DateTime.utc_now()) == :again
    {:ok, _long_there, []} = Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, deploy.id, %{stage_at: DateTime.to_iso8601(later(-700))}, later(0)), do: {:ok, deploy, []}) end)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")], "services_age_ms" => 3_600_000})
    assert Deploys.advance(deploy.id, DateTime.utc_now()) == :ended
    assert %{state: "failed", cause: cause} = DeployWorld.deploy(deploy.id)
    assert cause == "shop.tp.dev.br was not switched to the new version: pc has not said how its connector to Cloudflare is."
  end

  test "a live site's record stays when an earlier failed deploy never put the address back and a later one fails", world do
    first = DeployWorld.start!(world)
    assert DeployWorld.advance(first) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(first, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(first) == :wait
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 500)
    assert DeployWorld.advance(first, later(601)) == :wait

    DeployWorld.change(world, &%{&1 | down: false})
    DeployWorld.finish!(world, DeployWorld.start!(world))
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", nil)
    live = DeployWorld.records(world)
    assert map_size(live) == 1

    DeployWorld.commit!(world.upstream, "Broken")
    third = DeployWorld.start!(world)
    assert DeployWorld.advance(third) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(third, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(third) == :wait
    assert DeployWorld.advance(third, later(601)) == :ended
    assert %{state: "failed"} = DeployWorld.deploy(third.id)
    assert DeployWorld.records(world) == live
    assert DeployWorld.advance(first, later(620)) == :ended
    assert DeployWorld.records(world) == live
  end

  test "an address whose connector goes after the switch is not live, whatever answers", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")], "services" => %{}})
    for _asked <- 1..5, do: assert(DeployWorld.advance(deploy) == :wait)
    assert DeployWorld.advance(deploy, later(601)) == :ended
    assert %{state: "failed", cause: cause} = DeployWorld.deploy(deploy.id)
    assert cause == "shop.tp.dev.br does not answer the new version: the connector on pc has no connection to Cloudflare."
    assert DeployWorld.records(world) == %{}
  end

  test "an address whose record can't be read is not switched", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    DeployWorld.refuse(world, "GET", "/zones/z1/dns_records", 500)
    assert DeployWorld.advance(deploy) == :ended
    assert %{state: "failed", cause: "Cloudflare answered with an error (500)" <> _} = DeployWorld.deploy(deploy.id)
    assert ingress(world) == nil
  end

  test "a record a failed first deploy made goes with the next one that fails", world do
    first = DeployWorld.start!(world)
    assert DeployWorld.advance(first) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(first, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(first) == :wait
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 500)
    assert DeployWorld.advance(first, later(601)) == :wait

    second = DeployWorld.start!(world)
    assert DeployWorld.advance(second) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")]})
    assert DeployWorld.advance(second) == :wait
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", nil)
    # The address is the second one's now, so the first leaves it.
    assert DeployWorld.advance(first, later(620)) == :ended
    assert map_size(DeployWorld.records(world)) == 1
    assert DeployWorld.advance(second, later(1300)) == :ended
    assert DeployWorld.records(world) == %{}
  end

  test "a record taken over from a failed deploy goes though the connector never came back", world do
    first = DeployWorld.start!(world)
    assert DeployWorld.advance(first) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(first, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(first) == :wait
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 500)
    assert DeployWorld.advance(first, later(601)) == :wait

    second = DeployWorld.start!(world)
    assert DeployWorld.advance(second) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")]})
    # The host's stage ends, then, with the connector read since, the record of now is kept.
    assert Deploys.advance(second.id, DateTime.utc_now()) == :again
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")], "services_age_ms" => 0})
    assert Deploys.advance(second.id, DateTime.utc_now()) == :again
    assert %{address: %{"before" => nil}} = DeployWorld.deploy(second.id)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")], "services" => %{}})
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", nil)
    assert DeployWorld.advance(first, later(620)) == :ended
    assert map_size(DeployWorld.records(world)) == 1
    assert DeployWorld.advance(second, later(1300)) == :ended
    assert %{state: "failed", stage: nil, cause: "shop.tp.dev.br was not switched to the new version: " <> _} = DeployWorld.deploy(second.id)
    assert DeployWorld.records(world) == %{}
  end

  test "what Cloudflare refuses after a deploy ended is asked again less and less often", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 500)
    tries = fn -> Enum.count(DeployWorld.outside(world).calls, &(elem(&1, 0) == "DELETE")) end

    for second <- 601..1200, do: assert(DeployWorld.advance(deploy, later(second)) == :wait)
    # After 5 seconds, then 10, 20, 40, 80, 160 and 300.
    assert tries.() == 7
    for second <- 1201..1500, do: assert(DeployWorld.advance(deploy, later(second)) == :wait)
    assert tries.() == 8
    assert DeployWorld.environment(world).cause =~ ~r/The address is not back on the old version yet: .*\(500\).*\. Symphony tries again by itself\.$/

    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", nil)
    assert DeployWorld.advance(deploy, later(1900)) == :ended
    assert %{retry: nil, trouble: nil, stage: nil} = DeployWorld.deploy(deploy.id)
  end

  test "an address that never answers the new version goes back to the old one before that is taken away", world do
    first = DeployWorld.start!(world)
    DeployWorld.finish!(world, first)
    DeployWorld.commit!(world.upstream, "Down")
    second = DeployWorld.start!(world)
    assert DeployWorld.advance(second) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(second) == :wait
    assert DeployWorld.advance(second, later(60)) == :wait

    # Cloudflare does not take the way back at once: the new version stays up until it does.
    DeployWorld.refuse(world, "PUT", "/accounts/a1/cfd_tunnel/tun1/configurations", 500)
    assert DeployWorld.advance(second, later(601)) == :wait
    assert %{state: "failed", stage: "undo", trouble: "The address is not back on the old version yet: " <> refused} = DeployWorld.deploy(second.id)
    assert refused =~ "500"
    assert DeployWorld.advance(second, later(605)) == :wait
    assert %{status: "failed", cause: cause} = DeployWorld.environment(world)
    assert cause == "shop.tp.dev.br does not answer the new version: it answered 502. The address is not back on the old version yet: " <> refused
    assert [%{payload: %{cause: "The address is not back on the old version yet: " <> _, deploy_state: "failed"}}] = events("deploy_trouble")
    assert [%{id: id}] = Deploys.unfinished()
    assert id == second.id
    assert [%{"state" => "started"}, %{"state" => "started"}] = manifest(world).deploys
    DeployWorld.refuse(world, "PUT", "/accounts/a1/cfd_tunnel/tun1/configurations", nil)
    assert DeployWorld.advance(second, later(610)) == :ended

    assert %{state: "failed", stage: nil, trouble: nil, cause: "shop.tp.dev.br does not answer the new version: it answered 502." = cause} = DeployWorld.deploy(second.id)
    assert %{status: "failed", cause: ^cause} = DeployWorld.environment(world)
    assert Enum.map(manifest(world).deploys, & &1["id"]) == [first.id]
    assert services(world) == [upstream(first)]
    assert DeployWorld.records(world) == %{@hostname => "tun1.cfargotunnel.com"}
    assert states(second) |> List.last() == {"Send visitors to the new version", "failed"}
  end

  test "a first deploy that fails at the address leaves no DNS record", world do
    deploy = DeployWorld.start!(world)
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    assert DeployWorld.advance(deploy) == :wait
    assert map_size(DeployWorld.records(world)) == 1
    assert DeployWorld.advance(deploy, later(601)) == :ended
    assert DeployWorld.records(world) == %{}
    assert ingress(world) == [%{"service" => "http_status:404"}]
  end

  test "a record taken away while the address is waited for is the cause the deploy says", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.change(world, &%{&1 | records: %{}})
    assert DeployWorld.advance(deploy, later(601)) == :ended
    assert %{state: "failed", cause: "shop.tp.dev.br does not answer the new version: no DNS record yet."} = DeployWorld.deploy(deploy.id)
  end

  test "a record someone made meanwhile is never overwritten: the deploy fails and it stays", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.change(world, &put_in(&1, [:records, "rec9"], %{"name" => @hostname, "type" => "A", "content" => "192.0.2.1"}))
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    assert DeployWorld.advance(deploy) == :ended
    assert %{state: "failed", cause: cause} = DeployWorld.deploy(deploy.id)
    assert cause =~ "Symphony didn't make"
    assert DeployWorld.records(world) == %{@hostname => "192.0.2.1"}
  end

  test "a tunnel Cloudflare refuses fails the deploy before anything is on the host", world do
    DeployWorld.refuse(world, "GET", "/accounts/a1/cfd_tunnel", 403)
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :ended
    assert %{state: "failed", cause: cause} = DeployWorld.deploy(deploy.id)
    assert cause =~ "403"
    assert hd(states(deploy)) == {"Make the host reachable", "failed"}
    assert %{deploys: [], projects: []} = manifest(world)
  end

  test "a domain account whose credential is gone fails the deploy at its tunnel", world do
    deploy = DeployWorld.start!(world)
    Vault.delete(world.account.credential_secret_id)
    assert DeployWorld.advance(deploy) == :ended
    assert %{state: "failed"} = DeployWorld.deploy(deploy.id)
  end

  test "an environment with no address is live once its host started it", world do
    DeployWorld.save!(world, %{domain: nil})
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    assert DeployWorld.host(world).tunnel == nil
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    assert DeployWorld.advance(deploy) == :ended
    assert %{state: "live"} = DeployWorld.deploy(deploy.id)
    assert states(deploy) |> Enum.map(&elem(&1, 0)) == ["Download the new version", "Connect to the data", "Update the database", "Start the new version"]
  end

  test "a changed address answers before the old one's record goes, and a refusal to remove it is tried again", world do
    DeployWorld.finish!(world, DeployWorld.start!(world))
    DeployWorld.save!(world, %{domain: %{"name" => "new.tp.dev.br", "domain_provider_account_id" => world.account.id}})
    second = DeployWorld.start!(world)
    assert DeployWorld.advance(second) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")]})
    assert DeployWorld.advance(second) == :wait
    assert Map.keys(DeployWorld.records(world)) == ["new.tp.dev.br", @hostname]
    assert length(services(world)) == 2

    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 500)
    for _answer <- 1..3, do: assert(DeployWorld.advance(second) == :wait)
    assert %{state: "live", cleanup: [_old], trouble: "The old address is not removed yet: " <> refused = trouble} = DeployWorld.deploy(second.id)
    assert refused =~ "500"
    assert %{status: "live", cause: ^trouble} = DeployWorld.environment(world)
    assert [%{payload: %{cause: ^trouble}}] = events("deploy_trouble")
    assert [%{id: id}] = Deploys.unfinished()
    assert id == second.id
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", nil)
    assert DeployWorld.advance(second, later(6)) == :ended
    assert Map.keys(DeployWorld.records(world)) == ["new.tp.dev.br"]
    assert services(world) == [upstream(second)]
    assert %{status: "live", cause: nil} = DeployWorld.environment(world)
    assert DeployWorld.advance(second) == :ended
  end

  test "an address that can't be put back keeps no other deploy waiting, and is not taken from the next one", world do
    first = DeployWorld.start!(world)
    assert DeployWorld.advance(first) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(first, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(first) == :wait
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 500)
    assert DeployWorld.advance(first, later(601)) == :wait
    assert %{state: "failed", stage: "undo"} = DeployWorld.deploy(first.id)

    DeployWorld.change(world, &%{&1 | down: false})
    DeployWorld.commit!(world.upstream, "Works")
    second = DeployWorld.start!(world)
    assert DeployWorld.advance(second) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")]})
    assert DeployWorld.advance(second) == :wait
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", nil)
    assert DeployWorld.advance(first, later(620)) == :ended
    assert DeployWorld.records(world) == %{@hostname => "tun1.cfargotunnel.com"}
    assert services(world) == [upstream(second)]
    assert %{status: "applying"} = DeployWorld.environment(world)
    for _answer <- 1..3, do: DeployWorld.advance(second)
    assert %{state: "live"} = DeployWorld.deploy(second.id)
  end

  test "a domain account whose credential is gone before the address is switched leaves nothing to put back", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    Vault.delete(world.account.credential_secret_id)
    assert DeployWorld.advance(deploy) == :ended
    assert %{state: "failed", stage: nil} = DeployWorld.deploy(deploy.id)
  end

  test "a domain account whose credential goes while the address is switched is said until it is back", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    assert DeployWorld.advance(deploy) == :wait
    Vault.delete(world.account.credential_secret_id)
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(deploy, later(601)) == :wait
    assert %{state: "failed", stage: "undo", trouble: "The address is not back on the old version yet: " <> why} = DeployWorld.deploy(deploy.id)
    assert why =~ "Symphony tries again by itself."
  end

  test "what a failed step printed is kept when the runner reads the host's report before the deploy is brought to it", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    steps = [%{"name" => "pull", "state" => "done", "seconds" => 1}, %{"name" => "data", "state" => "failed", "seconds" => 2}]
    said = %{"id" => deploy.id, "state" => "failed", "steps" => steps, "error" => "the data is not healthy", "output" => "disk full"}

    {:ok, _host, []} =
      Store.write(fn -> with({:ok, host} <- Store.update(Infrastructure.Host, world.host.id, %{last_report: %{"deploys" => [said]}}, later(0)), do: {:ok, host, []}) end)

    assert DeployWorld.advance(deploy) == :ended
    assert %{state: "failed", cause: "the data is not healthy", output: "disk full"} = DeployWorld.deploy(deploy.id)
    assert {"Connect to the data", "failed"} in states(deploy)
  end

  test "a failure the host gives no reason for says so", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "failed")]})
    assert DeployWorld.advance(deploy) == :ended
    assert %{cause: "pc gave no reason."} = DeployWorld.deploy(deploy.id)
  end

  test "two hosts of one name have a tunnel each, and one Symphony did not make is not taken", world do
    DeployWorld.finish!(world, DeployWorld.start!(world))
    twin = DeployWorld.host!("pc")
    domain = %{"name" => "twin.tp.dev.br", "domain_provider_account_id" => world.account.id}
    {:ok, revision} = Infrastructure.save_environment("shop", "twin", %{DeployWorld.settings(world) | host_id: twin.id, domain: domain})
    name = "symphony-host-#{twin.id}"
    DeployWorld.change(world, &put_in(&1, [:tunnels, "tunx"], name))

    refused = DeployWorld.start!(%{world | environment_id: revision.environment_id})
    assert DeployWorld.advance(refused) == :ended
    assert DeployWorld.deploy(refused.id).cause == "Cloudflare has a tunnel named #{name} that Symphony has no record of making: delete it or rename it."

    # Made, its answer lost: it is the host's own at the next deploy.
    DeployWorld.change(world, &%{&1 | tunnels: Map.delete(&1.tunnels, "tunx")})
    DeployWorld.refuse(world, "POST", "/accounts/a1/cfd_tunnel", 502)
    cut = DeployWorld.start!(%{world | environment_id: revision.environment_id})
    assert DeployWorld.advance(cut) == :ended
    assert %{deploys: [], networks: []} = elem(Infrastructure.manifest_for_host(twin.id), 1)
    DeployWorld.refuse(world, "POST", "/accounts/a1/cfd_tunnel", nil)
    DeployWorld.change(world, &put_in(&1, [:tunnels, "tuny"], name))
    again = DeployWorld.start!(%{world | environment_id: revision.environment_id})
    assert DeployWorld.advance(again) == :wait
    assert DeployWorld.host(%{host: twin}).tunnel["id"] == "tuny"
    assert DeployWorld.host(world).tunnel["id"] == "tun1"
    DeployWorld.refuse(world, "GET", "/accounts/a1/cfd_tunnel", nil)
  end

  test "pressed twice it is one deploy; another commit on the same host waits for it to end", world do
    first = DeployWorld.start!(world)
    assert DeployWorld.start!(world).id == first.id
    DeployWorld.commit!(world.upstream, "Other")
    assert {:error, {:deploy_running, sentence} = reason} = Deploys.start(world.environment_id, %{commit: nil, by: nil})
    assert Infrastructure.refusal_message(reason) == sentence
    assert Deploys.plan("env_none") == {:error, {:not_found, "env_none"}}
  end

  test "a host silent for half an hour fails the deploy; one that still reports has longer", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    assert DeployWorld.advance(deploy, later(29 * 60)) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "running", %{"steps" => []})]})

    {:ok, _given_long_ago, []} =
      Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, deploy.id, %{stage_at: DateTime.to_iso8601(later(-3600))}, later(0)), do: {:ok, deploy, []}) end)

    assert DeployWorld.advance(deploy) == :wait
    assert DeployWorld.advance(deploy, later(31 * 60)) == :ended
    assert %{state: "failed", cause: "pc has not answered for 30 minutes."} = DeployWorld.deploy(deploy.id)
    # What the agent says of it afterwards changes nothing.
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    assert %{state: "failed"} = DeployWorld.deploy(deploy.id)
  end

  test "the pull credential is the host's only while it pulls for the deploy", world do
    deploy = DeployWorld.start!(world)
    assert Infrastructure.deploy_pull_credential(world.host.id, deploy.id) == {:error, :not_found}
    DeployWorld.advance(deploy)
    assert {:ok, %{"username" => "puller", "set_at" => set_at}} = Infrastructure.deploy_pull_credential(world.host.id, deploy.id)
    assert Infrastructure.deploy_pull_credential("hst_other", deploy.id) == {:error, :not_found}

    assert Infrastructure.refuse_deploy_pull_credential("hst_other", deploy.id, set_at) == {:error, :not_found}
    on_exit(fn -> :mnesia.change_table_access_mode(Secret.table(), :read_write) end)
    {:atomic, :ok} = :mnesia.change_table_access_mode(Secret.table(), :read_only)
    assert {:error, _not_stored} = Infrastructure.refuse_deploy_pull_credential(world.host.id, deploy.id, set_at)
    {:atomic, :ok} = :mnesia.change_table_access_mode(Secret.table(), :read_write)
    assert Infrastructure.refuse_deploy_pull_credential(world.host.id, deploy.id, set_at) == :ok
    assert Infrastructure.deploy_pull_credential(world.host.id, deploy.id) == {:error, :pull_credential_refused}
  end

  test "an environment that runs on a host stays on it when it is saved", world do
    DeployWorld.start!(world)
    other = DeployWorld.host!("other")
    assert {:error, {:environment_deployed, sentence} = reason} = Infrastructure.save_environment("shop", "production", Map.put(DeployWorld.settings(world), :host_id, other.id))
    assert sentence == "shop production runs on pc: Symphony can't move it to another host yet."
    assert Infrastructure.refusal_message(reason) == sentence
  end

  test "what a host says is read, shortened to its end, and what does not read is left out" do
    long = String.duplicate("a", 9_000) <> "é"
    deploy = %{"id" => "dep_1", "state" => "failed", "error" => "x", "output" => long, "steps" => [%{"name" => "pull", "state" => "done", "seconds" => "2"}, %{"name" => "other", "state" => "done"}]}
    said = Deploys.read_report([deploy, %{"id" => 1}, "x"], [%{"project" => "p", "state" => "kept", "other" => 1}, %{"project" => "p", "state" => "odd"}])

    assert %{deploys: [read], adopted: [%{"project" => "p", "state" => "kept"}]} = said
    assert read["steps"] == [%{"name" => "pull", "state" => "done", "seconds" => nil}]
    assert byte_size(read["output"]) <= 8_192 and String.valid?(read["output"])
    assert String.ends_with?(read["output"], "aé")
    assert Deploys.read_report(nil, nil) == %{deploys: [], adopted: []}
  end

  test "the health of the live version's services and of the data is what the host said of their containers", world do
    deploy = DeployWorld.finish!(world, DeployWorld.start!(world))
    project = deploy.plan["app"]["project"]["name"]
    site = Compose.app_service("site", deploy.id)
    DeployWorld.report!(world.host, %{"services" => %{"#{project}/#{site}" => "healthy", "shop-production/postgres" => "starting"}})

    [view] = Infrastructure.environments("shop")
    assert view.live.id == deploy.id
    assert Deploys.health(view.environment, view.live, view.host) == %{"site" => "healthy", "postgres" => "starting"}
    assert Deploys.health(view.environment, nil, view.host) == %{}
    assert Store.read(fn -> Deploys.of_environment(world.environment_id) end) |> Enum.map(& &1.id) == [deploy.id]
  end

  test "data that lost a password it was adopted with is never given a new one", world do
    {:ok, _environment, []} =
      Store.write(fn ->
        {:ok, environment} = Store.update(Infrastructure.Environment, world.environment_id, %{adopted_data: %{"project" => "shop-production", "services" => ["postgres", "redis"]}}, DateTime.utc_now())
        {:ok, environment, []}
      end)

    assert {:error, {:cannot_deploy, [%{message: "Symphony no longer holds shop/production/POSTGRES_PASSWORD and shop/production/REDIS_PASSWORD."}]}} =
             Deploys.start(world.environment_id, %{commit: nil, by: nil})
  end
end
