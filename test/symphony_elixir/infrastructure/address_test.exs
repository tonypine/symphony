defmodule SymphonyElixir.Infrastructure.AddressTest do
  # The whole switch, through fakes of everything outside: Cloudflare's API (the driver's
  # `Req.Test` stand-in), the Tailscale CLI, `cloudflared`, the check from outside, and the
  # consumers. Nothing reaches a real provider, and no real token is used.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.FakeTailscale
  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Address, CommandStream, Entity, Host, PublicAddress, Secret, Store, Tunnels}
  alias SymphonyElixir.Infrastructure.Drivers.Driver
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault
  alias SymphonyElixir.RemoteRuns.Control

  @dns "mac.tail1234.ts.net"
  # How the sentences name the machine the tests run on.
  @machine SymphonyElixir.Infrastructure.Funnel.this_machine()
  @api "/client/v4"

  # The switch runs in a task of the address's owner: the Cloudflare stand-in answers every process.
  setup {Req.Test, :set_req_test_to_shared}

  setup do
    :ok = RunStore.clear()
    previous = Application.get_env(:symphony_elixir, :host_agent)
    dir = Path.join(System.tmp_dir!(), "address-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    cli = Path.join(dir, "tailscale")
    File.write!(cli, "")
    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)

    on_exit(fn ->
      RunStore.clear()
      File.rm_rf(dir)
      SymphonyElixir.TestSupport.restore_app_env(:host_agent, previous)
    end)

    empty = %{tunnels: %{}, records: %{}, ingress: %{}, healthy: true, next: 1, refuse: %{}}
    cloudflare = start_supervised!({Agent, fn -> empty end}, id: :cloudflare)
    cloudflare_api(cloudflare)

    tailnet_credentials = %{oauth_client_id: "client", oauth_client_secret: "marker"}
    {:ok, network} = Infrastructure.add_provider_account("prv_tailscale", %{name: "main", credentials: tailnet_credentials})
    {:ok, domain} = Infrastructure.add_domain_provider_account("dpv_cloudflare", %{name: "main", credentials: %{api_token: "cf-marker-token"}})
    assert domain.zones == ["tp.dev.br"]

    bin = Path.join(dir, "cloudflared")
    File.write!(bin, "#!/bin/sh\nexec sleep 30\n")
    File.chmod!(bin, 0o755)
    tunnels = Module.concat(__MODULE__, "Tunnels#{System.unique_integer([:positive])}")
    tunnels_dir = Path.join(dir, "tunnels")
    start_supervised!({Tunnels, name: tunnels, timer: fn _ms, _message -> make_ref() end, dir: tunnels_dir})

    tailscale = FakeTailscale.start(@dns)
    reach = start_supervised!({Agent, fn -> %{} end}, id: :reach)
    consumers = start_supervised!({Agent, fn -> %{github: :ok, linear: :ok} end}, id: :consumers)
    test = self()

    deps =
      Address.deps(
        port: fn -> 4000 end,
        tailscale: FakeTailscale.runner(tailscale),
        reachable: fn hostname -> Map.get(Agent.get(reach, & &1), hostname, :ok) end,
        tunnels: tunnels,
        install: fn getting -> getting.() && {:ok, bin} end,
        github: fn url -> send(test, {:github, url}) && Agent.get(consumers, & &1.github) end,
        linear: fn url, opts -> send(test, {:linear, url}) && send(test, {:linear_opts, opts}) && Agent.get(consumers, & &1.linear) end,
        instance: fn -> "test" end,
        attempts: 3,
        wait_ms: 0,
        sleep: fn 0 -> send(test, :waited) end
      )

    %{
      deps: deps,
      network: network,
      domain: domain,
      cloudflare: cloudflare,
      tailscale: tailscale,
      reach: reach,
      consumers: consumers,
      tunnels: tunnels,
      tunnels_dir: tunnels_dir
    }
  end

  # Cloudflare's API as a stand-in keeps it: tunnels, DNS records, each tunnel's ingress.
  defp cloudflare_api(cloudflare) do
    test = self()

    Req.Test.stub(Driver, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      body = if raw == "", do: nil, else: Jason.decode!(raw)
      send(test, {:cloudflare, conn.method, conn.request_path})
      {status, result} = Agent.get_and_update(cloudflare, &cloudflare_answer(&1, conn.method, conn.request_path, conn.query_params, body))
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"success" => status < 300, "result" => result})
    end)
  end

  defp cloudflare_answer(state, method, path, query, body) do
    case Map.fetch(state.refuse, {method, path}) do
      {:ok, status} -> {{status, nil}, state}
      :error -> cloudflare_route(state, method, String.replace_prefix(path, @api, ""), query, body)
    end
  end

  defp cloudflare_route(state, "GET", "/user/tokens/verify", _query, _body), do: {{200, %{"status" => "active"}}, state}
  defp cloudflare_route(state, "GET", "/zones", %{"name" => name}, _body), do: {{200, [%{"id" => "z1", "name" => name, "account" => %{"id" => "a1"}}]}, state}
  defp cloudflare_route(state, "GET", "/zones", _query, _body), do: {{200, [%{"name" => "tp.dev.br"}]}, state}

  defp cloudflare_route(state, "GET", "/accounts/a1/cfd_tunnel", %{"name" => name}, _body),
    do: {{200, for({id, ^name} <- state.tunnels, do: %{"id" => id, "name" => name})}, state}

  defp cloudflare_route(state, "POST", "/accounts/a1/cfd_tunnel", _query, %{"name" => name}) do
    id = "tun#{state.next}"
    {{200, %{"id" => id}}, %{state | tunnels: Map.put(state.tunnels, id, name), next: state.next + 1}}
  end

  defp cloudflare_route(state, method, "/accounts/a1/cfd_tunnel/" <> rest, _query, body) do
    case {method, String.split(rest, "/")} do
      {"GET", [id, "token"]} -> {{200, "token-of-" <> id}, state}
      {"PUT", [id, "configurations"]} -> {{200, %{}}, %{state | ingress: Map.put(state.ingress, id, body["config"]["ingress"])}}
      {"GET", [_id]} -> {{200, %{"status" => tunnel_status(state.healthy)}}, state}
      {"DELETE", [_id, "connections"]} -> {{200, %{}}, state}
      {"DELETE", [id]} -> {{200, %{}}, %{state | tunnels: Map.delete(state.tunnels, id)}}
    end
  end

  defp cloudflare_route(state, "GET", "/zones/z1/dns_records", %{"name" => name}, _body),
    do: {{200, for({id, %{"name" => ^name} = record} <- state.records, do: Map.put(record, "id", id))}, state}

  defp cloudflare_route(state, "POST", "/zones/z1/dns_records", _query, body) do
    id = "rec#{state.next}"
    {{200, %{"id" => id}}, %{state | records: Map.put(state.records, id, body), next: state.next + 1}}
  end

  defp cloudflare_route(state, method, "/zones/z1/dns_records/" <> id, _query, body) do
    case {method, Map.fetch(state.records, id)} do
      {"GET", {:ok, record}} -> {{200, record}, state}
      {"PATCH", {:ok, _record}} -> {{200, %{"id" => id}}, %{state | records: Map.put(state.records, id, body)}}
      {"DELETE", {:ok, _record}} -> {{200, %{}}, %{state | records: Map.delete(state.records, id)}}
      {_method, :error} -> {{404, nil}, state}
    end
  end

  defp tunnel_status(true), do: "healthy"
  defp tunnel_status(false), do: "inactive"
  defp tunnel_status(status), do: status

  defp cloudflare_state(cloudflare), do: Agent.get(cloudflare, & &1)

  # A switch as the owner runs it, the wait for DNS caches (`{:wait, id, ms}`) skipped.
  defp switch(params, deps) do
    with {:ok, record} <- Address.choose(params, deps) do
      case Address.run(record.id, deps) do
        {:wait, address_id, _ms} -> Address.finish(address_id, deps)
        result -> result
      end
    end
  end

  defp tailscale(ctx), do: %{"via" => "tailscale", "account_id" => ctx.network.id}
  defp cloudflare(ctx, subdomain \\ "symphony"), do: %{"via" => "cloudflare", "account_id" => ctx.domain.id, "zone" => "tp.dev.br", "subdomain" => subdomain}

  defp by_hostname(hostname), do: Store.read(fn -> PublicAddress |> Store.where(:hostname, hostname) |> List.last() end)
  defp event_types, do: Enum.map(Infrastructure.events(), & &1.type) |> Enum.filter(&String.starts_with?(&1, "infrastructure.address"))

  test "Tailscale first: Funnel on, checked from outside, then active, the consumers moved and the hosts given its agent channel", ctx do
    assert switch(tailscale(ctx), ctx.deps) == :ok

    assert %{state: "active", reason: nil, checks: %{"funnel" => true, "reachable" => true}, consumers: consumers} = by_hostname(@dns)
    assert consumers == %{"github" => %{"result" => "moved"}, "linear" => %{"result" => "moved"}, "hosts" => %{"result" => "none"}, "runs" => %{"result" => "none"}}
    assert FakeTailscale.funnel?(ctx.tailscale)
    assert FakeTailscale.handlers(ctx.tailscale)["/api/v1/github/webhook"] == "http://127.0.0.1:4000/api/v1/github/webhook"
    assert_received {:github, "https://" <> @dns}
    assert_received {:linear, "https://" <> @dns}
    assert Address.public_url() == "https://" <> @dns
    assert Address.agent_url() == "https://#{@dns}/agent"
    assert Application.get_env(:symphony_elixir, :host_agent)[:url] == "https://#{@dns}/agent"

    assert event_types() ==
             ~w(infrastructure.address_chosen infrastructure.address_step infrastructure.address_checked infrastructure.address_activated infrastructure.address_consumers_moved)

    assert [%{payload: %{step: "Turning Funnel on", hostname: @dns}}] = Enum.filter(Infrastructure.events(), &(&1.type == "infrastructure.address_step"))
    assert %{step: nil} = by_hostname(@dns)
  end

  test "whether Symphony answers at its address is asked from outside; with no address, its hosts reach it another way", ctx do
    assert Address.answers_from_outside() == :ok

    assert switch(tailscale(ctx), ctx.deps) == :ok
    before = Application.get_env(:symphony_elixir, :address, [])
    on_exit(fn -> Application.put_env(:symphony_elixir, :address, before) end)
    asked = self()
    resolve = fn name -> send(asked, {:asked, name}) && [] end
    Application.put_env(:symphony_elixir, :address, reachability: [resolve: resolve])

    assert Address.answers_from_outside() == {:error, "No DNS record yet"}
    assert_received {:asked, @dns}
  end

  test "then Cloudflare: the tunnel, its ingress, one CNAME and the connector come up; once reachable the consumers move and Funnel goes off", ctx do
    Agent.update(ctx.consumers, &%{&1 | linear: {:ok, ["wh1"]}})
    :ok = switch(tailscale(ctx), ctx.deps)
    assert %{consumers: %{"linear" => %{"result" => "moved", "ids" => ["wh1"]}}} = by_hostname(@dns)
    flush()

    assert switch(cloudflare(ctx), ctx.deps) == :ok

    hostname = "symphony.tp.dev.br"
    cloudflare = cloudflare_state(ctx.cloudflare)
    assert cloudflare.tunnels == %{"tun1" => "symphony-test"}
    assert [%{"name" => ^hostname, "type" => "CNAME", "content" => "tun1.cfargotunnel.com", "proxied" => true}] = Map.values(cloudflare.records)
    assert [%{"hostname" => ^hostname, "service" => "http://127.0.0.1:4000", "path" => path}, %{"service" => "http_status:404"}] = cloudflare.ingress["tun1"]
    assert path == Address.path_pattern()
    assert Regex.match?(~r/#{path}/, "/agent/report") and Regex.match?(~r/#{path}/, "/api/v1/github/webhook")
    refute Regex.match?(~r/#{path}/, "/api/v1/state") or Regex.match?(~r/#{path}/, "/agentx")
    assert Tunnels.running(ctx.tunnels) == ["tun1"]

    active = by_hostname(hostname)
    assert %{state: "active", checks: %{"tunnel" => true, "dns" => true, "reachable" => true}, tunnel_id: "tun1"} = active
    assert {:ok, %{"token" => "token-of-tun1"}} = Vault.fetch(active.tunnel_secret_id)
    assert_received {:github, "https://symphony.tp.dev.br"}
    assert_received {:linear, "https://symphony.tp.dev.br"}
    # Linear moves only Symphony's webhooks: at its addresses, or the ones it moved before.
    assert_received {:linear_opts, [own: own, ids: ["wh1"]]}
    assert Enum.sort(own) == ["https://#{@dns}", "https://symphony.tp.dev.br"]
    # Each step of the switch is on its row while it runs.
    steps = for %{type: "infrastructure.address_step", payload: %{hostname: "symphony.tp.dev.br", step: step}} <- Infrastructure.events(), do: step
    assert steps == ["Getting cloudflared", "Creating the tunnel", "Starting the connector", "Setting the DNS record"]

    assert %{state: "retired"} = by_hostname(@dns)
    refute FakeTailscale.funnel?(ctx.tailscale)
    assert Address.public_url() == "https://symphony.tp.dev.br"
    assert Application.get_env(:symphony_elixir, :host_agent)[:url] == "https://symphony.tp.dev.br/agent"
    assert "infrastructure.address_retired" in event_types()

    # Choosing it again checks it again: nothing is made twice.
    assert switch(cloudflare(ctx), ctx.deps) == :ok
    assert map_size(cloudflare_state(ctx.cloudflare).records) == 1
    assert map_size(cloudflare_state(ctx.cloudflare).tunnels) == 1
  end

  test "a check that fails moves nothing: the address says why, the active one stays, the connector stops", ctx do
    :ok = switch(tailscale(ctx), ctx.deps)
    flush()
    Agent.update(ctx.reach, &Map.put(&1, "symphony.tp.dev.br", {:error, "DNS points elsewhere"}))

    assert switch(cloudflare(ctx), ctx.deps) == {:error, "DNS points elsewhere"}
    assert_received :waited

    assert %{state: "failed", reason: "DNS points elsewhere", checks: %{"tunnel" => true, "reachable" => false}} = by_hostname("symphony.tp.dev.br")
    refute_received {:github, _url}
    refute_received {:linear, _url}
    assert %{state: "active"} = by_hostname(@dns)
    assert FakeTailscale.funnel?(ctx.tailscale)
    assert Address.public_url() == "https://" <> @dns
    assert Tunnels.running(ctx.tunnels) == []
    assert "infrastructure.address_failed" in event_types()

    view = Address.view(port: fn -> 4000 end, tailscale: FakeTailscale.runner(ctx.tailscale))
    assert %{hostname: @dns, state: "active"} = view.active
    assert %{hostname: "symphony.tp.dev.br", state: "failed", reason: "DNS points elsewhere"} = view.pending

    # A name public DNS doesn't know yet says so on its row while the switch waits.
    Agent.update(ctx.reach, &Map.put(&1, "symphony.tp.dev.br", {:error, "No DNS record yet"}))
    assert switch(cloudflare(ctx), ctx.deps) == {:error, "No DNS record yet"}
    assert "Waiting for DNS" in for(%{type: "infrastructure.address_step", payload: %{step: step}} <- Infrastructure.events(), do: step)

    # Choosing it again once it is reachable reuses the same record.
    Agent.update(ctx.reach, &Map.delete(&1, "symphony.tp.dev.br"))
    assert switch(cloudflare(ctx), ctx.deps) == :ok
    assert %{state: "active", reason: nil} = by_hostname("symphony.tp.dev.br")
    assert Store.read(fn -> length(Store.all(PublicAddress)) end) == 2

    # The active address chosen again and failing its check stays active, and says why.
    Agent.update(ctx.reach, &Map.put(&1, "symphony.tp.dev.br", {:error, "DNS points elsewhere"}))
    assert switch(cloudflare(ctx), ctx.deps) == {:error, "DNS points elsewhere"}
    assert %{state: "active", reason: "DNS points elsewhere", step: nil} = by_hostname("symphony.tp.dev.br")
  end

  test "a tunnel that never connects, and a step Cloudflare refuses, fail with their sentence", ctx do
    Agent.update(ctx.cloudflare, &%{&1 | healthy: false})
    assert switch(cloudflare(ctx), ctx.deps) == {:error, "Tunnel not connected"}
    assert %{state: "failed", checks: %{"tunnel" => false, "dns" => true}, step: nil, left_behind: [], created: %{}} = by_hostname("symphony.tp.dev.br")
    # What the switch made is deleted again: the tunnel, its DNS record, its token.
    assert %{tunnels: tunnels, records: records} = cloudflare_state(ctx.cloudflare)
    assert tunnels == %{} and records == %{}
    assert Tunnels.running(ctx.tunnels) == []
    assert by_hostname("symphony.tp.dev.br").tunnel_secret_id == nil

    Agent.update(ctx.cloudflare, &%{&1 | healthy: true, refuse: %{{"POST", @api <> "/zones/z1/dns_records"} => 403}})
    assert switch(cloudflare(ctx, "other"), ctx.deps) == {:error, "The API token may not set the DNS record of other.tp.dev.br (403)."}
    assert %{state: "failed", reason: "The API token may not set the DNS record of other.tp.dev.br (403)."} = by_hostname("other.tp.dev.br")
    assert Address.public_url() == nil

    install = Map.put(ctx.deps, :install, fn getting -> getting.() && {:error, "Couldn't download cloudflared: GitHub couldn't be reached."} end)
    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{}})
    assert switch(cloudflare(ctx, "third"), install) == {:error, "Couldn't download cloudflared: GitHub couldn't be reached."}

    next = "tun#{cloudflare_state(ctx.cloudflare).next}"
    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{{"GET", @api <> "/accounts/a1/cfd_tunnel/" <> next} => 403}})
    assert switch(cloudflare(ctx, "fourth"), ctx.deps) == {:error, "The API token may not read the tunnel (403)."}
  end

  test "Tailscale goes on a Funnel port Serve has no route of its own on; with none, the choice says why", ctx do
    runner = FakeTailscale.runner(ctx.tailscale)
    {_output, 0} = runner.("tailscale", ["serve", "--bg", "--yes", "--set-path", "/", "http://127.0.0.1:8090"])

    assert [%{via: "tailscale", hostname: hostname, reason: nil} | _cloudflare] = Address.choices(ctx.deps)
    assert hostname == @dns <> ":8443"
    # Symphony not listening yet: its name, and the choice is refused for that.
    assert [%{hostname: @dns} | _cloudflare] = Address.choices(%{ctx.deps | port: fn -> nil end})
    assert switch(tailscale(ctx), ctx.deps) == :ok
    assert %{state: "active"} = by_hostname(hostname)
    assert FakeTailscale.funnel?(ctx.tailscale, 8443)
    # The tailnet-only server on 443 stays tailnet-only.
    refute FakeTailscale.funnel?(ctx.tailscale)
    assert Address.agent_url() == "https://#{@dns}:8443/agent"

    # Taken down, then every port has a route of Serve's own: nothing to choose.
    :ok = switch(cloudflare(ctx), ctx.deps)
    for port <- [8443, 10_000], do: {_output, 0} = runner.("tailscale", ["serve", "--bg", "--yes", "--https=#{port}", "--set-path", "/x", "http://127.0.0.1:9000"])
    assert [%{via: "tailscale", hostname: nil, reason: "No Funnel port is free: " <> _routes} | _cloudflare] = Address.choices(ctx.deps)
    assert {:error, {:address_refused, "No Funnel port is free: " <> _routes}} = Address.choose(tailscale(ctx), ctx.deps)
  end

  test "Funnel that can't come up, or a tailnet name that changed, fails the switch", ctx do
    FakeTailscale.fail(ctx.tailscale, ["funnel"], "Funnel not available; \"funnel\" node attribute not set.")
    assert switch(tailscale(ctx), ctx.deps) == {:error, "Funnel isn't allowed for #{@machine}: allow it in the tailnet's policy, in Tailscale's admin console."}

    {:ok, record} = Address.choose(tailscale(ctx), ctx.deps)
    other = FakeTailscale.start("renamed.tail1234.ts.net")
    assert Address.run(record.id, %{ctx.deps | tailscale: FakeTailscale.runner(other)}) == {:error, "#{machine()}'s tailnet name is renamed.tail1234.ts.net now: choose Tailscale again."}

    # Funnel came up, then went off before the check: the check says so.
    {:ok, record} = Address.choose(tailscale(ctx), ctx.deps)
    FakeTailscale.fail(ctx.tailscale, ["funnel"], "")
    Agent.update(ctx.tailscale, &%{&1 | failures: %{}})
    runner = FakeTailscale.runner(ctx.tailscale)

    turned_off = fn cli, args ->
      reads = Process.get(:status_reads, 0)
      if args == ["serve", "status", "--json"], do: Process.put(:status_reads, reads + 1)
      if args == ["serve", "status", "--json"] and reads >= 2, do: {"{}", 0}, else: runner.(cli, args)
    end

    assert Address.run(record.id, %{ctx.deps | tailscale: turned_off}) == {:error, "Funnel off"}
  end

  test "a consumer that doesn't move keeps the old address up; choosing the new one again retries and takes it down", ctx do
    :ok = switch(tailscale(ctx), ctx.deps)
    Agent.update(ctx.consumers, &%{&1 | linear: {:error, "Linear refused to move its webhook: Symphony's API key needs a workspace admin's access."}})

    assert switch(cloudflare(ctx), ctx.deps) == :ok
    assert %{state: "active", consumers: %{"linear" => %{"result" => "failed", "reason" => "Linear refused" <> _}}} = by_hostname("symphony.tp.dev.br")
    assert %{state: "retiring"} = by_hostname(@dns)
    assert FakeTailscale.funnel?(ctx.tailscale)
    assert [%{hostname: @dns}] = Address.view(tailscale: FakeTailscale.runner(ctx.tailscale)).retiring

    Agent.update(ctx.consumers, &%{&1 | linear: :none})
    assert switch(cloudflare(ctx), ctx.deps) == :ok
    assert %{consumers: %{"linear" => %{"result" => "none"}}} = by_hostname("symphony.tp.dev.br")
    assert %{state: "retired"} = by_hostname(@dns)
  end

  test "Cloudflare to another Cloudflare name shares the tunnel: the old name leaves its ingress and DNS, the tunnel stays", ctx do
    :ok = switch(cloudflare(ctx, "old"), ctx.deps)
    :ok = switch(cloudflare(ctx, "new"), ctx.deps)

    cloudflare = cloudflare_state(ctx.cloudflare)
    assert Map.keys(cloudflare.tunnels) == ["tun1"]
    assert [%{"name" => "new.tp.dev.br"}] = Map.values(cloudflare.records)
    assert [%{"hostname" => "new.tp.dev.br"}, %{"service" => "http_status:404"}] = cloudflare.ingress["tun1"]
    assert Tunnels.running(ctx.tunnels) == ["tun1"]
    old = by_hostname("old.tp.dev.br")
    assert %{state: "retired", tunnel_secret_id: nil} = old
    refute Store.read(fn -> Enum.any?(Store.all(Secret), &(&1.owner_id == old.id)) end)
    assert "infrastructure.secret_removed" in Enum.map(Infrastructure.events(), & &1.type)

    # Then to Tailscale: the last name on the tunnel takes the tunnel down with it.
    :ok = switch(tailscale(ctx), ctx.deps)
    assert cloudflare_state(ctx.cloudflare).tunnels == %{}
    assert cloudflare_state(ctx.cloudflare).records == %{}
    assert Tunnels.running(ctx.tunnels) == []
  end

  test "an old address Symphony can't take down says why and stays retiring", ctx do
    :ok = switch(cloudflare(ctx, "old"), ctx.deps)
    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{{"DELETE", @api <> "/accounts/a1/cfd_tunnel/tun1"} => 403}})
    :ok = switch(tailscale(ctx), ctx.deps)
    assert %{state: "retiring", reason: "Not taken down: The API token may not delete the tunnel (403)."} = by_hostname("old.tp.dev.br")

    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{}})
    FakeTailscale.fail(ctx.tailscale, ["serve", "--bg"], "boom")
    :ok = switch(cloudflare(ctx, "old"), ctx.deps)
    assert %{state: "retiring", reason: "Not taken down: Tailscale refused to change Funnel."} = by_hostname(@dns)
  end

  test "the choice is checked before anything is kept", ctx do
    assert Address.choose(%{"via" => "carrier-pigeon", "account_id" => "x"}, ctx.deps) == {:error, {:invalid_field, "via"}}
    assert Address.choose(%{"via" => "tailscale"}, ctx.deps) == {:error, {:missing_field, "account_id"}}
    assert Address.choose(%{"via" => "tailscale", "account_id" => ctx.domain.id}, ctx.deps) == {:error, {:not_found, ctx.domain.id}}
    assert Address.choose(%{"via" => "cloudflare", "account_id" => ctx.network.id, "zone" => "tp.dev.br", "subdomain" => "s"}, ctx.deps) == {:error, {:not_found, ctx.network.id}}
    assert Address.choose(%{cloudflare(ctx) | "zone" => "example.com"}, ctx.deps) == {:error, {:invalid_field, "zone"}}
    assert Address.choose(%{cloudflare(ctx) | "subdomain" => "-bad-"}, ctx.deps) == {:error, {:invalid_field, "subdomain"}}
    assert Address.choose(%{cloudflare(ctx) | "subdomain" => nil}, ctx.deps) == {:error, {:invalid_field, "subdomain"}}
    assert {:error, {:address_refused, "Symphony's web server isn't listening yet."}} = Address.choose(cloudflare(ctx), %{ctx.deps | port: fn -> nil end})

    FakeTailscale.running(ctx.tailscale, false)
    assert Address.choose(tailscale(ctx), ctx.deps) == {:error, {:address_refused, "Tailscale isn't running on #{@machine}."}}
    assert Infrastructure.refusal_message({:address_refused, "Tailscale isn't running on #{@machine}."}) == "Tailscale isn't running on #{@machine}."

    # One switch at a time.
    assert {:ok, _record} = Address.choose(%{cloudflare(ctx) | "subdomain" => " Mixed "}, ctx.deps)
    assert %{hostname: "mixed.tp.dev.br"} = by_hostname("mixed.tp.dev.br")
    assert Address.choose(cloudflare(ctx, "other"), ctx.deps) == {:error, :switch_running}
    assert Address.run("pad_missing", ctx.deps) == {:error, "Symphony has no such address."}
    assert event_types() == ["infrastructure.address_chosen"]
  end

  test "the choices: each Tailscale network with this Mac's name, each Cloudflare account with its zones", ctx do
    choices = Address.choices(ctx.deps)

    assert [
             %{via: "tailscale", label: "Tailscale · main", hostname: @dns, reason: nil, account_id: network_id},
             %{via: "cloudflare", label: "Cloudflare · main", zones: ["tp.dev.br"], hostname: nil}
           ] = choices

    assert network_id == ctx.network.id

    # An account whose name already says its provider isn't named twice.
    work = %{name: "Tailscale · work", credentials: %{oauth_client_id: "c", oauth_client_secret: "m"}}
    {:ok, _work} = Infrastructure.add_provider_account("prv_tailscale", work)
    assert ["Tailscale · main", "Tailscale · work", "Cloudflare · main"] = Enum.map(Address.choices(ctx.deps), & &1.label)

    FakeTailscale.running(ctx.tailscale, false)
    assert [%{hostname: nil, reason: "Tailscale isn't running on #{@machine}."} | _rest] = Address.choices(ctx.deps)

    view = Address.view(tailscale: FakeTailscale.runner(ctx.tailscale))
    assert %{active: nil, pending: nil, retiring: [], funnel_ports: [443, 8443, 10_000]} = view
    assert Address.public_url() == nil and Address.agent_url() == nil
  end

  test "at start: a switch cut short is failed, the active address comes up on today's port, its connector runs", ctx do
    :ok = switch(cloudflare(ctx), ctx.deps)
    {:ok, cut} = Address.choose(cloudflare(ctx, "cut"), ctx.deps)
    Tunnels.stop(ctx.tunnels, "tun1")
    cli = Application.get_env(:symphony_elixir, :host_agent)[:tailscale_cli]
    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)

    assert Address.boot(%{ctx.deps | port: fn -> 4100 end}) == :ok

    assert %{state: "failed", reason: "Restarted mid-switch: choose it again"} = Store.read(fn -> Store.get(PublicAddress, cut.id) end)
    assert %{state: "active", port: 4100} = by_hostname("symphony.tp.dev.br")
    assert [%{"service" => "http://127.0.0.1:4100"} | _rest] = cloudflare_state(ctx.cloudflare).ingress["tun1"]
    assert Tunnels.running(ctx.tunnels) == ["tun1"]
    assert Application.get_env(:symphony_elixir, :host_agent)[:url] == "https://symphony.tp.dev.br/agent"

    # A start that can't bring it up says why on the address, which stays active.
    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{{"PUT", @api <> "/accounts/a1/cfd_tunnel/tun1/configurations"} => 403}})
    assert Address.boot(%{ctx.deps | port: fn -> 4200 end}) == :again
    assert %{state: "active", reason: "The API token may not configure the tunnel (403)."} = by_hostname("symphony.tp.dev.br")

    assert Address.boot(%{ctx.deps | port: fn -> nil end}) == :again
    assert %{reason: "Symphony's web server isn't listening yet."} = by_hostname("symphony.tp.dev.br")
  end

  test "rules Cloudflare gives no answer to are sent again, and only three times", ctx do
    unanswered = %{{"PUT", @api <> "/accounts/a1/cfd_tunnel/tun1/configurations"} => 504}
    Agent.update(ctx.cloudflare, &%{&1 | refuse: unanswered})
    :ok = switch(cloudflare(ctx), %{ctx.deps | sleep: fn 0 -> Agent.update(ctx.cloudflare, fn state -> %{state | refuse: %{}} end) end})
    assert %{state: "active"} = by_hostname("symphony.tp.dev.br")
    assert [%{"service" => "http://127.0.0.1:" <> _port} | _rest] = cloudflare_state(ctx.cloudflare).ingress["tun1"]
  end

  test "rules Cloudflare never answers fail the switch with what was asked", ctx do
    unanswered = %{{"PUT", @api <> "/accounts/a1/cfd_tunnel/tun1/configurations"} => 504}
    Agent.update(ctx.cloudflare, &%{&1 | refuse: unanswered})
    _failed = switch(cloudflare(ctx), ctx.deps)
    assert %{state: "failed", reason: "Cloudflare answered with an error (504) when asked to configure the tunnel."} = by_hostname("symphony.tp.dev.br")
    for _sent <- 1..3, do: assert_received({:cloudflare, "PUT", _configurations})
    refute_received {:cloudflare, "PUT", _configurations}
  end

  test "at start a Tailscale address has Funnel publish today's port; a lost tunnel token says so", ctx do
    :ok = switch(tailscale(ctx), ctx.deps)
    assert Address.boot(%{ctx.deps | port: fn -> 4300 end}) == :ok
    assert FakeTailscale.handlers(ctx.tailscale)["/agent"] == "http://127.0.0.1:4300/agent"

    :ok = switch(cloudflare(ctx), ctx.deps)
    active = by_hostname("symphony.tp.dev.br")
    Vault.delete(active.tunnel_secret_id)
    assert Address.boot(ctx.deps) == :again
    assert %{reason: "Symphony can't read the tunnel's token: choose the address again."} = by_hostname("symphony.tp.dev.br")
  end

  test "a connector that stops is written on its address at once; the check again clears it once it connects", ctx do
    :ok = switch(cloudflare(ctx), ctx.deps)
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    start_supervised!({Address, Keyword.merge(Map.to_list(ctx.deps), name: server, boot: false)})

    Agent.update(ctx.cloudflare, &%{&1 | healthy: false})
    :ok = Address.tunnel_stopped(server, "tun1", "cloudflared stopped (exit status 1).")
    assert wait_until(fn -> match?(%{reason: "Tunnel not connected"}, by_hostname("symphony.tp.dev.br")) end)
    assert %{checks: %{"tunnel" => false}} = by_hostname("symphony.tp.dev.br")

    Agent.update(ctx.cloudflare, &%{&1 | healthy: true})
    :ok = Address.tunnel_stopped(server, "tun1", "cloudflared stopped (exit status 1).")
    assert wait_until(fn -> match?(%{reason: nil, checks: %{"tunnel" => true}}, by_hostname("symphony.tp.dev.br")) end)

    # A tunnel no address uses changes nothing.
    :ok = Address.tunnel_stopped(server, "tun9", "cloudflared stopped (exit status 1).")
  end

  test "the owner switches in a task, one at a time, and answers the view at once", ctx do
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    test = self()
    slow = fn hostname -> send(test, {:checking, self()}) && receive(do: (:go -> Map.get(%{}, hostname, :ok))) end
    start_supervised!({Address, Keyword.merge(Map.to_list(%{ctx.deps | reachable: slow}), name: server, boot: false)})

    assert {:ok, %{pending: %{hostname: "symphony.tp.dev.br", state: "bringing_up"}}} = Address.switch(cloudflare(ctx), server)
    assert_receive {:checking, checker}, 5_000
    assert Address.switch(tailscale(ctx), server) == {:error, :switch_running}
    send(checker, :go)
    assert wait_until(fn -> Address.public_url() == "https://symphony.tp.dev.br" end)
    assert wait_until(fn -> Address.switch(cloudflare(ctx, "x!"), server) == {:error, {:invalid_field, "subdomain"}} end)
  end

  test "a switch task that crashes fails its address", ctx do
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    crash = fn _hostname -> raise "boom" end
    start_supervised!({Address, Keyword.merge(Map.to_list(%{ctx.deps | reachable: crash}), name: server, boot: false)})

    capture_log(fn ->
      assert {:ok, _view} = Address.switch(cloudflare(ctx), server)
      assert wait_until(fn -> match?(%{state: "failed", reason: "Switch stopped: choose it again"}, by_hostname("symphony.tp.dev.br")) end)
    end)

    send(server, :unrelated)
    assert %{task: nil} = :sys.get_state(server)
  end

  test "a check whose account's token is gone says so", ctx do
    :ok = switch(cloudflare(ctx), ctx.deps)
    Vault.delete(ctx.domain.credential_secret_id)
    assert Address.recheck([by_hostname("symphony.tp.dev.br")], ctx.deps) == :ok
    assert %{reason: "Symphony can't read the Cloudflare account's API token."} = by_hostname("symphony.tp.dev.br")
    assert "/agent" in Address.public_paths() and "/api/v1/health" in Address.public_paths()
    refute "/api/v1/state" in Address.public_paths()
  end

  test "an address the operator set for hosts stays theirs" do
    Application.put_env(:symphony_elixir, :host_agent, url: "https://lan.example/agent")
    Address.hand_to_hosts("https://symphony.tp.dev.br/agent")
    assert Application.get_env(:symphony_elixir, :host_agent)[:url] == "https://lan.example/agent"

    Application.put_env(:symphony_elixir, :host_agent, [])
    Address.hand_to_hosts("https://symphony.tp.dev.br/agent")
    Address.hand_to_hosts("https://other.tp.dev.br/agent")
    assert Application.get_env(:symphony_elixir, :host_agent)[:url] == "https://other.tp.dev.br/agent"
    Address.hand_to_hosts(nil)
    assert Application.get_env(:symphony_elixir, :host_agent) == []
  end

  describe "the hosts move with the address" do
    setup ctx do
      test = self()
      server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
      # The names the hosts reached, as the owner keeps them (the default reads the app's owner).
      reached = Address.deps(name: server).reached
      command = fn host_id, command -> send(test, {:command, host_id, command}) end
      update = fn host_id -> send(test, {:update, host_id}) end
      deps = %{ctx.deps | command: command, update: update, reached: reached, host_wait_ms: 60_000, server: server}
      deps = Map.put(deps, :hosts_port, fn -> 4443 end)

      # Each host last reached Symphony on its network, as the owner keeps it across restarts.
      hosts =
        Map.new(
          [
            {:linux, %{name: "tp-linux-1"}},
            {:windows, %{name: "tp-windows"}},
            {:lan, %{name: "tp-lan"}},
            {:quiet, %{name: "tp-quiet", last_reported_at: "2026-01-01T00:00:00Z"}},
            {:never, %{name: "tp-never", last_reported_at: nil}},
            {:this_mac, %{name: "this-mac", machine_identity: %{"serial" => "X"}}},
            {:unenrolled, %{name: "tp-new", agent_credential_hash: nil}}
          ],
          fn {key, attrs} -> {key, enrolled_host(Map.put_new(attrs, :reached_at, "192.168.1.20:4443"))} end
        )

      start_supervised!({Address, Keyword.merge(Map.to_list(deps), name: server, boot: false)})
      %{deps: deps, server: server, hosts: hosts}
    end

    test "every host on the old address is sent the new one; the old goes down once each connects there", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      flush_commands()
      %{linux: linux, windows: windows, lan: lan, quiet: quiet, this_mac: this_mac} = ctx.hosts
      :ok = Address.host_reached(linux.id, @dns, ctx.server)
      :ok = Address.host_reached(windows.id, @dns, ctx.server)
      :ok = Address.host_reached(quiet.id, @dns, ctx.server)
      :ok = Address.host_reached(ctx.hosts.never.id, @dns, ctx.server)
      :ok = Address.host_reached(lan.id, "192.168.1.20:4443", ctx.server)
      :ok = Address.host_reached(this_mac.id, "192.168.64.1:4443", ctx.server)

      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{consumers: %{"hosts" => %{"result" => "moving"}}}, by_hostname("symphony.tp.dev.br")) end)

      # The hosts that came through the Tailscale name, an offline one too; never one on Symphony's
      # LAN listener (this Mac's own VM is one), one not enrolled, or one gone (silent 7 days), which
      # is named.
      %{consumers: %{"hosts" => %{"waiting" => waiting, "skipped" => skipped}}} = by_hostname("symphony.tp.dev.br")
      assert Enum.sort(Enum.map(waiting, & &1["name"])) == ["tp-linux-1", "tp-never", "tp-windows"]
      assert skipped == [%{"id" => quiet.id, "name" => "tp-quiet", "why" => "gone"}]

      # A host a person renamed since is named as it is now, though what the switch kept has the name it had.
      {:ok, _host} = Infrastructure.rename_host(quiet.id, "Old laptop", "tony")
      {:ok, _host} = Infrastructure.rename_host(windows.id, "Studio PC", "tony")
      %{active: %{consumers: %{"hosts" => shown}}} = Address.view(name: ctx.server, tailscale: FakeTailscale.runner(ctx.tailscale))
      assert %{"waiting" => waiting_now, "skipped" => [%{"name" => "Old laptop"}]} = shown
      assert Enum.sort(Enum.map(waiting_now, & &1["name"])) == ["Studio PC", "tp-linux-1", "tp-never"]

      for host <- [linux, windows, ctx.hosts.never] do
        assert_receive {:command, host_id, %{type: "agent.address", host_id: host_id, url: "https://symphony.tp.dev.br/agent"}} when host_id == host.id
      end

      refute_received {:command, _host_id, _command}
      assert %{state: "retiring"} = by_hostname(@dns)

      # A host connecting at the old name, or another host, moves nothing.
      :ok = Address.host_reached(linux.id, @dns, ctx.server)
      :ok = Address.host_reached(lan.id, "symphony.tp.dev.br", ctx.server)
      :ok = Address.host_reached(linux.id, "symphony.tp.dev.br", ctx.server)
      assert wait_until(fn -> length(by_hostname("symphony.tp.dev.br").consumers["hosts"]["waiting"]) == 2 end)
      assert %{state: "retiring"} = by_hostname(@dns)
      assert FakeTailscale.funnel?(ctx.tailscale)

      :ok = Address.host_reached(windows.id, "symphony.tp.dev.br", ctx.server)
      assert wait_until(fn -> match?(%{"waiting" => [%{"name" => "tp-never"}]}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      assert %{state: "retiring"} = by_hostname(@dns)

      # The offline host comes back at the old address, which is still up: it is sent the new one,
      # and moves.
      flush_commands()
      never = ctx.hosts.never.id
      :ok = Address.host_reached(never, @dns, ctx.server)
      assert_receive {:command, ^never, %{type: "agent.address", url: "https://symphony.tp.dev.br/agent"}}
      :ok = Address.host_reached(never, "symphony.tp.dev.br", ctx.server)
      assert wait_until(fn -> match?(%{state: "retired"}, by_hostname(@dns)) end)
      assert %{"result" => "moved", "skipped" => [%{"name" => "tp-quiet"}]} = by_hostname("symphony.tp.dev.br").consumers["hosts"]
      refute FakeTailscale.funnel?(ctx.tailscale)
    end

    test "a host a person deleted is waited for no longer", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      %{linux: linux, windows: windows} = ctx.hosts
      for host <- [linux, windows], do: :ok = Address.host_reached(host.id, @dns, ctx.server)
      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{"result" => "moving"}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)

      # One it did not wait for changes nothing.
      :ok = Address.host_removed(ctx.hosts.lan.id, ctx.server)
      :ok = Address.host_removed(windows.id, ctx.server)
      assert wait_until(fn -> match?(%{"waiting" => [%{"name" => "tp-linux-1"}]}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      refute is_map_key(:sys.get_state(ctx.server).reached, windows.id)
      :ok = Address.host_removed(linux.id, ctx.server)
      assert wait_until(fn -> match?(%{state: "retired"}, by_hostname(@dns)) end)
    end

    test "a host not heard from since Symphony restarted is moved by the address it last reached, or none kept", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      %{linux: linux, windows: windows} = ctx.hosts
      # The first owner saw linux at the Tailscale name; the restarted one has heard from no host.
      :ok = Address.host_reached(linux.id, @dns, ctx.server)
      assert wait_until(fn -> match?(%{reached_at: @dns}, Store.read(fn -> Store.get(Host, linux.id) end)) end)

      for host <- [windows, ctx.hosts.this_mac] do
        {:ok, {:ok, _host}, []} = Store.write(fn -> {:ok, Store.update(Host, host.id, %{reached_at: nil}, DateTime.utc_now()), []} end)
      end

      stop_supervised!(Address)
      start_supervised!({Address, Keyword.merge(Map.to_list(ctx.deps), name: ctx.server, boot: false)})
      assert :sys.get_state(ctx.server).reached[linux.id] == @dns

      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{"result" => "moving"}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      %{"waiting" => waiting} = by_hostname("symphony.tp.dev.br").consumers["hosts"]
      # linux by the name it reached last; windows because Symphony keeps none of its; this Mac's
      # machine never.
      assert Enum.sort(Enum.map(waiting, & &1["name"])) == ["tp-linux-1", "tp-windows"]
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)

      # windows, whose address Symphony doesn't know, is told nothing until it comes back.
      windows_id = windows.id
      refute_received {:command, ^windows_id, _command}

      # Each comes back at the old name and is told the new one; one that comes back on Symphony's
      # network listener stays there.
      flush_commands()
      :ok = Address.host_reached(windows_id, @dns, ctx.server)
      assert_receive {:command, ^windows_id, %{type: "agent.address", url: "https://symphony.tp.dev.br/agent"}}
      :ok = Address.host_reached(windows_id, "symphony.tp.dev.br", ctx.server)
      :ok = Address.host_reached(linux.id, "192.168.1.30:4443", ctx.server)
      assert wait_until(fn -> match?(%{state: "retired"}, by_hostname(@dns)) end)
    end

    test "a host on the tailnet stays there, though Funnel publishes the same name; so does one unknown that comes back there", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      %{windows: windows, linux: linux} = ctx.hosts

      for host <- Map.values(ctx.hosts), host.id not in [windows.id, linux.id] do
        :ok = Address.host_reached(host.id, "192.168.1.20:4443", ctx.server)
      end

      # linux reaches the Funnel's name over the tailnet (Serve): not a public address.
      :ok = Address.host_reached(linux.id, "tailnet:" <> @dns, ctx.server)
      # Kept on the host before the restart below.
      assert wait_until(fn -> Store.read(fn -> Store.get(Host, linux.id).reached_at end) == "tailnet:" <> @dns end)

      {:ok, {:ok, _host}, []} = Store.write(fn -> {:ok, Store.update(Host, windows.id, %{reached_at: nil}, DateTime.utc_now()), []} end)
      stop_supervised!(Address)
      start_supervised!({Address, Keyword.merge(Map.to_list(ctx.deps), name: ctx.server, boot: false)})

      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{"waiting" => [%{"name" => "tp-windows", "unknown" => true}]}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)
      flush_commands()

      # linux was never waited for. windows comes back on the tailnet, at the Funnel's name: it stays,
      # told nothing, and the old address goes.
      linux_id = linux.id
      refute_received {:command, ^linux_id, _command}
      assert Address.run_api_base(linux.id, "https://symphony.tp.dev.br", ctx.server) == "https://" <> @dns
      :ok = Address.host_reached(windows.id, "tailnet:" <> @dns, ctx.server)
      assert wait_until(fn -> match?(%{state: "retired"}, by_hostname(@dns)) end)
      windows_id = windows.id
      refute_received {:command, ^windows_id, _command}
    end

    test "a host that doesn't connect in time is named and keeps the old address up; it still moves later", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      %{linux: linux, windows: windows, lan: lan, quiet: quiet} = ctx.hosts
      for host <- [windows, lan, quiet], do: Address.host_reached(host.id, "192.168.1.20", ctx.server)
      :ok = Address.host_reached(linux.id, @dns, ctx.server)

      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert_receive {:command, _host_id, %{type: "agent.address"}}, 5_000
      %{id: address_id} = by_hostname("symphony.tp.dev.br")
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)

      send(ctx.server, {:hosts_deadline, address_id})
      assert wait_until(fn -> match?(%{"result" => "failed", "reason" => "tp-linux-1 hasn't moved"}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      assert %{state: "retiring"} = by_hostname(@dns)
      assert "infrastructure.address_consumers_moved" in event_types()

      # A deadline for hosts that all moved, or another address, changes nothing.
      send(ctx.server, {:hosts_deadline, "pad_missing"})
      :ok = Address.host_reached(linux.id, "symphony.tp.dev.br", ctx.server)
      assert wait_until(fn -> match?(%{state: "retired"}, by_hostname(@dns)) end)
      send(ctx.server, {:hosts_deadline, address_id})
      assert by_hostname("symphony.tp.dev.br").consumers["hosts"] == %{"result" => "moved"}
    end

    test "several late hosts are named together; one that declines has its agent updated, then moves", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      for host <- [ctx.hosts.linux, ctx.hosts.windows], do: Address.host_reached(host.id, @dns, ctx.server)
      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{"result" => "moving"}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)
      %{id: address_id} = by_hostname("symphony.tp.dev.br")

      send(ctx.server, {:hosts_deadline, address_id})
      assert wait_until(fn -> to_string(by_hostname("symphony.tp.dev.br").consumers["hosts"]["reason"]) =~ "haven't moved" end)

      # An agent too old to know agent.address: still waited for, the old address up, its agent
      # brought up to date at once.
      linux = ctx.hosts.linux.id
      :ok = Address.host_declined(linux, "unknown command type", ctx.server)
      assert_receive {:update, ^linux}
      assert %{"waiting" => waiting} = by_hostname("symphony.tp.dev.br").consumers["hosts"]
      assert %{"id" => linux, "name" => "tp-linux-1", "why" => "declined: unknown command type"} in waiting
      assert %{state: "retiring"} = by_hostname(@dns)

      # A host it doesn't wait for declining changes nothing.
      :ok = Address.host_declined(ctx.hosts.this_mac.id, "no", ctx.server)
      :ok = Address.host_declined(ctx.hosts.unenrolled.id, "no", ctx.server)
      refute_receive {:update, _host_id}

      # The updated agent connects at the old name: it is sent the address again, and moves.
      flush_commands()
      :ok = Address.host_reached(linux, @dns, ctx.server)
      assert_receive {:command, ^linux, %{type: "agent.address"}}
      :ok = Address.host_reached(linux, "symphony.tp.dev.br", ctx.server)
      :ok = Address.host_reached(ctx.hosts.windows.id, "symphony.tp.dev.br", ctx.server)
      assert wait_until(fn -> match?(%{state: "retired"}, by_hostname(@dns)) end)
    end

    test "a host silent for 7 days no longer holds the old address up; until then it does", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      :ok = Address.host_reached(ctx.hosts.linux.id, @dns, ctx.server)
      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{"result" => "moving"}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)
      %{id: address_id} = by_hostname("symphony.tp.dev.br")

      # Each look again names it, writing once.
      send(ctx.server, {:hosts_deadline, address_id})
      assert wait_until(fn -> match?(%{"result" => "failed", "reason" => "tp-linux-1 hasn't moved"}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      written = length(event_types())
      send(ctx.server, {:hosts_deadline, address_id})
      _state = :sys.get_state(ctx.server)
      assert length(event_types()) == written
      assert %{state: "retiring"} = by_hostname(@dns)

      {:ok, {:ok, _host}, []} = Store.write(fn -> {:ok, Store.update(Host, ctx.hosts.linux.id, %{last_reported_at: "2026-01-01T00:00:00Z"}, DateTime.utc_now()), []} end)
      send(ctx.server, {:hosts_deadline, address_id})
      assert wait_until(fn -> match?(%{state: "retired"}, by_hostname(@dns)) end)
      assert %{"result" => "moved", "skipped" => [%{"name" => "tp-linux-1", "why" => "gone"}]} = by_hostname("symphony.tp.dev.br").consumers["hosts"]
    end

    test "the last host moving while a switch runs takes the old address down once the switch ends", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      %{linux: linux} = ctx.hosts
      for host <- Map.values(ctx.hosts), host.id != linux.id, do: Address.host_reached(host.id, "192.168.1.20", ctx.server)
      :ok = Address.host_reached(linux.id, @dns, ctx.server)
      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{"result" => "moving"}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)

      # A task stands in for a switch still running when the host connects.
      :sys.replace_state(ctx.server, &%{&1 | task: Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> receive(do: (:go -> :ok)) end)})
      :ok = Address.host_reached(linux.id, "symphony.tp.dev.br", ctx.server)
      assert wait_until(fn -> :sys.get_state(ctx.server).retire_after_task end)
      assert %{state: "retiring"} = by_hostname(@dns)

      send(:sys.get_state(ctx.server).task.pid, :go)
      assert wait_until(fn -> match?(%{state: "retired"}, by_hostname(@dns)) end)
    end

    test "at start the hosts still waited for are sent the address again", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      :ok = Address.host_reached(ctx.hosts.linux.id, @dns, ctx.server)
      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{"result" => "moving"}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)
      flush_commands()

      assert Address.boot(ctx.deps) == :ok
      assert_received {:command, _host_id, %{type: "agent.address", url: "https://symphony.tp.dev.br/agent"}}
    end

    test "hosts the operator pointed elsewhere stay there", ctx do
      cli = Application.get_env(:symphony_elixir, :host_agent)[:tailscale_cli]
      Application.put_env(:symphony_elixir, :host_agent, url: "https://lan.example/agent", tailscale_cli: cli)
      :ok = switch(tailscale(ctx), ctx.deps)
      assert by_hostname(@dns).consumers["hosts"] == %{"result" => "none"}
      refute_received {:command, _host_id, _command}
    end

    test "with every host already at the new name, the hosts moved at once", ctx do
      for host <- Map.values(ctx.hosts), do: Address.host_reached(host.id, @dns, ctx.server)
      _state = :sys.get_state(ctx.server)
      assert {:ok, _view} = Address.switch(tailscale(ctx), ctx.server)
      assert wait_until(fn -> match?(%{"result" => "moved"}, (by_hostname(@dns) || %{consumers: %{}}).consumers["hosts"]) end)
      refute_received {:command, _host_id, _command}

      # With no owner running, no host was heard from.
      assert Address.deps(name: Module.concat(__MODULE__, "Nobody")).reached.() == %{}
    end

    test "a host's agent declining agent.address reaches the address through the command stream" do
      host = enrolled_host(%{name: "tp-old-agent"})
      {:ok, id} = CommandStream.send(host.id, %{type: "agent.address", host_id: host.id, url: "https://symphony.tp.dev.br/agent"})
      assert {:ok, %{type: "agent.address"}} = Control.decline(host.id, id, "refused 12 times, the last: unknown command type")
    end
  end

  describe "runs in progress keep their Run API" do
    setup ctx do
      server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
      deps = %{ctx.deps | server: server}
      start_supervised!({Address, Keyword.merge(Map.to_list(deps), name: server, boot: false)})
      %{deps: deps, server: server}
    end

    defp run_spec(run_id, api_url, identifier) do
      :ok = RunStore.put_run_spec(run_id, %{run_id: run_id, api_url: api_url, ticket: %{identifier: identifier}})
    end

    test "the old address stays up until every run started on it has ended, lifted at each run's end", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      run_spec("run-1", "https://#{@dns}/run-api/run-1", "TP-1")
      run_spec("run-2", "https://#{@dns}/run-api/run-2", "TP-2")
      run_spec("run-lan", "http://192.168.1.20:4000/run-api/run-lan", "TP-3")
      run_spec("run-local", nil, "TP-4")

      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{"result" => "moving"}, by_hostname("symphony.tp.dev.br").consumers["runs"]) end)
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)
      %{consumers: %{"runs" => %{"waiting" => waiting}}} = by_hostname("symphony.tp.dev.br")
      assert Enum.map(waiting, & &1["name"]) |> Enum.sort() == ["TP-1", "TP-2"]
      assert %{state: "retiring"} = by_hostname(@dns)

      # Another run's end, or the same end twice, changes nothing more.
      :ok = Address.run_ended("run-lan", ctx.server)
      :ok = Address.run_ended("run-1", ctx.server)
      :ok = Address.run_ended("run-1", ctx.server)
      assert wait_until(fn -> match?(%{"waiting" => [%{"id" => "run-2"}]}, by_hostname("symphony.tp.dev.br").consumers["runs"]) end)
      assert %{state: "retiring"} = by_hostname(@dns)
      assert FakeTailscale.funnel?(ctx.tailscale)

      :ok = Address.run_ended("run-2", ctx.server)
      assert wait_until(fn -> match?(%{state: "retired"}, by_hostname(@dns)) end)
      assert by_hostname("symphony.tp.dev.br").consumers["runs"] == %{"result" => "moved"}
      refute FakeTailscale.funnel?(ctx.tailscale)
    end

    test "a run that ended while Symphony was down is forgotten at start", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      run_spec("run-1", "https://#{@dns}/run-api/run-1", "TP-1")
      run_spec("run-2", "https://#{@dns}/run-api/run-2", "TP-2")
      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{"result" => "moving"}, by_hostname("symphony.tp.dev.br").consumers["runs"]) end)
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)

      :ok = RunStore.delete_run_spec("run-1")
      assert Address.boot(ctx.deps) == :ok
      assert %{"waiting" => [%{"id" => "run-2"}]} = by_hostname("symphony.tp.dev.br").consumers["runs"]

      # A start with no run waited for changes nothing.
      :ok = RunStore.delete_run_spec("run-2")
      :ok = Address.run_ended("run-2", ctx.server)
      assert wait_until(fn -> match?(%{state: "retired"}, by_hostname(@dns)) end)
      assert Address.boot(ctx.deps) == :ok
    end
  end

  test "at start a Funnel turned on by hand, with no address kept, becomes the active address", ctx do
    runner = FakeTailscale.runner(ctx.tailscale)
    {_output, 0} = runner.("tailscale", ["funnel", "--bg", "--yes", "--set-path", "/", "http://127.0.0.1:4000/"])

    assert Address.boot(ctx.deps) == :ok
    assert %{state: "active", via: "tailscale", account_id: account_id} = by_hostname(@dns)
    assert account_id == ctx.network.id
    assert Address.public_url() == "https://" <> @dns
    assert "infrastructure.address_activated" in event_types()

    # A switch takes it down: the / mount that made Symphony public is the tailnet's only again.
    :ok = switch(cloudflare(ctx), ctx.deps)
    assert %{state: "retired"} = by_hostname(@dns)
    refute FakeTailscale.funnel?(ctx.tailscale)
    assert FakeTailscale.handlers(ctx.tailscale)["/"] == "http://127.0.0.1:4000/"
    refute Enum.any?(FakeTailscale.handlers(ctx.tailscale), fn {path, _to} -> path in (Address.public_paths() -- ["/agent", "/join", "/run-api"]) end)

    # Once Symphony keeps an address, a Funnel is never adopted again.
    {_output, 0} = runner.("tailscale", ["funnel", "--bg", "--yes", "--set-path", "/", "http://127.0.0.1:4000/"])
    assert Address.boot(ctx.deps) == :ok
    assert [_one] = Store.read(fn -> Store.where(PublicAddress, :hostname, @dns) end)
  end

  test "at start a Funnel with the webhooks on 8443 and the hosts' paths on 10000 is adopted as it is; a switch takes both down", ctx do
    runner = FakeTailscale.runner(ctx.tailscale)
    on = fn port, path -> {_output, 0} = runner.("tailscale", ["funnel", "--bg", "--yes", "--https=#{port}", "--set-path", path, "http://127.0.0.1:4000" <> path]) end
    for path <- ["/api/v1/github/webhook", "/api/v1/linear/webhook"], do: on.(8443, path)
    for path <- ["/agent", "/join", "/run-api"], do: on.(10_000, path)
    # 443 is the tailnet's only, for another server.
    {_output, 0} = runner.("tailscale", ["serve", "--bg", "--yes", "--set-path", "/", "http://127.0.0.1:8090"])

    assert Address.boot(ctx.deps) == :ok
    hostname = @dns <> ":8443"
    assert %{state: "active", paths: %{"/agent" => 10_000, "/join" => 10_000, "/run-api" => 10_000} = paths} = by_hostname(hostname)
    assert map_size(paths) == 3
    assert Address.public_url() == "https://" <> hostname
    assert Address.agent_url() == "https://#{@dns}:10000/agent"
    # Bringing it back up publishes every public path on the port that serves it.
    assert FakeTailscale.handlers(ctx.tailscale, 8443)["/api/v1/health"] == "http://127.0.0.1:4000/api/v1/health"
    assert FakeTailscale.handlers(ctx.tailscale, 10_000)["/agent"] == "http://127.0.0.1:4000/agent"
    assert [%{hostname: ^hostname, via: "tailscale"} | _cloudflare] = Address.choices(ctx.deps)
    assert Address.view(tailscale: runner).active.hostname == hostname

    :ok = switch(cloudflare(ctx), ctx.deps)
    assert %{state: "retired"} = by_hostname(hostname)
    assert FakeTailscale.handlers(ctx.tailscale, 8443) == %{}
    assert FakeTailscale.handlers(ctx.tailscale, 10_000) == %{}
    assert FakeTailscale.handlers(ctx.tailscale) == %{"/" => "http://127.0.0.1:8090"}
  end

  test "a switch onto a name that pointed elsewhere unproxied waits out its TTL, at most 5 minutes, before moving anyone", ctx do
    mine = %{"name" => "mine.tp.dev.br", "type" => "CNAME", "content" => "old.example.com", "proxied" => false, "ttl" => 120}

    wait = fn name, record ->
      Agent.update(ctx.cloudflare, &%{&1 | records: %{"rec0" => Map.put(record, "name", name <> ".tp.dev.br")}})
      {:ok, chosen} = Address.choose(cloudflare(ctx, name), ctx.deps)
      Address.run(chosen.id, ctx.deps)
    end

    assert {:wait, id, 120_000} = wait.("mine", mine)
    assert %{state: "bringing_up"} = Store.read(fn -> Store.get(PublicAddress, id) end)
    steps = for %{type: "infrastructure.address_step", payload: %{step: step}} <- Infrastructure.events(), do: step
    assert "Waiting 120 s for DNS caches to drop the old record" in steps
    assert Address.finish(id, ctx.deps) == :ok
    assert %{state: "active"} = by_hostname("mine.tp.dev.br")

    # Cloudflare's automatic TTL (1) is 5 minutes, and no wait is longer; a proxied one, or a new
    # name, waits for nothing.
    assert {:wait, auto, 300_000} = wait.("auto", %{mine | "ttl" => 1})
    :ok = Address.finish(auto, ctx.deps)
    assert {:wait, long, 300_000} = wait.("long", %{mine | "ttl" => 86_400})
    :ok = Address.finish(long, ctx.deps)

    # The wait over, it is checked from outside again: one no longer answering moves no one.
    assert {:wait, late, 120_000} = wait.("late", mine)
    Agent.update(ctx.reach, &Map.put(&1, "late.tp.dev.br", {:error, "Timed out"}))
    assert {:error, _sentence} = Address.finish(late, ctx.deps)
    assert %{state: "failed"} = by_hostname("late.tp.dev.br")
    assert %{state: "active"} = by_hostname("long.tp.dev.br")
    assert wait.("prox", %{mine | "proxied" => true}) == :ok
    assert switch(cloudflare(ctx, "fresh"), ctx.deps) == :ok
  end

  test "the wait for DNS caches is a timer: the owner keeps the live address up meanwhile, and takes no other switch", ctx do
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    deps = %{ctx.deps | server: server, retry_ms: 10}
    start_supervised!({Address, Keyword.merge(Map.to_list(deps), name: server, boot: false)})
    mine = %{"name" => "mine.tp.dev.br", "type" => "CNAME", "content" => "old.example.com", "proxied" => false, "ttl" => 120}
    Agent.update(ctx.cloudflare, &%{&1 | records: %{"rec0" => mine}})

    assert {:ok, _view} = Address.switch(cloudflare(ctx, "mine"), server)
    assert wait_until(fn -> match?(%{task: nil, waiting: {_id, _timer}}, :sys.get_state(server)) end)
    %{waiting: {id, timer}} = :sys.get_state(server)
    assert Process.read_timer(timer) > 100_000
    assert Address.switch(cloudflare(ctx, "other"), server) == {:error, :switch_running}

    # The owner is free: a network change is looked at.
    :ok = Address.network_changed(server)
    pid = Process.whereis(server)
    # A task running when the wait ends: it waits on, then finishes.
    running = %Task{ref: make_ref(), pid: self(), owner: pid, mfa: {:erlang, :apply, 2}}
    :sys.replace_state(server, &%{&1 | task: running})
    send(pid, {:resolvers_forgot, id})
    assert wait_until(fn -> match?(%{waiting: {^id, _timer}}, :sys.get_state(server)) end)
    :sys.replace_state(server, &%{&1 | task: nil})
    assert wait_until(fn -> match?(%{state: "active"}, by_hostname("mine.tp.dev.br")) end)
    assert wait_until(fn -> match?(%{task: nil, waiting: nil}, :sys.get_state(server)) end)
  end

  test "a failed switch deletes what it made; what Cloudflare kept is named, and deleted at the next start", ctx do
    records = @api <> "/zones/z1/dns_records"
    # A CNAME a person made on the name is changed by the switch, and put back by the cleanup.
    mine = %{"name" => "mine.tp.dev.br", "type" => "CNAME", "content" => "old.example.com", "proxied" => false, "comment" => "my blog", "ttl" => 300}
    Agent.update(ctx.cloudflare, &%{&1 | records: %{"rec0" => mine}})
    Agent.update(ctx.cloudflare, &%{&1 | healthy: false, refuse: %{{"DELETE", @api <> "/accounts/a1/cfd_tunnel/tun1"} => 403}})

    assert switch(cloudflare(ctx, "mine"), ctx.deps) == {:error, "Tunnel not connected"}
    # Each delete of the tunnel is tried again after a wait, then given up.
    for _attempt <- 1..4, do: assert_received(:waited)

    record = by_hostname("mine.tp.dev.br")
    assert %{state: "failed", reason: "Tunnel not connected", step: nil, left_behind: ["the tunnel"], created: %{"tunnel" => true}} = record
    # Put back exactly as found: not proxied, its comment and TTL.
    assert %{tunnels: %{"tun1" => "symphony-test"}, records: %{"rec0" => ^mine}} = cloudflare_state(ctx.cloudflare)
    assert_received {:cloudflare, "PATCH", path} when path == records <> "/rec0"
    # The connector is stopped; its token is kept for the tunnel's delete.
    assert Tunnels.running(ctx.tunnels) == []
    assert {:ok, %{"token" => "token-of-tun1"}} = Vault.fetch(record.tunnel_secret_id)
    steps = for %{type: "infrastructure.address_step", payload: %{hostname: "mine.tp.dev.br", step: step}} <- Infrastructure.events(), do: step
    assert Enum.take(steps, -2) == ["Cleaning up", "Left behind: the tunnel (The API token may not delete the tunnel (403).)"]
    assert %{cleanup_tries: 1, cleanup_error: "The API token may not delete the tunnel (403)."} = record

    # Cloudflare still refusing: it stays named, and the start tries again later.
    assert Address.boot(ctx.deps) == :again
    assert %{left_behind: ["the tunnel"]} = by_hostname("mine.tp.dev.br")

    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{}})
    assert Address.boot(ctx.deps) == :ok
    assert %{state: "failed", left_behind: [], created: %{}, tunnel_secret_id: nil} = by_hostname("mine.tp.dev.br")
    assert cloudflare_state(ctx.cloudflare).tunnels == %{}
    assert Vault.fetch(record.tunnel_secret_id) != {:ok, %{"token" => "token-of-tun1"}}
    # Done: nothing more to delete at the next start.
    flush()
    assert Address.boot(ctx.deps) == :ok
    refute_received {:cloudflare, "DELETE", _path}
  end

  test "a tunnel the switch found already there is kept when it fails; only its connector stops", ctx do
    Agent.update(ctx.cloudflare, &%{&1 | healthy: false, tunnels: %{"tun0" => "symphony-test"}})
    assert switch(cloudflare(ctx), ctx.deps) == {:error, "Tunnel not connected"}
    assert %{tunnels: %{"tun0" => "symphony-test"}, records: records} = cloudflare_state(ctx.cloudflare)
    assert records == %{}
    assert Tunnels.running(ctx.tunnels) == []
    assert %{left_behind: [], created: %{}} = by_hostname("symphony.tp.dev.br")
  end

  test "at start a switch from before ids were kept is found by its DNS record's comment, and deleted", ctx do
    legacy = fn hostname ->
      attrs = %{via: "cloudflare", account_id: ctx.domain.id, zone: "tp.dev.br", hostname: hostname, state: "failed", reason: "cloudflared isn't installed on this Mac.", checks: %{}, consumers: %{}}
      record = Entity.new(PublicAddress, attrs, DateTime.utc_now())
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(PublicAddress, record), []} end)
      record
    end

    left = legacy.("symphony.tp.dev.br")
    clean = legacy.("clean.tp.dev.br")
    ours = %{"name" => "symphony.tp.dev.br", "type" => "CNAME", "content" => "tun7.cfargotunnel.com", "comment" => "Symphony's public address"}
    Agent.update(ctx.cloudflare, &%{&1 | tunnels: %{"tun7" => "symphony"}, records: %{"rec7" => ours}})

    # Cloudflare not answering: named with its answer, and looked for again next time.
    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{{"GET", @api <> "/zones"} => 500}})
    assert Address.boot(ctx.deps) == :again
    assert %{created: nil, step: nil, left_behind: ["what the switch made"], cleanup_tries: 1, cleanup_error: error} = Store.read(fn -> Store.get(PublicAddress, left.id) end)
    assert error =~ "500"

    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{}})
    assert Address.boot(ctx.deps) == :ok
    assert %{tunnels: tunnels, records: records} = cloudflare_state(ctx.cloudflare)
    assert tunnels == %{} and records == %{}
    assert %{left_behind: [], created: %{}, tunnel_id: "tun7"} = Store.read(fn -> Store.get(PublicAddress, left.id) end)
    assert %{left_behind: [], created: %{}} = Store.read(fn -> Store.get(PublicAddress, clean.id) end)
  end

  test "a switch from before Symphony kept what it made is cleaned up by the ids it kept", ctx do
    attrs = %{via: "cloudflare", account_id: ctx.domain.id, zone: "tp.dev.br", hostname: "symphony.tp.dev.br", state: "failed", reason: "Tunnel not connected"}
    ids = %{zone_id: "z1", cloudflare_account_id: "a1", tunnel_id: "tun7", dns_record_id: "rec7", checks: %{}, consumers: %{}}
    record = Entity.new(PublicAddress, Map.merge(attrs, ids), DateTime.utc_now())
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(PublicAddress, record), []} end)
    ours = %{"name" => "symphony.tp.dev.br", "type" => "CNAME", "content" => "tun7.cfargotunnel.com", "comment" => "Symphony's public address"}
    Agent.update(ctx.cloudflare, &%{&1 | tunnels: %{"tun7" => "symphony"}, records: %{"rec7" => ours}})

    assert Address.boot(ctx.deps) == :ok
    assert %{tunnels: tunnels, records: records} = cloudflare_state(ctx.cloudflare)
    assert tunnels == %{} and records == %{}
    assert %{left_behind: [], created: %{}, cleanup_tries: 0} = by_hostname("symphony.tp.dev.br")
    # Nothing is retried after.
    flush()
    assert Address.boot(ctx.deps) == :ok
    refute_received {:cloudflare, _method, _path}
  end

  test "a DNS record Cloudflare won't delete is left behind with its answer", ctx do
    attrs = %{via: "cloudflare", account_id: ctx.domain.id, zone: "tp.dev.br", hostname: "symphony.tp.dev.br", state: "failed", reason: "x"}
    ids = %{zone_id: "z1", cloudflare_account_id: "a1", tunnel_id: "tun7", dns_record_id: "rec7", checks: %{}, consumers: %{}}
    record = Entity.new(PublicAddress, Map.merge(attrs, ids), DateTime.utc_now())
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(PublicAddress, record), []} end)
    ours = %{"name" => "symphony.tp.dev.br", "type" => "CNAME", "content" => "tun7.cfargotunnel.com", "comment" => "Symphony's public address"}
    Agent.update(ctx.cloudflare, &%{&1 | records: %{"rec7" => ours}, refuse: %{{"DELETE", @api <> "/zones/z1/dns_records/rec7"} => 403}})

    assert Address.boot(ctx.deps) == :again
    assert %{left_behind: ["the DNS record of symphony.tp.dev.br"], cleanup_error: error} = by_hostname("symphony.tp.dev.br")
    assert error =~ "403"
  end

  test "what is already gone counts as deleted: a zone deleted, a domain account removed from Symphony", ctx do
    insert = fn hostname, account_id ->
      attrs = %{via: "cloudflare", account_id: account_id, zone: "gone.example", hostname: hostname, state: "failed", reason: "x"}
      attrs = Map.merge(attrs, %{checks: %{}, consumers: %{}})
      record = Entity.new(PublicAddress, attrs, DateTime.utc_now())
      {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(PublicAddress, record), []} end)
      record
    end

    zone_gone = insert.("a.gone.example", ctx.domain.id)
    account_gone = insert.("b.gone.example", "dpa_removed")
    made = %{created: %{"tunnel" => true}, left_behind: ["the tunnel"], tunnel_id: "tun9"}
    {:ok, {:ok, _record}, []} = Store.write(fn -> {:ok, Store.update(PublicAddress, account_gone.id, made, DateTime.utc_now()), []} end)

    assert Address.boot(ctx.deps) == :ok
    assert %{left_behind: [], created: %{}} = by_hostname(zone_gone.hostname)
    assert %{left_behind: [], created: %{}} = by_hostname(account_gone.hostname)
  end

  test "Cloudflare refusing a delete five times: Symphony stops, and the row says what to delete and why", ctx do
    Agent.update(ctx.cloudflare, &%{&1 | healthy: false, refuse: %{{"DELETE", @api <> "/accounts/a1/cfd_tunnel/tun1"} => 403}})
    assert switch(cloudflare(ctx), ctx.deps) == {:error, "Tunnel not connected"}

    for tries <- 2..5 do
      assert Address.boot(ctx.deps) == :again
      assert %{cleanup_tries: ^tries} = by_hostname("symphony.tp.dev.br")
    end

    # Given up: the start no longer tries, and the row says it stopped.
    flush()
    assert Address.boot(ctx.deps) == :ok
    refute_received {:cloudflare, "DELETE", _path}
    assert %{pending: %{left_behind: ["the tunnel"], cleanup_error: "The API token may not delete the tunnel (403).", cleanup_stopped: true}} = Address.view(ctx.deps |> Map.to_list())
    steps = for %{type: "infrastructure.address_step", payload: %{step: step}} <- Infrastructure.events(), do: step
    assert "Gave up deleting the tunnel: The API token may not delete the tunnel (403)." in steps
  end

  test "with the account's token gone, a failed switch names what it made, and is looked into again", ctx do
    {:ok, record} = Address.choose(cloudflare(ctx), ctx.deps)
    Vault.delete(ctx.domain.credential_secret_id)
    assert Address.run(record.id, ctx.deps) == {:error, "Symphony can't read the Cloudflare account's API token."}
    # It made nothing yet: nothing is left.
    assert %{state: "failed", left_behind: [], step: nil} = by_hostname("symphony.tp.dev.br")

    made = %{created: %{"dns_record" => true, "tunnel" => true}, left_behind: ["the tunnel"], tunnel_id: "tun9", dns_record_id: "rec9"}
    {:ok, {:ok, _record}, []} = Store.write(fn -> {:ok, Store.update(PublicAddress, record.id, made, DateTime.utc_now()), []} end)
    assert Address.boot(ctx.deps) == :again
    assert %{left_behind: ["the DNS record of symphony.tp.dev.br", "the tunnel"]} = by_hostname("symphony.tp.dev.br")

    # A person's CNAME the switch changed is named too, as kept: a map of what it was.
    changed = %{created: %{"dns_previous" => %{"content" => "old.example.com", "proxied" => false}}, left_behind: ["x"], tunnel_id: nil}
    {:ok, {:ok, _record}, []} = Store.write(fn -> {:ok, Store.update(PublicAddress, record.id, changed, DateTime.utc_now()), []} end)
    assert Address.boot(ctx.deps) == :again
    assert %{left_behind: ["the DNS record of symphony.tp.dev.br"]} = by_hostname("symphony.tp.dev.br")
  end

  test "a restarted connector process runs the connectors again; the address says so, and is tried again until up", ctx do
    :ok = switch(cloudflare(ctx), ctx.deps)
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    deps = %{ctx.deps | retry_ms: 10, server: server}
    start_supervised!({Address, Keyword.merge(Map.to_list(deps), name: server, boot: false)})

    restart = fn ->
      stop_supervised!(Tunnels)
      # Not back at once: the owner looks for it again until it is.
      Process.sleep(300)
      start_supervised!({Tunnels, name: ctx.tunnels, timer: fn _ms, _message -> make_ref() end, dir: ctx.tunnels_dir})
    end

    # A switch running when it restarts: the connectors run again once it ends.
    running = fn -> Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> receive(do: (:go -> :ok)) end) end
    :sys.replace_state(server, &%{&1 | task: running.()})
    task = :sys.get_state(server).task
    restart.()
    assert wait_until(fn -> match?(%{reason: "Symphony's connector process restarted."}, by_hostname("symphony.tp.dev.br")) end)
    assert Tunnels.running(ctx.tunnels) == []
    send(task.pid, :go)
    assert wait_until(fn -> Tunnels.running(ctx.tunnels) == ["tun1"] end)
    assert wait_until(fn -> match?(%{reason: nil, checks: %{"tunnel" => true}}, by_hostname("symphony.tp.dev.br")) end)

    # Cloudflare refusing the ingress: tried again, after a wait that grows, until it answers.
    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{{"PUT", @api <> "/accounts/a1/cfd_tunnel/tun1/configurations"} => 403}})
    :sys.replace_state(server, &%{&1 | again: Process.send_after(self(), :unrelated, 60_000)})
    restart.()
    assert wait_until(fn -> :sys.get_state(server).retries >= 2 end)
    assert %{reason: "The API token may not configure the tunnel (403)."} = by_hostname("symphony.tp.dev.br")
    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{}})
    assert wait_until(fn -> match?(%{reason: nil}, by_hostname("symphony.tp.dev.br")) end)
    assert wait_until(fn -> :sys.get_state(server).retries == 0 end)
  end

  test "a network change brings the address back at once, not at the end of the retry's wait", ctx do
    :ok = switch(cloudflare(ctx), ctx.deps)
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    # A retry's wait far longer than the test: only the change can bring it back.
    deps = %{ctx.deps | retry_ms: 3_600_000, server: server, network_settle_ms: 0, network_interval_ms: 0}
    start_supervised!({Address, Keyword.merge(Map.to_list(deps), name: server, boot: false)})

    # Not answering from outside: the change brings it back.
    Agent.update(ctx.reach, &Map.put(&1, "symphony.tp.dev.br", {:error, "Timed out"}))
    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{{"PUT", @api <> "/accounts/a1/cfd_tunnel/tun1/configurations"} => 403}})
    :ok = Address.network_changed(server)
    assert wait_until(fn -> :sys.get_state(server).retries == 1 end)
    assert %{reason: "The API token may not configure the tunnel (403)."} = by_hostname("symphony.tp.dev.br")
    waiting = :sys.get_state(server).again
    assert is_reference(waiting)

    # The network changes again with Cloudflare answering: back at once, the wait cancelled.
    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{}})
    Agent.update(ctx.reach, &Map.delete(&1, "symphony.tp.dev.br"))
    :ok = Address.network_changed(server)
    assert wait_until(fn -> match?(%{reason: nil}, by_hostname("symphony.tp.dev.br")) end)
    assert wait_until(fn -> match?(%{retries: 0, task: nil}, :sys.get_state(server)) end)
    assert Process.read_timer(waiting) == false

    # With no wait running, a change brings it back all the same.
    :ok = Address.network_changed(server)
    assert wait_until(fn -> :sys.get_state(server).task == nil end)

    # A switch that fails is no address to bring back: nothing waits to retry it.
    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{{"POST", @api <> "/zones/z1/dns_records"} => 403}})
    assert {:ok, _view} = Address.switch(cloudflare(ctx, "other"), server)
    assert wait_until(fn -> match?(%{state: "failed"}, by_hostname("other.tp.dev.br")) end)
    assert wait_until(fn -> match?(%{task: nil, retries: 0}, :sys.get_state(server)) end)
  end

  test "a network change deletes a failed switch's leftovers too, as the retry it cancelled would have", ctx do
    :ok = switch(cloudflare(ctx), ctx.deps)
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    deps = %{ctx.deps | server: server, network_settle_ms: 0, network_interval_ms: 0, retry_ms: 3_600_000}
    start_supervised!({Address, Keyword.merge(Map.to_list(deps), name: server, boot: false)})

    # A failed switch whose tunnel Cloudflare wouldn't delete.
    attrs = %{via: "cloudflare", account_id: ctx.domain.id, zone: "tp.dev.br", hostname: "x.tp.dev.br", state: "failed", reason: "x"}
    ids = %{zone_id: "z1", cloudflare_account_id: "a1", tunnel_id: "tun8", checks: %{}, consumers: %{}}
    made = %{created: %{"tunnel" => true}, left_behind: ["the tunnel"], cleanup_tries: 1}
    record = Entity.new(PublicAddress, attrs |> Map.merge(ids) |> Map.merge(made), DateTime.utc_now())
    {:ok, :ok, []} = Store.write(fn -> {:ok, Store.insert(PublicAddress, record), []} end)
    Agent.update(ctx.cloudflare, &%{&1 | tunnels: Map.put(&1.tunnels, "tun8", "old")})
    flush()

    # The live address is up: only the leftover is looked at, and deleted.
    :ok = Address.network_changed(server)
    assert wait_until(fn -> match?(%{left_behind: []}, by_hostname("x.tp.dev.br")) end)
    assert_received {:cloudflare, "DELETE", "/client/v4/accounts/a1/cfd_tunnel/tun8"}
    refute Map.has_key?(cloudflare_state(ctx.cloudflare).tunnels, "tun8")
  end

  test "network changes close together are one look, spaced out; an address that is up is left as it is", ctx do
    :ok = switch(cloudflare(ctx), ctx.deps)
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    deps = %{ctx.deps | server: server, network_settle_ms: 50, network_interval_ms: 300}
    start_supervised!({Address, Keyword.merge(Map.to_list(deps), name: server, boot: false)})
    flush()

    # The OS watch and the app tell the same change: one look, after the settle.
    :ok = Address.network_changed(server)
    :ok = Address.network_changed(server)
    looked? = fn -> match?(%{network: nil, task: nil, network_at: at} when is_integer(at), :sys.get_state(server)) end
    assert wait_until(looked?)
    first = :sys.get_state(server).network_at
    # Up and answering from outside: no write to Cloudflare.
    refute_received {:cloudflare, "PUT", _path}
    refute_received {:cloudflare, "POST", _path}

    # A change soon after waits for the interval since the last look.
    :ok = Address.network_changed(server)

    looked_again? = fn ->
      match?(
        %{network: nil, task: nil, network_at: at} when at != first,
        :sys.get_state(server)
      )
    end

    assert wait_until(looked_again?)
    assert :sys.get_state(server).network_at - first >= 300

    # One that isn't answering is brought back.
    Agent.update(ctx.reach, &Map.put(&1, "symphony.tp.dev.br", {:error, "Timed out"}))
    :ok = Address.network_changed(server)
    assert_receive {:cloudflare, "PUT", _path}, 2_000
    assert wait_until(fn -> :sys.get_state(server).task == nil end)
  end

  test "a network change starts a connector waiting out its backoff at once", ctx do
    :ok = switch(cloudflare(ctx), ctx.deps)
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    deps = %{ctx.deps | server: server, network_settle_ms: 0, network_interval_ms: 0}
    start_supervised!({Address, Keyword.merge(Map.to_list(deps), name: server, boot: false)})
    %{tunnel_id: tunnel_id} = by_hostname("symphony.tp.dev.br")

    # The connector stopped while the network was gone: it waits to start again (this test's timer
    # never fires), and the address no longer answers from outside.
    %{os_pid: os_pid} = :sys.get_state(ctx.tunnels).tunnels[tunnel_id]
    System.cmd("kill", ["-9", Integer.to_string(os_pid)])
    assert wait_until(fn -> match?(%{port: nil}, :sys.get_state(ctx.tunnels).tunnels[tunnel_id]) end)
    Agent.update(ctx.reach, &Map.put(&1, "symphony.tp.dev.br", {:error, "Timed out"}))

    :ok = Address.network_changed(server)
    running? = fn -> match?(%{port: port} when is_port(port), :sys.get_state(ctx.tunnels).tunnels[tunnel_id]) end
    assert wait_until(running?)
    refute :sys.get_state(ctx.tunnels).tunnels[tunnel_id].os_pid == os_pid
    assert wait_until(fn -> :sys.get_state(server).task == nil end)
  end

  test "a look already running when a change settles waits for it, then looks", ctx do
    :ok = switch(cloudflare(ctx), ctx.deps)
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    gate = self()
    slow = fn hostname -> send(gate, {:asked, self()}) && receive(do: (:go -> :ok)) && ctx.deps.reachable.(hostname) end
    deps = %{ctx.deps | server: server, network_settle_ms: 10, network_interval_ms: 0, reachable: slow}
    start_supervised!({Address, Keyword.merge(Map.to_list(deps), name: server, boot: false)})

    :ok = Address.network_changed(server)
    assert_receive {:asked, first}, 1_000
    :ok = Address.network_changed(server)
    Process.sleep(50)
    assert is_reference(:sys.get_state(server).network)
    send(first, :go)
    assert_receive {:asked, second}, 1_000
    send(second, :go)
    assert wait_until(fn -> match?(%{network: nil, task: nil}, :sys.get_state(server)) end)
  end

  test "a tunnel Cloudflare calls degraded passes when Symphony answers from outside", ctx do
    Agent.update(ctx.cloudflare, &%{&1 | healthy: "degraded"})
    :ok = switch(cloudflare(ctx), ctx.deps)
    assert %{state: "active", reason: nil, checks: %{"tunnel" => true, "reachable" => true}} = by_hostname("symphony.tp.dev.br")

    # Degraded and not answering from outside fails on the outside check.
    Agent.update(ctx.reach, &Map.put(&1, "symphony.tp.dev.br", {:error, "Timed out"}))
    Address.recheck([by_hostname("symphony.tp.dev.br")], ctx.deps)
    assert %{reason: "Timed out"} = by_hostname("symphony.tp.dev.br")
  end

  test "a run reports at the address its host reached Symphony at, unless that is a public name", ctx do
    :ok = switch(tailscale(ctx), ctx.deps)
    server = Module.concat(__MODULE__, "Server#{System.unique_integer([:positive])}")
    # With no connector process running, there is none to watch.
    deps = %{ctx.deps | tunnels: Module.concat(__MODULE__, "NoTunnels")}
    start_supervised!({Address, Keyword.merge(Map.to_list(deps), name: server, boot: false)})
    assert %{tunnels_ref: nil} = :sys.get_state(server)
    :ok = Address.host_reached("h-lan", "192.168.1.5:4443", server)
    :ok = Address.host_reached("h-public", @dns, server)
    assert Address.run_api_base("h-lan", "https://default", server) == "https://192.168.1.5:4443"
    assert Address.run_api_base("h-public", "https://default", server) == "https://default"
    assert Address.run_api_base("h-none", "https://default", server) == "https://default"

    # The agent of the machine Symphony runs on: its loopback is not the one of a run's VM.
    for own <- ["127.0.0.1:4000", "localhost:4000", "[::1]:4000"] do
      :ok = Address.host_reached("h-own", own, server)
      assert Address.run_api_base("h-own", "https://default", server) == "https://default"
    end
  end

  test "this Symphony's id is made once and kept" do
    assert Address.instance_id() =~ ~r/^[0-9a-f]{12}$/
    root = Path.join(System.tmp_dir!(), "instance-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    id = Address.instance_id(root)
    assert id =~ ~r/^[0-9a-f]{12}$/
    assert Address.instance_id(root) == id
    File.write!(Path.join(root, "instance_id"), "")
    refute Address.instance_id(root) in [id, ""]
  end

  test "at start with Funnel off nothing is adopted", ctx do
    assert Address.boot(ctx.deps) == :ok
    assert Address.public_url() == nil
  end

  defp enrolled_host(attrs) do
    heard = DateTime.utc_now() |> DateTime.to_iso8601()
    attrs = Map.merge(%{agent_credential_hash: "hash-#{System.unique_integer([:positive])}", kind: "host", last_reported_at: heard}, attrs)

    {:ok, host, _events} =
      Store.write(fn ->
        host = Entity.new(Host, attrs, DateTime.utc_now())
        :ok = Store.insert(Host, host)
        {:ok, host, []}
      end)

    host
  end

  # "This Mac" on a Mac, "This machine" elsewhere (CI runs on Linux).
  defp machine, do: if(:os.type() == {:unix, :darwin}, do: "This Mac", else: "This machine")

  defp flush_commands do
    receive do
      {:command, _host_id, _command} -> flush_commands()
    after
      0 -> :ok
    end
  end

  defp wait_until(fun), do: Enum.find_value(1..300, fn _ -> fun.() || (Process.sleep(10) && nil) end)

  defp flush do
    receive do
      {_tag, _value} -> flush()
      {_tag, _method, _path} -> flush()
    after
      0 -> :ok
    end
  end
end
