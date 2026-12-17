defmodule SymphonyElixir.Infrastructure.Drivers.MagaluTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.Drivers.{Driver, Magalu}

  # The recorded answers this driver's check reads, shipped with the driver: no real key, no account.
  @fixtures Path.expand("../../../support/fixtures/infrastructure/drivers/magalu", __DIR__)
  @key "magalu-marker-key"
  @provider %{driver: "magalu", api_url: "https://api.magalu.test", regions: ["br-ne1", "br-se1"]}

  defp fixture(name), do: @fixtures |> Path.join(name) |> File.read!() |> Jason.decode!()
  defp input(provider \\ @provider), do: %{credentials: %{"api_key" => @key}, provider: provider}

  defp answer(status, body) do
    test = self()

    Req.Test.stub(Driver, fn conn ->
      send(test, {:request, conn.host, conn.request_path, Plug.Conn.get_req_header(conn, "x-api-key")})
      conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)
    end)
  end

  test "an accepted key: the check lists the first region's availability zones with the key" do
    answer(200, fixture("availability_zones_ok.json"))
    assert Magalu.check(input()) == {:ok, %{}}
    assert_received {:request, "api.magalu.test", "/br-ne1/compute/v1/availability-zones", [@key]}
  end

  test "a provider row with no address or region uses Magalu's API and br-se1" do
    answer(200, fixture("availability_zones_ok.json"))
    assert Magalu.check(input(%{driver: "magalu"})) == {:ok, %{}}
    assert_received {:request, "api.magalu.cloud", "/br-se1/compute/v1/availability-zones", [@key]}
  end

  test "a refused key is refused with its status" do
    answer(401, fixture("refused.json"))
    assert Magalu.check(input()) == {:refused, "The API key was refused (401)."}
    answer(403, fixture("refused.json"))
    assert Magalu.check(input()) == {:refused, "The API key was refused (403)."}
  end

  test "another error, an unreadable answer or no answer is refused with what happened" do
    answer(503, %{"error" => "unavailable"})
    assert Magalu.check(input()) == {:refused, "The provider answered with an error (503)."}

    answer(200, %{"unexpected" => true})
    assert Magalu.check(input()) == {:refused, "The provider's answer could not be read."}

    Req.Test.stub(Driver, &Req.Test.transport_error(&1, :econnrefused))
    assert Magalu.check(input()) == {:refused, "Magalu Cloud refused the connection when asked to list its availability zones."}
  end
end
