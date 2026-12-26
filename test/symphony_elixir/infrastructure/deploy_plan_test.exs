defmodule SymphonyElixir.Infrastructure.DeployPlanTest do
  # What a plan says, and each thing that can be known to fail, refused before anything changes.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{Deploy, DeployPlan, Environment, EnvironmentRevision, Host, Secret, Store}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  defp plan(world, commit \\ nil), do: Infrastructure.plan_deploy(world.environment_id, commit)

  defp refused(world, commit \\ nil) do
    sentences = for problem <- problems(world, commit), do: problem.message
    {:error, reason} = plan(world, commit)
    assert Infrastructure.refusal_message(reason) == Enum.join(sentences, "\n")
    sentences
  end

  defp problems(world, commit \\ nil) do
    assert {:error, {:cannot_deploy, problems}} = plan(world, commit)
    problems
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
    assert plan["address"]["hostname"] == "shop.example.com"

    assert for(change <- plan["changes"], do: {change["what"], change["from"]}) ==
             [{"api", nil}, {"site", nil}, {"postgres", nil}, {"redis", nil}, {"migration", nil}, {"address", nil}]

    asked = Enum.drop(DeployWorld.outside(world).calls, calls)
    assert asked != [] and Enum.all?(asked, &(elem(&1, 0) == "GET"))
    assert DeployWorld.environment(world).status != "applying"
    # An older commit is deployed by its hash, short or whole.
    DeployWorld.commit!(world.upstream, "Second version")
    assert {:ok, %{"commit" => ^commit, "title" => "First version"}} = plan(world, String.slice(commit, 0, 8))
  end

  test "an update names the version that is live, the commits in between and the migrations it adds", world do
    manifest = deploy_block(%{"command: [bin/migrate, up]" => ~s(command: [bin/migrate, up], files: "db/*.sql")})
    add = fn name -> File.mkdir_p!(Path.join(world.upstream, "db")) && File.write!(Path.join(world.upstream, "db/#{name}"), "") end
    add.("0001_first.sql")
    add.("journal.json")
    first = DeployWorld.commit!(world.upstream, manifest, "With migrations")
    # Before anything is live every migration is new, and no version is there to compare with.
    assert {:ok, %{"live" => nil, "commits" => [], "migrations" => ["0001_first.sql"], "memory_mb" => 2432}} = plan(world)
    DeployWorld.finish!(world, DeployWorld.start!(world))

    assert {:ok, %{"commit" => ^first, "commits" => [], "migrations" => [], "changes" => [%{"what" => "migration"}]}} = plan(world)

    for number <- 1..7, do: DeployWorld.commit!(world.upstream, manifest, "Change #{number}")
    add.("0002_reviews.sql")
    DeployWorld.commit!(world.upstream, manifest, "Reviews")
    assert {:ok, plan} = plan(world)
    assert plan["title"] == "Reviews"
    assert %{"commit" => ^first, "title" => "With migrations", "memory_mb" => 2432, "committed_at" => committed_at, "id" => id} = plan["live"]
    assert {:ok, _at, 0} = DateTime.from_iso8601(committed_at)
    assert String.ends_with?(committed_at, "Z")
    assert id == Store.read(fn -> live_id(world.environment_id) end)
    assert for(commit <- plan["commits"], do: commit["title"]) == ["Reviews" | for(number <- 7..1//-1, do: "Change #{number}")]
    assert plan["migrations"] == ["0002_reviews.sql"]

    # What a live version that is gone from the clone has in between, and which migrations it ran, is not known.
    {:ok, _live, []} =
      Store.write(fn -> with({:ok, live} <- Store.update(Deploy, DeployWorld.environment(world).id |> live_id(), %{commit: String.duplicate("0", 40)}, DateTime.utc_now()), do: {:ok, live, []}) end)

    assert {:ok, %{"commits" => nil, "migrations" => nil, "changes" => changes}} = plan(world)
    assert Enum.any?(changes, &(&1["what"] == "migration"))
  end

  test "a site live since the release before this one is planned, read and deployed over, whatever its plan lacks", world do
    saved = "../../fixtures/previous_release/deploy_plans.json" |> Path.expand(__DIR__) |> File.read!() |> Jason.decode!()
    deploy = DeployWorld.start!(world)
    DeployWorld.finish!(world, deploy)

    live = fn kind, plan, adopted ->
      {:ok, _set, []} =
        Store.write(fn ->
          {:ok, _environment} = Store.update(Environment, world.environment_id, %{adopted_data: adopted}, DateTime.utc_now())
          changes = %{plan: plan, kind: kind, commit: if(kind == "deploy", do: deploy.commit)}
          with({:ok, deploy} <- Store.update(Deploy, deploy.id, changes, DateTime.utc_now()), do: {:ok, deploy, []})
        end)

      [view] = Infrastructure.environments("shop")
      assert %{"live" => %{"services" => ["api", "site", "postgres", "redis"], "address" => "shop.example.com"}, "host_silent" => false} = Infrastructure.Payload.environment(view)
      assert {:ok, plan} = plan(world)
      assert Infrastructure.Payload.deploy_plan(plan)["live"] == plan["live"]
      plan["live"]["memory_mb"]
    end

    data = saved["adopted"]["adopts"]["data"]
    assert live.("deploy", saved["deploy"], nil) == 1024 + 1408
    assert live.("deploy", saved["over"], data) == 1024 + data["memory_mb"]
    assert live.("adopted", saved["adopted"], data) == saved["adopted"]["adopted"]["memory_mb"] + data["memory_mb"]
  end

  test "a newest commit that could not be read is said, with git's reason and when the last one came", world do
    DeployWorld.commit!(world.upstream, "Second version")
    assert {:ok, %{"unread" => nil, "commit" => second}} = plan(world)
    File.rename!(world.upstream, world.upstream <> "-gone")
    assert {:ok, %{"unread" => %{"error" => error, "fetched_at" => fetched_at}, "commit" => ^second}} = plan(world)
    assert error == "'#{world.upstream}' does not appear to be a git repository"
    {:ok, fetched_at, _offset} = DateTime.from_iso8601(fetched_at)
    assert abs(DateTime.diff(DateTime.utc_now(), fetched_at)) < 60
    # A commit asked for by its hash is that commit, whatever the newest is.
    assert {:ok, %{"unread" => nil}} = plan(world, second)

    newest = %{commit: nil, by: "tony"}
    assert {:error, {:cannot_deploy, [%{message: message}]}} = Infrastructure.start_deploy(world.environment_id, newest)
    assert message =~ "The newest commit could not be read: "
    assert {:ok, %{commit: ^second}} = Infrastructure.start_deploy(world.environment_id, %{commit: second, by: "tony"})
  end

  defp live_id(environment_id), do: Deploy |> Store.all() |> Enum.find(&(&1.environment_id == environment_id and &1.state == "live")) |> Map.fetch!(:id)

  # What no page can set is in the row.
  defp set_revision!(world, changes) do
    {:atomic, :ok} = :mnesia.transaction(fn -> :mnesia.write({EnvironmentRevision.table(), world.revision.id, Map.merge(world.revision, changes)}) end)
  end

  test "the health path is the environment's when it has one", world do
    set_revision!(world, %{rollout: %{"health_path" => "/ready"}})
    assert {:ok, %{"public" => %{"health_path" => "/ready"}}} = plan(world)
  end

  test "an environment never saved, and one whose host is gone", world do
    none = %{environment: %{}, revision: nil, host: nil, live: nil, deploys: []}
    assert DeployPlan.build(none, %{id: "dep_1", commit: nil}) == {:error, {:cannot_deploy, [%{message: "Save the environment first.", fix: "environment"}]}}
    assert DeployPlan.build(%{none | revision: %{}}, %{id: "dep_1", commit: nil}) == {:error, {:cannot_deploy, [%{message: "The environment's host is gone: choose another.", fix: "environment"}]}}
    assert world.environment_id
  end

  test "a host that is silent, whose agent is too old or that named no platform", world do
    report = DeployWorld.host(world).last_report
    set_host!(world, %{last_reported_at: "2026-01-01T00:00:00Z"})
    assert refused(world) == ["pc has not answered since 00:00 UTC on Jan 1"]
    set_host!(world, %{last_reported_at: nil})
    assert refused(world) == ["pc has not answered"]
    set_host!(world, %{last_reported_at: DateTime.to_iso8601(DateTime.utc_now()), last_report: Map.delete(report, "carries_deploys")})
    assert refused(world) == ["The agent on pc is too old to deploy: it updates itself within minutes, so check again then."]
    set_host!(world, %{last_report: Map.put(report, "vm_check", %{"state" => "running"})})
    assert refused(world) == ["pc is a new VM being checked: it takes work once its checks pass."]
    set_host!(world, %{last_report: report, agent_arch: nil})
    assert refused(world) == ["pc has not said which platform it runs: check again in a minute."]
    set_host!(world, %{stopped_by: %{"by" => "Tony"}})
    assert refused(world) == ["pc is stopped: start it first."]
    set_host!(world, %{recovery: %{"step" => "delete"}})
    assert refused(world) == ["pc is being deleted: choose another."]
    set_host!(world, %{recovery: nil})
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
    assert refused(world, sha) == ["shop's .symphony/manifest.yml has no deploy block at #{String.slice(sha, 0, 7)}: add one and merge it."]
    broken = DeployWorld.commit!(world.upstream, "version: 7\nstatus: mapped\nservices: {}\n", "Broken")
    assert [sentence] = refused(world, broken)
    assert sentence =~ "shop's .symphony/manifest.yml is refused: "
    sha = DeployWorld.commit!(world.upstream, nil, "None")
    assert refused(world, sha) == ["shop has no .symphony/manifest.yml at #{String.slice(sha, 0, 7)}: add one and merge it."]
    # With none named it is the newest that can be deployed.
    assert {:ok, %{"title" => "First version"}} = plan(world)
    File.rm_rf!(Path.join(world.root, "clone"))
    assert refused(world) == ["Symphony has no clone of shop: check its Source."]
  end

  test "every service of the manifest runs but a web app that is off, which nothing that runs may need", world do
    two = deploy_block([{"public: site", "public: [site, admin]"}, {~r/^    api: \{/m, "    admin: {image: ghcr.io/acme/shop-admin, port: 3002}\n    api: {"}])
    DeployWorld.commit!(world.upstream, two, "A second web app")
    assert {:ok, %{"services" => ["api", "site"], "data_services" => ["postgres", "redis"], "more_addresses" => []}} = plan(world)

    DeployWorld.commit!(world.upstream, String.replace(two, "needs: [postgres, redis]}", "needs: [postgres, admin]}"), "The api needs the admin")
    assert refused(world) == ["api needs admin, which is off: turn it on."]
    DeployWorld.save_unchecked!(world, %{services: ["api"]})
    assert refused(world) == ["No web app is on: turn one on."]
  end

  defp says_of_files!(world, file_storage), do: set_host!(world, %{last_report: Map.put(DeployWorld.host(world).last_report, "file_storage", file_storage)})
  defp storage_limited(gigabytes), do: %{services: %{"site" => %{}, "file-storage" => %{"memory_mb" => 256, "storage_limit_mb" => gigabytes * 1024}}}

  test "a host that can't hold the site's file storage is refused, with why; one that needs none is not asked", world do
    set_host!(world, %{last_report: Map.delete(DeployWorld.host(world).last_report, "file_storage")})
    assert {:ok, _plan} = plan(world)
    DeployWorld.commit!(world.upstream, DeployWorld.file_storage_manifest(), "With files")
    assert problems(world) == [%{message: "The agent on pc is too old to run file storage: it updates itself within minutes, so check again then.", fix: nil}]

    says_of_files!(world, %{"ready" => false, "reason" => "it has no loop devices."})
    assert problems(world) == [%{message: "pc can't run file storage: it has no loop devices.", fix: nil}]

    says_of_files!(world, %{"ready" => true, "room_gb" => 4})
    assert problems(world) == [%{message: "pc has 4 GB of disk to give, and the file storage needs 5 GB: lower its size limit or choose another host.", fix: "environment"}]
    says_of_files!(world, %{"ready" => true, "room_gb" => 5})
    assert {:ok, _plan} = plan(world)
  end

  test "file storage added to a live site is the only data that starts; later only what its limit grows by has to fit", world do
    DeployWorld.finish!(world, DeployWorld.start!(world))
    DeployWorld.commit!(world.upstream, DeployWorld.file_storage_manifest(), "With files")
    assert {:ok, plan} = plan(world)
    assert for(%{"to" => "started"} = change <- plan["changes"], do: change) == [%{"what" => "file-storage", "from" => nil, "to" => "started"}]
    failed = DeployWorld.start!(world)
    DeployWorld.advance(failed)
    DeployWorld.report!(world.host, %{"file_storage" => %{"ready" => true, "room_gb" => 0}, "deploys" => [DeployWorld.said(failed, "failed", %{"error" => "no"})]})
    assert DeployWorld.advance(failed) == :ended
    # The failed deploy left its volume there, which the next one goes on with.
    assert {:ok, _plan} = plan(world)
    says_of_files!(world, %{"ready" => true, "room_gb" => 5})
    DeployWorld.finish!(world, DeployWorld.start!(world))

    DeployWorld.save_unchecked!(world, storage_limited(20))
    says_of_files!(world, %{"ready" => true, "room_gb" => 14})
    assert ["pc has 14 GB of disk to give, and the file storage needs 15 GB: " <> _rest] = refused(world)
    says_of_files!(world, %{"ready" => true, "room_gb" => 15})
    assert {:ok, plan} = plan(world)
    assert %{"what" => "file-storage size limit", "from" => "5 GB", "to" => "20 GB"} in plan["changes"]
    assert [%{size_limit_mb: 20_480}] = plan["data_project"].volumes
  end

  test "an app with no migration, address or data is planned without them", world do
    DeployWorld.commit!(world.upstream, deploy_block([{"  public: site\n", ""}, {~r/  migrate: .*\n/, ""}, {"needs: [postgres, redis]", "needs: []"}]), "Bare")
    DeployWorld.save_unchecked!(world, %{services: ["site", "api"], addresses: %{}})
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

    DeployWorld.save_unchecked!(world, %{services: ["site", "api"]})
    assert refused(world) == ["The manifest's deploy block names no public service for the address to reach: add it and merge it."]
  end

  test "a secret nobody has set is named, with its place, and so is an address there is none of", world do
    api =
      "needs: [postgres, redis], secrets: {SETUP_SECRET: {min_length: 16}, MAIL_KEY: {}}, address_env: {ADMIN_HOST: {service: admin, value: hostname}, SITE_HOST: {service: site, value: hostname}}}"

    two = deploy_block([{"public: site", "public: [site, admin]"}, {~r/^    api: \{/m, "    admin: {image: ghcr.io/acme/shop-admin, port: 3002}\n    api: {"}, {"needs: [postgres, redis]}", api}])
    DeployWorld.commit!(world.upstream, two, "With an admin")

    assert problems(world) == [
             %{message: "api's ADMIN_HOST is the address of admin, which is off: turn it on.", fix: "environment"},
             %{message: "MAIL_KEY is not set.", fix: "variables", variable: "MAIL_KEY"},
             %{message: "SETUP_SECRET is not set.", fix: "variables", variable: "SETUP_SECRET"}
           ]

    {:ok, _secret} = Infrastructure.put_secret("application_secret", "shop/production/variables/MAIL_KEY", "key")
    # Another environment's is not this one's.
    {:ok, _secret} = Infrastructure.put_secret("application_secret", "shop/preview/variables/SETUP_SECRET", "0123456789abcdef")
    assert ["api's ADMIN_HOST" <> _, "SETUP_SECRET is not set."] = refused(world)
  end

  test "a web app that runs with no address is refused: the live one's would be taken away", world do
    DeployWorld.save_unchecked!(world, %{services: ["site"], addresses: %{}})
    assert refused(world) == ["site has no address: set one."]
  end

  test "every image the registry does not give is named at once", world do
    DeployWorld.change(world, &%{&1 | images: %{"shop-site" => 404, "shop-api" => 404}})
    assert [api, site] = refused(world)
    assert api =~ ~r/^The image of api for [0-9a-f]{7} is not published, and whether it is being built is not known: shop is not on GitHub\.$/
    assert site =~ "The image of site for"
    refute api =~ "ghcr.io"
    assert [nil, nil] = for(problem <- problems(world), do: problem.fix)
    # Two services of one image are one problem, and a credential that may not read it is put right in the settings.
    DeployWorld.commit!(world.upstream, deploy_block(%{"shop-api" => "shop-site"}), "One image")
    DeployWorld.change(world, &%{&1 | images: %{"shop-site" => 403}})
    assert [%{message: "ghcr.io refused Symphony's image pull credential for the image of api and site (403)" <> _, fix: "settings"}] = problems(world)
  end

  test "no image pull credential, and one ghcr refused", world do
    {:ok, %{"set_at" => set_at}} = Infrastructure.stored_image_pull_credential()
    deploy = DeployWorld.start!(world)
    DeployWorld.advance(deploy)
    :ok = Infrastructure.refuse_deploy_pull_credential(world.host.id, deploy.id, set_at)
    assert refused(world) == ["ghcr.io refused Symphony's image pull credential: put another in Settings."]
    forget_pull_credential()
    assert problems(world) == [%{message: "Symphony has no image pull credential: add one in Settings.", fix: "settings"}]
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
    DeployWorld.save_unchecked!(world, %{services: ["site"], addresses: %{"site" => %{"name" => "shop.example.net", "domain_provider_account_id" => world.account.id}}})
    assert refused(world) == ["The API token sees no zone shop.example.net is in."]
    DeployWorld.change(world, &%{&1 | records: %{}})
    DeployWorld.save!(world)
    # One Symphony was only about to make holds the host to no account.
    set_host!(world, %{tunnel: %{"making" => "symphony-host-x", "account_id" => "a2"}})
    assert {:ok, _plan} = Infrastructure.plan_deploy(world.environment_id)
    set_host!(world, %{tunnel: %{"id" => "tun1", "account_id" => "a2"}})
    assert refused(world) == ["example.com is in another Cloudflare account than the tunnel of pc: choose another domain or host."]
    Vault.delete(world.account.credential_secret_id)
    assert refused(world) == ["The environment's domain account has no credential: add it again in Settings."]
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
