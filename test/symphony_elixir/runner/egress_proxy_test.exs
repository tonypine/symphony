defmodule SymphonyElixir.Runner.EgressProxyTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.Runner.EgressProxy

  defp env(variables), do: &Map.get(variables, &1)

  test "the sandbox's proxy, by either name, tunnels the calls to Symphony" do
    assert EgressProxy.req_options(env(%{"HTTPS_PROXY" => "http://10.0.0.1:3128"})) == [connect_options: [proxy: {:http, "10.0.0.1", 3128, []}]]
    assert EgressProxy.req_options(env(%{"https_proxy" => "http://127.0.0.1:41000"})) == [connect_options: [proxy: {:http, "127.0.0.1", 41_000, []}]]
  end

  test "the lower-case name wins, as curl and so git read it" do
    variables = %{"https_proxy" => "http://10.0.0.1:3128", "HTTPS_PROXY" => "http://10.0.0.2:3128"}
    assert EgressProxy.req_options(env(variables)) == [connect_options: [proxy: {:http, "10.0.0.1", 3128, []}]]
  end

  test "no variable, or an empty one, is no proxy" do
    assert EgressProxy.req_options(env(%{})) == []
    assert EgressProxy.req_options(env(%{"https_proxy" => "", "HTTPS_PROXY" => ""})) == []
  end

  test "an address that is not http://<host>:<port> is no proxy, with a warning that does not print it" do
    for malformed <- ["10.0.0.1:3128", "socks5://10.0.0.1:1080", "http://", "http://:3128", "not a url at all"] do
      log = capture_log(fn -> assert EgressProxy.req_options(env(%{"HTTPS_PROXY" => malformed})) == [] end)

      assert log =~ "Runner ignores its egress proxy variable=HTTPS_PROXY", malformed
      refute log =~ malformed
    end
  end

  test "it reads the process's environment by default" do
    assert is_list(EgressProxy.req_options())
  end
end
