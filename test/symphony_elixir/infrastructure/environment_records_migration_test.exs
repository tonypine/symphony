defmodule SymphonyElixir.Infrastructure.EnvironmentRecordsMigrationTest do
  # A store the release before this one wrote (`test/fixtures/previous_release/environments.json`): its environments load,
  # and the live site's host is told to run exactly what it ran.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}

  alias SymphonyElixir.Infrastructure.{
    Compose,
    Deploy,
    EnvironmentRecordsMigration,
    EnvironmentRevision,
    HostProjects,
    Payload,
    Store
  }

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  @before Path.expand("../../fixtures/previous_release/environments.json", __DIR__) |> File.read!() |> Jason.decode!()

  # The revision's row as the previous release wrote it.
  defp write_before!(revision, name) do
    row =
      revision
      |> Map.drop([:addresses, :released_fields])
      |> Map.merge(for(key <- ~w(services domain rollout)a, into: %{}, do: {key, @before[name][Atom.to_string(key)]}))

    {:atomic, :ok} = :mnesia.transaction(fn -> :mnesia.write({EnvironmentRevision.table(), row.id, row}) end)
    row
  end

  defp migrate!(id) do
    {:atomic, :ok} = :mnesia.transaction(&EnvironmentRecordsMigration.run/0)
    Store.read(fn -> Store.get(EnvironmentRevision, id) end)
  end

  test "the live site keeps its containers, data, address and limits, and is shown live", world do
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    rendered = Store.read(fn -> HostProjects.render(world.host.id) end)
    row = write_before!(world.revision, "live")
    records = DeployWorld.records(world)

    migrated = migrate!(row.id)
    assert migrated.services == %{"site" => %{"memory_mb" => 512}, "api" => %{"memory_mb" => 512}, "postgres" => %{"memory_mb" => 1024}, "redis" => %{"memory_mb" => 384}}
    assert migrated.addresses == %{"site" => %{"name" => "shop.example.com", "domain_provider_account_id" => "dpa_before"}}
    assert migrated.rollout == %{"health_path" => "/healthz"}
    assert migrated.released_fields == Map.take(@before["live"], ~w(services domain rollout))
    refute Map.has_key?(migrated, :domain)

    assert Store.read(fn -> HostProjects.render(world.host.id) end) == rendered
    assert DeployWorld.deploy(live.id) == live
    assert DeployWorld.records(world) == records
    assert {:ok, view} = Infrastructure.environment(world.environment_id)
    assert %{"status" => "live", "changes_waiting" => false, "addresses" => ["shop.example.com"], "live" => %{"steps" => steps}} = Payload.environment(view)
    assert Enum.all?(steps, &(&1["state"] == "done"))
    # Run again at every start, it changes nothing.
    assert migrate!(row.id) == migrated
  end

  test "one never deployed has its address on the site, or on its only app", world do
    assert %{addresses: %{"site" => %{"name" => "preview.example.com"}}} = migrate!(write_before!(world.revision, "saved").id)
    assert %{addresses: %{"web" => _}, rollout: rollout} = migrate!(write_before!(world.revision, "another_app").id)
    assert rollout == %{}
  end

  test "one with no domain, or with no app to send it to, has no address", world do
    for name <- ["no_domain", "empty_domain", "only_data"] do
      assert %{addresses: addresses} = migrate!(write_before!(world.revision, name).id)
      assert addresses == %{}, name
    end

    assert Compose.memory_mb("site") == 512
    assert Store.read(fn -> Store.all(Deploy) end) == []
  end
end
