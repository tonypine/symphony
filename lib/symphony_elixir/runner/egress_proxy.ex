defmodule SymphonyElixir.Runner.EgressProxy do
  @moduledoc """
  How a runner in a sandbox reaches Symphony: through its sandbox's egress proxy, the host agent's
  CONNECT-only proxy, which the sandbox names in `https_proxy` / `HTTPS_PROXY` (an
  `http://<host>:<port>` address: the network's gateway in a docker sandbox, 127.0.0.1 in a macOS
  user's). The sandbox's network has no other way out.

  `Req` (Finch, Mint) reads no proxy variable, so the runner reads it once when it starts
  (`SymphonyElixir.Runner.run/2`) and hands `req_options/1` to every call it makes to Symphony's
  Run API (`SymphonyElixir.Runner.RunApiClient`). Mint tunnels an `https://` request through the
  proxy with `CONNECT`; a plain `http://` one it would forward as an absolute URI, which the proxy
  refuses, so a runner behind a proxy reaches Symphony only over HTTPS
  (`SymphonyElixir.Runner.run/2` refuses another address). Calls to the sandbox's own loopback or
  unix sockets (an app the run started, the host agent's desktop socket) never go through it.

  No variable, or an empty one, is no proxy: the runner calls Symphony directly, as an unsandboxed
  run and the tests do. A value that is not an `http://<host>:<port>` address is no proxy either,
  with a warning that does not print it.
  """

  require Logger

  # Lower case first, as curl, and so git, reads them.
  @proxy_variables ["https_proxy", "HTTPS_PROXY"]

  @typedoc "Reads an environment variable, as `System.get_env/1`."
  @type read_variable :: (String.t() -> String.t() | nil)

  @doc """
  The `Req` options that send a call to Symphony through the sandbox's egress proxy
  (`connect_options: [proxy: {:http, host, port, []}]`), or none when the environment `read_variable`
  reads names no usable proxy.
  """
  @spec req_options(read_variable()) :: keyword()
  def req_options(read_variable \\ &System.get_env/1) do
    case proxy_address(read_variable) do
      nil -> []
      {variable, address} -> address |> parse(variable) |> options()
    end
  end

  defp proxy_address(read_variable) do
    Enum.find_value(@proxy_variables, fn variable ->
      case read_variable.(variable) do
        address when is_binary(address) and address != "" -> {variable, address}
        _unset -> nil
      end
    end)
  end

  defp parse(address, variable) do
    case URI.new(address) do
      {:ok, %URI{scheme: "http", host: host, port: port}} when is_binary(host) and host != "" and is_integer(port) ->
        {:ok, host, port}

      _malformed ->
        Logger.warning("Runner ignores its egress proxy variable=#{variable}: not an HTTP proxy address with a host and a port; it calls Symphony directly")
        :malformed
    end
  end

  defp options({:ok, host, port}), do: [connect_options: [proxy: {:http, host, port, []}]]
  defp options(:malformed), do: []
end
