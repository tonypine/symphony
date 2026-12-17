defmodule SymphonyElixir.Infrastructure.DeployPlanTest do
  # What a plan says, and each thing that can be known to fail, refused before anything changes.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{DeployPlan, Host, Secret, Store}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  defp plan(world, commit \\ nil), do: Infrastructure.plan_deploy(world.environment_id, commit)

  defp refused(world, commit \\ nil) do
    assert {:error, {:cannot_deploy, sentences} = reason} = plan(world, commit)
    assert Infrastructure.refusal_message(reason) == Enum.join(sentences, "\n")
    sentences
  end

  defp set_host!(world, changes) do
    {:ok, _host, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, world.host.id, changes, DateTime.utc_now()), do: {:ok, host, []}) end)
  end

  defp forget_pull_credential do
    {:ok, _forgotten, []} =
      Store.write(fn ->
        for %{name: "@symphony/image-pull:" <> _host} = secret <- Store.all(Secret), do: :ok = Store.delete(Secret, secret.id)
        {:ok, :forgotten, []}
      end)
  end

  defp deploy_block(changes), do: Enum.reduce(changes, DeployWorld.manifest(), fn {from, to}, manifest -> String.replace(manifest, from, to) end)

  test "the first plan starts everything, at the newest commit and each image's digest, and changes nothing", world do
    calls = length(DeployWorld.outside(world).calls)
    assert {:ok, plan} = plan(world)
    commit = plan["commit"]
    assert plan["title"] == "First version"
    assert plan["images"] == [%{"service" => "api", "digest" => DeployWorld.digest("shop-api", commit)}, %{"service" => "site", "digest" => DeployWorld.digest("shop-site", commit)}]
    assert plan["public"]["health_path"] == DeployPlan.health_path()
    assert plan["address"]["hostname"] == "shop.tp.dev.br"

    assert for(change <- plan["changes"], do: {change["what"], change["from"]}) ==
             [{"api", nil}, {"site", nil}, {"postgres", nil}, {"redis", nil}, {"migration", nil}, {"address", nil}]

    asked = Enum.drop(DeployWorld.outside(world).calls, calls)
    assert asked != [] and Enum.all?(asked, &(elem(&1, 0) == "GET"))
    assert DeployWorld.environment(world).status != "applying"
    # An older commit is deployed by its hash, short or whole.
    DeployWorld.commit!(world.upstream, "Second version")
    assert {:ok, %{"commit" => ^commit, "title" => "First version"}} = plan(world, String.slice(commit, 0, 8))
  end

  test "the health path is the environment's when it has one", world do
    DeployWorld.save!(world, %{rollout: %{"health_path" => "/ready"}})
    assert {:ok, %{"public" => %{"health_path" => "/ready"}}} = plan(world)
  end

  test "an environment never saved, and one whose host is gone", world do
    none = %{environment: %{}, revision: nil, host: nil, live: nil}
    assert DeployPlan.build(none, %{id: "dep_1", commit: nil}) == {:error, {:cannot_deploy, ["Save the environment first."]}}
    assert DeployPlan.build(%{none | revision: %{}}, %{id: "dep_1", commit: nil}) == {:error, {:cannot_deploy, ["The environment's host is gone: choose another."]}}
    assert world.environment_id
  end

  test "a host that is silent, whose agent is too old or that named no platform", world do
    report = DeployWorld.host(world).last_report
    set_host!(world, %{last_reported_at: "2026-01-01T00:00:00Z"})
    assert refused(world) == ["pc is offline."]
    set_host!(world, %{last_reported_at: nil})
    assert refused(world) == ["pc is offline."]
    set_host!(world, %{last_reported_at: DateTime.to_iso8601(DateTime.utc_now()), last_report: Map.delete(report, "carries_deploys")})
    assert refused(world) == ["The agent on pc is too old to deploy: it updates itself within minutes."]
    set_host!(world, %{last_report: report, agent_arch: nil})
    assert refused(world) == ["pc has not said which platform it runs."]
    set_host!(world, %{stopped_by: %{"by" => "Tony"}})
    assert refused(world) == ["pc is stopped: start it first."]
    set_host!(world, %{stopped_by: nil})
    set_host!(world, %{last_report: Map.put(report, "capacity", %{"platform" => "linux-arm64"})})
    assert Enum.all?(refused(world), &(&1 =~ "not for linux-arm64"))
  end

  test "a commit that is none, and a branch's name", world do
    assert refused(world, "deadbeef") == ["There is no commit deadbeef."]
    assert refused(world, "main") == ["There is no commit main."]
    assert refused(world, "--all") == ["There is no commit --all."]
  end

  test "a repository with no manifest, one refused, one with no deploy block, and no clone", world do
    sha = DeployWorld.commit!(world.upstream, "version: 7\nstatus: empty\n", "No deploy")
    assert refused(world) == ["shop's .symphony/manifest.yml has no deploy block at #{String.slice(sha, 0, 7)}."]
    DeployWorld.commit!(world.upstream, "version: 7\nstatus: mapped\nservices: {}\n", "Broken")
    assert [sentence] = refused(world)
    assert sentence =~ "shop's .symphony/manifest.yml is refused: "
    sha = DeployWorld.commit!(world.upstream, nil, "None")
    assert refused(world) == ["shop has no .symphony/manifest.yml at #{String.slice(sha, 0, 7)}."]
    File.rm_rf!(Path.join(world.root, "clone"))
    assert refused(world) == ["Symphony has no clone of shop."]
  end

  test "services that are on and not declared, needed and off, or none", world do
    DeployWorld.save!(world, %{services: %{"site" => %{}, "worker" => %{}, "postgres" => %{}}})

    assert refused(world) == [
             "worker is on, and the manifest's deploy block has no such service.",
             "site needs api, which is off.",
             "The migration needs redis, which is off."
           ]

    DeployWorld.save!(world, %{services: %{"postgres" => %{}}})
    assert refused(world) == ["No app service is on."]
  end

  test "an app with no migration, address or data is planned without them", world do
    DeployWorld.commit!(world.upstream, deploy_block([{"  public: site\n", ""}, {~r/  migrate: .*\n/, ""}, {"needs: [postgres, redis]", "needs: []"}]), "Bare")
    DeployWorld.save!(world, %{services: %{"site" => %{}, "api" => %{}}, domain: nil})
    assert {:ok, plan} = plan(world)
    assert %{"migration" => nil, "address" => nil, "public" => nil, "data_project" => nil} = plan
    assert plan["app"].migration == nil and plan["app"].data == nil
    assert Enum.map(plan["changes"], & &1["what"]) == ["api", "site"]
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    assert {:ok, %{projects: [], secret_names: [], deploys: [%{"project" => %{"secrets" => []}} = given]}} = Infrastructure.manifest_for_host(world.host.id)
    refute Map.has_key?(given, "data") or Map.has_key?(given, "migration")
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "failed", %{"steps" => [], "error" => "no"})]})
    assert DeployWorld.advance(deploy) == :ended

    DeployWorld.save!(world, %{services: %{"site" => %{}, "api" => %{}}})
    assert refused(world) == ["The manifest's deploy block names no public service for the address to reach."]
  end

  test "an address whose service is off", world do
    DeployWorld.save!(world, %{services: %{"api" => %{}, "postgres" => %{}, "redis" => %{}}})
    assert refused(world) == ["site, which the address reaches, is off."]
  end

  test "every image the registry does not give is named at once", world do
    DeployWorld.change(world, &%{&1 | images: %{"shop-site" => 404, "shop-api" => 404}})
    assert [api, site] = refused(world)
    assert api =~ "ghcr.io/acme/shop-api has no image for"
    assert site =~ "ghcr.io/acme/shop-site has no image for"
  end

  test "no image pull credential, and one ghcr refused", world do
    {:ok, %{"set_at" => set_at}} = Infrastructure.stored_image_pull_credential()
    deploy = DeployWorld.start!(world)
    DeployWorld.advance(deploy)
    :ok = Infrastructure.refuse_deploy_pull_credential(world.host.id, deploy.id, set_at)
    assert refused(world) == ["ghcr.io refused Symphony's image pull credential: put another."]
    forget_pull_credential()
    assert refused(world) == ["Symphony has no image pull credential."]
  end

  test "a secret store that can't be read is said, not taken for no credential", world do
    SymphonyElixir.TestSupport.unreadable_secrets!()
    assert refused(world) |> hd() == "Symphony can't read its saved secrets."
    assert {:error, {:pull_credential_unreadable, _why}} = Infrastructure.stored_image_pull_credential()
  end

  test "a DNS record someone else made, a name in no zone, an account with no credential and another Cloudflare account", world do
    DeployWorld.change(world, &put_in(&1, [:records, "rec9"], %{"name" => DeployWorld.hostname(), "type" => "A", "content" => "192.0.2.1"}))
    assert [sentence] = refused(world)
    assert sentence =~ "already has an A record Symphony didn't make"
    DeployWorld.save!(world, %{domain: %{"name" => "shop.example.com", "domain_provider_account_id" => world.account.id}})
    assert refused(world) == ["The API token sees no zone shop.example.com is in."]
    DeployWorld.save!(world)
    DeployWorld.change(world, &%{&1 | records: %{}})
    # One Symphony was only about to make holds the host to no account.
    set_host!(world, %{tunnel: %{"making" => "symphony-host-x", "account_id" => "a2"}})
    assert {:ok, _plan} = Infrastructure.plan_deploy(world.environment_id)
    set_host!(world, %{tunnel: %{"id" => "tun1", "account_id" => "a2"}})
    assert refused(world) == ["tp.dev.br is in another Cloudflare account than the tunnel of pc."]
    Vault.delete(world.account.credential_secret_id)
    assert refused(world) == ["The environment's domain account has no credential."]
    assert Infrastructure.domain_account_access(nil) == {:error, {:unknown_domain_provider_account, nil}}
  end

  test "a live version a person put up from a tag is told by its name", world do
    by_hand = %{"services" => ["site"], "data_services" => [], "images" => [%{"service" => "site", "digest" => "shop-site:by-hand"}]}
    fields = %{environment_id: world.environment_id, host_id: world.host.id, kind: "adopted", state: "live", plan: by_hand}
    live = Infrastructure.Entity.new(Infrastructure.Deploy, fields, DateTime.utc_now())
    {:ok, :put, []} = Store.write(fn -> with(:ok <- Store.insert(Infrastructure.Deploy, live), do: {:ok, :put, []}) end)
    assert {:ok, plan} = plan(world)
    assert %{"from" => "shop-site:by-hand"} = Enum.find(plan["changes"], &(&1["what"] == "site"))
  end
end
