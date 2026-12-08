defmodule SymphonyElixir.Runner.EgressProxyTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.EgressProxy

  defp env(variables), do: &Map.get(variables, &1)

  test "the sandbox's proxy, by either name, tunnels the calls to Symphony" do
    assert EgressProxy.req_options(env(%{"HTTPS_PROXY" => "http://10.0.0.1:3128"})) == {:ok, [connect_options: [proxy: {:http, "10.0.0.1", 3128, []}]]}
    assert EgressProxy.req_options(env(%{"https_proxy" => "http://127.0.0.1:41000"})) == {:ok, [connect_options: [proxy: {:http, "127.0.0.1", 41_000, []}]]}
  end

  test "the lower-case name wins, as curl and so git read it" do
    variables = %{"https_proxy" => "http://10.0.0.1:3128", "HTTPS_PROXY" => "http://10.0.0.2:3128"}
    assert EgressProxy.req_options(env(variables)) == {:ok, [connect_options: [proxy: {:http, "10.0.0.1", 3128, []}]]}
  end

  test "no variable, or an empty one, is no proxy" do
    assert EgressProxy.req_options(env(%{})) == {:ok, []}
    assert EgressProxy.req_options(env(%{"https_proxy" => "", "HTTPS_PROXY" => ""})) == {:ok, []}
  end

  test "a proxy that is not http://<host>:<port>, or that carries credentials, is refused by its variable's name, never its value" do
    malformed = ["10.0.0.1:3128", "socks5://10.0.0.1:1080", "http://", "http://:3128", "not a url at all", "http://fake-user:fake-pass@10.0.0.1:3128"]

    for address <- malformed do
      assert {:error, reason} = EgressProxy.req_options(env(%{"HTTPS_PROXY" => address})), address
      assert reason =~ "the egress proxy in HTTPS_PROXY is not an http://<host>:<port> address without credentials", address
      refute reason =~ "10.0.0.1", address
      refute reason =~ "fake-pass", address
    end
  end

  test "it reads the process's environment by default" do
    assert {_ok_or_error, _options_or_reason} = EgressProxy.req_options()
  end
end
