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
    start_supervised!({Tunnels, name: tunnels, executable: bin, timer: fn _ms, _message -> make_ref() end})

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
        install: fn -> {:ok, bin} end,
        github: fn url -> send(test, {:github, url}) && Agent.get(consumers, & &1.github) end,
        linear: fn url -> send(test, {:linear, url}) && Agent.get(consumers, & &1.linear) end,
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
      tunnels: tunnels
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
      {"GET", [_id]} -> {{200, %{"status" => if(state.healthy, do: "healthy", else: "inactive")}}, state}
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

  defp cloudflare_state(cloudflare), do: Agent.get(cloudflare, & &1)

  defp switch(params, deps) do
    with {:ok, record} <- Address.choose(params, deps), do: Address.run(record.id, deps)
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

    assert event_types() == ~w(infrastructure.address_chosen infrastructure.address_checked infrastructure.address_activated infrastructure.address_consumers_moved)
  end

  test "then Cloudflare: the tunnel, its ingress, one CNAME and the connector come up; once reachable the consumers move and Funnel goes off", ctx do
    :ok = switch(tailscale(ctx), ctx.deps)
    flush()

    assert switch(cloudflare(ctx), ctx.deps) == :ok

    hostname = "symphony.tp.dev.br"
    cloudflare = cloudflare_state(ctx.cloudflare)
    assert cloudflare.tunnels == %{"tun1" => "symphony"}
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

    # Choosing it again once it is reachable reuses the same record.
    Agent.update(ctx.reach, &Map.delete(&1, "symphony.tp.dev.br"))
    assert switch(cloudflare(ctx), ctx.deps) == :ok
    assert %{state: "active", reason: nil} = by_hostname("symphony.tp.dev.br")
    assert Store.read(fn -> length(Store.all(PublicAddress)) end) == 2
  end

  test "a tunnel that never connects, and a step Cloudflare refuses, fail with their sentence", ctx do
    Agent.update(ctx.cloudflare, &%{&1 | healthy: false})
    assert switch(cloudflare(ctx), ctx.deps) == {:error, "Tunnel not connected"}
    assert %{state: "failed", checks: %{"tunnel" => false, "dns" => true}} = by_hostname("symphony.tp.dev.br")

    Agent.update(ctx.cloudflare, &%{&1 | healthy: true, refuse: %{{"POST", @api <> "/zones/z1/dns_records"} => 403}})
    assert switch(cloudflare(ctx, "other"), ctx.deps) == {:error, "The API token may not set the DNS record of other.tp.dev.br (403)."}
    assert %{state: "failed", reason: "The API token may not set the DNS record of other.tp.dev.br (403)."} = by_hostname("other.tp.dev.br")
    assert Address.public_url() == nil

    install = Map.put(ctx.deps, :install, fn -> {:error, "Homebrew couldn't install cloudflared."} end)
    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{}})
    assert switch(cloudflare(ctx, "third"), install) == {:error, "Homebrew couldn't install cloudflared."}

    Agent.update(ctx.cloudflare, &%{&1 | refuse: %{{"GET", @api <> "/accounts/a1/cfd_tunnel/tun1"} => 403}})
    assert switch(cloudflare(ctx, "fourth"), ctx.deps) == {:error, "The API token may not read the tunnel (403)."}
  end

  test "Funnel that can't come up, or a tailnet name that changed, fails the switch", ctx do
    FakeTailscale.fail(ctx.tailscale, ["funnel"], "Funnel not available; \"funnel\" node attribute not set.")
    assert switch(tailscale(ctx), ctx.deps) == {:error, "Funnel isn't allowed for this Mac: allow it in the tailnet's policy, in Tailscale's admin console."}

    {:ok, record} = Address.choose(tailscale(ctx), ctx.deps)
    other = FakeTailscale.start("renamed.tail1234.ts.net")
    assert Address.run(record.id, %{ctx.deps | tailscale: FakeTailscale.runner(other)}) == {:error, "This Mac's tailnet name is renamed.tail1234.ts.net now: choose Tailscale again."}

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
    assert Address.choose(tailscale(ctx), ctx.deps) == {:error, {:address_refused, "Tailscale isn't running on this Mac."}}
    assert Infrastructure.refusal_message({:address_refused, "Tailscale isn't running on this Mac."}) == "Tailscale isn't running on this Mac."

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

    FakeTailscale.running(ctx.tailscale, false)
    assert [%{hostname: nil, reason: "Tailscale isn't running on this Mac."}, _cloudflare] = Address.choices(ctx.deps)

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
    assert Address.boot(%{ctx.deps | port: fn -> 4200 end}) == :ok
    assert %{state: "active", reason: "The API token may not configure the tunnel (403)."} = by_hostname("symphony.tp.dev.br")

    assert Address.boot(%{ctx.deps | port: fn -> nil end}) == :ok
    assert %{reason: "Symphony's web server isn't listening yet."} = by_hostname("symphony.tp.dev.br")
  end

  test "at start a Tailscale address has Funnel publish today's port; a lost tunnel token says so", ctx do
    :ok = switch(tailscale(ctx), ctx.deps)
    assert Address.boot(%{ctx.deps | port: fn -> 4300 end}) == :ok
    assert FakeTailscale.handlers(ctx.tailscale)["/agent"] == "http://127.0.0.1:4300/agent"

    :ok = switch(cloudflare(ctx), ctx.deps)
    active = by_hostname("symphony.tp.dev.br")
    Vault.delete(active.tunnel_secret_id)
    assert Address.boot(ctx.deps) == :ok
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
      deps = %{ctx.deps | command: fn host_id, command -> send(test, {:command, host_id, command}) end, reached: reached, host_wait_ms: 60_000, server: server}
      start_supervised!({Address, Keyword.merge(Map.to_list(deps), name: server, boot: false)})

      hosts =
        Map.new(
          [
            {:linux, %{name: "tp-linux-1"}},
            {:windows, %{name: "tp-windows"}},
            {:lan, %{name: "tp-lan"}},
            {:quiet, %{name: "tp-quiet"}},
            {:this_mac, %{name: "this-mac", machine_identity: %{"serial" => "X"}}},
            {:unenrolled, %{name: "tp-new", agent_credential_hash: nil}}
          ],
          fn {key, attrs} -> {key, enrolled_host(attrs)} end
        )

      %{deps: deps, server: server, hosts: hosts}
    end

    test "every host on the old address is sent the new one; the old goes down once each connects there", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      flush_commands()
      %{linux: linux, windows: windows, lan: lan, quiet: quiet} = ctx.hosts
      :ok = Address.host_reached(linux.id, @dns, ctx.server)
      :ok = Address.host_reached(windows.id, @dns, ctx.server)
      :ok = Address.host_reached(lan.id, "192.168.1.20", ctx.server)

      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{consumers: %{"hosts" => %{"result" => "moving"}}}, by_hostname("symphony.tp.dev.br")) end)

      # The hosts that came through the Tailscale name, and the one not heard from since start; never
      # the LAN one, this Mac's own, or one not enrolled.
      %{consumers: %{"hosts" => %{"waiting" => waiting}}} = by_hostname("symphony.tp.dev.br")
      assert Enum.sort(Enum.map(waiting, & &1["name"])) == ["tp-linux-1", "tp-quiet", "tp-windows"]

      for host <- [linux, windows, quiet] do
        assert_receive {:command, host_id, %{type: "agent.address", host_id: host_id, url: "https://symphony.tp.dev.br/agent"}} when host_id == host.id
      end

      refute_received {:command, _host_id, _command}
      assert %{state: "retiring"} = by_hostname(@dns)

      # A host connecting at the old name, or another host, moves nothing.
      :ok = Address.host_reached(linux.id, @dns, ctx.server)
      :ok = Address.host_reached(lan.id, "symphony.tp.dev.br", ctx.server)
      :ok = Address.host_reached(linux.id, "symphony.tp.dev.br", ctx.server)
      :ok = Address.host_reached(windows.id, "symphony.tp.dev.br", ctx.server)
      assert wait_until(fn -> match?(%{"waiting" => [%{"name" => "tp-quiet"}]}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      assert %{state: "retiring"} = by_hostname(@dns)
      assert FakeTailscale.funnel?(ctx.tailscale)

      :ok = Address.host_reached(quiet.id, "symphony.tp.dev.br", ctx.server)
      assert wait_until(fn -> match?(%{state: "retired"}, by_hostname(@dns)) end)
      assert by_hostname("symphony.tp.dev.br").consumers["hosts"] == %{"result" => "moved"}
      refute FakeTailscale.funnel?(ctx.tailscale)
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

    test "several late hosts are named together; one that declines is named with why", ctx do
      :ok = switch(tailscale(ctx), ctx.deps)
      assert {:ok, _view} = Address.switch(cloudflare(ctx), ctx.server)
      assert wait_until(fn -> match?(%{"result" => "moving"}, by_hostname("symphony.tp.dev.br").consumers["hosts"]) end)
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)
      %{id: address_id} = by_hostname("symphony.tp.dev.br")

      send(ctx.server, {:hosts_deadline, address_id})
      assert wait_until(fn -> to_string(by_hostname("symphony.tp.dev.br").consumers["hosts"]["reason"]) =~ "haven't moved" end)

      :ok = Address.host_declined(ctx.hosts.linux.id, "agent.address carries no http(s) address of the agent channel", ctx.server)
      assert wait_until(fn -> by_hostname("symphony.tp.dev.br").consumers["hosts"]["reason"] == "tp-linux-1 declined: agent.address carries no http(s) address of the agent channel" end)

      # A host it doesn't wait for declining changes nothing.
      :ok = Address.host_declined(ctx.hosts.this_mac.id, "no", ctx.server)
      :ok = Address.host_declined(ctx.hosts.unenrolled.id, "no", ctx.server)
      assert wait_until(fn -> :sys.get_state(ctx.server).task == nil end)
      assert by_hostname("symphony.tp.dev.br").consumers["hosts"]["reason"] =~ "tp-linux-1 declined"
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

    # A switch takes it down.
    :ok = switch(cloudflare(ctx), ctx.deps)
    assert %{state: "retired"} = by_hostname(@dns)
    refute FakeTailscale.funnel?(ctx.tailscale)

    # Once Symphony keeps an address, a Funnel is never adopted again.
    {_output, 0} = runner.("tailscale", ["funnel", "--bg", "--yes", "--set-path", "/", "http://127.0.0.1:4000/"])
    assert Address.boot(ctx.deps) == :ok
    assert [_one] = Store.read(fn -> Store.where(PublicAddress, :hostname, @dns) end)
  end

  test "at start with Funnel off nothing is adopted", ctx do
    assert Address.boot(ctx.deps) == :ok
    assert Address.public_url() == nil
  end

  defp enrolled_host(attrs) do
    attrs = Map.merge(%{agent_credential_hash: "hash-#{System.unique_integer([:positive])}", kind: "host"}, attrs)

    {:ok, host, _events} =
      Store.write(fn ->
        host = Entity.new(Host, attrs, DateTime.utc_now())
        :ok = Store.insert(Host, host)
        {:ok, host, []}
      end)

    host
  end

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
