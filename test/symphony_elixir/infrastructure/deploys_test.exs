defmodule SymphonyElixir.Infrastructure.DeploysTest do
  # A deploy's whole way through stand-ins of everything outside Symphony (`SymphonyElixir.DeployWorld`):
  # each stage, what a failure of it leaves, and what survives a restart, which is all in the row.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}

  alias SymphonyElixir.Infrastructure.{
    CommandStream,
    Compose,
    Deploy,
    DeployAddresses,
    Deploys,
    EnvironmentDraft,
    EnvironmentRemoval,
    HostTunnel,
    Secret,
    Store
  }

  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault
  alias SymphonyElixir.RemoteRuns.RepoClone

  @hostname DeployWorld.hostname()
  @rules "/accounts/a1/cfd_tunnel/tun1/configurations"
  @records "/zones/z1/dns_records"

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  defp later(seconds), do: DateTime.add(DateTime.utc_now(), seconds)
  defp states(deploy), do: for(step <- Deploys.steps(DeployWorld.deploy(deploy.id)), do: {step["title"], step["state"]})
  defp manifest(world), do: elem(Infrastructure.manifest_for_host(world.host.id), 1)
  defp ingress(world), do: DeployWorld.outside(world).ingress |> Map.values() |> List.first()
  defp services(world), do: for(%{"service" => "http://" <> _ = service} <- ingress(world) || [], do: service)
  defp upstream(deploy), do: deploy.plan["public"]["upstream"]

  defp events(type), do: Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure." <> type))

  # Whether the live version reaches nobody, as the read API says it to the page.
  defp unanswered? do
    [view] = Infrastructure.environments(:all)
    Infrastructure.Payload.environment(view)["address_unanswered"]
  end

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
    assert states(deploy) |> Enum.take(2) == [{"Make the host reachable", "done"}, {"Download the version", "current"}]

    # Nothing was made public yet.
    assert DeployWorld.records(world) == %{}

    DeployWorld.report!(world.host, %{
      "deploys" => [DeployWorld.said(deploy, "running", %{"steps" => [%{"name" => "pull", "state" => "done", "seconds" => 9}, %{"name" => "data", "state" => "running"}]})]
    })

    assert states(deploy) |> Enum.slice(1, 3) == [{"Download the version", "done"}, {"Start postgres and redis", "current"}, {"Update the database", "pending"}]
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

    # Three answers in a row, asked soon after each other, and one that fails starts the count again.
    assert DeployWorld.advance(deploy) == :soon
    DeployWorld.change(world, &%{&1 | health: 503})
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.change(world, &%{&1 | health: 200})
    assert DeployWorld.advance(deploy) == :soon
    assert DeployWorld.advance(deploy) == :soon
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
    for _answer <- 1..2, do: assert(DeployWorld.advance(second) == :soon)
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

    assert states(second) |> Enum.drop(3) == [
             {"Send visitors to it", "pending"},
             {"Answers from outside", "pending"},
             {"Stop the old version", "pending"}
           ]

    assert Enum.take(states(second), 3) == [{"Download the version", "done"}, {"Update the database", "failed"}, {"Start it beside the live one", "pending"}]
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
    assert cause == "shop.example.com was not switched to the new version: the connector on pc has no connection to Cloudflare."
    assert length(DeployWorld.outside(world).calls) == asked
    assert Enum.take(states(deploy), -2) == [{"Connect the address", "failed"}, {"Answers from outside", "pending"}]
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
      assert move.() == :soon
      assert %{address: %{"answers" => ^answers}} = DeployWorld.deploy(deploy.id)
    end

    # A silent host's word is no word.
    assert Deploys.advance(deploy.id, later(400)) == :wait
    assert %{state: "running", address: %{"answers" => 0}} = DeployWorld.deploy(deploy.id)
    assert Deploys.advance(deploy.id, later(700)) == :again
    assert Deploys.advance(deploy.id, later(700)) == :ended
    assert %{cause: "shop.example.com does not answer the new version: pc does not answer."} = DeployWorld.deploy(deploy.id)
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
    assert cause == "shop.example.com was not switched to the new version: pc has not said how its connector to Cloudflare is."
  end

  test "a live site's record stays when an earlier failed deploy never put the address back and a later one fails", world do
    first = DeployWorld.start!(world)
    assert DeployWorld.advance(first) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(first, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(first) == :wait
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 400)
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
    assert cause == "shop.example.com does not answer the new version: the connector on pc has no connection to Cloudflare."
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
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 400)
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
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 400)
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
    assert %{state: "failed", stage: nil, cause: "shop.example.com was not switched to the new version: " <> _} = DeployWorld.deploy(second.id)
    assert DeployWorld.records(world) == %{}
  end

  test "what Cloudflare refuses after a deploy ended is asked again less and less often", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 400)
    tries = fn -> Enum.count(DeployWorld.outside(world).calls, &(elem(&1, 0) == "DELETE")) end

    for second <- 601..1200, do: assert(DeployWorld.advance(deploy, later(second)) == :wait)
    # After 5 seconds, then 10, 20, 40, 80, 160 and 300.
    assert tries.() == 7
    for second <- 1201..1500, do: assert(DeployWorld.advance(deploy, later(second)) == :wait)
    assert tries.() == 8
    assert DeployWorld.environment(world).cause =~ ~r/The address is not put back yet: .*\(400\).*\.$/
    # Nothing was live before it.
    refute unanswered?()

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
    DeployWorld.refuse(world, "PUT", "/accounts/a1/cfd_tunnel/tun1/configurations", 400)
    assert DeployWorld.advance(second, later(601)) == :wait
    assert %{state: "failed", stage: "undo", trouble: "The address is not put back yet: " <> refused} = DeployWorld.deploy(second.id)
    assert refused =~ "400"
    assert DeployWorld.advance(second, later(605)) == :wait
    assert %{status: "failed", cause: cause} = DeployWorld.environment(world)
    assert cause == "shop.example.com does not answer the new version: it answered 502. The address is not put back yet: " <> refused <> " shop.example.com answers 502 from outside."

    # The next try is kept before the address is asked, which may take its time.
    assert ["The address is not put back yet: " <> _, "shop.example.com answers 502 from outside."] = for(%{payload: payload} <- events("deploy_trouble"), do: payload.cause)

    assert [%{id: id}] = Deploys.unfinished()
    assert id == second.id
    # The old version is live, and its visitors get the one that failed.
    assert unanswered?()
    assert events("deploy_trouble_over") == []
    DeployWorld.change(world, &%{&1 | down: false})
    assert [%{"state" => "started"}, %{"state" => "started"}] = manifest(world).deploys
    DeployWorld.refuse(world, "PUT", "/accounts/a1/cfd_tunnel/tun1/configurations", nil)
    assert DeployWorld.advance(second, later(610)) == :ended

    assert %{state: "failed", stage: nil, trouble: nil, cause: "shop.example.com does not answer the new version: it answered 502." = cause} = DeployWorld.deploy(second.id)
    assert %{status: "failed", cause: ^cause} = DeployWorld.environment(world)
    refute unanswered?()
    # The deploy failed: nothing says that it was put right.
    outcomes = for %{payload: payload} <- events("deploy_trouble_over"), payload.deploy_id == id, do: payload.outcome
    assert outcomes == ["address_put_back", "changed"]
    refute Enum.any?(events("deploy_trouble_over"), &(&1.payload.outcome == "put_right"))
    assert Enum.map(manifest(world).deploys, & &1["id"]) == [first.id]
    assert services(world) == [upstream(first)]
    assert DeployWorld.records(world) == %{@hostname => "tun1.cfargotunnel.com"}
    assert Enum.take(states(second), -3) == [{"Send visitors to it", "done"}, {"Answers from outside", "failed"}, {"Stop the old version", "pending"}]
  end

  describe "a write whose answer is lost" do
    setup world do
      first = DeployWorld.finish!(world, DeployWorld.start!(world))
      DeployWorld.commit!(world.upstream, "Second version")
      second = DeployWorld.start!(world)
      assert DeployWorld.advance(second) == :wait
      DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")]})
      Map.merge(world, %{first: first, second: second})
    end

    # The deploy's time, 5 seconds a step as the runner's, `at` holding what happens at a second. At every step the
    # address must be on a version its host keeps up.
    defp pass(world, deploy, seconds, at \\ %{}) do
      for second <- Enum.take_every(seconds, 5) do
        if event = at[second], do: event.()
        moved = DeployWorld.advance(deploy, later(second))
        up = for %{"id" => id} <- manifest(world).deploys, do: upstream(DeployWorld.deploy(id))
        assert services(world) -- up == [], "after #{second} s the address is on a version that is down"
        moved
      end
    end

    defp puts(world), do: Enum.count(DeployWorld.outside(world).calls, &(&1 == {"PUT", @rules}))
    defp live?(deploy), do: DeployWorld.deploy(deploy.id).state == "live"

    test "a switch done and not answered goes on, and the old version stays while that write may still come", %{first: first, second: second} = world do
      before = puts(world)
      DeployWorld.lose(world, "PUT", @rules, :applied)
      assert DeployWorld.advance(second, later(0)) == :wait
      assert %{state: "running", stage: "address", cause: nil, address: address} = DeployWorld.deploy(second.id)
      refute address["switched"]
      pass(world, second, 5..115)
      # What was done is read, not done again.
      assert puts(world) == before + 1
      assert %{state: "running", address: %{"switched" => true, "late_until" => _until}} = DeployWorld.deploy(second.id)
      assert length(manifest(world).deploys) == 2
      pass(world, second, 120..130)
      assert live?(second)
      assert %{state: "replaced"} = DeployWorld.deploy(first.id)
      assert services(world) == [upstream(second)]
    end

    test "a switch that never came is made again", %{second: second} = world do
      DeployWorld.lose(world, "PUT", @rules, :never)
      pass(world, second, 0..130)
      assert live?(second)
      assert services(world) == [upstream(second)]
    end

    test "a switch Cloudflare never answers fails after two minutes, naming what was asked and how it failed", %{first: first, second: second} = world do
      lose = fn -> DeployWorld.lose(world, "PUT", @rules, :never) end
      pass(world, second, 0..115, Map.new(0..115, &{&1, lose}))
      assert %{state: "running"} = DeployWorld.deploy(second.id)
      lose.()
      assert DeployWorld.advance(second, later(121)) == :wait
      assert %{state: "failed", stage: "undo", cause: "Cloudflare gave no answer in 15 seconds when asked to configure the tunnel."} = DeployWorld.deploy(second.id)
      pass(world, second, 125..250)
      assert %{state: "failed", stage: nil, trouble: nil} = DeployWorld.deploy(second.id)
      assert Enum.map(manifest(world).deploys, & &1["id"]) == [first.id]
      assert services(world) == [upstream(first)]
    end

    test "a record that can't be read before the switch is read again, and nothing is put back when it never is", %{second: second} = world do
      lose = fn -> DeployWorld.lose(world, "GET", @records, :never) end
      lose.()
      assert DeployWorld.advance(second, later(0)) == :wait
      assert %{state: "running", address: %{"unanswered_since" => _since}} = DeployWorld.deploy(second.id)
      lose.()
      assert DeployWorld.advance(second, later(121)) == :ended
      assert %{state: "failed", stage: nil, cause: cause} = DeployWorld.deploy(second.id)
      assert cause == "Cloudflare gave no answer in 15 seconds when asked to read the DNS records of shop.example.com."
    end

    for {answer, outcome} <- [{"no answer", :late}, {"a 503", {503, :late}}, {"an answer that can't be read", {:unreadable, :late}}] do
      @outcome outcome
      test "a switch that got #{answer} and comes after the way back is put back before the failed version goes", %{first: first, second: second} = world do
        # Switched, and then not answering from outside, with the switch of another try still on its way.
        DeployWorld.lose(world, "PUT", @rules, @outcome)
        assert DeployWorld.advance(second, later(0)) == :wait
        # Refused at the next try: the way back begins at once, and Cloudflare takes it.
        DeployWorld.refuse(world, "PUT", @rules, 403)
        assert DeployWorld.advance(second, later(5)) == :wait
        DeployWorld.refuse(world, "PUT", @rules, nil)
        assert %{state: "failed", stage: "undo", cause: cause} = DeployWorld.deploy(second.id)
        assert cause =~ "403"
        pass(world, second, 10..60)
        assert services(world) == [upstream(first)]
        assert %{stage: "undo", trouble: "The address is back. Cloudflare gave no answer to a change of it" <> _} = DeployWorld.deploy(second.id)
        assert DeployWorld.environment(world).cause =~ "Symphony keeps the failed version up until"

        # All of it is in the rows: what runs next knows no more than them.
        assert [%{id: id}] = Deploys.unfinished()
        assert id == second.id
        pass(world, second, 65..115, %{65 => fn -> DeployWorld.land!(world) end})
        assert services(world) == [upstream(first)]
        assert length(manifest(world).deploys) == 2
        pass(world, second, 120..130)
        assert %{stage: nil, trouble: nil} = DeployWorld.deploy(second.id)
        assert Enum.map(manifest(world).deploys, & &1["id"]) == [first.id]
      end
    end

    # How often it is to change, in seconds: at each step, and at the worst moments, each time it is asked.
    for changes_every <- [5, 30] do
      @changes_every changes_every
      test "a site that comes and goes every #{changes_every} s while the way back is refused is asked every 30 s, and says little", %{second: second} = world do
        DeployWorld.change(world, &%{&1 | down: true})
        assert DeployWorld.advance(second, later(0)) == :wait
        DeployWorld.refuse(world, "PUT", @rules, 400)
        assert DeployWorld.advance(second, later(601)) == :wait
        said = fn -> length(events("deploy_trouble")) + length(events("deploy_trouble_over")) end
        asked_at = fn -> DeployWorld.deploy(second.id).address["asked_at"] end
        before = said.()

        asked =
          for seconds <- 5..300//5, reduce: [asked_at.()] do
            asked ->
              DeployWorld.change(world, &%{&1 | down: rem(div(seconds, @changes_every), 2) == 0})
              assert DeployWorld.advance(second, later(601 + seconds)) == :wait
              Enum.uniq([asked_at.() | asked])
          end

        # Never later than a try that comes between.
        assert length(asked) == 11
        assert said.() - before <= 10
      end
    end

    test "a switch nobody confirmed is no reason to read live while the site is down", %{second: second} = world do
      DeployWorld.lose(world, "PUT", @rules, :applied)
      assert DeployWorld.advance(second, later(0)) == :wait
      DeployWorld.change(world, &%{&1 | down: true})
      DeployWorld.refuse(world, "GET", @rules, 403)
      assert DeployWorld.advance(second, later(5)) == :wait
      assert %{state: "failed", stage: "undo", address: address} = DeployWorld.deploy(second.id)
      refute address["switched"]
      assert unanswered?()
    end

    test "an address that is back stays so when it can't be read, until it is read elsewhere", %{first: first, second: second} = world do
      DeployWorld.change(world, &%{&1 | down: true})
      assert DeployWorld.advance(second, later(0)) == :wait
      DeployWorld.lose(world, "PUT", @rules, :late)
      assert DeployWorld.advance(second, later(601)) == :wait
      DeployWorld.change(world, &%{&1 | down: false})
      assert DeployWorld.advance(second, later(610)) == :wait
      assert %{address: %{"back" => true}} = DeployWorld.deploy(second.id)
      refute unanswered?()

      DeployWorld.refuse(world, "GET", @rules, 400)
      assert DeployWorld.advance(second, later(615)) == :wait
      assert %{address: %{"back" => true}, trouble: "The address is back, and can't be checked again: " <> _} = DeployWorld.deploy(second.id)
      refute unanswered?()

      # The late write sends it elsewhere, and Cloudflare does not take it back: that was read.
      DeployWorld.refuse(world, "GET", @rules, nil)
      DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], [%{"hostname" => @hostname, "service" => upstream(second)}]))
      DeployWorld.refuse(world, "PUT", @rules, 400)
      assert DeployWorld.advance(second, later(630)) == :wait
      assert %{address: address, trouble: "The address is not put back yet: " <> _} = DeployWorld.deploy(second.id)
      refute address["back"]

      DeployWorld.refuse(world, "PUT", @rules, nil)
      assert DeployWorld.advance(second, later(660)) == :wait
      assert %{address: %{"back" => true}} = DeployWorld.deploy(second.id)
      assert services(world) == [upstream(first)]
    end

    test "a way back that something else undoes at once is tried again, less and less often", %{first: first, second: second} = world do
      DeployWorld.change(world, &%{&1 | down: true})
      assert DeployWorld.advance(second, later(0)) == :wait
      # At the read after the write that puts them back, the rules are another's again.
      theirs = fn -> DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], [%{"hostname" => @hostname, "service" => "http://theirs:80"}])) end
      at_the_next = fn event -> DeployWorld.change(world, &Map.put(&1, :before, {@rules, event})) end
      at_the_next.(fn -> at_the_next.(fn -> at_the_next.(theirs) end) end)
      assert DeployWorld.advance(second, later(601)) == :wait

      assert %{trouble: "The address is not put back yet: Cloudflare took what Symphony set for the address, and has something else."} =
               DeployWorld.deploy(second.id)

      # Again, and this time Cloudflare does not take what puts them back either.
      at_the_next.(fn -> at_the_next.(fn -> at_the_next.(fn -> theirs.() && DeployWorld.refuse(world, "PUT", @rules, 400) end) end) end)
      DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], [%{"hostname" => @hostname, "service" => "http://theirs:80"}]))
      assert DeployWorld.advance(second, later(610)) == :wait
      assert %{trouble: "The address is not put back yet: " <> refused, address: address} = DeployWorld.deploy(second.id)
      assert refused =~ "400"
      refute address["back"]

      DeployWorld.refuse(world, "PUT", @rules, nil)
      assert DeployWorld.advance(second, later(630)) == :ended
      assert services(world) == [upstream(first)]
    end

    test "the step says what it waits for, and so does the refusal of another site's deploy meanwhile", %{second: second} = world do
      title = fn -> second.id |> DeployWorld.deploy() |> Deploys.steps() |> Enum.at(-2) |> Map.fetch!("title") end
      other = DeployWorld.another_site!(world, "blog")
      refused = fn -> elem(Deploys.start(other.environment_id, %{commit: nil, by: nil}), 1) |> Infrastructure.refusal_message() end
      assert title.() == "Answers from outside"
      assert refused.() == "shop production is being deployed on this host."

      DeployWorld.lose(world, "PUT", @rules, :applied)
      pass(world, second, 0..30)
      until = Calendar.strftime(HostTunnel.late_write_until(world.host.id, later(0)), "%H:%M")
      waits = "Cloudflare gave no answer to a change of the address, and may still make it: the version before stays up until #{until} UTC"
      assert title.() == "Answers from outside. #{waits}"
      assert Enum.any?(DeployWorld.environment(world).steps, &(&1["title"] == "Answers from outside. #{waits}"))
      assert refused.() == "shop production is being deployed on this host. #{waits}."
      pass(world, second, 120..130)
      assert live?(second)
      assert title.() == "Answers from outside"
      assert {:ok, _deploy} = Deploys.start(other.environment_id, %{commit: nil, by: nil})
    end

    test "what a person added to the tunnel stays through a switch and its way back", %{first: first, second: second} = world do
      theirs = %{"hostname" => "theirs.example.com", "service" => "http://theirs:80", "originRequest" => %{"httpHostHeader" => "x"}}
      last = %{"service" => "http_status:503"}
      DeployWorld.change(world, fn state -> state |> Map.put(:settings, %{"warp-routing" => %{"enabled" => true}}) |> update_in([:ingress, "tun1"], &(Enum.drop(&1, -1) ++ [theirs, last])) end)
      DeployWorld.change(world, &%{&1 | down: true})
      assert DeployWorld.advance(second, later(0)) == :wait
      assert services(world) == [upstream(second), "http://theirs:80"]
      assert Enum.take(ingress(world), -2) == [theirs, last]
      assert DeployWorld.advance(second, later(601)) == :ended
      assert services(world) == [upstream(first), "http://theirs:80"]
      assert Enum.take(ingress(world), -2) == [theirs, last]
      assert DeployWorld.outside(world).settings == %{"warp-routing" => %{"enabled" => true}}
    end

    test "a write Symphony's own end cut short counts as one without an answer", %{second: second} = world do
      at = %{host: world.host, now: DateTime.utc_now()}
      assert catch_exit(HostTunnel.write_marking_unanswered(at, fn -> exit(:killed) end)) == :killed
      pass(world, second, 0..100)
      refute live?(second)
      pass(world, second, 120..130)
      assert live?(second)
    end

    test "the late way back of a failed deploy never takes the address from the next one", %{first: first, second: second} = world do
      DeployWorld.change(world, &%{&1 | down: true})
      assert DeployWorld.advance(second, later(0)) == :wait
      DeployWorld.lose(world, "PUT", @rules, :late)
      assert DeployWorld.advance(second, later(601)) == :wait
      assert %{state: "failed", stage: "undo", trouble: "The address is not put back yet: Cloudflare gave no answer" <> _} = DeployWorld.deploy(second.id)
      assert unanswered?()
      DeployWorld.change(world, &%{&1 | down: false})
      assert DeployWorld.advance(second, later(610)) == :wait
      # It is back, and only a late write is still waited for.
      assert %{stage: "undo"} = DeployWorld.deploy(second.id)
      refute unanswered?()
      assert services(world) == [upstream(first)]

      DeployWorld.commit!(world.upstream, "Third version")
      third = DeployWorld.start!(world)
      assert DeployWorld.advance(third, later(615)) == :wait
      DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(third, "started")]})
      pass(world, third, 620..630)
      assert services(world) == [upstream(third)]
      pass(world, third, 635..700, %{635 => fn -> DeployWorld.land!(world) end})
      assert services(world) == [upstream(third)]
      refute live?(third)
      pass(world, third, 725..740)
      assert live?(third)
      assert DeployWorld.deploy(third.id).address_check["corrected"] =~ "the tunnel sent shop.example.com to #{upstream(first)}, which is not what Symphony set"
    end
  end

  describe "a DNS record's write whose answer is lost" do
    defp at_the_address(world) do
      deploy = DeployWorld.start!(world)
      assert DeployWorld.advance(deploy) == :wait
      DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
      deploy
    end

    test "one made and not answered is found by its name, not made twice", world do
      deploy = at_the_address(world)
      DeployWorld.lose(world, "POST", @records, :applied)
      assert DeployWorld.advance(deploy, later(0)) == :wait
      assert %{state: "running"} = DeployWorld.deploy(deploy.id)
      for seconds <- [5, 10, 15, 121], do: DeployWorld.advance(deploy, later(seconds))
      assert %{state: "live", address: %{"record_id" => "rec2"}} = DeployWorld.deploy(deploy.id)
      assert Map.keys(DeployWorld.outside(world).records) == ["rec2"]
    end

    test "one made after the way back goes before the failed version does", world do
      deploy = at_the_address(world)
      DeployWorld.lose(world, "POST", @records, :late)
      assert DeployWorld.advance(deploy, later(0)) == :wait
      DeployWorld.refuse(world, "POST", @records, 403)
      assert DeployWorld.advance(deploy, later(5)) == :wait
      assert DeployWorld.records(world) == %{}
      DeployWorld.land!(world)
      assert map_size(DeployWorld.records(world)) == 1
      assert DeployWorld.advance(deploy, later(10)) == :wait
      assert DeployWorld.records(world) == %{}
      assert [%{"state" => "started"}] = manifest(world).deploys
      assert DeployWorld.advance(deploy, later(121)) == :ended
      assert manifest(world).deploys == []
    end

    test "the old address's record that something else makes again at once is removed again", world do
      DeployWorld.finish!(world, DeployWorld.start!(world))
      DeployWorld.save!(world, %{addresses: %{"site" => DeployWorld.address(world, "new")}})
      second = at_the_address(world)
      for seconds <- [0, 5, 10], do: DeployWorld.advance(second, later(seconds))
      old = DeployWorld.outside(world).records["rec2"]
      at_the_next = fn event -> DeployWorld.change(world, &Map.put(&1, :before, {@records, event})) end
      at_the_next.(fn -> at_the_next.(fn -> DeployWorld.change(world, &put_in(&1, [:records, "rec9"], old)) end) end)
      DeployWorld.advance(second, later(15))

      assert %{state: "live", trouble: "The old address is not removed yet: Cloudflare took what Symphony set for the address, and has something else." <> _} =
               DeployWorld.deploy(second.id)

      assert DeployWorld.advance(second, later(30)) == :ended
      assert Map.keys(DeployWorld.records(world)) == ["new.example.com"]
    end

    test "the old address's record removed and not answered keeps the version it reached up until that is sure", world do
      first = DeployWorld.finish!(world, DeployWorld.start!(world))
      DeployWorld.save!(world, %{addresses: %{"site" => DeployWorld.address(world, "new")}})
      second = at_the_address(world)
      DeployWorld.lose(world, "DELETE", "/zones/z1/dns_records/rec2", :applied)
      for seconds <- [0, 5, 10, 15], do: DeployWorld.advance(second, later(seconds))

      assert %{state: "live", trouble: "The old address is not removed yet: Cloudflare gave no answer in 15 seconds when asked to delete the DNS record."} =
               DeployWorld.deploy(second.id)

      assert Enum.map(manifest(world).deploys, & &1["id"]) == [first.id, second.id]
      assert DeployWorld.advance(second, later(30)) == :wait
      assert %{trouble: "The old address is removed. Cloudflare gave no answer" <> _} = DeployWorld.deploy(second.id)
      assert DeployWorld.advance(second, later(136)) == :ended
      assert Enum.map(manifest(world).deploys, & &1["id"]) == [second.id]
      assert Map.keys(DeployWorld.records(world)) == ["new.example.com"]
    end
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
    assert %{state: "failed", cause: "shop.example.com does not answer the new version: no DNS record yet."} = DeployWorld.deploy(deploy.id)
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

  test "an old address whose account Symphony has no credential for is said as not removed", world do
    DeployWorld.finish!(world, DeployWorld.start!(world))
    DeployWorld.save!(world, %{addresses: %{"site" => DeployWorld.address(world, "new")}})
    second = DeployWorld.start!(world)
    DeployWorld.advance(second)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")]})
    for _answer <- 1..3, do: DeployWorld.advance(second)
    Vault.delete(world.account.credential_secret_id)
    DeployWorld.advance(second)
    assert %{state: "live", trouble: "The old address is not removed yet: The domain's account has no credential." <> _} = DeployWorld.deploy(second.id)
  end

  test "an app with no web app, so no address, is live once its host started it", world do
    DeployWorld.commit!(world.upstream, String.replace(DeployWorld.manifest(), ~r/^ *public: site\n/m, ""), "No web app")
    :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")
    DeployWorld.save_unchecked!(world, %{services: ["site"], addresses: %{}})
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    assert DeployWorld.host(world).tunnel == nil
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    assert DeployWorld.advance(deploy) == :ended
    assert %{state: "live"} = DeployWorld.deploy(deploy.id)
    assert states(deploy) |> Enum.map(&elem(&1, 0)) == ["Download the version", "Start postgres and redis", "Update the database", "Start api and site"]
  end

  test "a changed address answers before the old one's record goes, and a refusal to remove it is tried again", world do
    DeployWorld.finish!(world, DeployWorld.start!(world))
    DeployWorld.save!(world, %{addresses: %{"site" => DeployWorld.address(world, "new")}})
    second = DeployWorld.start!(world)
    assert DeployWorld.advance(second) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")]})
    assert DeployWorld.advance(second) == :wait
    assert Map.keys(DeployWorld.records(world)) == ["new.example.com", @hostname]
    assert length(services(world)) == 2

    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 400)
    assert for(_answer <- 1..3, do: DeployWorld.advance(second)) == [:soon, :soon, :wait]
    assert %{state: "live", cleanup: [_old], trouble: "The old address is not removed yet: " <> refused = trouble} = DeployWorld.deploy(second.id)
    assert refused =~ "400"
    assert %{status: "live", cause: ^trouble} = DeployWorld.environment(world)
    assert [%{payload: %{cause: ^trouble}}] = events("deploy_trouble")
    assert [%{id: id}] = Deploys.unfinished()
    assert id == second.id
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", nil)
    assert DeployWorld.advance(second, later(6)) == :ended
    assert Map.keys(DeployWorld.records(world)) == ["new.example.com"]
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
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 400)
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
    assert %{state: "failed", stage: "undo", trouble: "The address is not put back yet: " <> why} = DeployWorld.deploy(deploy.id)
    assert why == "The domain's account has no credential."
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
    assert {"Start postgres and redis", "failed"} in states(deploy)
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
    draft = %{DeployWorld.draft(world, "twin") | host_id: twin.id, addresses: %{"site" => DeployWorld.address(world, "twin")}}
    {:ok, %{revision: revision}} = EnvironmentDraft.save(draft, "tony")
    name = "symphony-host-#{twin.id}"
    DeployWorld.change(world, &put_in(&1, [:tunnels, "tunx"], name))

    refused = DeployWorld.start!(%{world | environment_id: revision.environment_id})
    assert DeployWorld.advance(refused) == :ended
    assert DeployWorld.deploy(refused.id).cause == "Cloudflare has a tunnel named #{name} that Symphony has no record of making: delete it or rename it."

    # Made, its answer lost: it is the host's own at the next deploy.
    DeployWorld.change(world, &%{&1 | tunnels: Map.delete(&1.tunnels, "tunx")})
    DeployWorld.refuse(world, "POST", "/accounts/a1/cfd_tunnel", 400)
    cut = DeployWorld.start!(%{world | environment_id: revision.environment_id})
    assert DeployWorld.advance(cut) == :ended
    assert %{deploys: [], networks: []} = elem(Infrastructure.manifest_for_host(twin.id), 1)
    assert DeployWorld.host(%{host: twin}).tunnel == %{"making" => name, "account_id" => "a1", "domain_provider_account_id" => world.account.id}
    # One whose making a version before this one began names no domain account.
    {:ok, _twin, []} =
      Store.write(fn -> with({:ok, host} <- Store.update(Infrastructure.Host, twin.id, %{tunnel: %{"making" => name, "account_id" => "a1"}}, DateTime.utc_now()), do: {:ok, host, []}) end)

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
    assert sentence == "shop production is being deployed on this host."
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
    assert {:error, {:environment_deployed, sentence} = reason} = EnvironmentDraft.save(%{DeployWorld.draft(world, "production") | host_id: other.id}, "tony")
    assert sentence == "production runs on pc."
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
    # Its migration, which ended, is no service of it.
    ended = %{"#{project}/#{String.replace_prefix(site, "site", "migrate")}" => "finished", "#{project}/migrate" => "finished"}
    DeployWorld.report!(world.host, %{"services" => Map.merge(ended, %{"#{project}/#{site}" => "healthy", "shop-production/postgres" => "starting"})})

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

    # The deploy is on record, ended with why, and the host is free for the next.
    assert [%{state: "failed", cause: "Symphony no longer holds " <> _}] = Store.read(fn -> Deploys.of_environment(world.environment_id) end)
    assert Store.read(fn -> Enum.filter(Store.all(Deploy), &(&1.state == "running")) end) == []
  end

  describe "after it is live" do
    setup world do
      first = DeployWorld.finish!(world, DeployWorld.start!(world))
      DeployWorld.commit!(world.upstream, "Second version")
      second = DeployWorld.start!(world)
      DeployWorld.advance(second)
      DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")]})
      assert for(_step <- 1..4, do: step(second)) == [:wait, :soon, :soon, :wait]
      assert %{state: "live", stage: "stop"} = DeployWorld.deploy(second.id)
      Map.merge(world, %{first: first, second: second})
    end

    # As the runner moves it, the host having said no more than it did.
    defp step(deploy, now \\ DateTime.utc_now()) do
      if DeployWorld.deploy(deploy.id).stage == "address", do: DeployWorld.heard!(deploy.host_id, now)

      case Deploys.advance(deploy.id, now) do
        :again -> step(deploy, now)
        moved -> moved
      end
    end

    defp tell!(world, report), do: DeployWorld.report!(world.host, Map.put(report, "host_manifest_id", manifest(world).id))

    test "the old version is stopped only once its host says so, and one that stays is said", %{first: first, second: second} = world do
      old = first.plan["app"]["project"]["name"]
      assert %{status: "applying", steps: steps} = DeployWorld.environment(world)
      assert %{"title" => "Stop the old version", "state" => "current"} = List.last(steps)
      tell!(world, %{"stopping" => [old]})
      assert step(second) == :wait
      assert step(second, later(121)) == :wait
      assert %{status: "live", cause: "pc has not stopped the version before yet."} = DeployWorld.environment(world)
      tell!(world, %{"stopping" => []})
      assert step(second) == :ended
      assert %{status: "live", cause: nil, steps: nil} = DeployWorld.environment(world)
      assert List.last(states(second)) == {"Stop the old version", "done"}
    end

    test "an agent from before it said what stops has stopped it when its pass ended well", %{second: second} = world do
      tell!(world, %{"status" => "applying"})
      assert step(second) == :wait
      tell!(world, %{})
      assert step(second) == :ended
    end

    test "a next version that is live before that takes over what is left to stop", %{second: second} = world do
      DeployWorld.commit!(world.upstream, "Third version")
      third = DeployWorld.finish!(world, DeployWorld.start!(world))
      assert %{state: "replaced", stage: "stop"} = DeployWorld.deploy(second.id)
      assert step(second) == :ended
      assert %{state: "replaced", stage: nil} = DeployWorld.deploy(second.id)
      assert %{state: "live", stage: nil} = DeployWorld.deploy(third.id)
    end
  end

  test "a migration that could not be undone is said with what it printed; the older version stays live", world do
    manifest = String.replace(DeployWorld.manifest(), "command: [bin/migrate, up]", ~s(command: [bin/migrate, up], files: "db/*.sql", undo: {command: [bin/undo], files: "db/*.sql"}))
    first = DeployWorld.commit!(world.upstream, manifest, "First")
    DeployWorld.finish!(world, DeployWorld.start!(world))
    File.mkdir_p!(Path.join(world.upstream, "db"))
    for file <- ["0001_a.sql", "0002_b.sql"], do: File.write!(Path.join(world.upstream, "db/#{file}"), "")
    DeployWorld.commit!(world.upstream, manifest, "Second")
    second = DeployWorld.finish!(world, DeployWorld.start!(world))

    {:ok, back} = Deploys.start(world.environment_id, %{commit: first, by: "tony", undo_migrations: true})
    DeployWorld.finish!(world, back)
    undo = fn -> for given <- manifest(world).deploys, given["id"] == back.id, do: given["undo"] end
    set! = fn changes -> {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(Deploy, back.id, changes, DateTime.utc_now()), do: {:ok, row, []}) end) end
    assert [service] = undo.()
    assert is_binary(service)
    # Live, and the newer version not yet found stopped: no undo goes.
    set!.(%{stage: "stop"})
    assert undo.() == [nil]
    # The newer version's old address still taken down keeps it up there: no undo goes meanwhile.
    set!.(%{stage: "undo_migrations", cleanup: [%{"deploy_id" => second.id}]})
    assert undo.() == [nil]
    set!.(%{cleanup: []})
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(back, "started", %{"undo" => %{"state" => "running"}})]})
    assert DeployWorld.advance(back) == :wait
    undo = %{"state" => "failed", "error" => "The undo ended with status 1.", "output" => "relation does not exist", "seconds" => 3}
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(back, "started", %{"undo" => undo})]})
    assert DeployWorld.advance(back) == :ended

    assert %{state: "live", stage: nil, output: "relation does not exist", trouble: trouble} = DeployWorld.deploy(back.id)
    assert trouble == "0001_a.sql, 0002_b.sql were not undone: The undo ended with status 1."
    assert %{status: "live", cause: ^trouble} = DeployWorld.environment(world)
    assert List.last(states(back)) == {"Undo the migrations", "failed"}
    # The host is told no more to run it, and still which container it is.
    assert [%{"undo_service" => ^service} = given] = for(given <- manifest(world).deploys, given["id"] == back.id, do: given)
    refute Map.has_key?(given, "undo")
    # They are in the database all the same, and it is over with the next version.
    assert {:ok, %{"kind" => "deploy", "migrations" => []}} = Deploys.plan(world.environment_id)
    DeployWorld.finish!(world, DeployWorld.start!(world))
    assert %{cause: nil} = DeployWorld.environment(world)
  end

  test "an undo its host never answers is said after its time, and a person ends it as not undone; deploys and removal go on", world do
    manifest = String.replace(DeployWorld.manifest(), "command: [bin/migrate, up]", ~s(command: [bin/migrate, up], files: "db/*.sql", undo: {command: [bin/undo], files: "db/*.sql"}))
    first = DeployWorld.commit!(world.upstream, manifest, "First")
    DeployWorld.finish!(world, DeployWorld.start!(world))
    File.mkdir_p!(Path.join(world.upstream, "db"))
    File.write!(Path.join(world.upstream, "db/0001_a.sql"), "")
    DeployWorld.commit!(world.upstream, manifest, "Second")
    DeployWorld.finish!(world, DeployWorld.start!(world))
    assert Deploys.end_undo(world.environment_id, "tony") == {:error, {:no_undo_to_end, "There is no undo to end."}}

    {:ok, back} = Deploys.start(world.environment_id, %{commit: first, by: "tony", undo_migrations: true})
    DeployWorld.finish!(world, back)
    assert %{stage: "undo_migrations"} = DeployWorld.deploy(back.id)
    assert DeployWorld.advance(back) == :wait
    refute Deploys.undo_late?(DeployWorld.deploy(back.id))
    # The version before late to stop is no late undo: the undo was not sent yet.
    refute Deploys.undo_late?(%{DeployWorld.deploy(back.id) | stage: "stop", trouble: "pc has not stopped the version before yet."})
    assert Deploys.end_undo(world.environment_id, "tony") == {:error, {:no_undo_to_end, "There is no undo to end."}}

    # The host's own limit is 30 minutes: past 35 it is said, and it still waits.
    assert DeployWorld.advance(back, later(35 * 60 + 1)) == :wait
    assert %{trouble: "pc has not undone the migrations."} = late = DeployWorld.deploy(back.id)
    assert Deploys.undo_late?(late)
    assert %{status: "applying", cause: "pc has not undone the migrations."} = DeployWorld.environment(world)
    assert {:error, {:deploy_running, _sentence}} = Deploys.start(world.environment_id, %{commit: nil, by: "tony"})
    assert {:error, {:deploy_running, _sentence}} = EnvironmentRemoval.start(world.environment_id, %{name: "production", by: "tony"})

    assert {:ok, %{stage: nil}} = Deploys.end_undo(world.environment_id, "tony")
    assert %{trouble: trouble} = DeployWorld.deploy(back.id)
    assert trouble == "0001_a.sql was not undone: pc did not answer, and tony ended it."
    assert %{status: "live", cause: ^trouble} = DeployWorld.environment(world)
    assert List.last(states(back)) == {"Undo the migrations", "failed"}
    assert for(given <- manifest(world).deploys, given["id"] == back.id, do: given["undo"]) == [nil]
    assert DeployWorld.advance(back) == :ended
    assert {:ok, %{"kind" => "deploy"}} = Deploys.plan(world.environment_id)
  end

  describe "a version with two web apps" do
    setup world do
      two =
        DeployWorld.manifest()
        |> String.replace("public: site", "public: [site, admin]")
        |> String.replace(~r/^    api: \{/m, "    admin: {image: ghcr.io/acme/shop-admin, port: 3002, needs: [api]}\n    api: {")

      DeployWorld.commit!(world.upstream, two, "Two web apps")
      :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")
      addresses = %{"site" => DeployWorld.address(world, "shop"), "admin" => DeployWorld.address(world, "admin")}
      DeployWorld.save!(world, %{services: %{"site" => %{}, "admin" => %{}}, addresses: addresses})
      Map.put(world, :two, two)
    end

    test "both are switched, then both must answer; a failure puts both back", world do
      first = DeployWorld.finish!(world, DeployWorld.start!(world))
      assert Enum.sort(Map.keys(DeployWorld.records(world))) == ["admin.example.com", @hostname]
      ports = fn deploy -> for service <- ["site:3000", "admin:3002"], [name, port] = String.split(service, ":"), do: "http://#{Compose.app_service(name, deploy.id)}:#{port}" end
      assert Enum.sort(services(world)) == Enum.sort(ports.(first))
      assert DeployAddresses.hostnames(DeployWorld.deploy(first.id)) == [@hostname, "admin.example.com"]

      DeployWorld.commit!(world.upstream, world.two, "Down")
      second = DeployWorld.start!(world)
      DeployWorld.advance(second)
      DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "started")]})
      DeployWorld.change(world, &%{&1 | down: true})
      DeployWorld.advance(second)
      assert Enum.sort(services(world)) == Enum.sort(ports.(second))
      assert DeployWorld.advance(second, later(601)) == :ended
      assert %{state: "failed", stage: nil} = DeployWorld.deploy(second.id)
      assert Enum.sort(services(world)) == Enum.sort(ports.(first))
      assert [%{live: %{id: live}}] = Infrastructure.environments("shop")
      assert live == first.id
    end

    test "an address that stops answering is looked at and said by its own name", world do
      first = DeployWorld.finish!(world, DeployWorld.start!(world))
      DeployWorld.change(world, &%{&1 | records: Map.reject(&1.records, fn {_id, record} -> record["name"] == "admin.example.com" end)})
      for seconds <- [60, 120, 180], do: Infrastructure.AddressKeeper.keep(world.host.id, later(seconds))
      assert %{"admin.example.com" => _, @hostname => _} = DeployWorld.records(world)
      assert DeployWorld.environment(world).cause =~ "admin.example.com"
      assert %{more_addresses: [%{"address_check" => %{}, "public" => %{"service" => "admin"}}]} = DeployWorld.deploy(first.id)
    end

    test "one that is turned off gives its address up", world do
      DeployWorld.finish!(world, DeployWorld.start!(world))
      DeployWorld.save!(world, %{services: %{"site" => %{}}})
      DeployWorld.finish!(world, DeployWorld.start!(world))
      assert Map.keys(DeployWorld.records(world)) == [@hostname]
      assert length(services(world)) == 1
    end

    test "domains of two Cloudflare accounts are refused: a host is reached through one tunnel", world do
      DeployWorld.save_unchecked!(world, %{
        services: ["site", "admin"],
        addresses: Map.merge(DeployWorld.saved_address(world, "shop"), %{"admin" => %{"name" => "admin.other.example", "domain_provider_account_id" => world.account.id}})
      })

      DeployWorld.change(world, &Map.put(&1, :other_zone, "other.example"))
      assert {:error, {:cannot_deploy, [%{message: message}]}} = Deploys.plan(world.environment_id)
      assert message == "#{@hostname} and admin.other.example are in two Cloudflare accounts: choose domains of one."
    end
  end

  test "file storage added to a live site starts beside its data, with keys made once and given to its host alone", world do
    first = DeployWorld.finish!(world, DeployWorld.start!(world))
    refute "Start postgres and redis" in for({title, _state} <- states(DeployWorld.start!(world)), do: title)
    [running] = Deploys.unfinished()
    DeployWorld.finish!(world, running)
    keys = ["shop/production/FILE_STORAGE_ACCESS_KEY_ID", "shop/production/FILE_STORAGE_SECRET_ACCESS_KEY"]
    value = fn name -> Infrastructure.agent_secret(world.host.id, name) end
    assert Enum.map(keys, value) == [{:error, :not_found}, {:error, :not_found}]
    {:ok, password} = value.("shop/production/POSTGRES_PASSWORD")
    data = fn -> Enum.find(manifest(world).projects, &(&1["name"] == "shop-production")) end
    compose = fn -> Jason.decode!(data.()["files"]["compose.yml"]) end
    before = compose.()
    refute Map.has_key?(data.(), "volumes")

    DeployWorld.commit!(world.upstream, DeployWorld.file_storage_manifest(), "With files")
    added = DeployWorld.start!(world)
    assert {"Start file-storage", "pending"} in states(added)
    assert DeployWorld.advance(added) == :wait
    assert data.()["volumes"] == [%{"name" => "shop-production_file-storage_data", "service" => "file-storage", "size_limit_mb" => 5120}]
    # The database's container stays as it is.
    assert Map.take(compose.()["services"], ["postgres", "redis"]) == before["services"]
    assert [{:ok, key_id}, {:ok, secret_key}] = made = Enum.map(keys, value)
    assert key_id =~ ~r/^[A-Z2-7]{32}$/ and byte_size(secret_key) >= 32
    assert value.("shop/production/POSTGRES_PASSWORD") == {:ok, password}
    other = DeployWorld.host!("other")
    assert Infrastructure.agent_secret(other.id, hd(keys)) == {:error, :not_found}
    for given <- [manifest(world), DeployWorld.deploy(added.id), Infrastructure.events()], do: refute(inspect(given, limit: :infinity, printable_limit: :infinity) =~ secret_key)
    DeployWorld.finish!(world, added)

    again = DeployWorld.finish!(world, DeployWorld.start!(world))
    assert Enum.map(keys, value) == made
    refute Enum.any?(states(again), fn {title, _state} -> title =~ "file-storage" end)
    # One that failed at its data says so, though it adds none.
    failed = %{again | state: "failed", steps: [%{"name" => "data", "state" => "failed", "seconds" => 3}]}
    assert %{"title" => "Start file-storage, postgres and redis", "state" => "failed"} = Enum.find(Deploys.steps(failed), &(&1["state"] == "failed"))
    assert first.id != again.id
  end

  test "a host with too little memory for a version that may use more than the live one refuses it", world do
    small = fn ram -> DeployWorld.report!(world.host, %{"machine" => %{"ram_gb" => ram}}) end
    small.(2)
    assert {:error, {:cannot_deploy, [%{message: "pc is 0.6 GB short of memory for it.", fix: "environment"}]}} = Deploys.plan(world.environment_id)
    small.(32)
    DeployWorld.finish!(world, DeployWorld.start!(world))
    small.(2)
    # What runs there already may go on running there.
    assert {:ok, _plan} = Deploys.plan(world.environment_id)
    DeployWorld.save_unchecked!(world, %{services: %{"site" => %{"memory_mb" => 1024}, "api" => %{"memory_mb" => 1024}}})
    assert {:error, {:cannot_deploy, [%{message: "pc is " <> _}]}} = Deploys.plan(world.environment_id)
  end

  test "the steps name what they start", world do
    title = fn data_services ->
      deploy = DeployWorld.deploy(DeployWorld.start!(world).id)
      Enum.at(Deploys.steps(%{deploy | plan: Map.put(deploy.plan, "data_services", data_services)}), 2)["title"]
    end

    assert Enum.map([[], ["postgres"], ["postgres", "redis"], ["a", "b", "c"]], title) == ["Start the data", "Start postgres", "Start postgres and redis", "Start a, b and c"]
  end
end
