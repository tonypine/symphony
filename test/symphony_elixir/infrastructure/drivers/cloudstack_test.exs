defmodule SymphonyElixir.Infrastructure.Drivers.CloudstackTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.Drivers.{Cloudstack, Driver}

  # The recorded answers this driver's check reads, shipped with the driver: no real key, no account.
  @fixtures Path.expand("../../../support/fixtures/infrastructure/drivers/cloudstack", __DIR__)
  @credentials %{"api_key" => "cloudstack-marker-key", "secret_key" => "cloudstack-marker-secret"}
  @provider %{driver: "cloudstack", api_url: "https://cloud.example.test/client/api"}

  defp fixture(name), do: @fixtures |> Path.join(name) |> File.read!() |> Jason.decode!()
  defp input(provider \\ @provider), do: %{credentials: @credentials, provider: provider}

  defp answer(status, body) do
    test = self()

    Req.Test.stub(Driver, fn conn ->
      send(test, {:request, conn.host, conn.request_path, conn.query_string})
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  test "the signature is CloudStack's: the example of its developer guide" do
    params = [
      {"command", "listUsers"},
      {"response", "json"},
      {"apikey", "plgWJfZK4gyS3mOMTVmjUVg-X-jlWlnfaUJ9GAbBbf9EdM-kAYMmAiLqzzq1ElZLYq_u38zCm0bewzGUdP66mg"}
    ]

    secret = "VDaACYb0LV9eNjTetIOElcVQkvJck_J_QljX_FcHRj87ZKiy0z0ty0ZsYBkoXkY9b7eq1EhwJaw7FF3akA3KBQ"

    assert Cloudstack.signed_query(params, secret) ==
             "apikey=plgWJfZK4gyS3mOMTVmjUVg-X-jlWlnfaUJ9GAbBbf9EdM-kAYMmAiLqzzq1ElZLYq_u38zCm0bewzGUdP66mg&command=listUsers&response=json" <>
               "&signature=TTpdDq%2F7j%2FJ58XCRHomKoQXEQds%3D"
  end

  test "a value with a space is encoded as %20 before it is signed" do
    assert Cloudstack.signed_query([{"name", "a b"}], "s") =~ "name=a%20b&signature="
  end

  test "accepted keys: the check lists the zones at the provider row's address, signed" do
    answer(200, fixture("list_zones_ok.json"))
    assert Cloudstack.check(input()) == {:ok, %{}}

    assert_received {:request, "cloud.example.test", "/client/api", query}
    assert %{"apikey" => "cloudstack-marker-key", "command" => "listZones", "response" => "json", "signature" => signature} = URI.decode_query(query)
    refute query =~ "cloudstack-marker-secret"
    assert signature == :hmac |> :crypto.mac(:sha, "cloudstack-marker-secret", "apikey=cloudstack-marker-key&command=listzones&response=json") |> Base.encode64()
  end

  test "refused keys are refused with their status" do
    answer(401, fixture("refused.json"))
    assert Cloudstack.check(input()) == {:refused, "The API key was refused (401)."}
  end

  test "a provider row with no API address is refused before any request" do
    assert Cloudstack.check(input(%{driver: "cloudstack", api_url: nil})) == {:refused, "The provider has no API address."}
    assert Cloudstack.check(input(%{driver: "cloudstack", api_url: ""})) == {:refused, "The provider has no API address."}
    assert Cloudstack.check(input(%{driver: "cloudstack"})) == {:refused, "The provider has no API address."}
    refute_received {:request, _host, _path, _query}
  end

  test "another error, an unreadable answer or no answer is refused with what happened" do
    answer(530, %{"errorcode" => 530})
    assert Cloudstack.check(input()) == {:refused, "The provider answered with an error (530)."}

    answer(200, %{"something" => []})
    assert Cloudstack.check(input()) == {:refused, "The provider's answer could not be read."}

    Req.Test.stub(Driver, &Req.Test.transport_error(&1, :nxdomain))
    assert Cloudstack.check(input()) == {:refused, "The provider was not found by its name when asked to list its zones."}
  end
end
