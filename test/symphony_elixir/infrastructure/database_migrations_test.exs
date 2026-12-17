defmodule SymphonyElixir.Infrastructure.DatabaseMigrationsTest do
  # What a database has is what its deploys did to it, not what the live version's files say.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{DatabaseMigrations, Deploys, Host, Store}

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  @command "command: [bin/migrate, up]"
  defp manifest(undo \\ ~s(, undo: {command: [bin/undo, down], files: "db/undo/*.sql"})),
    do: String.replace(DeployWorld.manifest(), @command, ~s(#{@command}, files: "db/*.sql") <> undo)

  defp merge!(world, files, title, manifest \\ manifest()) do
    for file <- files do
      path = Path.join([world.upstream, "db", file])
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, title)
    end

    DeployWorld.commit!(world.upstream, manifest, title)
  end

  defp live!(world, commit \\ nil), do: DeployWorld.finish!(world, DeployWorld.start!(world, commit))
  defp plan(world, commit, undo? \\ false), do: Infrastructure.plan_deploy(world.environment_id, commit, undo?)

  test "a version that failed after its migration left it in the database, and so did a rollback", world do
    first = merge!(world, ["0001_first.sql"], "First")
    live!(world)
    second = merge!(world, ["0002_second.sql"], "Second")
    broken = DeployWorld.start!(world)
    DeployWorld.advance(broken)
    steps = [%{"name" => "migrate", "state" => "done", "seconds" => 1}, %{"name" => "start", "state" => "failed", "seconds" => 1}]
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(broken, "failed", %{"steps" => steps, "error" => "unhealthy"})]})
    DeployWorld.advance(broken)
    assert {:ok, %{"kind" => "deploy", "migrations" => []}} = plan(world, second)

    live!(world, second)
    assert {:ok, %{"kind" => "rollback", "migrations" => ["0002_second.sql"], "migration" => nil}} = plan(world, first)
    live!(world, first)
    assert {:ok, %{"kind" => "deploy", "migrations" => []}} = plan(world, second)
    # The version it went back to ran no migration, and its host is asked for none.
    assert %{deploys: [given]} = elem(Infrastructure.manifest_for_host(world.host.id), 1)
    refute Map.has_key?(given, "migration") or Map.has_key?(given, "undo")
  end

  test "undone by the version that migrated last, newest first, with what it was asked and how it can't", world do
    first = merge!(world, ["0001_first.sql"], "First")
    live!(world)
    merge!(world, ["0002_second.sql", "undo/0002_second.down.sql"], "Second")
    live!(world)
    merge!(world, ["0003_third.sql", "undo/0003_third.sql"], "Third")
    third = live!(world)

    assert {:ok, %{"undo_choice" => %{"available" => true, "reason" => nil}, "migrations" => ["0002_second.sql", "0003_third.sql"], "undo" => nil}} = plan(world, first)
    assert {:ok, %{"undo" => %{"files" => ["0002_second.sql", "0003_third.sql"]}, "app" => app}} = plan(world, first, true)
    service = app.undo
    compose = Jason.decode!(app.project.files["compose.yml"])
    assert %{"command" => ["bin/undo", "down", "0003_third.sql", "0002_second.sql"], "profiles" => ["undo"], "image" => image} = compose["services"][service]
    assert image == Enum.find(third.plan["images"], &(&1["service"] == "api"))["digest"]
    assert image in app.project.images

    # An agent from before it could is never asked.
    {:ok, _host, []} =
      Store.write(fn ->
        with({:ok, host} <- Store.update(Host, world.host.id, %{last_report: Map.delete(DeployWorld.host(world).last_report, "carries_undo")}, DateTime.utc_now()), do: {:ok, host, []})
      end)

    assert {:ok, %{"undo_choice" => %{"available" => false, "reason" => "The agent on pc is too old to undo migrations"}}} = plan(world, first)
    assert {:error, {:cannot_deploy, [%{message: "The agent on pc is too old to undo migrations."}]}} = plan(world, first, true)
  end

  test "one without a script keeps them all, and is named", world do
    first = merge!(world, ["0001_first.sql"], "First")
    live!(world)
    merge!(world, ["0002_second.sql"], "Second")
    live!(world)
    assert {:ok, %{"undo_choice" => %{"available" => false, "reason" => "0002_second.sql has no undo script"}}} = plan(world, first)
    merge!(world, ["0003_third.sql", "0004_fourth.sql", "undo/0004_fourth.undo.sql"], "Third")
    live!(world)
    assert {:ok, %{"undo_choice" => %{"reason" => "0002_second.sql and 0003_third.sql have no undo script"}}} = plan(world, first)
    merge!(world, [], "No undo command", manifest(""))
    live!(world)
    assert {:ok, %{"undo_choice" => %{"reason" => "0002_second.sql, 0003_third.sql and 0004_fourth.sql have no undo script"}}} = plan(world, first)
  end

  test "nothing to undo, or nothing known of it, offers nothing", world do
    first = merge!(world, ["0001_first.sql"], "First")
    live!(world)
    merge!(world, [], "Second")
    live!(world)
    assert {:ok, %{"migrations" => [], "undo_choice" => %{"available" => false, "reason" => nil}}} = plan(world, first)
    assert {:error, {:cannot_deploy, [%{message: "There is no migration to undo."}]}} = plan(world, first, true)

    by_hand = [%{kind: "adopted", commit: nil, plan: %{}, steps: []}]
    clone = Path.join(world.root, "clone")
    assert DatabaseMigrations.applied(clone, by_hand) == nil
    assert DatabaseMigrations.applied(clone, by_hand ++ Store.read(fn -> Deploys.of_environment(world.environment_id) end)) == MapSet.new(["0001_first.sql"])
    assert DatabaseMigrations.files(clone, String.duplicate("0", 40)) == nil
    assert DatabaseMigrations.script?("0001.down.sql", "0001.sql")
    refute DatabaseMigrations.script?("0002.sql", "0001.sql")
  end

  test "a version that never ran there is not rolled back to", world do
    between = merge!(world, [], "Between")
    merge!(world, [], "Live")
    live!(world)
    assert {:error, {:cannot_deploy, [%{message: message}]}} = plan(world, between)
    assert message == "#{String.slice(between, 0, 7)} never ran on production: only a version that ran there can be rolled back to."
  end

  test "an image the version ran with that the registry no longer has is said before anything starts", world do
    first = merge!(world, [], "First")
    live!(world)
    merge!(world, [], "Second")
    live!(world)
    DeployWorld.change(world, &%{&1 | manifests: %{}})
    assert {:error, {:cannot_deploy, [%{message: api}, _site]}} = plan(world, first)
    assert api == "The image of api that #{String.slice(first, 0, 7)} ran with is no longer on ghcr.io."
  end
end
