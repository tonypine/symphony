defmodule SymphonyElixir.Infrastructure.Drivers.DriverTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.Drivers.{Cloudflare, Cloudstack, Driver, Magalu, None}

  @stub Driver

  test "a provider row's driver name finds its module, out of a closed list" do
    assert Driver.names() == ["cloudflare", "cloudstack", "magalu", "none", "tailscale"]
    assert Driver.module("magalu") == {:ok, Magalu}
    assert Driver.module("cloudstack") == {:ok, Cloudstack}
    assert Driver.module("cloudflare") == {:ok, Cloudflare}
    assert Driver.module("none") == {:ok, None}
    assert Driver.module("aws") == {:error, {:unknown_driver, "aws"}}
    assert Driver.module(nil) == {:error, {:unknown_driver, nil}}
  end

  test "every driver implements the behaviour" do
    for {:ok, module} <- Enum.map(Driver.names(), &Driver.module/1) do
      behaviours = module.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()
      assert Driver in behaviours, inspect(module)
    end
  end

  test "sizes, resources and user_data are not built yet in any driver: OpenTofu and cloud-init come later" do
    for {:ok, module} <- Enum.map(Driver.names(), &Driver.module/1) do
      assert module.sizes() == {:error, :not_yet}
      assert module.resources(%{}) == {:error, :not_yet}
      assert module.user_data(%{}) == {:error, :not_yet}
    end
  end

  test "the none driver has nothing to check: its check is always ok" do
    assert None.check(%{credentials: %{}, provider: %{driver: "none"}}) == {:ok, %{}}
  end

  test "a request answers the provider's response, whatever its status" do
    Req.Test.stub(@stub, fn conn -> conn |> Plug.Conn.put_status(418) |> Req.Test.json(%{"ok" => false}) end)
    assert {:ok, %Req.Response{status: 418, body: %{"ok" => false}}} = Driver.request(method: :get, url: "https://provider.test/x")
  end

  test "a request that gets no answer is unreachable, says how, and carries nothing of the request" do
    for {reason, how} <- [
          timeout: "gave no answer in 15 seconds",
          closed: "closed the connection without an answer",
          econnrefused: "refused the connection",
          nxdomain: "was not found by its name",
          ehostunreach: "could not be reached (ehostunreach)"
        ] do
      Req.Test.stub(@stub, &Req.Test.transport_error(&1, reason))
      assert Driver.request(method: :get, url: "https://provider.test/x", headers: [{"authorization", "Bearer marker"}]) == {:error, {:unreachable, how}}
    end
  end

  test "a request that raises on its way is unreachable too" do
    # No stub for this process: Req.Test raises, as a broken connection pool would.
    assert Driver.request(method: :get, url: "https://provider.test/x") == {:error, {:unreachable, "could not be reached"}}
  end

  test "a refusal is a sentence built from the status only" do
    assert Driver.refusal(401, "API key") == {:refused, "The API key was refused (401)."}
    assert Driver.refusal(403, "API token") == {:refused, "The API token was refused (403)."}
    assert Driver.refusal(500, "API key") == {:refused, "The provider answered with an error (500)."}
    assert Driver.unreachable("Cloudflare", "closed the connection", "read the tunnel") == {:refused, "Cloudflare closed the connection when asked to read the tunnel."}
    assert Driver.unreadable() == {:refused, "The provider's answer could not be read."}
  end
end
