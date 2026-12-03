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
  # request's page; tells the test every request it got.
  defp answer(answers) do
    test = self()

    Req.Test.stub(Driver, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      send(test, {:request, conn.host, conn.request_path, conn.query_params, Plug.Conn.get_req_header(conn, "authorization")})

      {status, body} =
        case Map.fetch!(answers, conn.request_path) do
          fun when is_function(fun, 1) -> fun.(String.to_integer(conn.query_params["page"]))
          answer -> answer
        end

      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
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
    assert requests() == [{"/client/v4/zones", "1"}, {"/client/v4/zones", "2"}]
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
    assert Cloudflare.check(input()) == {:refused, "The provider could not be reached."}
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

    assert Cloudflare.check(input()) == {:refused, "The provider could not be reached."}
    assert_received :zones
  end
end
