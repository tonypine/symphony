defmodule SymphonyElixir.Infrastructure.VersionsTest do
  # The versions an environment can be taken to, from the repository's own history.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{Deploy, Deploys, PublishedImages, RepositoryHistory}
  alias SymphonyElixir.Infrastructure.{RepositoryVersion, Store, Versions}
  alias SymphonyElixir.RemoteRuns.RepoClone

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  defp manifest, do: String.replace(DeployWorld.manifest(), "command: [bin/migrate, up]", ~s(command: [bin/migrate, up], files: "db/*.sql"))
  defp clone(world), do: Path.join(world.root, "clone")

  defp merge!(world, title, file \\ nil, manifest \\ manifest()) do
    if file do
      File.mkdir_p!(Path.join(world.upstream, "db"))
      File.write!(Path.join(world.upstream, "db/" <> file), "")
    end

    commit = DeployWorld.commit!(world.upstream, manifest, title)
    :ok = RepoClone.fetch_newest(clone(world), "main")
    commit
  end

  defp deploys(world), do: Store.read(fn -> Deploys.of_environment(world.environment_id) end)

  defp list(world, tries \\ 200, revision \\ nil) do
    %{list: list} = versions = Versions.list("shop", deploys(world), revision)

    if Enum.any?(list, &(&1.images == "unknown")) and tries > 0 do
      Process.sleep(10)
      list(world, tries - 1, revision)
    else
      versions
    end
  end

  defp standing(world), do: Versions.standing("shop", Enum.find(deploys(world), &(&1.state == "live")), list(world).list)

  test "the newest are listed, with the older ones that ran there, and each one's migrations and images", world do
    DeployWorld.finish!(world, DeployWorld.start!(world))
    without = String.replace(manifest(), ~r/deploy:.*/s, "")
    merge!(world, "Nothing to deploy", nil, without)
    second = merge!(world, "Reviews", "0001_reviews.sql")
    for number <- 1..19, do: merge!(world, "Change #{number}")
    assert %{problem: nil, list: list} = list(world)
    assert length(list) == 21
    assert %{title: "Change 19", latest: true, action: "deploy", images: "published", migrations: [], ran: false, state: nil} = hd(list)
    assert %{commit: ^second, migrations: ["0001_reviews.sql"]} = Enum.at(list, 19)
    assert %{title: "First version", ran: true, state: "live", action: nil} = List.last(list)

    # The manifest is the commit's own: one without a deploy block has no image to ask for.
    DeployWorld.finish!(world, DeployWorld.start!(world))
    assert %{title: "First version", ran: true, state: nil, action: "roll_back"} = List.last(list(world).list)
    assert %{latest_commit: latest, deployable_commit: latest, behind: 0} = standing(world)
    assert latest == hd(list).commit
  end

  test "only what runs needs its images: a web app that is off needs none, and one that ran here needs no tag", world do
    DeployWorld.finish!(world, DeployWorld.start!(world))
    two = manifest() |> String.replace("public: site", "public: [site, admin]") |> String.replace(~r/^    api: \{/m, "    admin: {image: ghcr.io/acme/shop-admin, port: 3002}\n    api: {")
    merge!(world, "Admin", nil, two)
    DeployWorld.change(world, &%{&1 | images: Map.put(&1.images, "shop-admin", 404)})
    revision = DeployWorld.environment(world).current_revision_id |> then(&Store.read(fn -> Store.get(Infrastructure.EnvironmentRevision, &1) end))
    assert %{images: "published", action: "deploy"} = hd(list(world, 200, revision).list)

    # The tags of what ran are gone: it is rolled back to by its digests.
    merge!(world, "Newer")
    DeployWorld.finish!(world, DeployWorld.start!(world))
    DeployWorld.change(world, &%{&1 | images: Map.merge(&1.images, %{"shop-site" => 404, "shop-api" => 404})})
    assert %{title: "First version", ran: true, images: "published", action: "roll_back"} = List.last(list(world, 200, revision).list)
  end

  test "a version that ran with a web app off needs that app's tag once it is on, and names it", world do
    two = manifest() |> String.replace("public: site", "public: [site, admin]") |> String.replace(~r/^    api: \{/m, "    admin: {image: ghcr.io/acme/shop-admin, port: 3002}\n    api: {")
    ran = merge!(world, "Admin", nil, two)
    DeployWorld.finish!(world, DeployWorld.start!(world))
    merge!(world, "Newer", nil, two)
    DeployWorld.finish!(world, DeployWorld.start!(world))
    DeployWorld.change(world, &%{&1 | images: Map.put(&1.images, "shop-admin", 404)})
    revision = DeployWorld.save_unchecked!(world, %{services: ["site", "admin", "api"]})
    assert %{commit: ^ran, ran: true, images: "none", unpublished: ["admin"], action: nil} = Enum.find(list(world, 200, revision).list, &(&1.commit == ran))
  end

  test "a version deployed twice is judged by its newest deploy, as a rollback goes back to that one", world do
    two = manifest() |> String.replace("public: site", "public: [site, admin]") |> String.replace(~r/^    api: \{/m, "    admin: {image: ghcr.io/acme/shop-admin, port: 3002}\n    api: {")
    ran = merge!(world, "Admin", nil, two)
    DeployWorld.finish!(world, DeployWorld.start!(world))
    newer = merge!(world, "Newer", nil, two)
    DeployWorld.finish!(world, DeployWorld.start!(world))
    # Rolled back to with admin on, then the newer one again: its second deploy has admin's digest.
    revision =
      DeployWorld.save_unchecked!(world, %{
        services: ["site", "admin", "api"],
        addresses: Map.put(DeployWorld.saved_address(world, "shop"), "admin", hd(Map.values(DeployWorld.saved_address(world, "admin"))))
      })

    DeployWorld.finish!(world, DeployWorld.start!(world, ran))
    DeployWorld.finish!(world, DeployWorld.start!(world, newer))
    DeployWorld.change(world, &%{&1 | images: Map.put(&1.images, "shop-admin", 404)})
    assert %{commit: ^ran, images: "published", unpublished: [], action: "roll_back"} = Enum.find(list(world, 200, revision).list, &(&1.commit == ran))
  end

  test "a version between two others that did not run there can't be rolled back to, nor one without images", world do
    bare = merge!(world, "Bare", nil, nil)
    merge!(world, "Between")
    live = merge!(world, "Live")
    DeployWorld.finish!(world, DeployWorld.start!(world))
    merge!(world, "Newer")
    assert [newer, %{commit: ^live, state: "live"}, between, without, _first] = list(world).list
    assert %{commit: ^bare, images: "none", status: "nothing_to_deploy", action: nil} = without
    assert %{action: "deploy"} = newer
    assert %{title: "Between", action: nil} = between
    assert %{behind: 1} = standing(world)
  end

  test "one that is deployed, rolled back to or failed says so", world do
    first = DeployWorld.finish!(world, DeployWorld.start!(world))
    merge!(world, "Second")
    second = DeployWorld.start!(world)
    assert [%{state: "deploying", status: "deploying", action: nil}, %{state: "live"}] = list(world).list
    DeployWorld.advance(second)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(second, "failed", %{"error" => "no"})]})
    DeployWorld.advance(second)
    assert [%{state: "failed", status: "deploy_failed", action: "deploy"}, %{state: "live", status: "live"}] = list(world).list
    DeployWorld.finish!(world, DeployWorld.start!(world))
    DeployWorld.start!(world, first.commit)
    assert [%{state: "live"}, %{state: "rolling_back", action: nil}] = list(world).list
  end

  test "the version that serves is live while its site moves to another host", world do
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    moving = Map.merge(live, %{id: "dep_moving", state: "running", move_id: "mov_1"})
    assert [%{state: "live", action: nil}] = Versions.list("shop", deploys(world) ++ [moving]).list
  end

  test "a live version the clone does not hold is older than all there is", world do
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    {:ok, gone, []} = Store.write(fn -> with({:ok, gone} <- Store.update(Deploy, live.id, %{commit: String.duplicate("0", 40)}, DateTime.utc_now()), do: {:ok, gone, []}) end)
    assert [%{action: "deploy"}] = list(world).list
    assert %{behind: nil} = Versions.standing("shop", gone, list(world).list)
    by_hand = %{gone | commit: nil}
    assert [%{action: "deploy", ran: false}] = Versions.list("shop", [by_hand]).list
    assert %{behind: nil, latest_commit: <<_hash::binary-size(40)>>} = Versions.standing("shop", nil, list(world).list)
  end

  test "what kept the images from being read is said, and without a clone there is nothing to list", world do
    DeployWorld.change(world, &%{&1 | images: %{"shop-site" => 403, "shop-api" => 403}})
    :sys.replace_state(PublishedImages, &%{&1 | left_until: nil, problem: nil})
    Versions.list("shop", [])
    assert Enum.any?(1..200, fn _try -> Versions.list("shop", []).problem != nil or Process.sleep(10) == :never end)
    assert %{problem: "The images could not be read: ghcr.io refused the image pull credential (403).", list: [%{images: "unknown", status: "unknown", action: nil}]} = Versions.list("shop", [])
    :sys.replace_state(PublishedImages, &%{&1 | left_until: nil, problem: nil})

    assert Versions.list("nowhere", []) == %{problem: "Symphony has no clone of nowhere.", list: []}
    assert Versions.standing("nowhere", nil, []) == %{latest_commit: nil, deployable_commit: nil, behind: nil}
    assert Infrastructure.list_environments("nowhere") == []
  end

  test "what a version says of itself is read from the clone once; a manifest Symphony refuses is read again", world do
    broken = merge!(world, "Broken", nil, "version: 7\nstatus: mapped\nservices: {}\n")
    merge!(world, "Reviews", "0001_reviews.sql")
    list(world)
    kept = Store.read(fn -> Store.all(RepositoryVersion) end)
    assert length(kept) == 2
    refute broken in Enum.map(kept, & &1.commit)
    list(world)
    assert Store.read(fn -> Store.all(RepositoryVersion) end) == kept
    assert %{commit: ^broken, status: "nothing_to_deploy"} = Enum.at(list(world).list, 1)
    assert RepositoryVersion.prefix() == "rpv"
  end

  test "what git can't say is not known, not none", world do
    none = String.duplicate("0", 40)
    assert RepositoryHistory.commits(clone(world), [none]) == nil
    assert RepositoryHistory.commit(clone(world), none) == nil
    assert RepositoryHistory.files(clone(world), none, "db/*.sql") == nil
    assert RepositoryHistory.count_between(clone(world), none, "origin/main") == nil
    assert RepositoryHistory.added_files(clone(world), none, 3, "db/*.sql") == %{}
    assert RepositoryHistory.commits_of(clone(world), [none]) == []
    refute RepositoryHistory.before?(clone(world), "origin/main", "origin/main")
    refute RepositoryHistory.before?(clone(world), none, "origin/main")
  end
end
