defmodule SymphonyElixir.Infrastructure.Drivers.TailscaleTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.Drivers.{Driver, Tailscale}

  @credentials %{"oauth_client_id" => "client-marker", "oauth_client_secret" => "secret-marker"}
  @provider %{driver: "tailscale"}

  # Answers each path from `answers` (`{status, body}`) and tells the test what each request carried.
  defp answer(answers) do
    test = self()

    Req.Test.stub(Driver, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(test, {:request, conn.host, conn.request_path, Plug.Conn.get_req_header(conn, "authorization"), raw})
      {status, body} = Map.fetch!(answers, conn.request_path)
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  defp input, do: %{credentials: @credentials, provider: @provider}

  test "a client the API trades for a token is accepted; the form carries the client" do
    answer(%{"/api/v2/oauth/token" => {200, %{"access_token" => "tok", "token_type" => "Bearer"}}})

    assert Tailscale.check(input()) == {:ok, %{}}
    assert_received {:request, "api.tailscale.com", "/api/v2/oauth/token", [], form}
    assert URI.decode_query(form) == %{"grant_type" => "client_credentials", "client_id" => "client-marker", "client_secret" => "secret-marker"}
  end

  test "a refused, unreadable or unreachable token exchange is a refusal that names no secret" do
    for status <- [400, 401] do
      answer(%{"/api/v2/oauth/token" => {status, %{"message" => "invalid client"}}})
      assert Tailscale.check(input()) == {:refused, "The OAuth client was refused (401)."}
    end

    answer(%{"/api/v2/oauth/token" => {500, %{}}})
    assert Tailscale.check(input()) == {:refused, "The provider answered with an error (500)."}

    answer(%{"/api/v2/oauth/token" => {200, %{"token_type" => "Bearer"}}})
    assert Tailscale.check(input()) == Driver.unreadable()

    Req.Test.stub(Driver, &Req.Test.transport_error(&1, :econnrefused))
    assert Tailscale.check(%{credentials: %{}, provider: %{api_url: "https://tailscale.test"}}) == {:refused, "Tailscale refused the connection when asked to check the OAuth client."}
  end

  test "an auth key is single use, pre-authorized, tagged and expires with the enrolment" do
    answer(%{
      "/api/v2/oauth/token" => {200, %{"access_token" => "tok"}},
      "/api/v2/tailnet/-/keys" => {200, %{"id" => "k1", "key" => "tskey-auth-marker"}}
    })

    assert Tailscale.auth_key(Map.put(input(), :seconds, 3600)) == {:ok, "tskey-auth-marker"}
    assert_received {:request, _host, "/api/v2/oauth/token", _auth, _form}
    assert_received {:request, _host, "/api/v2/tailnet/-/keys", ["Bearer tok"], body}

    assert Jason.decode!(body) == %{
             "capabilities" => %{"devices" => %{"create" => %{"reusable" => false, "ephemeral" => false, "preauthorized" => true, "tags" => [Tailscale.tag()]}}},
             "expirySeconds" => 3600,
             "description" => "symphony enrolment"
           }
  end

  test "a key the API refuses, does not give or cannot be asked for is a refusal" do
    token = {200, %{"access_token" => "tok"}}

    answer(%{"/api/v2/oauth/token" => token, "/api/v2/tailnet/-/keys" => {403, %{"message" => "missing scope"}}})
    assert Tailscale.auth_key(Map.put(input(), :seconds, 60)) == {:refused, "The OAuth client was refused (403)."}

    answer(%{"/api/v2/oauth/token" => token, "/api/v2/tailnet/-/keys" => {200, %{"id" => "k1"}}})
    assert Tailscale.auth_key(Map.put(input(), :seconds, 60)) == Driver.unreadable()

    answer(%{"/api/v2/oauth/token" => {401, %{}}})
    assert Tailscale.auth_key(Map.put(input(), :seconds, 60)) == {:refused, "The OAuth client was refused (401)."}

    test = self()

    Req.Test.stub(Driver, fn conn ->
      if conn.request_path == "/api/v2/oauth/token" do
        Req.Test.json(conn, %{"access_token" => "tok"})
      else
        send(test, :keys)
        Req.Test.transport_error(conn, :timeout)
      end
    end)

    assert Tailscale.auth_key(Map.put(input(), :seconds, 60)) == {:refused, "Tailscale gave no answer in 15 seconds when asked to make an auth key."}
    assert_received :keys
  end

  test "the driver has nothing to build yet" do
    assert Tailscale.sizes() == {:error, :not_yet}
    assert Tailscale.resources(%{}) == {:error, :not_yet}
    assert Tailscale.user_data(%{}) == {:error, :not_yet}
  end
end
