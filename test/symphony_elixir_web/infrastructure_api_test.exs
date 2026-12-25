defmodule SymphonyElixirWeb.InfrastructureApiTest do
  # The infrastructure module's read and control API (SymphonyElixirWeb.InfrastructureController): the
  # design's scenario (section 3.2) built through the control routes, read back through the read routes,
  # and compared with the Mac app's fixtures, which must keep the read API's shape.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, put: 3, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.{AuditLog, ControlToken, DirectorMoves, Infrastructure, SavedEnvironments}
  alias SymphonyElixir.Infrastructure.{Address, Entity, Host, HostsListener, HostsTls, PublicAddress, Secret, Store}
  alias SymphonyElixir.Infrastructure.Drivers.Driver
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault

  @endpoint SymphonyElixirWeb.Endpoint
  @magalu_key "mgc-key-api-5d2e81"
  @locaweb_secret "lw-secret-api-a07c44"
  @cloudflare_token "cf-token-api-93be10"
  @drivers Path.expand("../support/fixtures/infrastructure/drivers", __DIR__)
  @director_app "macos/Tests/Fixtures/director-app/_base/api/v1/infrastructure"
  @gallery "macos/Tests/Fixtures/gallery/api/v1/infrastructure"

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)

    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})

    # Magalu and Cloudflare accept, from their drivers' recorded answers: no test reaches a provider.
    # Cloudflare's permission probes (an empty write) are invalid, as for a token that may write.
    Req.Test.stub(Driver, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)

      {status, body} =
        case {conn.method, conn.host, conn.request_path} do
          {_method, "api.magalu.cloud", _path} -> {200, driver_fixture("magalu/availability_zones_ok.json")}
          {_method, _host, "/client/v4/user/tokens/verify"} -> {200, driver_fixture("cloudflare/verify_ok.json")}
          {_method, _host, "/client/v4/zones"} -> {200, driver_fixture("cloudflare/zones_page_#{conn.query_params["page"]}.json")}
          {"POST", _host, _probe} -> {400, %{"success" => false}}
        end

      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)

    # GitHub, where Symphony downloads cloudflared from, is out of reach.
    Req.Test.stub(SymphonyElixir.Infrastructure.Cloudflared, &Req.Test.transport_error(&1, :econnrefused))

    :ok
  end

  defp driver_fixture(path), do: @drivers |> Path.join(path) |> File.read!() |> Jason.decode!()

  # The bearer plug caches the daemon's token for the BEAM's lifetime.
  defp control_token do
    case :persistent_term.get(SymphonyElixirWeb.Plugs.BearerToken, :unresolved) do
      :unresolved -> ControlToken.current()
      token -> token
    end
  end

  defp control(path, body), do: control_on(build_conn(), path, body)

  defp control_on(conn, path, body) do
    conn
    |> put_req_header("authorization", "Bearer " <> control_token())
    |> put_req_header("content-type", "application/json")
    |> post("/api/v1/control/infrastructure" <> path, Jason.encode!(body))
  end

  defp ok!(path, body), do: path |> control(body) |> json_response(200)
  defp read!(route), do: build_conn() |> get("/api/v1/infrastructure/" <> route) |> json_response(200)

  defp magalu! do
    ok!("/provider_accounts", %{kind: "host", provider_id: "prv_magalu", name: "Magalu main", default_region: "br-se1", credentials: %{api_key: @magalu_key}})["account"]
  end

  defp cloudflare! do
    ok!("/provider_accounts", %{kind: "domain", provider_id: "dpv_cloudflare", name: "Cloudflare tonypine", credentials: %{api_token: @cloudflare_token}})["account"]
  end

  defp enrolled!(owner_id, name) do
    %{"token" => token} = ok!("/hosts/enrolment_tokens", %{owner_id: owner_id})
    ok!("/hosts/enrol", %{token: token, name: name, agent_version: "0.1.4"})
  end

  # The scenario of section 3.2, through the control API: a Magalu account (its check passes), a
  # Locaweb account (refused: its provider row has no address yet), a Cloudflare account, a host under
  # Magalu and the Windows VM under Owned, and storefront's production and staging.
  defp scenario! do
    magalu = magalu!()

    locaweb =
      ok!("/provider_accounts", %{
        kind: "host",
        provider_id: "prv_locaweb",
        name: "Locaweb tonypine",
        default_region: "sao-paulo",
        credentials: %{api_key: "lw-key", secret_key: @locaweb_secret}
      })["account"]

    cloudflare = cloudflare!()
    %{"host" => magalu_host, "agent_credential" => magalu_agent} = enrolled!(magalu["id"], "br-se1-a")
    %{"host" => vm, "agent_credential" => vm_agent} = enrolled!("pac_owned", "windows-vm")

    production =
      SavedEnvironments.save!("storefront", "production", %{
        host_id: magalu_host["id"],
        services: ~w(site api worker postgres redis),
        addresses: %{"site" => %{"name" => "mayor.com.br", "domain_provider_account_id" => cloudflare["id"]}}
      })

    staging = SavedEnvironments.save!("storefront", "staging", %{host_id: vm["id"], services: ["site"]})

    %{
      magalu: magalu,
      locaweb: locaweb,
      cloudflare: cloudflare,
      magalu_host: magalu_host,
      vm: vm,
      agent_credentials: [magalu_agent, vm_agent],
      production: production,
      staging: staging
    }
  end

  describe "the read API" do
    test "answers the providers with their accounts, the hosts with their repositories and the environments with their current revision" do
      s = scenario!()

      %{"providers" => providers, "domain_providers" => [cloudflare]} = read!("providers")
      assert providers |> Enum.map(& &1["id"]) |> Enum.sort() == ["prv_locaweb", "prv_magalu", "prv_owned", "prv_tailscale"]

      accounts = Map.new(providers, &{&1["id"], Enum.map(&1["accounts"], fn account -> account["id"] end)})
      assert accounts == %{"prv_magalu" => [s.magalu["id"]], "prv_locaweb" => [s.locaweb["id"]], "prv_owned" => ["pac_owned"], "prv_tailscale" => []}
      assert %{"id" => "dpv_cloudflare", "accounts" => [%{"id" => id, "zones" => zones, "credential_check" => "ok"}]} = cloudflare
      assert id == s.cloudflare["id"] and zones != []

      [magalu] = Enum.find(providers, &(&1["id"] == "prv_magalu"))["accounts"]
      assert %{"credential_check" => "ok", "credential_secret_id" => "sec_" <> _rest} = magalu
      [locaweb] = Enum.find(providers, &(&1["id"] == "prv_locaweb"))["accounts"]
      assert %{"credential_check" => "refused", "credential_check_reason" => reason} = locaweb
      assert is_binary(reason)

      %{"hosts" => hosts} = read!("hosts")
      assert hosts |> Enum.map(&{&1["name"], &1["repositories"]}) |> Enum.sort() == [{"br-se1-a", ["storefront"]}, {"windows-vm", ["storefront"]}]

      for host <- hosts do
        refute Map.has_key?(host, "agent_credential_hash")
        assert "agc_" <> _rest = host["agent_credential_id"]
      end

      %{"environments" => environments} = read!("environments")

      assert environments |> Enum.map(&{&1["repository_id"], &1["name"], &1["current_revision"]["id"]}) |> Enum.sort() ==
               [{"storefront", "production", s.production.id}, {"storefront", "staging", s.staging.id}]

      production = Enum.find(environments, &(&1["name"] == "production"))
      assert production["host_id"] == s.magalu_host["id"]
      assert production["current_revision"]["services"]["api"] == %{"memory_mb" => 512}
      assert production["current_revision"]["addresses"]["site"]["domain_provider_account_id"] == s.cloudflare["id"]
    end

    test "no answer holds a secret: only the ids of the secrets the store keeps" do
      s = scenario!()

      answers = Enum.map_join(["providers", "hosts", "environments"], &Jason.encode!(read!(&1)))

      for secret <- [@magalu_key, @locaweb_secret, @cloudflare_token, hd(s.agent_credentials), List.last(s.agent_credentials)] do
        refute answers =~ secret
      end

      assert {:ok, %{"api_key" => @magalu_key}} = Vault.fetch(s.magalu["credential_secret_id"])
    end

    test "with nothing saved, the hosts and environments reads are empty" do
      assert %{"environments" => []} = read!("environments")
      assert %{"hosts" => []} = read!("hosts")
      assert %{"running" => [], "waiting" => _held_by_the_orchestrator} = read!("runs")
      assert %{"picture" => nil} = read!("runs/run-none/picture")
    end
  end

  describe "the control API" do
    test "an enrolled host keeps the name and port it enrolled at, where Symphony's address moves it from" do
      %{"token" => token} = ok!("/hosts/enrolment_tokens", %{owner_id: "pac_owned"})

      %{"host" => %{"id" => id}} =
        %{build_conn() | host: "192.168.1.20"}
        |> control_on("/hosts/enrol", %{token: token, name: "lan-box", kind: "machine"})
        |> json_response(200)

      assert %{reached_at: "192.168.1.20"} = Store.read(fn -> Store.get(Host, id) end)
      # The address's owner knows it at once: a run there reports where the host reaches Symphony.
      _state = :sys.get_state(Address)
      assert Address.run_api_base(id, "https://agent.example") == "https://192.168.1.20"
    end

    test "the Director restarts or recreates a host VM through its machine; a host with none is refused" do
      %{"token" => token} = ok!("/hosts/enrolment_tokens", %{owner_id: "pac_owned"})
      %{"host" => machine} = ok!("/hosts/enrol", %{token: token, name: "tony-pc", kind: "machine"})
      {:ok, %{host: host}} = Infrastructure.enrol_host_vm(machine["id"])

      assert %{"host" => %{"recovery" => %{"step" => "restart", "by" => "director"}}} = ok!("/hosts/#{host.id}/restart", %{})
      enrolled = %{enrolled_at: DateTime.to_iso8601(DateTime.utc_now())}
      enrol = fn -> with {:ok, host} <- Store.update(Host, host.id, enrolled, DateTime.utc_now()), do: {:ok, host, []} end
      {:ok, _host, []} = Store.write(enrol)
      # Its agent enrolled and has not said what lives on it: refused with what the hosts say, to confirm.
      refused = "/hosts/#{host.id}/recreate" |> control(%{}) |> json_response(409)
      assert %{"error" => %{"code" => "recreate_erases", "message" => message}} = refused
      [shown] = for %{"recreate" => erases} when erases != nil <- json_response(get(build_conn(), "/api/v1/infrastructure/hosts"), 200)["hosts"], do: erases
      assert message == Enum.join([shown["title"], shown["message"], shown["cause"]], "\n")
      assert %{"host" => %{"recovery" => %{"step" => "recreate"}}} = ok!("/hosts/#{host.id}/recreate", %{confirmed: shown["digest"]})
      assert %{"error" => %{"code" => "no_machine"}} = "/hosts/#{machine["id"]}/restart" |> control(%{}) |> json_response(422)
      assert %{"error" => %{"code" => "unknown_host"}} = "/hosts/hst_none/recreate" |> control(%{}) |> json_response(422)

      assert %{"error" => %{"code" => "no_vm_to_attach"}} = "/hosts/#{machine["id"]}/attach_vm" |> control(%{}) |> json_response(422)

      # Each is a Director move, recorded as the moves on tickets are.
      actions = for %{type: "person.action", payload: payload} <- Infrastructure.events(), do: payload.action
      assert actions == ["restart_host", "recreate_host"]

      # The machine never reported: nothing can act yet, and the host says so.
      assert %{"status" => "Machine offline", "silence" => %{"state" => "machine_offline", "reporting_vms" => []}} = Enum.find(read!("hosts")["hosts"], &(&1["id"] == host.id))
    end

    test "a person replaces a host VM once they confirmed what Replace does, a Director move" do
      %{"token" => token} = ok!("/hosts/enrolment_tokens", %{owner_id: "pac_owned"})
      %{"host" => machine} = ok!("/hosts/enrol", %{token: token, name: "tony-pc", kind: "machine"})
      {:ok, %{host: host}} = Infrastructure.enrol_host_vm(machine["id"], making: "create")

      [offer] = for %{"replace" => offer} when offer != nil <- read!("hosts")["hosts"], do: offer
      assert %{"title" => "Replace symphony-host?", "action" => "Replace", "digest" => digest} = offer
      assert %{"error" => %{"code" => "replace_changed"}} = "/hosts/#{host.id}/replace" |> control(%{}) |> json_response(409)
      assert %{"host" => %{"vm_replace" => %{"stage" => "copy", "by" => "Tony"}}} = ok!("/hosts/#{host.id}/replace", %{confirmed: digest, by: "Tony"})
      assert %{"vm_replace" => %{"stage" => "copy"}, "replace" => nil} = Enum.find(read!("hosts")["hosts"], &(&1["id"] == host.id))
      assert %{"error" => %{"code" => "replace_refused"}} = "/hosts/#{machine["id"]}/replace" |> control(%{}) |> json_response(422)

      actions = for %{type: "person.action", payload: payload} <- Infrastructure.events(), do: payload.action
      assert actions == ["replace_host"]
    end

    test "a person stops and starts a host VM, told first what goes offline" do
      %{"token" => token} = ok!("/hosts/enrolment_tokens", %{owner_id: "pac_owned"})
      %{"host" => machine} = ok!("/hosts/enrol", %{token: token, name: "tony-pc", kind: "machine"})
      {:ok, %{host: host}} = Infrastructure.enrol_host_vm(machine["id"], making: "create")
      {:ok, _} = Infrastructure.report_host(machine["id"], %{status: "live", host_vms: [%{"name" => "symphony-host", "state" => "Running"}]})
      site = %{"projects" => [%{"name" => "cycle-dev", "containers" => 2, "volumes" => ["data"]}], "age_seconds" => 0}
      {:ok, _} = Infrastructure.report_host(host.id, %{status: "live", contents: site})

      refused = "/hosts/#{host.id}/stop" |> control(%{by: "Tony"}) |> json_response(409)
      assert %{"error" => %{"code" => "stop_takes_offline", "message" => message}} = refused
      %{"stop" => shown, "vm_size" => nil, "stopped_by" => nil} = Enum.find(read!("hosts")["hosts"], &(&1["id"] == host.id))
      assert message == shown["title"] <> "\n" <> shown["message"]
      assert message =~ "cycle-dev: 2 containers, 1 volume"

      assert %{"error" => %{"code" => "invalid_field"}} = "/hosts/#{host.id}/stop" |> control(%{by: 3}) |> json_response(422)
      stop = %{by: "Tony", why: "maintenance", confirmed: shown["digest"]}
      assert %{"host" => %{"stopped_by" => %{"by" => "Tony", "why" => "maintenance"}, "vm_name" => "symphony-host"}} = ok!("/hosts/#{host.id}/stop", stop)
      assert %{"status" => "Stopping host", "stop" => nil} = Enum.find(read!("hosts")["hosts"], &(&1["id"] == host.id))
      assert %{"error" => %{"code" => "vm_stopped"}} = "/hosts/#{host.id}/restart" |> control(%{}) |> json_response(422)
      assert %{"host" => %{"stopped_by" => nil, "recovery" => %{"step" => "start"}}} = ok!("/hosts/#{host.id}/start", %{by: "Tony"})
      assert %{"error" => %{"code" => "vm_not_stopped"}} = "/hosts/#{host.id}/start" |> control(%{}) |> json_response(422)
    end

    test "refuses every write without the control token" do
      routes = [
        "/provider_accounts",
        "/provider_accounts/pac_owned/check",
        "/provider_accounts/pac_owned/remove",
        "/hosts/enrolment_tokens",
        "/hosts/enrol",
        "/environments",
        "/pairing_codes",
        "/hosts/hst_any/stop",
        "/hosts/hst_any/start"
      ]

      for route <- routes do
        conn = build_conn() |> put_req_header("content-type", "application/json") |> post("/api/v1/control/infrastructure" <> route, "{}")
        assert %{"error" => %{"code" => "unauthorized"}} = json_response(conn, 401), route
      end

      conn = build_conn() |> put_req_header("content-type", "application/json") |> put("/api/v1/control/infrastructure/hosts/hst_any/vm_settings", "{}")
      assert %{"error" => %{"code" => "unauthorized"}} = json_response(conn, 401)

      assert Infrastructure.list_provider_accounts() |> Enum.map(& &1.id) == ["pac_owned"]
      assert Infrastructure.list_hosts() == []
    end

    test "Add a machine… mints a pairing code, answered once with the onboarding page's address" do
      assert %{"code" => code, "expires_at" => _at, "join_url" => "https://symphony.test/join", "ca_sha256" => nil} =
               ok!("/pairing_codes", %{owner_id: "pac_owned"})

      assert code =~ ~r/^[A-Z2-9]{4}-[A-Z2-9]{4}$/
      refute inspect(Infrastructure.events()) =~ code

      previous = Application.get_env(:symphony_elixir, :host_agent)
      on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
      Application.put_env(:symphony_elixir, :host_agent, url: nil, tailscale_cli: "/nonexistent/tailscale")
      assert %{"join_url" => nil, "ca_sha256" => nil} = ok!("/pairing_codes", %{owner_id: "pac_owned"})
    end

    test "a join address on Symphony's own HTTPS listener comes with its authority's SHA-256" do
      start_supervised!({HostsListener, port: 0, ip: {127, 0, 0, 1}})
      port = HostsListener.port()
      previous = Application.get_env(:symphony_elixir, :host_agent)
      on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
      Application.put_env(:symphony_elixir, :host_agent, url: "https://localhost:#{port}/agent")

      fingerprint = HostsTls.fingerprint(HostsTls.ca_pem())
      assert %{"join_url" => join_url, "ca_sha256" => ^fingerprint} = ok!("/pairing_codes", %{owner_id: "pac_owned"})
      assert join_url == "https://localhost:#{port}/join"

      assert %{"error" => %{"code" => "unknown_owner"}} = "/pairing_codes" |> control(%{owner_id: "pac_nothing"}) |> json_response(404)
    end

    test "the Mac app changes a machine's host VM settings, through the one write path, with its limits read back" do
      %{"token" => token} = ok!("/hosts/enrolment_tokens", %{owner_id: "pac_owned"})
      %{"host" => %{"id" => machine_id}} = ok!("/hosts/enrol", %{token: token, name: "tony-pc", kind: "machine"})
      machine = %{vcpu: 16, ram_gb: 32, disk_free_gb: 400}
      {:ok, _} = Infrastructure.report_host(machine_id, %{status: "live", services: %{}, machine: machine})

      settings = fn body ->
        build_conn()
        |> put_req_header("authorization", "Bearer " <> control_token())
        |> put_req_header("content-type", "application/json")
        |> put("/api/v1/control/infrastructure/hosts/#{machine_id}/vm_settings", Jason.encode!(body))
      end

      assert %{"host" => %{"vm_settings" => %{"cpu_cores" => 4, "memory_gb" => 8, "disk_gb" => 100}}} =
               settings.(%{cpu_cores: 4, memory_gb: 8, disk_gb: 100}) |> json_response(200)

      assert %{"error" => %{"code" => "invalid_settings", "message" => "The disk can grow but not shrink."}} =
               settings.(%{cpu_cores: 4, memory_gb: 8, disk_gb: 60}) |> json_response(422)

      assert [%{payload: %{action: "change_host_vm_settings", by: "mac_app"}}] = Enum.filter(Infrastructure.events(), &(&1.type == "person.action"))

      hosts = read!("hosts")["hosts"]
      assert %{"vm_settings_limits" => %{"cpu_cores" => %{"min" => 1, "max" => 14}, "disk_gb" => %{"min" => 100, "max" => 480}}} = Enum.find(hosts, &(&1["id"] == machine_id))

      %{"host" => %{"id" => bare_id}} = ok!("/hosts/enrol", %{token: ok!("/hosts/enrolment_tokens", %{owner_id: "pac_owned"})["token"], name: "bare", kind: "machine"})
      assert %{"vm_settings_limits" => nil} = Enum.find(read!("hosts")["hosts"], &(&1["id"] == bare_id))
    end

    test "the Mac app changes how much work a host takes, read back with the limits it works by" do
      %{"host" => %{"id" => host_id}} = enrolled!("pac_owned", "linux-1")
      capacity = %{host_kind: "linux", slots_total: 2, slots_used: 0}
      report = %{status: "live", services: %{}, machine: %{vcpu: 6, ram_gb: 10.8}, capacity: capacity}
      {:ok, _} = Infrastructure.report_host(host_id, report)
      row = fn -> Enum.find(read!("hosts")["hosts"], &(&1["id"] == host_id)) end
      read = fn -> row.()["vm_limits"] end
      assert %{"places" => 2, "tickets" => 2, "github_jobs" => 0} = read.()

      limits = fn body, token ->
        build_conn()
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("content-type", "application/json")
        |> put("/api/v1/control/infrastructure/hosts/#{host_id}/limits", Jason.encode!(body))
      end

      assert json_response(limits.(%{places: 1}, "wrong"), 401)
      changed = %{places: 4, tickets: 3, github_jobs: 2, kept_for_github: 1, place_reserve_mb: 2048}
      assert %{"host" => %{"vm_limits" => %{"places" => 4}}} = changed |> limits.(control_token()) |> json_response(200)
      assert %{"places" => 4, "tickets" => 3, "github_jobs" => 2, "kept_for_github" => 1, "heavy_steps" => 2, "place_reserve_mb" => 2048} = read.()
      assert row.()["fewer_places_reason"] == nil

      # A site's memory leaves room for fewer than the four it is set to: the read says how many, and why.
      SavedEnvironments.save!("shop", "production", %{host_id: host_id, services: %{"site" => %{"memory_mb" => 4096}}})
      assert row.()["fewer_places_reason"] =~ ~r/\Aset to 4 at once, 3 fit: 11059 MB reported, 4352 MB promised to its sites and their connector, 0 MB kept free, 2048 MB reserved for each\z/

      assert %{"error" => %{"code" => "invalid_settings", "message" => "Tickets can't be more than what runs at once."}} =
               %{tickets: 5} |> limits.(control_token()) |> json_response(422)
    end

    test "a Mac VM is refused GitHub jobs, beside tickets or alone, in one sentence; it takes tickets" do
      %{"host" => %{"id" => host_id}} = enrolled!("pac_owned", "mac-1")
      capacity = %{host_kind: "macos", slots_total: 2, slots_used: 0}
      report = %{status: "live", services: %{}, machine: %{vcpu: 6, ram_gb: 12}, capacity: capacity}
      {:ok, _} = Infrastructure.report_host(host_id, report)

      limits = fn body ->
        build_conn()
        |> put_req_header("authorization", "Bearer " <> control_token())
        |> put_req_header("content-type", "application/json")
        |> put("/api/v1/control/infrastructure/hosts/#{host_id}/limits", Jason.encode!(body))
      end

      sentence = "A Mac VM takes no GitHub jobs: the Mac runs them in a job VM of their own."
      assert %{"error" => %{"code" => "invalid_settings", "message" => ^sentence}} = %{github_jobs: 1} |> limits.() |> json_response(422)
      assert %{"error" => %{"code" => "invalid_settings", "message" => ^sentence}} = %{tickets: 0, github_jobs: 2} |> limits.() |> json_response(422)

      assert %{"host" => %{"vm_limits" => %{"tickets" => 1, "github_jobs" => 0}}} = %{tickets: 1} |> limits.() |> json_response(200)
    end

    # A Mac and a Windows PC, each paired by a person, and what the Mac app sends to change a host's job VM.
    defp job_vm_machines! do
      now = DateTime.utc_now()
      mac = Entity.new(Host, %{name: "tony-mac", kind: "machine", agent_arch: "darwin-arm64", provider_account_id: "pac_owned"}, now)
      pc = Entity.new(Host, %{name: "tony-pc", kind: "machine", agent_arch: "windows-amd64", provider_account_id: "pac_owned"}, now)
      {:ok, :ok, []} = Store.write(fn -> {:ok, Enum.each([mac, pc], &Store.insert(Host, &1)), []} end)
      %{mac: mac.id, pc: pc.id}
    end

    defp put_job_vm(host_id, body) do
      build_conn()
      |> put_req_header("authorization", "Bearer " <> control_token())
      |> put_req_header("content-type", "application/json")
      |> put("/api/v1/control/infrastructure/hosts/#{host_id}/job_vm", Jason.encode!(body))
    end

    test "the Mac app changes what a Mac's job VM is made with, read back with the host" do
      %{mac: mac} = job_vm_machines!()
      assert Enum.find(read!("hosts")["hosts"], &(&1["id"] == mac))["job_vm"] == %{"cpu" => 8, "memory_mb" => 6144, "slots" => 1}

      assert %{"host" => %{"id" => ^mac, "job_vm" => %{"cpu" => 8, "memory_mb" => 8192, "slots" => 2}}} =
               mac |> put_job_vm(%{memory_mb: 8192, slots: 2}) |> json_response(200)

      assert Enum.find(read!("hosts")["hosts"], &(&1["id"] == mac))["job_vm"] == %{"cpu" => 8, "memory_mb" => 8192, "slots" => 2}

      assert [%{payload: %{action: "change_job_vm", host_id: ^mac}, summary: %{title: "The Director changed the Mac's job VM"}}] =
               Enum.filter(Infrastructure.events(), &(&1.type == "person.action"))

      assert [%{payload: %{host_id: ^mac, cpu: 8, memory_mb: 8192, slots: 2}, summary: %{title: "Job VM settings changed"}}] =
               Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.job_vm_changed"))
    end

    test "a job VM is refused to a host that is no Mac, to one Symphony does not know, and with settings that do not fit, each in words" do
      %{mac: mac, pc: pc} = job_vm_machines!()
      %{"host" => %{"id" => linux}} = enrolled!("pac_owned", "linux-1")

      for host <- [pc, linux] do
        assert %{"error" => %{"code" => "not_a_mac", "message" => "Only a Mac has a job VM."}} = host |> put_job_vm(%{slots: 2}) |> json_response(422)
      end

      assert %{"error" => %{"code" => "unknown_host"}} = "hst_none" |> put_job_vm(%{slots: 2}) |> json_response(422)

      for {body, sentence} <- [
            {%{cpu: 0}, "Cores must be a whole number above zero."},
            {%{memory_mb: "lots"}, "Memory must be a whole number above zero."},
            {%{slots: -1}, "Jobs at once must be a whole number above zero."},
            {%{slots: 5}, "A job VM runs 4 jobs at once at most."},
            {%{memory_mb: 2048}, "A job VM needs 4 GB of memory at least."},
            {%{slots: 5, memory_mb: 2048}, "A job VM runs 4 jobs at once at most. A job VM needs 4 GB of memory at least."}
          ] do
        assert %{"error" => %{"code" => "invalid_settings", "message" => ^sentence}} = mac |> put_job_vm(body) |> json_response(422)
      end

      assert Enum.find(read!("hosts")["hosts"], &(&1["id"] == mac))["job_vm"] == %{"cpu" => 8, "memory_mb" => 6144, "slots" => 1}
      refute Enum.any?(Infrastructure.events(), &(&1.type in ["person.action", "infrastructure.job_vm_changed"]))
    end

    test "the Mac app renames a host, read back at once with its system; a refusal is words" do
      %{mac: mac, pc: pc} = job_vm_machines!()

      rename = fn host_id, body ->
        build_conn()
        |> put_req_header("authorization", "Bearer " <> control_token())
        |> put_req_header("content-type", "application/json")
        |> put("/api/v1/control/infrastructure/hosts/#{host_id}/name", Jason.encode!(body))
      end

      assert %{"host" => %{"id" => ^mac, "name" => "Studio Mac"}} = mac |> rename.(%{name: "Studio Mac", by: "mac_app"}) |> json_response(200)
      hosts = Map.new(read!("hosts")["hosts"], &{&1["id"], {&1["name"], &1["system"]}})
      assert hosts == %{mac => {"Studio Mac", "macos"}, pc => {"tony-pc", "windows"}}
      assert [%{payload: %{by: "mac_app"}}] = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.host_renamed"))

      assert %{"error" => %{"code" => "host_name_refused", "message" => "Another host is called Studio Mac."}} =
               pc |> rename.(%{name: "studio mac"}) |> json_response(422)

      assert %{"error" => %{"message" => "Enter a name."}} = pc |> rename.(%{}) |> json_response(422)
      assert %{"error" => %{"code" => "unknown_host"}} = "hst_none" |> rename.(%{name: "Studio"}) |> json_response(422)
    end

    @tag :tmp_dir
    test "a change of a Mac's job VM is a Director move, in the audit log; a refused one records nothing", %{tmp_dir: tmp_dir} do
      %{mac: mac, pc: pc} = job_vm_machines!()

      assert {:error, :not_a_mac} = DirectorMoves.change_job_vm(pc, %{"slots" => 2}, audit_log: [dir: tmp_dir])
      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "director_move")
      assert Enum.to_list(stream) == []

      assert {:ok, %{job_vm: %{"slots" => 3}}} = DirectorMoves.change_job_vm(mac, %{"slots" => 3}, audit_log: [dir: tmp_dir])
      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "director_move")
      assert [%{"move" => "change_job_vm", "host_id" => ^mac, "host" => "tony-mac"}] = Enum.to_list(stream)
    end

    defp write(method, path, body, token \\ control_token()) do
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/json")
      |> Phoenix.ConnTest.dispatch(@endpoint, method, "/api/v1/control/infrastructure/hosts/" <> path, Jason.encode!(body))
    end

    defp read_host!(id), do: Enum.find(read!("hosts")["hosts"], &(&1["id"] == id))

    # A 12 core, 32 GB Mac whose agent lists its VMs, with a host VM beside them.
    defp mac_with_vms! do
      %{mac: mac, pc: pc} = job_vm_machines!()
      vm = Entity.new(Host, %{name: "macos-2", kind: "host", machine_id: mac, vm_name: "macos-2", provider_account_id: "pac_owned"}, DateTime.utc_now())
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(Host, vm), []} end)
      job_vm = %{"name" => "symphony-job-web", "kind" => "job", "key" => "web", "state" => "on", "made_at" => "2026-12-24T02:49:10Z"}
      capacity = %{host_kind: "macos", slots_total: 2, slots_used: 0}
      hosts = [%{host_id: vm.id, name: "macos-2", state: "Off"}]
      report = %{status: "live", machine: %{vcpu: 12, ram_gb: 32}, agent_arch: "darwin-arm64", capacity: capacity}
      listed = %{deletes_vms: true, host_vms: hosts, macos_vms: [job_vm]}
      {:ok, _} = Infrastructure.report_host(mac, Map.merge(report, listed))
      %{mac: mac, pc: pc, vm: vm.id}
    end

    @tag :tmp_dir
    test "the Mac app changes what a Mac's ticket VMs are made with, read back with the host, a Director move", %{tmp_dir: tmp_dir} do
      %{mac: mac, pc: pc} = mac_with_vms!()
      assert %{"ticket_vm" => %{"cpu" => 6, "memory_mb" => 8192}, "vm_limits" => %{"tickets" => tickets}} = read_host!(mac)
      assert read_host!(pc)["ticket_vm"] == nil

      changed = %{"cpu" => 8, "memory_mb" => 12_288}
      assert %{"host" => %{"id" => ^mac, "ticket_vm" => ^changed}} = :put |> write(mac <> "/ticket_vm", changed) |> json_response(200)
      assert read_host!(mac)["ticket_vm"] == changed
      assert [%{payload: %{action: "change_ticket_vm", host_id: ^mac}}] = Enum.filter(Infrastructure.events(), &(&1.type == "person.action"))
      assert [%{payload: %{host_id: ^mac, cpu: 8, memory_mb: 12_288}}] = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.ticket_vm_changed"))

      assert %{"error" => %{"code" => "makes_no_ticket_vms", "message" => "Only a Mac makes ticket VMs."}} = :put |> write(pc <> "/ticket_vm", changed) |> json_response(422)
      assert %{"error" => %{"code" => "unknown_host"}} = :put |> write("hst_none/ticket_vm", changed) |> json_response(422)
      assert %{"error" => %{"code" => "invalid_settings", "message" => message}} = :put |> write(mac <> "/ticket_vm", %{cpu: 13}) |> json_response(422)
      assert message == "A ticket VM can't have more cores than this Mac: it has 12."
      assert :put |> write(mac <> "/ticket_vm", changed, "wrong") |> json_response(401)

      # Two at once have to fit: a larger VM takes one at a time, and then stands in the way of a second.
      together = "Two ticket VMs at once would take 40 GB of memory, and the Mac can give 28 GB: lower their memory, or run one at a time."
      assert %{"host" => _host} = :put |> write(mac <> "/limits", %{tickets: 1, places: 1}) |> json_response(200)
      assert %{"host" => _host} = :put |> write(mac <> "/ticket_vm", %{memory_mb: 20_480}) |> json_response(200)
      assert tickets >= 1
      refused = :put |> write(mac <> "/limits", %{tickets: 2, places: 2}) |> json_response(422)
      assert %{"error" => %{"code" => "invalid_settings", "message" => ^together}} = refused
      assert %{"host" => _host} = :put |> write(mac <> "/ticket_vm", %{memory_mb: 8192}) |> json_response(200)
      assert %{"host" => %{"vm_limits" => %{"tickets" => 2}}} = :put |> write(mac <> "/limits", %{tickets: 2, places: 2}) |> json_response(200)

      assert {:error, :makes_no_ticket_vms} = DirectorMoves.change_ticket_vm(pc, %{"cpu" => 2}, audit_log: [dir: tmp_dir])
      assert {:ok, _host} = DirectorMoves.change_ticket_vm(mac, %{"cpu" => 2}, audit_log: [dir: tmp_dir])
      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "director_move")
      assert [%{"move" => "change_ticket_vm", "host_id" => ^mac}] = Enum.to_list(stream)
    end

    test "a Mac that takes runs and has not said what it has takes more of them at once" do
      %{mac: mac} = job_vm_machines!()
      capacity = %{host_kind: "macos", slots_total: 2, slots_used: 0}
      {:ok, _} = Infrastructure.report_host(mac, %{status: "live", agent_arch: "darwin-arm64", capacity: capacity})

      for tickets <- [1, 2] do
        assert %{"host" => _host} = :put |> write(mac <> "/limits", %{tickets: tickets, places: tickets}) |> json_response(200)
      end
    end

    test "a size for ticket VMs waits for a Mac that says what it has, and for an agent that takes one" do
      %{mac: mac} = job_vm_machines!()
      settings = %{memory_mb: 16_384}
      assert read_host!(mac)["ticket_vm"] == nil
      assert %{"error" => %{"code" => "no_machine_facts"}} = :put |> write(mac <> "/ticket_vm", settings) |> json_response(422)

      report = %{status: "live", machine: %{vcpu: 12, ram_gb: 32}, agent_arch: "darwin-arm64"}
      {:ok, _} = Infrastructure.report_host(mac, report)
      assert read_host!(mac)["ticket_vm"] == nil
      assert %{"error" => %{"code" => "agent_updating", "message" => message}} = :put |> write(mac <> "/ticket_vm", settings) |> json_response(422)
      assert message == "The agent on tony-mac is being updated: try again in a few minutes."

      # It has not said that it takes runs, so nobody could say one at a time: the size has to fit two.
      {:ok, _} = Infrastructure.report_host(mac, Map.put(report, :deletes_vms, true))
      assert %{"error" => %{"code" => "invalid_settings", "message" => "Two ticket VMs at once" <> _}} = :put |> write(mac <> "/ticket_vm", settings) |> json_response(422)
      assert %{"host" => %{"ticket_vm" => %{"memory_mb" => 12_288}}} = :put |> write(mac <> "/ticket_vm", %{memory_mb: 12_288}) |> json_response(200)
    end

    test "a person deletes a VM a Mac made on demand, and a host VM, confirmed with what the hosts read shows" do
      %{mac: mac, vm: vm} = mac_with_vms!()
      assert %{"macos_vms" => [%{"name" => "symphony-job-web", "delete" => %{"digest" => digest, "refused" => nil}}], "macos_image" => nil, "delete" => nil} = read_host!(mac)
      path = mac <> "/macos_vms/symphony-job-web"
      assert %{"error" => %{"code" => "delete_changed", "message" => "What Delete does changed: Delete web's job VM on tony-mac?"}} = :delete |> write(path, %{}) |> json_response(409)
      assert %{"error" => %{"code" => "invalid_field"}} = :delete |> write(path, %{by: 3, confirmed: digest}) |> json_response(422)
      assert %{"host" => %{"id" => ^mac}} = :delete |> write(path, %{by: "Tony", confirmed: digest}) |> json_response(200)
      assert %{"macos_vms" => [%{"deleting" => %{"by" => "Tony"}, "delete" => %{"refused" => "It is being deleted."}}]} = read_host!(mac)
      assert %{"error" => %{"code" => "delete_refused", "message" => "It is being deleted."}} = :delete |> write(path, %{confirmed: digest}) |> json_response(422)
      assert %{"error" => %{"code" => "unknown_vm"}} = :delete |> write(mac <> "/macos_vms/macos-2", %{}) |> json_response(422)

      assert %{"delete" => %{"title" => "Delete macos-2 on tony-mac?", "digest" => digest, "refused" => nil}} = read_host!(vm)
      assert %{"error" => %{"code" => "delete_changed"}} = :delete |> write(vm, %{}) |> json_response(409)
      assert %{"error" => %{"code" => "invalid_field"}} = :delete |> write(vm, %{by: 3, confirmed: digest}) |> json_response(422)
      deleting = :delete |> write(vm, %{by: "Tony", confirmed: digest}) |> json_response(200)
      assert %{"host" => %{"recovery" => %{"step" => "delete", "person" => "Tony"}}} = deleting
      assert %{"status" => "Deleting VM", "delete" => %{"refused" => "It is being deleted."}, "stop" => nil, "recreate" => nil} = read_host!(vm)
      assert %{"error" => %{"code" => "vm_being_deleted", "message" => "macos-2 is being deleted."}} = "/hosts/#{vm}/restart" |> control(%{}) |> json_response(422)
      assert %{"error" => %{"code" => "no_machine"}} = :delete |> write(mac, %{}) |> json_response(422)
      for route <- [vm, path], do: assert(:delete |> write(route, %{}, "wrong") |> json_response(401))
    end

    test "adds a VM to a machine, as the hosts read offers it" do
      facts = %{"vcpu" => 12, "ram_gb" => 31.7, "disk_free_gb" => 400, "host_vms" => []}
      now = DateTime.utc_now()
      machine = Entity.new(Host, %{name: "example-pc", kind: "machine", provider_account_id: "pac_owned", last_report: facts, last_reported_at: DateTime.to_iso8601(now)}, now)
      first = Entity.new(Host, %{name: "symphony-host", kind: "host", machine_id: machine.id, vm_name: "symphony-host", provider_account_id: "pac_owned"}, now)
      {:ok, :ok, []} = Store.write(fn -> {:ok, Enum.each([machine, first], &Store.insert(Host, &1)), []} end)

      read = fn -> build_conn() |> get("/api/v1/infrastructure/hosts") |> json_response(200) |> Map.fetch!("hosts") |> Map.new(&{&1["id"], &1}) end
      assert %{"system" => "linux", "refused" => nil, "suggested" => size, "vm_limits" => limits} = read.()[machine.id]["new_vm"]
      assert read.()[first.id]["new_vm"] == nil

      add = fn body, token ->
        build_conn()
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("content-type", "application/json")
        |> post("/api/v1/control/infrastructure/hosts/#{machine.id}/vms", Jason.encode!(body))
      end

      assert json_response(add.(%{name: "web", size: size}, "wrong"), 401)
      added = add.(%{name: "web", size: size, limits: limits}, control_token())
      assert %{"host" => %{"id" => id, "name" => "web"}} = json_response(added, 200)
      assert %{"vm_limits" => ^limits, "status" => "Making VM"} = read.()[id]
      assert %{"error" => %{"message" => "This machine has a VM called web."}} = %{name: "web", size: size} |> add.(control_token()) |> json_response(422)

      {:ok, _, []} = Store.write(fn -> with({:ok, row} <- Store.update(Host, machine.id, %{last_report: Map.put(facts, "ram_gb", 12)}, now), do: {:ok, row, []}) end)
      assert read.()[machine.id]["new_vm"]["refused"] =~ "is left beside"
    end

    test "checks and removes a host provider's account and a domain provider's account, each through the context" do
      magalu = magalu!()
      cloudflare = cloudflare!()

      assert %{"account" => %{"id" => id, "credential_check" => "ok"}} = ok!("/provider_accounts/#{magalu["id"]}/check", %{kind: "host"})
      assert id == magalu["id"]
      assert %{"account" => %{"zones" => [_zone | _zones]}} = ok!("/provider_accounts/#{cloudflare["id"]}/check", %{kind: "domain"})

      assert %{"account" => %{"id" => ^id}} = ok!("/provider_accounts/#{id}/remove", %{kind: "host"})
      assert %{"account" => _removed} = ok!("/provider_accounts/#{cloudflare["id"]}/remove", %{kind: "domain"})

      assert Infrastructure.list_provider_accounts() |> Enum.map(& &1.id) == ["pac_owned"]
      assert Infrastructure.list_domain_provider_accounts() == []
      assert {:error, :not_found} = Vault.fetch(magalu["credential_secret_id"])

      types = Enum.map(Infrastructure.events(), & &1.type)
      assert "infrastructure.provider_account_removed" in types and "infrastructure.domain_provider_account_removed" in types
    end

    test "refuses what the context refuses, as 404, 409 or 422 JSON naming why in a plain sentence" do
      s = scenario!()

      refusals = [
        {"/provider_accounts", %{kind: "cloud", provider_id: "prv_magalu"}, 422, "invalid_kind"},
        {"/provider_accounts", %{kind: "host", name: "No provider"}, 422, "missing_field"},
        {"/provider_accounts", %{kind: "host", provider_id: "prv_magalu", name: "Bad", credentials: "mgc-key"}, 422, "invalid_credentials"},
        {"/provider_accounts", %{kind: "host", provider_id: "prv_nowhere", name: "Nowhere", credentials: %{}}, 404, "unknown_provider"},
        {"/provider_accounts", %{kind: "host", provider_id: "prv_magalu", name: "Magalu", credentials: %{}}, 422, "missing_credential_fields"},
        {"/provider_accounts/pac_nothing/check", %{kind: "host"}, 404, "not_found"},
        {"/hosts/enrolment_tokens", %{owner_id: "pac_nothing"}, 404, "unknown_owner"},
        {"/hosts/enrolment_tokens", %{}, 422, "missing_field"},
        {"/hosts/enrol", %{token: "sec_nothing.value"}, 422, "invalid_enrolment_token"},
        {"/environments", %{repository_id: "storefront", name: "preview", host_id: "hst_nothing", services: %{}, addresses: %{}}, 422, "cannot_save"},
        {"/environments", %{repository_id: "storefront", host_id: s.vm["id"], domain: %{}}, 422, "invalid_field"},
        {"/environments", %{repository_id: "storefront", host_id: s.vm["id"], services: ["site"]}, 422, "invalid_field"},
        {"/environments/check", %{name: "preview"}, 422, "missing_field"}
      ]

      for {route, body, status, code} <- refusals do
        assert %{"error" => %{"code" => ^code, "message" => message}} = route |> control(body) |> json_response(status), "#{route} #{inspect(body)}"
        refute message =~ code
        refute message =~ "_"
      end

      setup = build_conn() |> put_req_header("authorization", "Bearer " <> control_token()) |> get("/api/v1/control/infrastructure/environments/setup")
      assert %{"error" => %{"code" => "missing_field"}} = json_response(setup, 422)
    end

    test "a Remove refused while the account is used says what uses it, and an add that requires an accepted check keeps nothing when it is refused" do
      s = scenario!()

      assert %{"error" => %{"code" => "account_in_use", "message" => "br-se1-a still uses this account."}} =
               "/provider_accounts/#{s.magalu["id"]}/remove" |> control(%{kind: "host"}) |> json_response(409)

      assert %{"error" => %{"code" => "account_in_use", "message" => "storefront production still uses this account."}} =
               "/provider_accounts/#{s.cloudflare["id"]}/remove" |> control(%{kind: "domain"}) |> json_response(409)

      before = Infrastructure.list_provider_accounts()

      body = %{
        kind: "host",
        provider_id: "prv_locaweb",
        name: "Locaweb second",
        default_region: "sao-paulo",
        credentials: %{api_key: "lw-key", secret_key: @locaweb_secret},
        require_accepted_check: true
      }

      assert %{"error" => %{"code" => "credential_refused", "message" => "The provider has no API address."}} =
               "/provider_accounts" |> control(body) |> json_response(422)

      assert Infrastructure.list_provider_accounts() == before

      accepted =
        ok!("/provider_accounts", %{
          kind: "domain",
          provider_id: "dpv_cloudflare",
          name: "Cloudflare second",
          credentials: %{api_token: @cloudflare_token},
          require_accepted_check: true
        })

      assert %{"account" => %{"credential_check" => "ok", "name" => "Cloudflare second"}} = accepted
    end

    test "a minted enrolment token comes with the cloud-init user-data that carries it" do
      %{"token" => token, "user_data" => user_data} = ok!("/hosts/enrolment_tokens", %{owner_id: "pac_owned"})
      assert user_data == Infrastructure.enrolment_user_data(token, %{agent_url: "https://symphony.test/agent", tailnet_auth_key: nil})
      assert user_data =~ "#cloud-config"
      assert user_data =~ token
    end

    test "a credential sent on add is kept in the secret store, and is in no log line, ledger event or answer" do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log([level: :debug], fn ->
          send(self(), {:answer, magalu!()})
          send(self(), {:answer, cloudflare!()})
        end)

      assert_received {:answer, magalu}
      assert_received {:answer, cloudflare}

      assert {:ok, %{"api_key" => @magalu_key}} = Vault.fetch(magalu["credential_secret_id"])
      assert {:ok, %{"api_token" => @cloudflare_token}} = Vault.fetch(cloudflare["credential_secret_id"])

      for secret <- [@magalu_key, @cloudflare_token] do
        refute log =~ secret
        refute inspect(Infrastructure.events(), limit: :infinity, printable_limit: :infinity) =~ secret
        refute Jason.encode!([magalu, cloudflare]) =~ secret
      end

      refute log =~ "credentials"
    end
  end

  describe "the image pull credential" do
    test "the Mac app sets it through the control API and reads back only whether it is set" do
      assert read!("image_pull_credential") == %{"set" => false, "refused" => false}
      assert fixture("image_pull_credential") == read!("image_pull_credential")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert ok!("/image_pull_credential", %{"username" => "fake-user", "token" => "fake-pull-token"}) == %{"set" => true}
        end)

      refute log =~ "fake-pull-token"
      assert read!("image_pull_credential") == %{"set" => true, "refused" => false}
      refute Jason.encode!(read!("image_pull_credential")) =~ "fake-pull-token"
    end

    test "a credential ghcr refused reads as refused until the Mac app puts another" do
      :ok = Infrastructure.put_image_pull_credential("fake-user", "fake-pull-token")
      [secret] = Store.read(fn -> Store.all(Secret) end)
      :ok = :mnesia.dirty_write({Secret.table(), secret.id, %{secret | refused_at: "2026-12-08T09:00:00Z"}})
      assert read!("image_pull_credential") == %{"set" => true, "refused" => true}

      assert ok!("/image_pull_credential", %{"username" => "fake-user", "token" => "fake-new-token"}) == %{"set" => true}
      assert read!("image_pull_credential") == %{"set" => true, "refused" => false}
    end

    test "a missing field is refused as 422, and a write without the control token as 401" do
      assert %{"error" => %{"code" => _code}} = "/image_pull_credential" |> control(%{"username" => "fake-user"}) |> json_response(422)
      assert %{"error" => %{"code" => _code}} = "/image_pull_credential" |> control(%{"username" => " ", "token" => "fake-pull-token"}) |> json_response(422)

      conn = build_conn() |> put_req_header("content-type", "application/json") |> post("/api/v1/control/infrastructure/image_pull_credential", "{}")
      assert %{"error" => %{"code" => "unauthorized"}} = json_response(conn, 401)
      assert read!("image_pull_credential") == %{"set" => false, "refused" => false}
    end

    test "the read route answers 405 to another method" do
      conn = build_conn() |> put_req_header("content-type", "application/json") |> post("/api/v1/infrastructure/image_pull_credential", "{}")
      assert conn.status == 405
    end
  end

  describe "Connect Claude" do
    # Claude Code is the recorded stand-in (test/support/fixtures/claude_setup_token/fake_claude): a
    # code starting good-code is accepted and prints a fake token.
    setup do
      previous = Application.get_env(:symphony_elixir, :claude_login)
      Application.put_env(:symphony_elixir, :claude_login, command: Path.expand("../support/fixtures/claude_setup_token/fake_claude", __DIR__))

      on_exit(fn ->
        if previous,
          do: Application.put_env(:symphony_elixir, :claude_login, previous),
          else: Application.delete_env(:symphony_elixir, :claude_login)

        :ok = Infrastructure.disconnect_claude()
      end)
    end

    test "the Mac app starts a login, sends the code and reads back only when it expires" do
      assert read!("claude") == %{"connected" => false, "expired" => false, "set_at" => nil, "expires_at" => nil}
      assert fixture("claude") == read!("claude")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert %{"login_id" => login_id, "url" => "https://claude.ai/oauth/authorize?" <> _query} = ok!("/claude/login", %{})
          answer = ok!("/claude/login/#{login_id}/code", %{"code" => "good-code#state"})
          assert %{"connected" => true, "expired" => false, "set_at" => set_at, "expires_at" => expires_at} = answer
          assert is_binary(set_at) and is_binary(expires_at)
          refute Jason.encode!(answer) =~ "sk-ant-oat"
        end)

      refute log =~ "sk-ant-oat"
      refute log =~ "good-code"
      assert %{"connected" => true} = read!("claude")
      refute Jason.encode!(read!("claude")) =~ "sk-ant-oat"
      refute inspect(Infrastructure.events()) =~ "sk-ant-oat"

      assert ok!("/claude/disconnect", %{}) == %{"connected" => false, "expired" => false, "set_at" => nil, "expires_at" => nil}
      assert %{"connected" => false} = read!("claude")
    end

    test "a wrong code, an unknown login and a missing code are refused" do
      %{"login_id" => login_id} = ok!("/claude/login", %{})
      assert %{"error" => %{"code" => _code, "message" => "That code wasn't accepted." <> _rest}} = "/claude/login/#{login_id}/code" |> control(%{"code" => "wrong-code"}) |> json_response(422)
      assert %{"error" => %{"code" => "unknown_login"}} = "/claude/login/cl_unknown/code" |> control(%{"code" => "good-code"}) |> json_response(404)
      assert %{"error" => %{"code" => _code}} = "/claude/login/cl_unknown/code" |> control(%{}) |> json_response(422)
      assert %{"connected" => false} = read!("claude")

      conn = build_conn() |> put_req_header("content-type", "application/json") |> post("/api/v1/control/infrastructure/claude/login", "{}")
      assert %{"error" => %{"code" => "unauthorized"}} = json_response(conn, 401)
    end

    test "the read route answers 405 to another method" do
      conn = build_conn() |> put_req_header("content-type", "application/json") |> post("/api/v1/infrastructure/claude", "{}")
      assert conn.status == 405
    end
  end

  describe "the Mac app's fixtures" do
    test "hold the scenario of section 3.2, in the director-app base and the gallery alike" do
      for name <- ["providers", "hosts", "environments", "image_pull_credential", "claude", "address"] do
        assert File.read!(Path.join(@director_app, name <> ".json")) == File.read!(Path.join(@gallery, name <> ".json")), name
      end

      %{"providers" => providers, "domain_providers" => domain_providers} = fixture("providers")

      accounts =
        for provider <- providers, account <- provider["accounts"], into: %{} do
          {account["name"], {provider["name"], account["credential_check"]}}
        end

      assert accounts == %{
               "Magalu · main" => {"Magalu Cloud", "ok"},
               "Locaweb · acme" => {"Locaweb Cloud", "refused"},
               "Tailnet · acme" => {"Tailscale", "ok"},
               "Owned" => {"Owned", nil}
             }

      assert [%{"name" => "Cloudflare", "accounts" => [%{"name" => "Cloudflare · acme", "credential_check" => "ok"}]}] = domain_providers

      %{"hosts" => hosts} = fixture("hosts")
      vm = Enum.find(hosts, &(&1["provider_account_id"] == "pac_owned"))
      assert %{"name" => "windows-vm", "created_by" => "person", "enrolled_at" => "2026-" <> _rest} = vm

      %{"environments" => environments} = fixture("environments")
      assert environments |> Enum.map(&{&1["repository_id"], &1["name"]}) |> Enum.sort() == [{"shop", "preview"}, {"shop", "production"}]
    end

    test "have the read API's shape: the same fields, of the same types" do
      scenario!()

      api_providers = read!("providers")
      fixture_providers = fixture("providers")

      assert_shape(api_providers, fixture_providers, "providers.json")
      assert_shape(api_providers["providers"], fixture_providers["providers"], "providers")
      assert_shape(Enum.flat_map(api_providers["providers"], & &1["accounts"]), Enum.flat_map(fixture_providers["providers"], & &1["accounts"]), "accounts")
      assert_shape(api_providers["domain_providers"], fixture_providers["domain_providers"], "domain_providers")

      assert_shape(
        Enum.flat_map(api_providers["domain_providers"], & &1["accounts"]),
        Enum.flat_map(fixture_providers["domain_providers"], & &1["accounts"]),
        "domain accounts"
      )

      assert_shape(read!("hosts"), fixture("hosts"), "hosts.json")
      assert_shape(read!("hosts")["hosts"], fixture("hosts")["hosts"], "hosts")

      api_environments = read!("environments")
      fixture_environments = fixture("environments")
      assert_shape(api_environments, fixture_environments, "environments.json")
      assert_shape(api_environments["environments"], fixture_environments["environments"], "environments")
      assert_shape(Enum.map(api_environments["environments"], & &1["current_revision"]), Enum.map(fixture_environments["environments"], & &1["current_revision"]), "revisions")

      # The address: a failed switch reads as the pending one, with every field an active one has.
      now = DateTime.utc_now()
      cloudflare = Enum.find(read!("providers")["domain_providers"], &(&1["id"] == "dpv_cloudflare"))["accounts"] |> hd()

      failed = %{
        via: "cloudflare",
        account_id: cloudflare["id"],
        hostname: "s.mayor.com.br",
        zone: "mayor.com.br",
        subdomain: "s",
        state: "failed",
        reason: "Funnel isn't on.",
        checks: %{"reachable" => false},
        consumers: %{}
      }

      record = Entity.new(PublicAddress, failed, now)
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(PublicAddress, record), []} end)

      api_address = read!("address")
      fixture_address = fixture("address")
      assert_shape(api_address, fixture_address, "address.json")
      assert_shape(api_address["pending"], fixture_address["active"], "address")
      assert_shape(api_address["choices"], fixture_address["choices"], "address choices")
    end
  end

  defp fixture(name), do: @director_app |> Path.join(name <> ".json") |> File.read!() |> Jason.decode!()

  # Every record of `fixtures` has the keys the API's records have, and each value the API gives a
  # type to (a value that is not null) has that type where the fixture's is not null either.
  defp assert_shape(api, fixtures, where) when is_map(api), do: assert_shape([api], [fixtures], where)

  defp assert_shape(api, fixtures, where) do
    assert [keys] = api |> Enum.map(&(&1 |> Map.keys() |> Enum.sort())) |> Enum.uniq(), where
    assert fixtures != [], where

    for record <- fixtures do
      assert record |> Map.keys() |> Enum.sort() == keys, "#{where}: #{inspect(record["id"])}"

      for key <- keys, api_value <- [Enum.find_value(api, & &1[key])], api_value != nil, record[key] != nil do
        assert type(record[key]) == type(api_value), "#{where}.#{key}"
      end
    end
  end

  defp type(value) when is_map(value), do: :object
  defp type(value) when is_list(value), do: :array
  defp type(value) when is_binary(value), do: :string
  defp type(value) when is_boolean(value), do: :boolean
  defp type(value) when is_number(value), do: :number

  describe "Symphony's public address" do
    test "reads the address, its choices and Funnel's ports; a switch answers at once and goes on in the background" do
      assert %{"active" => nil, "pending" => nil, "retiring" => [], "funnel_ports" => [443, 8443, 10_000], "choices" => []} = read!("address")

      cloudflare = cloudflare!()
      body = %{via: "cloudflare", account_id: cloudflare["id"], zone: "mayor.com.br", subdomain: "symphony"}
      assert %{"error" => %{"code" => "address_refused", "message" => "Symphony's web server isn't listening yet."}} = "/address" |> control(body) |> json_response(422)
      write_workflow_file!(Workflow.workflow_file_path(), server_port: 4123)

      assert [%{"via" => "cloudflare", "label" => "Cloudflare tonypine", "zones" => ["cycle.app", "mayor.com.br"]}] = read!("address")["choices"]

      # The switch's task, started by the app's address owner, downloads through this test's stub.
      Req.Test.allow(SymphonyElixir.Infrastructure.Cloudflared, self(), Process.whereis(SymphonyElixir.Infrastructure.Address))
      assert %{"pending" => %{"hostname" => "symphony.mayor.com.br", "state" => "bringing_up"}} = ok!("/address", body)

      # GitHub is out of reach, so Symphony can't get cloudflared: the switch fails, with why, and
      # nothing moved.
      assert Enum.find_value(1..300, fn _ -> match?(%{"pending" => %{"state" => "failed"}}, read!("address")) || (Process.sleep(10) && nil) end)
      assert %{"active" => nil, "pending" => %{"reason" => "Couldn't download cloudflared: GitHub couldn't be reached."}} = read!("address")
    end

    test "a choice Symphony refuses, and a switch while one runs" do
      assert %{"error" => %{"code" => "invalid_field", "message" => "The via isn't valid."}} = "/address" |> control(%{via: "smoke"}) |> json_response(422)
      assert %{"error" => %{"code" => "not_found"}} = "/address" |> control(%{via: "cloudflare", account_id: "dpa_none"}) |> json_response(404)

      cloudflare = cloudflare!()
      now = DateTime.utc_now()
      bringing_up = Entity.new(PublicAddress, %{via: "cloudflare", hostname: "x.mayor.com.br", state: "bringing_up"}, now)
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(PublicAddress, bringing_up), []} end)

      body = %{via: "cloudflare", account_id: cloudflare["id"], zone: "mayor.com.br", subdomain: "other"}
      assert %{"error" => %{"code" => "switch_running", "message" => "Symphony is still switching its address: wait for it to finish."}} = "/address" |> control(body) |> json_response(409)
    end

    test "the Mac app's network monitor tells Symphony the network changed; the address is brought back" do
      assert %{"ok" => true} = ok!("/network_changed", %{})
      assert build_conn() |> post("/api/v1/control/infrastructure/network_changed", %{}) |> json_response(401)
    end
  end
end
