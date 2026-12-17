defmodule SymphonyElixir.Infrastructure.Drivers.CloudflareTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.Drivers.{Cloudflare, Driver}

  # The recorded answers this driver's check reads, shipped with the driver: no real token, no account.
  @fixtures Path.expand("../../../support/fixtures/infrastructure/drivers/cloudflare", __DIR__)
  @token "cloudflare-marker-token"
  @provider %{driver: "cloudflare"}

  defp fixture(name), do: @fixtures |> Path.join(name) |> File.read!() |> Jason.decode!()
  defp input, do: %{credentials: %{"api_token" => @token}, provider: @provider}

  # Answers each path from `answers`, a map of path to `{status, body}` or to a function of the
  # request's page; tells the test every request it got. A permission probe (a write with an empty
  # body) not in `answers` is refused as invalid, which a token that may write there gets.
  defp answer(answers) do
    test = self()

    Req.Test.stub(Driver, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      send(test, {:request, conn.host, conn.request_path, conn.query_params, Plug.Conn.get_req_header(conn, "authorization")})

      {status, body} =
        case Map.get(answers, conn.request_path) || probe(conn) do
          fun when is_function(fun, 1) -> fun.(String.to_integer(conn.query_params["page"]))
          answer -> answer
        end

      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  defp probe(%{method: "POST", request_path: path}) do
    if String.ends_with?(path, ["/dns_records", "/cfd_tunnel"]), do: {400, %{"success" => false}}, else: raise("unanswered POST #{path}")
  end

  defp requests(acc \\ []) do
    receive do
      {:request, _host, path, query, _authorization} -> requests([{path, query["page"]} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "an active token: the check verifies it, then lists every page of the zones it sees" do
    answer(%{
      "/client/v4/user/tokens/verify" => {200, fixture("verify_ok.json")},
      "/client/v4/zones" => &{200, fixture("zones_page_#{&1}.json")}
    })

    assert Cloudflare.check(input()) == {:ok, %{zones: ["cycle.app", "mayor.com.br"]}}
    assert_received {:request, "api.cloudflare.com", "/client/v4/user/tokens/verify", _query, ["Bearer " <> @token]}

    assert requests() == [
             {"/client/v4/zones", "1"},
             {"/client/v4/zones", "2"},
             {"/client/v4/zones/11111111111111111111111111111111/dns_records", nil},
             {"/client/v4/zones/22222222222222222222222222222222/dns_records", nil}
           ]
  end

  test "the check proves the token may edit tunnels on each account and DNS on each zone, without changing anything" do
    zones = %{
      "success" => true,
      "result" => [
        %{"id" => "z1", "name" => "tp.dev.br", "account" => %{"id" => "a1", "name" => "Tony"}},
        %{"id" => "z2", "name" => "cycle.app", "account" => %{"id" => "a1", "name" => "Tony"}}
      ]
    }

    verify = {200, fixture("verify_ok.json")}
    answer(%{"/client/v4/user/tokens/verify" => verify, "/client/v4/zones" => {200, zones}})
    assert Cloudflare.check(input()) == {:ok, %{zones: ["cycle.app", "tp.dev.br"]}}
    # One probe per account, one per zone, each an empty write.
    assert_received {:request, _host, "/client/v4/accounts/a1/cfd_tunnel", _query, _auth}
    refute_received {:request, _host, "/client/v4/accounts/a1/cfd_tunnel", _query, _auth}

    answer(%{"/client/v4/user/tokens/verify" => verify, "/client/v4/zones" => {200, zones}, "/client/v4/accounts/a1/cfd_tunnel" => {403, %{}}})
    assert Cloudflare.check(input()) == {:refused, "The API token lacks Cloudflare Tunnel Edit on the account Tony."}

    # A zone it may not write is left out; none it may write is refused, naming them.
    answer(%{"/client/v4/user/tokens/verify" => verify, "/client/v4/zones" => {200, zones}, "/client/v4/zones/z2/dns_records" => {403, %{}}})
    assert Cloudflare.check(input()) == {:ok, %{zones: ["tp.dev.br"]}}

    refused = {403, %{}}
    answer(%{"/client/v4/user/tokens/verify" => verify, "/client/v4/zones" => {200, zones}, "/client/v4/zones/z1/dns_records" => refused, "/client/v4/zones/z2/dns_records" => refused})
    assert Cloudflare.check(input()) == {:refused, "The API token lacks DNS Edit on tp.dev.br, cycle.app."}

    # Cloudflare's authentication error is a refusal whatever the status it comes with.
    auth = {400, %{"success" => false, "errors" => [%{"code" => 10_000, "message" => "Authentication error"}]}}
    answer(%{"/client/v4/user/tokens/verify" => verify, "/client/v4/zones" => {200, zones}, "/client/v4/accounts/a1/cfd_tunnel" => auth})
    assert Cloudflare.check(input()) == {:refused, "The API token lacks Cloudflare Tunnel Edit on the account Tony."}

    nameless = put_in(zones, ["result"], [%{"id" => "z1", "name" => "tp.dev.br", "account" => %{"id" => "a9"}}])
    answer(%{"/client/v4/user/tokens/verify" => verify, "/client/v4/zones" => {200, nameless}, "/client/v4/accounts/a9/cfd_tunnel" => {401, %{}}})
    assert Cloudflare.check(input()) == {:refused, "The API token lacks Cloudflare Tunnel Edit on the account a9."}

    answer(%{"/client/v4/user/tokens/verify" => verify, "/client/v4/zones" => {200, zones}, "/client/v4/accounts/a1/cfd_tunnel" => {500, %{}}})
    assert Cloudflare.check(input()) == {:refused, "The provider answered with an error (500)."}

    Req.Test.stub(Driver, fn conn ->
      case conn.request_path do
        "/client/v4/user/tokens/verify" -> Req.Test.json(conn, fixture("verify_ok.json"))
        "/client/v4/zones" -> Req.Test.json(conn, zones)
        _probe -> Req.Test.transport_error(conn, :closed)
      end
    end)

    assert Cloudflare.check(input()) == {:refused, "Cloudflare closed the connection without an answer when asked to check the API token's permissions."}
  end

  test "an answer without page information is one page; the pages stop at twenty" do
    one_page = Map.delete(fixture("zones_page_1.json"), "result_info")
    answer(%{"/client/v4/user/tokens/verify" => {200, fixture("verify_ok.json")}, "/client/v4/zones" => {200, one_page}})
    assert Cloudflare.check(input()) == {:ok, %{zones: ["mayor.com.br"]}}

    endless = put_in(fixture("zones_page_1.json"), ["result_info", "total_pages"], 100)
    answer(%{"/client/v4/user/tokens/verify" => {200, fixture("verify_ok.json")}, "/client/v4/zones" => {200, endless}})
    assert {:ok, %{zones: zones}} = Cloudflare.check(input())
    assert length(zones) == 20
  end

  test "with no api_url on the row, the app configuration's is the address the check calls" do
    previous = Application.get_env(:symphony_elixir, :cloudflare)
    Application.put_env(:symphony_elixir, :cloudflare, api_url: "https://stand-in.test/client/v4")
    on_exit(fn -> SymphonyElixir.TestSupport.restore_app_env(:cloudflare, previous) end)
    test = self()

    Req.Test.stub(Driver, fn conn ->
      send(test, {:host, conn.host})
      Plug.Conn.send_resp(conn, 401, "{}")
    end)

    assert Cloudflare.check(input()) == {:refused, "The API token was refused (401)."}
    assert_received {:host, "stand-in.test"}
  end

  test "a provider row's api_url is the address the check calls" do
    answer(%{"/v4/user/tokens/verify" => {401, fixture("verify_refused.json")}})
    assert Cloudflare.check(%{input() | provider: %{driver: "cloudflare", api_url: "https://cloudflare.test/v4"}}) == {:refused, "The API token was refused (401)."}
    assert_received {:request, "cloudflare.test", "/v4/user/tokens/verify", _query, _authorization}
  end

  test "a refused or inactive token is refused" do
    answer(%{"/client/v4/user/tokens/verify" => {401, fixture("verify_refused.json")}})
    assert Cloudflare.check(input()) == {:refused, "The API token was refused (401)."}

    answer(%{"/client/v4/user/tokens/verify" => {200, fixture("verify_expired.json")}})
    assert Cloudflare.check(input()) == {:refused, "The API token is not active (expired)."}
  end

  test "an unreadable verify answer, another error or no answer is refused with what happened" do
    answer(%{"/client/v4/user/tokens/verify" => {200, %{"success" => true}}})
    assert Cloudflare.check(input()) == {:refused, "The provider's answer could not be read."}

    answer(%{"/client/v4/user/tokens/verify" => {500, %{}}})
    assert Cloudflare.check(input()) == {:refused, "The provider answered with an error (500)."}

    Req.Test.stub(Driver, &Req.Test.transport_error(&1, :timeout))
    assert Cloudflare.check(input()) == {:refused, "Cloudflare gave no answer in 15 seconds when asked to check the API token."}
  end

  test "a zones listing that fails refuses the check" do
    verify = {200, fixture("verify_ok.json")}

    answer(%{"/client/v4/user/tokens/verify" => verify, "/client/v4/zones" => {403, fixture("verify_refused.json")}})
    assert Cloudflare.check(input()) == {:refused, "The API token was refused (403)."}

    answer(%{"/client/v4/user/tokens/verify" => verify, "/client/v4/zones" => {200, %{"result" => nil}}})
    assert Cloudflare.check(input()) == {:refused, "The provider's answer could not be read."}

    test = self()

    Req.Test.stub(Driver, fn conn ->
      if conn.request_path == "/client/v4/zones" do
        send(test, :zones)
        Req.Test.transport_error(conn, :closed)
      else
        Req.Test.json(conn, fixture("verify_ok.json"))
      end
    end)

    assert Cloudflare.check(input()) == {:refused, "Cloudflare closed the connection without an answer when asked to list the API token's zones."}
    assert_received :zones
  end

  describe "the public address's tunnel and DNS record" do
    # Answers each `{method, path}` from `answers` (`{status, body}`, the body's `result` wrapped as
    # Cloudflare's API wraps it) and tells the test each request with its query and JSON body.
    defp api(answers) do
      test = self()

      Req.Test.stub(Driver, fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        body = if raw == "", do: nil, else: Jason.decode!(raw)
        send(test, {:api, conn.method, conn.request_path, conn.query_params, body, Plug.Conn.get_req_header(conn, "authorization")})

        case Map.fetch(answers, {conn.method, conn.request_path}) do
          {:ok, {status, result}} -> conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"success" => status < 300, "result" => result})
          :error -> conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"success" => false, "result" => nil})
        end
      end)
    end

    @api "/client/v4"

    test "the zone and its account, found by name" do
      api(%{{"GET", @api <> "/zones"} => {200, [%{"id" => "z1", "name" => "tp.dev.br", "account" => %{"id" => "a1"}}]}})
      assert Cloudflare.zone(input(), "tp.dev.br") == {:ok, %{zone_id: "z1", account_id: "a1"}}
      assert_received {:api, "GET", _path, %{"name" => "tp.dev.br"}, nil, ["Bearer " <> @token]}

      api(%{{"GET", @api <> "/zones"} => {200, []}})
      assert Cloudflare.zone(input(), "tp.dev.br") == {:refused, "The API token sees no zone named tp.dev.br."}

      api(%{{"GET", @api <> "/zones"} => {200, %{"id" => "z1"}}})
      assert Cloudflare.zone(input(), "tp.dev.br") == {:refused, "The provider's answer could not be read."}

      api(%{{"GET", @api <> "/zones"} => {403, nil}})
      assert Cloudflare.zone(input(), "tp.dev.br") == {:refused, "The API token may not read the zone tp.dev.br (403)."}
    end

    test "the tunnel is found by name, or created with its configuration kept by Cloudflare" do
      tunnels = @api <> "/accounts/a1/cfd_tunnel"
      api(%{{"GET", tunnels} => {200, [%{"id" => "t1", "name" => "symphony"}]}})
      assert Cloudflare.ensure_tunnel(input(), "a1", "symphony") == {:ok, %{id: "t1", created: false}}
      assert_received {:api, "GET", ^tunnels, %{"name" => "symphony", "is_deleted" => "false"}, nil, _auth}

      api(%{{"GET", tunnels} => {200, []}, {"POST", tunnels} => {200, %{"id" => "t2"}}})
      assert Cloudflare.ensure_tunnel(input(), "a1", "symphony") == {:ok, %{id: "t2", created: true}}
      assert_received {:api, "POST", ^tunnels, _query, %{"name" => "symphony", "config_src" => "cloudflare"}, _auth}

      api(%{{"GET", tunnels} => {200, []}, {"POST", tunnels} => {403, nil}})
      assert Cloudflare.ensure_tunnel(input(), "a1", "symphony") == {:refused, "The API token may not create a tunnel (403)."}

      api(%{{"GET", tunnels} => {200, []}, {"POST", tunnels} => {200, %{}}})
      assert Cloudflare.ensure_tunnel(input(), "a1", "symphony") == {:unanswered, "Cloudflare gave an answer that could not be read when asked to create a tunnel."}

      api(%{{"GET", tunnels} => {200, %{}}})
      assert Cloudflare.ensure_tunnel(input(), "a1", "symphony") == {:refused, "The provider's answer could not be read."}

      api(%{{"GET", tunnels} => {500, nil}})
      assert Cloudflare.ensure_tunnel(input(), "a1", "symphony") == {:refused, "Cloudflare answered with an error (500) when asked to read the account's tunnels."}
    end

    test "the tunnel's token, ingress, status and deletion" do
      tunnel = @api <> "/accounts/a1/cfd_tunnel/t1"
      rules = [%{"hostname" => "s.tp.dev.br", "service" => "http://127.0.0.1:4000"}, %{"service" => "http_status:404"}]

      api(%{
        {"GET", tunnel <> "/token"} => {200, "tok"},
        {"PUT", tunnel <> "/configurations"} => {200, %{}},
        {"GET", tunnel} => {200, %{"status" => "healthy"}},
        {"DELETE", tunnel <> "/connections"} => {200, %{}},
        {"DELETE", tunnel} => {200, %{}}
      })

      assert Cloudflare.tunnel_token(input(), "a1", "t1") == {:ok, "tok"}
      assert Cloudflare.put_ingress(input(), "a1", "t1", rules) == :ok
      assert_received {:api, "PUT", _path, _query, %{"config" => %{"ingress" => ^rules}}, _auth}
      assert Cloudflare.tunnel_status(input(), "a1", "t1") == {:ok, "healthy"}
      assert Cloudflare.delete_tunnel(input(), "a1", "t1") == :ok
      # Its connections are cleared first: Cloudflare refuses to delete a tunnel that has some.
      assert_received {:api, "DELETE", path, _query, _body, _auth} when path == tunnel <> "/connections"
      assert_received {:api, "DELETE", ^tunnel, _query, _body, _auth}

      api(%{{"GET", tunnel <> "/token"} => {200, ""}, {"GET", tunnel} => {200, %{}}})
      assert Cloudflare.tunnel_token(input(), "a1", "t1") == {:refused, "The provider's answer could not be read."}
      assert Cloudflare.tunnel_status(input(), "a1", "t1") == {:refused, "The provider's answer could not be read."}
      # A tunnel already gone is deleted.
      assert Cloudflare.delete_tunnel(input(), "a1", "t1") == :ok

      api(%{
        {"GET", tunnel <> "/token"} => {401, nil},
        {"PUT", tunnel <> "/configurations"} => {403, nil},
        {"GET", tunnel} => {403, nil},
        {"DELETE", tunnel <> "/connections"} => {200, %{}},
        {"DELETE", tunnel} => {400, nil}
      })

      assert Cloudflare.tunnel_token(input(), "a1", "t1") == {:refused, "The API token may not read the tunnel's token (401)."}
      assert Cloudflare.put_ingress(input(), "a1", "t1", rules) == {:refused, "The API token may not configure the tunnel (403)."}
      assert Cloudflare.tunnel_status(input(), "a1", "t1") == {:refused, "The API token may not read the tunnel (403)."}
      assert Cloudflare.delete_tunnel(input(), "a1", "t1") == {:refused, "Cloudflare answered with an error (400) when asked to delete the tunnel."}

      api(%{{"DELETE", tunnel <> "/connections"} => {403, nil}})
      assert Cloudflare.delete_tunnel(input(), "a1", "t1") == {:refused, "The API token may not clear the tunnel's connections (403)."}

      Req.Test.stub(Driver, &Req.Test.transport_error(&1, :timeout))
      assert Cloudflare.tunnel_status(input(), "a1", "t1") == {:unanswered, "Cloudflare gave no answer in 15 seconds when asked to read the tunnel."}
      assert Cloudflare.put_ingress(input(), "a1", "t1", rules) == {:unanswered, "Cloudflare gave no answer in 15 seconds when asked to configure the tunnel."}

      # An error of its own, or an answer that can't be read, says nothing of whether a write was or will be done.
      for status <- [500, 503, 504, 520] do
        api(%{{"PUT", tunnel <> "/configurations"} => {status, nil}})
        assert Cloudflare.put_ingress(input(), "a1", "t1", rules) == {:unanswered, "Cloudflare answered with an error (#{status}) when asked to configure the tunnel."}
      end

      # A read has nothing to be done late: only an answer that means there was none is as none.
      api(%{{"GET", tunnel} => {504, nil}})
      assert Cloudflare.tunnel_status(input(), "a1", "t1") == {:unanswered, "Cloudflare answered with an error (504) when asked to read the tunnel."}
      api(%{{"GET", tunnel} => {500, nil}})
      assert Cloudflare.tunnel_status(input(), "a1", "t1") == {:refused, "Cloudflare answered with an error (500) when asked to read the tunnel."}

      Req.Test.stub(Driver, fn conn -> Req.Test.json(conn, if(conn.method == "GET", do: %{"result" => []}, else: %{"success" => true})) end)
      unread = fn doing -> {:unanswered, "Cloudflare gave an answer that could not be read when asked to #{doing}."} end
      assert Cloudflare.put_ingress(input(), "a1", "t1", rules) == unread.("configure the tunnel")
      assert Cloudflare.ensure_tunnel(input(), "a1", "symphony") == unread.("create a tunnel")
      assert Cloudflare.claim_cname(input(), "z1", "a.tp.dev.br", "t1.cfargotunnel.com", "c") == unread.("set the DNS record of a.tp.dev.br")
      Req.Test.stub(Driver, fn conn -> Req.Test.json(conn, %{"result" => if(conn.method == "GET", do: [], else: %{})}) end)
      assert Cloudflare.ensure_tunnel(input(), "a1", "symphony") == unread.("create a tunnel")
      assert Cloudflare.claim_cname(input(), "z1", "a.tp.dev.br", "t1.cfargotunnel.com", "c") == unread.("set the DNS record of a.tp.dev.br")

      Req.Test.stub(Driver, &Req.Test.json(&1, %{"success" => true}))
      assert Cloudflare.tunnel_status(input(), "a1", "t1") == {:refused, "The provider's answer could not be read."}
    end

    test "one proxied CNAME: made when the name has none, updated when it has one, refused over another type" do
      records = @api <> "/zones/z1/dns_records"
      target = "t1.cfargotunnel.com"

      api(%{{"GET", records} => {200, []}, {"POST", records} => {200, %{"id" => "r1"}}})
      assert Cloudflare.ensure_cname(input(), "z1", "s.tp.dev.br", target) == {:ok, %{id: "r1", created: true, previous: nil}}
      assert_received {:api, "GET", ^records, %{"name" => "s.tp.dev.br"}, nil, _auth}
      assert_received {:api, "POST", ^records, _query, %{"type" => "CNAME", "name" => "s.tp.dev.br", "content" => ^target, "proxied" => true}, _auth}

      found = %{"id" => "r9", "type" => "CNAME", "content" => "old.example.com", "proxied" => false, "comment" => "mine", "ttl" => 300}
      api(%{{"GET", records} => {200, [found]}, {"PATCH", records <> "/r9"} => {200, %{"id" => "r9"}}})
      previous = %{"content" => "old.example.com", "proxied" => false, "comment" => "mine", "ttl" => 300}
      assert Cloudflare.ensure_cname(input(), "z1", "s.tp.dev.br", target) == {:ok, %{id: "r9", created: false, previous: previous}}
      refute_received {:api, "POST", _path, _query, _body, _auth}

      api(%{{"GET", records} => {200, [%{"id" => "r9", "type" => "A"}]}})
      assert Cloudflare.ensure_cname(input(), "z1", "s.tp.dev.br", target) == {:refused, "s.tp.dev.br already has an A record: remove it in Cloudflare, or choose another name."}

      api(%{{"GET", records} => {200, [%{"id" => "r9", "type" => "TXT"}]}})
      assert {:refused, "s.tp.dev.br already has a TXT record" <> _rest} = Cloudflare.ensure_cname(input(), "z1", "s.tp.dev.br", target)

      api(%{{"GET", records} => {200, %{}}})
      assert Cloudflare.ensure_cname(input(), "z1", "s.tp.dev.br", target) == {:refused, "The provider's answer could not be read."}

      api(%{{"GET", records} => {403, nil}})
      assert Cloudflare.ensure_cname(input(), "z1", "s.tp.dev.br", target) == {:refused, "The API token may not read the DNS records of s.tp.dev.br (403)."}

      api(%{{"GET", records} => {200, []}, {"POST", records} => {403, nil}})
      assert Cloudflare.ensure_cname(input(), "z1", "s.tp.dev.br", target) == {:refused, "The API token may not set the DNS record of s.tp.dev.br (403)."}

      api(%{{"GET", records} => {200, []}, {"POST", records} => {200, %{}}})
      assert Cloudflare.ensure_cname(input(), "z1", "s.tp.dev.br", target) == {:unanswered, "Cloudflare gave an answer that could not be read when asked to set the DNS record of s.tp.dev.br."}
    end

    test "a CNAME a switch changed is put back; Symphony's own is found by its comment" do
      records = @api <> "/zones/z1/dns_records"

      api(%{{"PATCH", records <> "/r9"} => {200, %{"id" => "r9"}}})
      # Exactly as found: not proxied, its comment and TTL.
      previous = %{"content" => "old.example.com", "proxied" => false, "comment" => "mine", "ttl" => 300}
      assert Cloudflare.restore_cname(input(), "z1", "r9", "s.tp.dev.br", previous) == :ok
      assert_received {:api, "PATCH", _path, _query, body, _auth}
      assert body == %{"type" => "CNAME", "name" => "s.tp.dev.br", "content" => "old.example.com", "proxied" => false, "comment" => "mine", "ttl" => 300}
      # One with no comment has Symphony's cleared; one kept before more than the content was, its content.
      assert Cloudflare.restore_cname(input(), "z1", "r9", "s.tp.dev.br", %{"content" => "a.example.com", "proxied" => true}) == :ok
      assert_received {:api, "PATCH", _path, _query, %{"comment" => "", "proxied" => true}, _auth}
      assert Cloudflare.restore_cname(input(), "z1", "r9", "s.tp.dev.br", "old.example.com") == :ok
      assert_received {:api, "PATCH", _path, _query, %{"type" => "CNAME", "content" => "old.example.com"}, _auth}
      api(%{})
      assert Cloudflare.restore_cname(input(), "z1", "r9", "s.tp.dev.br", "old.example.com") == :ok
      api(%{{"PATCH", records <> "/r9"} => {403, nil}})
      assert Cloudflare.restore_cname(input(), "z1", "r9", "s.tp.dev.br", "x") == {:refused, "The API token may not put the DNS record of s.tp.dev.br back (403)."}

      ours = %{"id" => "r1", "type" => "CNAME", "comment" => "Symphony's public address", "content" => "t7.cfargotunnel.com"}
      api(%{{"GET", records} => {200, [%{"id" => "r0", "type" => "A"}, ours]}})
      assert Cloudflare.symphony_cname(input(), "z1", "s.tp.dev.br") == {:ok, %{id: "r1", tunnel_id: "t7"}}
      api(%{{"GET", records} => {200, [%{ours | "comment" => "a person's"}, %{ours | "content" => "elsewhere.example.com"}]}})
      assert Cloudflare.symphony_cname(input(), "z1", "s.tp.dev.br") == {:ok, nil}
      api(%{{"GET", records} => {200, %{}}})
      assert Cloudflare.symphony_cname(input(), "z1", "s.tp.dev.br") == {:refused, "The provider's answer could not be read."}
      api(%{{"GET", records} => {403, nil}})
      assert Cloudflare.symphony_cname(input(), "z1", "s.tp.dev.br") == {:refused, "The API token may not read the DNS records of s.tp.dev.br (403)."}
    end

    test "the CNAME is deleted only while it still points at the tunnel" do
      record = @api <> "/zones/z1/dns_records/r1"
      target = "t1.cfargotunnel.com"

      api(%{{"GET", record} => {200, %{"content" => target}}, {"DELETE", record} => {200, %{}}})
      assert Cloudflare.delete_cname(input(), "z1", "r1", target) == :ok
      assert_received {:api, "DELETE", ^record, _query, nil, _auth}

      api(%{{"GET", record} => {200, %{"content" => "elsewhere.example.com"}}})
      assert Cloudflare.delete_cname(input(), "z1", "r1", target) == :ok
      refute_received {:api, "DELETE", _path, _query, _body, _auth}

      api(%{})
      assert Cloudflare.delete_cname(input(), "z1", "r1", target) == :ok

      api(%{{"GET", record} => {200, %{"content" => target}}})
      # Gone between the read and the delete.
      assert Cloudflare.delete_cname(input(), "z1", "r1", target) == :ok

      api(%{{"GET", record} => {200, %{"content" => target}}, {"DELETE", record} => {403, nil}})
      assert Cloudflare.delete_cname(input(), "z1", "r1", target) == {:refused, "The API token may not delete the DNS record (403)."}

      api(%{{"GET", record} => {403, nil}})
      assert Cloudflare.delete_cname(input(), "z1", "r1", target) == {:refused, "The API token may not read the DNS record (403)."}
    end

    test "an environment's record: claimed when the name is free or ours by its comment, never anyone else's" do
      records = @api <> "/zones/z1/dns_records"
      target = "t1.cfargotunnel.com"
      comment = "Symphony environment env_1"
      claim = fn -> Cloudflare.claim_cname(input(), "z1", "shop.tp.dev.br", target, comment) end

      api(%{{"GET", records} => {200, []}, {"POST", records} => {200, %{"id" => "r1"}}})
      assert claim.() == {:ok, %{id: "r1", created: true}}
      assert_received {:api, "POST", ^records, _query, %{"content" => ^target, "proxied" => true, "comment" => ^comment}, _auth}

      ours = %{"id" => "r1", "type" => "CNAME", "comment" => comment}
      api(%{{"GET", records} => {200, [ours]}, {"PATCH", records <> "/r1"} => {200, %{"id" => "r1"}}})
      assert claim.() == {:ok, %{id: "r1", created: false}}

      # Someone else's CNAME, another environment's, an address record: never written to.
      for {other, sentence} <- [
            {%{"id" => "r2", "type" => "CNAME", "comment" => "mine"}, "shop.tp.dev.br already has a CNAME record Symphony didn't make"},
            {%{"id" => "r2", "type" => "CNAME", "comment" => "Symphony environment env_2"}, "shop.tp.dev.br already has a CNAME record Symphony didn't make"},
            {%{"id" => "r2", "type" => "A"}, "shop.tp.dev.br already has an A record Symphony didn't make"}
          ] do
        api(%{{"GET", records} => {200, [ours, other]}})
        assert {:refused, refusal} = claim.()
        assert refusal =~ sentence
      end

      api(%{{"GET", records} => {200, %{}}})
      assert claim.() == {:refused, "The provider's answer could not be read."}
      api(%{{"GET", records} => {403, nil}})
      assert claim.() == {:refused, "The API token may not read the DNS records of shop.tp.dev.br (403)."}
      refute_received {:api, "DELETE", _path, _query, _body, _auth}
    end

    test "what a site put up by hand is reached by: read as it is, and only its comment changed" do
      records = @api <> "/zones/z1/dns_records"
      configuration = @api <> "/accounts/a1/cfd_tunnel/t1/configurations"
      record = %{"id" => "r1", "name" => "shop.tp.dev.br", "type" => "CNAME", "content" => "t1.cfargotunnel.com", "proxied" => true, "ttl" => 1, "comment" => "mine"}
      rules = [%{"hostname" => "shop.tp.dev.br", "service" => "http://site:3000"}]

      configured = {200, %{"config" => %{"ingress" => rules, "warp-routing" => %{"enabled" => true}}}}
      changed = {200, %{"id" => "r1"}}
      api(%{{"GET", records} => {200, [record]}, {"GET", configuration} => configured, {"PATCH", records <> "/r1"} => changed})
      assert Cloudflare.records(input(), "z1", "shop.tp.dev.br") == {:ok, [record]}
      assert Cloudflare.configuration(input(), "a1", "t1") == {:ok, %{"ingress" => rules, "warp-routing" => %{"enabled" => true}}}
      assert Cloudflare.mark_cname(input(), "z1", record, "ours") == :ok
      path = records <> "/r1"
      assert_received {:api, "PATCH", ^path, _query, body, _auth}
      assert body == %{"type" => "CNAME", "name" => "shop.tp.dev.br", "content" => "t1.cfargotunnel.com", "proxied" => true, "ttl" => 1, "comment" => "ours"}

      api(%{{"GET", records} => {200, %{}}, {"GET", configuration} => {200, %{"config" => nil}}})
      assert Cloudflare.records(input(), "z1", "shop.tp.dev.br") == {:refused, "The provider's answer could not be read."}
      assert Cloudflare.configuration(input(), "a1", "t1") == {:ok, %{}}

      api(%{{"GET", records} => {403, nil}, {"GET", configuration} => {403, nil}})
      assert Cloudflare.records(input(), "z1", "shop.tp.dev.br") == {:refused, "The API token may not read the DNS records of shop.tp.dev.br (403)."}
      assert Cloudflare.configuration(input(), "a1", "t1") == {:refused, "The API token may not read the tunnel's configuration (403)."}
    end

    test "the zone of an address is the longest one the token sees" do
      zones = @api <> "/zones"

      Req.Test.stub(Driver, fn conn ->
        conn = Plug.Conn.fetch_query_params(conn)
        assert conn.request_path == zones
        found = if conn.query_params["name"] == "tp.dev.br", do: [%{"id" => "z1", "account" => %{"id" => "a1"}}], else: []
        Req.Test.json(conn, %{"success" => true, "result" => found})
      end)

      for hostname <- ["shop.tp.dev.br", "tp.dev.br"] do
        assert Cloudflare.zone_of(input(), hostname) == {:ok, %{zone: "tp.dev.br", zone_id: "z1", account_id: "a1"}}
      end

      assert Cloudflare.zone_of(input(), "shop.example.com") == {:refused, "The API token sees no zone shop.example.com is in."}
      api(%{{"GET", zones} => {403, nil}})
      assert {:refused, "The API token may not" <> _rest} = Cloudflare.zone_of(input(), "shop.example.com")
    end
  end
end
