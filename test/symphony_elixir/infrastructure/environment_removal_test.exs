defmodule SymphonyElixir.Infrastructure.EnvironmentRemovalTest do
  # Each step of a removal fails, says why, and is done again from there; nothing of another environment is touched
  # (`SymphonyElixirWeb.EnvironmentStoryTest` follows one that works).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure, SavedEnvironments}

  alias SymphonyElixir.Infrastructure.{
    AddressKeeper,
    Deploy,
    Deploys,
    Entity,
    Environment,
    EnvironmentRemoval,
    Host,
    Secret,
    Store
  }

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  @asked %{name: "production", by: "tony"}

  defp advance(world, now \\ DateTime.utc_now()) do
    case EnvironmentRemoval.advance(world.environment_id, now) do
      :again -> advance(world, now)
      moved -> moved
    end
  end

  defp removal(world), do: EnvironmentRemoval.view(DeployWorld.environment(world))
  defp states(world), do: for(step <- removal(world)["steps"], do: step["state"])
  defp removals(world), do: elem(Infrastructure.manifest_for_host(world.host.id), 1).removals
  defp row!(entity, id, changes), do: {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(entity, id, changes, DateTime.utc_now()), do: {:ok, row, []}) end)

  defp live!(world) do
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    DeployWorld.report!(world.host)
    live
  end

  test "a name that is not its own, a deploy that runs, a host that is away or too old refuse it, and change nothing", world do
    assert EnvironmentRemoval.start("env_none", @asked) == {:error, {:not_found, "env_none"}}
    assert EnvironmentRemoval.start(world.environment_id, %{@asked | name: nil}) == {:error, {:cannot_remove, "To remove production, type its name."}}
    deploy = DeployWorld.start!(world)
    assert EnvironmentRemoval.start(world.environment_id, @asked) == {:error, {:deploy_running, "A deploy of it is running."}}
    DeployWorld.finish!(world, deploy)

    row!(Host, world.host.id, %{last_report: Map.delete(DeployWorld.host(world).last_report, "carries_removals")})
    assert EnvironmentRemoval.start(world.environment_id, @asked) == {:error, {:cannot_remove, "The agent on pc is too old to remove an environment."}}
    row!(Host, world.host.id, %{last_reported_at: "2026-01-01T00:00:00Z"})
    assert {:error, {:cannot_remove, sentence} = reason} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert Infrastructure.refusal_message(reason) == sentence
    assert sentence == "pc has not answered since 00:00 UTC on Jan 1"
    assert removal(world) == nil
    assert EnvironmentRemoval.unfinished() == []
  end

  test "one never deployed has nothing on any host, and only its rows go", world do
    assert {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert Enum.map(removal(world)["steps"], & &1["title"]) == ["Take the address down", "Forget it"]
    assert advance(world) == :ended
    assert DeployWorld.environment(world) == nil
  end

  test "Cloudflare's refusal stops it at the address, with the data still there, and it goes on from there", world do
    live!(world)
    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", 403)
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert advance(world) == :ended
    assert %{"state" => "failed", "cause" => cause} = removal(world)
    assert cause =~ "403"
    assert states(world) == ["failed", "pending", "pending"]
    assert advance(world) == :ended
    assert removals(world) == []
    assert Deploys.plan(world.environment_id) == {:error, {:environment_removing, "production is being removed."}}
    assert [%{payload: %{cause: ^cause}}] = for(event <- Infrastructure.events(), event.type == "infrastructure.environment_removing", event.payload.state == "failed", do: event)

    DeployWorld.refuse(world, "DELETE", "/zones/z1/dns_records/rec2", nil)
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert advance(world) == :wait
    assert states(world) == ["done", "current", "pending"]
    # Asked while it runs, it is the same one.
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert states(world) == ["done", "current", "pending"]
    assert DeployWorld.records(world) == %{}
    # Nothing puts the address back meanwhile.
    AddressKeeper.keep(world.host.id, DateTime.utc_now())
    assert DeployWorld.records(world) == %{}
  end

  test "a record someone else made of the address stays, and one that is gone already is no failure", world do
    live!(world)
    DeployWorld.change(world, &%{&1 | records: %{"rec9" => %{"name" => DeployWorld.hostname(), "type" => "A", "content" => "192.0.2.1"}}})
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert advance(world) == :wait
    assert DeployWorld.records(world) == %{DeployWorld.hostname() => "192.0.2.1"}
  end

  test "a domain account whose credential is gone is said", world do
    live!(world)
    Infrastructure.Secrets.Store.delete(world.account.credential_secret_id)
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert advance(world) == :ended
    assert %{"state" => "failed", "cause" => "The domain's account has no credential."} = removal(world)
  end

  test "what the host could not remove is its own words; the next try waits for a new answer", world do
    live!(world)
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert advance(world) == :wait
    said = &%{"removals" => [Map.merge(%{"id" => world.environment_id, "attempt" => DeployWorld.environment(world).removal["attempt"]}, &1)]}
    DeployWorld.report!(world.host, said.(%{"state" => "failed", "error" => "volume is in use"}))
    assert advance(world) == :ended
    assert %{"state" => "failed", "cause" => "volume is in use"} = removal(world)
    assert states(world) == ["done", "failed", "pending"]

    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert [%{"attempt" => 2}] = removals(world)
    # The host reports again before it read the new try: what it says is of the try before.
    DeployWorld.report!(world.host, said.(%{"state" => "failed", "error" => "volume is in use", "attempt" => 1}))
    assert advance(world) == :wait
    assert removal(world)["state"] == "running"
    DeployWorld.report!(world.host, said.(%{"state" => "failed"}))
    assert advance(world) == :ended
    assert removal(world)["cause"] == "pc gave no reason."
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    DeployWorld.report!(world.host, said.(%{"state" => "done"}))
    assert advance(world) == :ended
    assert DeployWorld.environment(world) == nil
  end

  test "a host that does not answer, and one that takes too long", world do
    live!(world)
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert advance(world) == :wait
    assert advance(world, DateTime.add(DateTime.utc_now(), 1801)) == :ended
    assert removal(world)["cause"] == "pc did not answer."
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    row!(Host, world.host.id, %{last_reported_at: "2026-01-01T00:00:00Z"})
    assert advance(world, DateTime.add(DateTime.utc_now(), 5)) == :ended
    assert removal(world)["cause"] == "pc did not answer."
  end

  test "every host that has anything of it is cleared, an old copy's too", world do
    live = live!(world)
    old = DeployWorld.host!("old")
    moved = Entity.new(Deploy, %{live | id: nil, host_id: old.id, state: "replaced", address: nil}, DateTime.utc_now())
    {:ok, :put, []} = Store.write(fn -> with(:ok <- Store.insert(Deploy, moved), do: {:ok, :put, []}) end)

    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert Enum.map(removal(world)["steps"], & &1["title"]) == ["Take the address down", "Remove it from pc", "Remove it from old", "Forget it"]
    assert advance(world) == :wait
    DeployWorld.report!(world.host, %{"removals" => [%{"id" => world.environment_id, "attempt" => 1, "state" => "done"}]})
    assert advance(world) == :wait
    assert {:ok, %{removals: [%{"projects" => ["shop-production" | _]}]}} = Infrastructure.manifest_for_host(old.id)
    # A host that is gone has nothing left to clear.
    {:ok, :deleted, []} = Store.write(fn -> with(:ok <- Store.delete(Host, old.id), do: {:ok, :deleted, []}) end)
    assert advance(world) == :ended
    assert DeployWorld.environment(world) == nil
  end

  test "a site put up by hand goes with the projects it was in", world do
    live = live!(world)
    plan = Map.merge(live.plan, %{"adopted" => %{"project" => "by-hand"}, "adopts" => %{"data" => %{"project" => "by-hand-data"}}})
    row!(Deploy, live.id, %{kind: "adopted", plan: plan, address: Map.delete(live.address, "before")})
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert advance(world) == :wait
    assert DeployWorld.records(world) == %{}
    # Symphony's own project goes only as Symphony started it; the taken-over ones go whoever started them.
    assert [%{"projects" => ["shop-production"], "taken_over" => ["by-hand", "by-hand-data"]}] = removals(world)
  end

  test "another environment's taken-over project of its name is never its own to remove", world do
    live = live!(world)
    other = SavedEnvironments.save!("shop", "other", %{host_id: world.host.id})
    plan = Map.merge(live.plan, %{"adopted" => %{"project" => "shop-production"}, "adopts" => %{"data" => %{}}})
    taken = Entity.new(Deploy, %{live | id: nil, environment_id: other.environment_id, kind: "adopted", plan: plan, address: nil}, DateTime.utc_now())
    {:ok, :put, []} = Store.write(fn -> with(:ok <- Store.insert(Deploy, taken), do: {:ok, :put, []}) end)
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert advance(world) == :wait
    assert [%{"projects" => projects, "taken_over" => []}] = removals(world)
    refute "shop-production" in projects
  end

  test "a removal that starts while a deploy is planned refuses the deploy, and no password is made for it", world do
    removing = fn -> row!(Environment, world.environment_id, %{removal: %{"state" => "running", "attempt" => 1, "steps" => []}}) end
    DeployWorld.change(world, &Map.put(&1, :before, {"/zones", removing}))
    assert Deploys.start(world.environment_id, %{commit: nil, by: "tony"}) == {:error, {:environment_removing, "production is being removed."}}
    assert Store.read(fn -> Store.where(Deploy, :environment_id, world.environment_id) end) == []
    refute Infrastructure.application_secret?("shop/production/POSTGRES_PASSWORD")
  end

  test "an environment that is gone by the time its deploy is recorded refuses it", world do
    gone = fn -> {:ok, :deleted, []} = Store.write(fn -> with(:ok <- Store.delete(Environment, world.environment_id), do: {:ok, :deleted, []}) end) end
    DeployWorld.change(world, &Map.put(&1, :before, {"/zones", gone}))
    assert Deploys.start(world.environment_id, %{commit: nil, by: "tony"}) == {:error, {:not_found, world.environment_id}}
    assert Store.read(fn -> Store.where(Deploy, :environment_id, world.environment_id) end) == []
  end

  test "its secrets go, and no other environment's", world do
    SavedEnvironments.save!("shop", "other", %{host_id: world.host.id})
    names = ~w(POSTGRES_PASSWORD FILE_STORAGE_ACCESS_KEY_ID FILE_STORAGE_SECRET_ACCESS_KEY)
    :ok = Infrastructure.generate_passwords(["shop/other/POSTGRES_PASSWORD" | for(name <- names, do: "shop/production/" <> name)])
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert advance(world) == :ended
    assert [%{name: "shop/other/POSTGRES_PASSWORD"}] = Store.read(fn -> Enum.filter(Store.all(Secret), &(&1.kind == "application_secret" and &1.name =~ "shop/")) end)
    assert Store.read(fn -> Store.all(Environment) end) |> Enum.map(& &1.name) == ["other"]
  end

  test "a report's removals are read, and what does not read is left out" do
    done = %{"id" => "env_1", "state" => "done"}
    unreadable = [%{"id" => 1, "state" => "done"}, %{"id" => "env_2", "state" => "odd"}]
    assert EnvironmentRemoval.read_report([Map.put(done, "x", 1) | unreadable]) == [done]
    assert EnvironmentRemoval.read_report(nil) == []
  end

  test "a secret that can't be deleted keeps the environment, with its names", world do
    :ok = Infrastructure.generate_passwords(["shop/production/POSTGRES_PASSWORD"])
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    SymphonyElixir.TestSupport.unreadable_secrets!()
    assert advance(world) == :ended
    assert %{"state" => "failed", "cause" => "Symphony can't read its saved secrets" <> _} = removal(world)
    assert [%{name: "shop/production/POSTGRES_PASSWORD"}] = Store.read(fn -> Enum.filter(Store.all(Secret), &(&1.name == "shop/production/POSTGRES_PASSWORD")) end)
  end

  test "a rule something else puts back at once is no removal", world do
    live!(world)
    rules = "/accounts/a1/cfd_tunnel/tun1/configurations"
    theirs = DeployWorld.outside(world).ingress["tun1"]
    at_the_next = fn event -> DeployWorld.change(world, &Map.put(&1, :before, {rules, event})) end
    again = fn -> DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], theirs)) end
    at_the_next.(fn -> at_the_next.(fn -> at_the_next.(again) end) end)
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, @asked)
    assert advance(world) == :ended
    assert %{"state" => "failed", "cause" => "Cloudflare took what Symphony set for the address, and has something else."} = removal(world)
  end
end
