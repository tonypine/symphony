defmodule SymphonyElixir.Infrastructure.EnvironmentDraftTest do
  # What the page that sets an environment up is told, and what a save is refused by: the same check.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure, SavedEnvironments}
  alias SymphonyElixir.Infrastructure.{Environment, EnvironmentDraft, EnvironmentServices, Host, Store}
  alias SymphonyElixir.RemoteRuns.RepoClone

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  @two """
  version: 7
  status: mapped
  facts_hash: 0123456789abcdef
  parts:
    - {id: web, kind: client, platforms: [web], framework: Next.js, delivery: deploy, paths: [web/**]}
    - {id: jobs, kind: worker, delivery: deploy, paths: [jobs/**]}
  toolchain: {lint: [{name: x, check: "true", cost: fast, tool: other, source: a b}]}
  deploy:
    services:
      web: {image: ghcr.io/acme/shop-web, port: 3000, needs: [api]}
      admin: {image: ghcr.io/acme/shop-admin, port: 3002, stack: [Vite]}
      api: {image: ghcr.io/acme/shop-api, port: 3001, needs: [postgres]}
      jobs: {image: ghcr.io/acme/shop-jobs, port: 3003}
    public: [web, admin]
  """

  defp new(world, changes \\ %{}), do: Map.merge(%{DeployWorld.draft(world, "preview") | addresses: %{"site" => DeployWorld.address(world, "preview")}}, changes)
  defp check!(draft), do: draft |> EnvironmentDraft.check() |> elem(1)

  defp merge!(world, manifest) do
    DeployWorld.commit!(world.upstream, manifest, "Another manifest")
    :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")
  end

  defp row!(entity, id, changes) do
    {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(entity, id, changes, DateTime.utc_now()), do: {:ok, row, []}) end)
  end

  test "the services are the manifest's, each with what it is and its stack", world do
    merge!(world, @two)
    assert {:ok, setup} = EnvironmentDraft.setup("shop", nil)

    assert for(service <- setup.services, do: {service.name, service.kind, service.stack, service.needs}) == [
             {"web", "web", ["Next.js"], ["api"]},
             {"admin", "web", ["Vite"], []},
             {"api", "service", [], ["postgres"]},
             {"jobs", "worker", [], []},
             {"postgres", "database", ["PostgreSQL"], []}
           ]

    assert %{name: "", name_fixed: false, host_id: nil, host_fixed: false, domains: [%{name: "example.com"}]} = setup
    assert Map.keys(setup.addresses) == ["admin", "web"]
    assert EnvironmentServices.kind("api", nil) == "service"
  end

  test "data only an off web app needs is not run, as the check and the page both say", world do
    on = fn id ->
      {:ok, %{services: services}} = EnvironmentDraft.setup("shop", id)
      for %{on: true, name: name} <- services, do: name
    end

    merge!(world, String.replace(@two, "stack: [Vite]", "needs: [redis]"))
    both = %{"web" => DeployWorld.address(world, "preview"), "admin" => DeployWorld.address(world, "admin")}
    both_on = new(world, %{services: %{"web" => %{}, "admin" => %{}}, addresses: both})
    assert %{service_count: 6, running: ~w(admin api jobs postgres redis web)} = check!(both_on)
    # A limit sent for data that does not run is not read.
    only_web = new(world, %{services: %{"web" => %{}, "redis" => %{"memory_mb" => 256}}, addresses: Map.take(both, ["web"])})
    assert %{service_count: 4, running: ~w(api jobs postgres web), can_save: true} = check!(only_web)
    assert {:ok, %{revision: revision}} = EnvironmentDraft.save(%{only_web | name: "preview2"}, "tony")
    assert on.(revision.environment_id) == ~w(web api jobs postgres)
  end

  test "the data of the live version, and what the migration needs, is on though no app needs it", world do
    data_on = fn id ->
      {:ok, %{services: services}} = EnvironmentDraft.setup("shop", id)
      for %{on: true, kind: kind, name: name} <- services, kind in ["database", "cache"], do: name
    end

    assert data_on.(nil) == ["postgres", "redis"]
    DeployWorld.finish!(world, DeployWorld.start!(world))
    merge!(world, @two)
    assert data_on.(world.environment_id) == ["postgres", "redis"]
  end

  test "a web app may be off, and takes no address and no memory; the last one may not", world do
    merge!(world, @two)
    off = new(world, %{services: %{"web" => %{"memory_mb" => 256}}, addresses: %{"web" => DeployWorld.address(world, "preview")}})
    assert %{addresses: %{"web" => nil}, service_count: 4, memory_mb: 2304, can_save: true} = check!(off)
    assert {:ok, %{environment: %{id: id}, revision: revision}} = EnvironmentDraft.save(off, "tony")
    refute Map.has_key?(revision.services, "admin")
    assert {:ok, %{services: services, addresses: addresses, name_fixed: true, host_fixed: false}} = EnvironmentDraft.setup("shop", id)
    assert %{on: false} = Enum.find(services, &(&1.name == "admin"))
    assert addresses["web"] == %{subdomain: "preview", domain: "example.com", account_id: world.account.id}

    assert EnvironmentDraft.check(new(world, %{services: %{}})) == {:error, {:cannot_save, ["No web app is on."]}}
    merge!(world, String.replace(@two, "needs: [postgres]", "needs: [postgres, admin]"))
    assert EnvironmentDraft.check(off) == {:error, {:cannot_save, ["api needs admin, which is off."]}}
  end

  test "a name that can't be one, and one that is used", world do
    for {name, problem} <- [
          {"", "Enter a name"},
          {"Preview", "Lowercase letters, numbers and hyphens, 40 at most"},
          {"pre--view", "Lowercase letters, numbers and hyphens, 40 at most"},
          {String.duplicate("a", 41), "Lowercase letters, numbers and hyphens, 40 at most"},
          {"production", "Already used"}
        ] do
      assert %{name: ^problem, can_save: false} = check!(new(world, %{name: name, environment_id: nil}))
    end

    # "shop-api" and "x" come to the Compose project "shop" and "api-x" do.
    SavedEnvironments.save!("shop-api", "x", %{host_id: world.host.id})
    assert %{name: "Already used"} = check!(new(world, %{name: "api-x"}))
    assert {:error, {:cannot_save, ["Name: Enter a name." | _]}} = EnvironmentDraft.save(new(world, %{name: ""}), nil)
  end

  test "a name a moving site's maintenance page would take is refused", world do
    for name <- ["maintenance", "production-maintenance"], do: assert(%{name: "Can't be maintenance or end in -maintenance"} = check!(new(world, %{name: name})))
    assert %{name: nil} = check!(new(world, %{name: "maintenance-tests"}))
  end

  test "a name whose project a person started on the host is refused, unless the draft takes that one over", world do
    contents = %{"projects" => [%{"name" => "shop-staging", "containers" => 1, "volumes" => ["shop-staging_data"]}], "read_at" => DateTime.to_iso8601(DateTime.utc_now())}
    row!(Host, world.host.id, %{last_report: Map.put(DeployWorld.host(world).last_report, "contents", contents)})
    assert %{name: "shop-staging is on pc already", can_save: false} = check!(new(world, %{name: "staging", environment_id: nil}))
    assert %{name: nil} = check!(new(world, %{name: "staging", environment_id: nil, takes_over: true}))
    assert %{name: nil} = check!(new(world, %{name: "qa", environment_id: nil}))

    # A host that can't read what is on it: what it last knew is read, and with nothing known the name is refused.
    DeployWorld.report!(world.host, %{"contents" => %{"error" => "docker ps failed."}})
    assert %{name: "shop-staging is on pc already"} = check!(new(world, %{name: "staging", environment_id: nil}))
    row!(Host, world.host.id, %{last_report: Map.put(DeployWorld.host(world).last_report, "contents", %{"error" => "docker ps failed."})})
    assert %{name: "What is on pc can't be read: docker ps failed", can_save: false} = check!(new(world, %{name: "qa", environment_id: nil}))
    row!(Host, world.host.id, %{last_report: Map.delete(DeployWorld.host(world).last_report, "contents")})
    assert %{name: "pc has not said what is on it yet"} = check!(new(world, %{name: "qa", environment_id: nil}))
  end

  test "an address that can't be one, that is used, or whose record someone else made", world do
    problem = fn address -> check!(new(world, %{addresses: %{"site" => address}})).addresses["site"] end
    at = &Map.merge(DeployWorld.address(world, "preview"), &1)

    assert problem.(nil) == "Choose a domain"
    assert problem.(at.(%{"subdomain" => "a b"})) == "Not a valid address"
    assert problem.(at.(%{"account_id" => "dpa_none"})) == "Choose a domain"
    assert problem.(at.(%{"subdomain" => " Shop "})) == "Used by production"
    assert problem.(at.(%{"domain" => "example.net"})) == "The API token sees no zone preview.example.net is in"
    # No subdomain is the domain itself.
    assert problem.(at.(%{"subdomain" => ""})) == nil

    SavedEnvironments.save!("blog", "live", %{host_id: world.host.id, addresses: DeployWorld.saved_address(world, "blog")})
    assert problem.(at.(%{"subdomain" => "blog"})) == "Used by blog, live"

    DeployWorld.change(world, &put_in(&1, [:records, "rec9"], %{"name" => "preview.example.com", "type" => "A", "content" => "192.0.2.1"}))
    assert problem.(at.(%{})) == "Has a DNS record (A) Symphony did not make"
    assert {:error, {:cannot_save, ["preview.example.com: Has a DNS record (A) Symphony did not make."]}} = EnvironmentDraft.save(new(world), "tony")
    # A site put up by hand has its record, and is taken over at it.
    assert {:ok, _saved} = EnvironmentDraft.save(new(world, %{takes_over: true}), "tony")

    Infrastructure.Secrets.Store.delete(world.account.credential_secret_id)
    assert problem.(at.(%{"subdomain" => "other"})) == "The domain's account has no credential"
  end

  test "two web apps can't share an address", world do
    merge!(world, @two)
    same = DeployWorld.address(world, "preview")
    both = new(world, %{services: %{"web" => %{}, "admin" => %{}}, addresses: %{"web" => same, "admin" => same}})
    assert %{addresses: %{"admin" => nil, "web" => "Used by admin"}} = check!(both)
  end

  test "each host says what is there, what this adds and what it leaves; too little can't be chosen, and names what is missing", world do
    small = DeployWorld.host!("small")
    {:ok, small} = Infrastructure.report_host(small.id, %{"status" => "live", "services" => %{}, "machine" => %{"ram_gb" => 2, "vcpu" => 2}})
    {:ok, %{host: machine}} = Infrastructure.enrol_machine("pac_owned", %{name: "studio-pc"})
    row!(Host, machine.id, %{last_report: %{"vm_platform" => "hyperv"}})
    row!(Host, world.host.id, %{machine_id: machine.id})
    mac = DeployWorld.host!("mac")
    row!(Host, mac.id, %{last_report: %{"ram_gb" => 16, "capacity" => %{"host_kind" => "macos"}}})
    going = DeployWorld.host!("going")
    row!(Host, going.id, %{machine_id: machine.id, recovery: %{"step" => "delete"}})

    assert %{hosts: [pc, short], fits: true, memory_mb: 2432} = check!(new(world))
    assert %{name: "pc", machine: "studio-pc", system: "linux", machine_system: "windows"} = pc
    assert %{spec: "Linux VM, 8 cores", adds_mb: 2432, missing_mb: 0, selectable: true} = pc
    assert pc.environments == [%{label: "shop, production", memory_mb: 2432}]
    assert %{name: "small", machine: nil, system: nil, machine_system: nil} = short
    assert %{spec: "Linux server, 2 cores", total_mb: 1792, missing_mb: 640, selectable: false} = short

    on_small = new(world, %{host_id: small.id})
    assert %{fits: false, can_save: false} = check!(on_small)
    assert {:error, {:cannot_save, ["small is 0.6 GB short of memory for it."]}} = EnvironmentDraft.save(on_small, "tony")
    assert {:error, {:cannot_save, ["Choose a host."]}} = EnvironmentDraft.save(new(world, %{host_id: nil}), "tony")

    # One that is there already may stay on a host that is full, as long as it takes no more.
    row!(Host, small.id, %{last_report: %{"ram_gb" => 32, "contents" => %{"projects" => []}}})
    {:ok, %{environment: %{id: id}}} = EnvironmentDraft.save(on_small, "tony")
    row!(Host, small.id, %{last_report: %{"ram_gb" => 2, "vm_platform" => "orbstack"}})
    assert %{fits: true, hosts: hosts} = check!(Map.put(on_small, :environment_id, id))
    assert %{spec: "Linux server", missing_mb: 640} = Enum.find(hosts, &(&1.name == "small"))
    assert %{fits: false} = check!(Map.merge(on_small, %{environment_id: id, services: %{"site" => %{"memory_mb" => 1024}}}))
  end

  test "a limit is one of the steps, the one it has, or the usual one; what the manifest does not have is refused", world do
    assert {:error, {:cannot_save, ["The memory limit of site must be one of 128 MB, " <> _]}} = EnvironmentDraft.check(new(world, %{services: %{"site" => %{"memory_mb" => 100}}}))
    assert {:error, {:cannot_save, ["The memory limit of site" <> _]}} = EnvironmentDraft.check(new(world, %{services: %{"site" => 512}}))
    assert {:error, {:cannot_save, ["The manifest has no service mongo."]}} = EnvironmentDraft.check(new(world, %{services: %{"site" => %{}, "mongo" => %{}}}))
    assert EnvironmentDraft.check(new(world, %{services: ["site"]})) == {:error, :invalid_services}
    assert %{memory_mb: 2432} = check!(new(world, %{services: %{"site" => %{}}}))
    DeployWorld.save_unchecked!(world, %{services: %{"site" => %{"memory_mb" => 700}}})
    assert %{memory_mb: 2620} = check!(%{DeployWorld.draft(world, "production") | services: %{"site" => %{"memory_mb" => 700}}})
  end

  test "saved as it is, it stays the same revision; its host may change only until it is deployed", world do
    draft = DeployWorld.draft(world, "production")
    assert {:ok, %{revision: revision}} = EnvironmentDraft.save(draft, "tony")
    assert revision == world.revision
    other = DeployWorld.host!("other")
    assert {:ok, %{environment: %{host_id: host_id}, revision: %{number: 2}}} = EnvironmentDraft.save(%{draft | host_id: other.id}, "tony")
    assert host_id == other.id
    {:ok, _back} = EnvironmentDraft.save(draft, "tony")

    DeployWorld.start!(world)
    assert EnvironmentDraft.save(%{draft | host_id: other.id}, "tony") == {:error, {:environment_deployed, "production runs on pc."}}
    assert {:ok, %{host_fixed: true}} = EnvironmentDraft.setup("shop", world.environment_id)
    row!(Environment, world.environment_id, %{removal: %{"state" => "running", "steps" => []}})
    assert EnvironmentDraft.save(draft, "tony") == {:error, {:environment_removing, "production is being removed."}}
  end

  test "data put up by hand keeps the limit its container has, which the page says why it can't change", world do
    row!(Environment, world.environment_id, %{adopted_data: %{"project" => "by-hand", "services" => ["postgres", "redis"], "memory_mb" => 2432}})
    DeployWorld.report!(world.host, %{"usage" => %{"now" => %{"by-hand/postgres" => %{"memory_mb" => 60, "limit_mb" => 2048}}}})
    {:ok, %{services: services}} = EnvironmentDraft.setup("shop", world.environment_id)
    assert %{memory_mb: 2048, memory_fixed_reason: "Put up by hand: it keeps the limit it has"} = Enum.find(services, &(&1.name == "postgres"))
    assert %{memory_mb: 384} = Enum.find(services, &(&1.name == "redis"))
    draft = %{DeployWorld.draft(world, "production") | services: %{"site" => %{}, "postgres" => %{"memory_mb" => 4096}}}
    assert {:ok, %{revision: revision}} = EnvironmentDraft.save(draft, "tony")
    assert revision.services["postgres"] == %{"memory_mb" => 1024}
    assert %{memory_mb: 3456} = check!(draft)
  end

  test "an edit sends back the limit of the live version's data, which the manifest no longer needs", world do
    DeployWorld.finish!(world, DeployWorld.start!(world))
    merge!(world, String.replace(DeployWorld.manifest(), "needs: [postgres, redis]", "needs: [postgres]"))
    {:ok, %{services: services}} = EnvironmentDraft.setup("shop", world.environment_id)
    sent = Map.new(services, &{&1.name, %{"memory_mb" => &1.memory_mb}})
    assert Map.has_key?(sent, "redis")
    draft = %{DeployWorld.draft(world, "production") | services: sent}
    assert %{can_save: true} = check!(draft)
    assert {:ok, _saved} = EnvironmentDraft.save(draft, "tony")
  end

  test "an edit sends back the odd limit of data put up by hand, and is saved; the value is not read", world do
    row!(Environment, world.environment_id, %{adopted_data: %{"project" => "by-hand", "services" => ["postgres"], "memory_mb" => 768}})
    DeployWorld.report!(world.host, %{"usage" => %{"now" => %{"by-hand/postgres" => %{"memory_mb" => 60, "limit_mb" => 768}}}})
    {:ok, %{services: services}} = EnvironmentDraft.setup("shop", world.environment_id)
    assert %{memory_mb: 768} = Enum.find(services, &(&1.name == "postgres"))
    sent = Map.new(services, &{&1.name, %{"memory_mb" => &1.memory_mb}})
    draft = %{DeployWorld.draft(world, "production") | services: Map.take(sent, ["site", "postgres"])}
    assert %{can_save: true} = check!(draft)
    assert {:ok, %{revision: revision}} = EnvironmentDraft.save(draft, "tony")
    assert revision.services["postgres"] == %{"memory_mb" => 1024}
  end

  test "file storage has a size limit of 5 GB, one of the steps, kept when none is sent and never less than what is live", world do
    merge!(world, DeployWorld.file_storage_manifest())

    storage = fn id ->
      {:ok, setup} = EnvironmentDraft.setup("shop", id)
      limits = for %{storage_limit_mb: mb, name: name} when mb != nil <- setup.services, do: {name, mb}
      {setup.storage_limit_steps, limits}
    end

    steps = [1024, 2048, 5120, 10_240, 20_480, 51_200, 102_400]
    assert storage.(nil) == {steps, [{"file-storage", 5120}]}
    draft = DeployWorld.draft(world, "production")
    sized = fn size -> %{draft | services: %{"site" => %{}, "file-storage" => %{"storage_limit_mb" => size}, "postgres" => %{"storage_limit_mb" => 1024}}} end

    for size <- [3000, "5 GB"] do
      assert EnvironmentDraft.check(sized.(size)) ==
               {:error, {:cannot_save, ["The size limit of file-storage must be one of 1 GB, 2 GB, 5 GB, 10 GB, 20 GB, 50 GB, 100 GB."]}}
    end

    assert {:ok, %{revision: revision}} = EnvironmentDraft.save(sized.(20_480), "tony")
    assert revision.services["file-storage"] == %{"memory_mb" => 256, "storage_limit_mb" => 20_480}
    assert revision.services["postgres"] == %{"memory_mb" => 1024}
    # Nothing runs with it yet, so it may still go down.
    assert %{can_save: true} = check!(sized.(1024))
    assert {:ok, %{revision: kept}} = EnvironmentDraft.save(draft, "tony")
    assert kept.services["file-storage"]["storage_limit_mb"] == 20_480

    DeployWorld.finish!(world, DeployWorld.start!(world))
    assert storage.(world.environment_id) == {[20_480, 51_200, 102_400], [{"file-storage", 20_480}]}
    assert EnvironmentDraft.save(sized.(10_240), "tony") == {:error, {:cannot_save, ["File storage has 20 GB now, and its size limit can only go up."]}}
    assert {:ok, _saved} = EnvironmentDraft.save(sized.(51_200), "tony")
  end

  test "the form and a save read the manifest as it was just merged, which the clone has not fetched; a check while typing asks nothing", world do
    DeployWorld.commit!(world.upstream, DeployWorld.file_storage_manifest(), "File storage")
    draft = DeployWorld.draft(world, "production")
    with_storage = %{draft | services: Map.put(draft.services, "file-storage", %{})}

    assert EnvironmentDraft.check(with_storage) == {:error, {:cannot_save, ["The manifest has no service file-storage."]}}
    assert {:ok, %{revision: revision}} = EnvironmentDraft.save(with_storage, "tony")
    assert revision.services["file-storage"] == %{"memory_mb" => 256, "storage_limit_mb" => 5120}

    DeployWorld.commit!(world.upstream, DeployWorld.manifest(), "No file storage")
    assert {:ok, setup} = EnvironmentDraft.setup("shop", nil)
    refute Enum.any?(setup.services, &(&1.name == "file-storage"))
  end

  test "an environment that is none or another repository's, a repository with nothing to deploy, and no domain account", world do
    assert EnvironmentDraft.setup("shop", "env_none") == {:error, {:not_found, "env_none"}}
    other = SavedEnvironments.save!("blog", "live", %{host_id: world.host.id})
    assert EnvironmentDraft.setup("shop", other.environment_id) == {:error, {:not_found, other.environment_id}}
    assert EnvironmentDraft.setup("nowhere", nil) == {:error, {:cannot_save, ["Symphony has no clone of nowhere."]}}

    for {manifest, why} <- [
          {nil, "shop has no .symphony/manifest.yml."},
          {"version: 7\nstatus: empty\n", "shop's .symphony/manifest.yml has no deploy block."},
          {"version: 7\nstatus: mapped\nservices: {}\n", "shop's .symphony/manifest.yml is refused: "}
        ] do
      merge!(world, manifest)
      assert {:error, {:cannot_save, [sentence]}} = EnvironmentDraft.setup("shop", nil)
      assert String.starts_with?(sentence, why)
      assert EnvironmentServices.manifest("shop") == nil
    end

    merge!(world, DeployWorld.manifest())

    # An address of an account that no longer sees its domain is shown whole.
    row!(Infrastructure.DomainProviderAccount, world.account.id, %{zones: [%{"name" => "example.org"}]})
    assert {:ok, %{addresses: %{"site" => %{subdomain: "", domain: "shop.example.com"}}, domains: [%{name: "example.org"}]}} = EnvironmentDraft.setup("shop", world.environment_id)
    row!(Infrastructure.DomainProviderAccount, world.account.id, %{zones: nil})
    assert {:ok, %{addresses: %{"site" => %{domain: "", account_id: nil}}, domains: []}} = EnvironmentDraft.setup("shop", nil)
  end
end
