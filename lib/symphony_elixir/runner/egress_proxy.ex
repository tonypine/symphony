defmodule SymphonyElixir.Runner.EgressProxy do
  @moduledoc """
  How a runner in a sandbox reaches Symphony: through its sandbox's egress proxy, the host agent's
  proxy, which takes CONNECT alone but for the host's package cache
  (`SymphonyElixir.Runner.PackageCache`), and which the sandbox names in `https_proxy` / `HTTPS_PROXY` (an
  `http://<host>:<port>` address: the network's gateway in a docker sandbox, 127.0.0.1 in a macOS
  user's). The sandbox's network has no other way out.

  `Req` (Finch, Mint) reads no proxy variable, so the runner reads it once when it starts
  (`SymphonyElixir.Runner.run/2`) and hands `req_options/1`'s options to every call it makes to
  Symphony's Run API (`SymphonyElixir.Runner.RunApiClient`). Mint tunnels an `https://` request
  through the proxy with `CONNECT`; a plain `http://` one it would forward as an absolute URI, which
  the proxy refuses, so a runner behind a proxy reaches Symphony only over HTTPS
  (`SymphonyElixir.Runner.run/2` refuses another address). Calls to the sandbox's own loopback or
  unix sockets (an app the run started, the host agent's desktop socket) never go through it.

  No variable, or an empty one, is no proxy: the runner calls Symphony directly, as an unsandboxed
  run and the tests do. A variable set to anything but `http://<host>:<port>` (credentials in it
  included: the host agent's proxy takes none, and Mint would not send them) is refused, so the
  runner does not start rather than call Symphony directly from a network with no way out. The
  refusal names the variable, never its value.
  """

  # Lower case first, as curl, and so git, reads them.
  @proxy_variables ["https_proxy", "HTTPS_PROXY"]
  @only_way_out "a sandbox reaches Symphony only through it"

  @typedoc "Reads an environment variable, as `System.get_env/1`."
  @type read_variable :: (String.t() -> String.t() | nil)

  @doc """
  The `Req` options that send a call to Symphony through the sandbox's egress proxy
  (`connect_options: [proxy: {:http, host, port, []}]`), none when the environment `read_variable`
  reads names no proxy, or why the proxy it names cannot be used.
  """
  @spec req_options(read_variable()) :: {:ok, keyword()} | {:error, String.t()}
  def req_options(read_variable \\ &System.get_env/1) do
    case proxy_address(read_variable) do
      nil -> {:ok, []}
      {variable, address} -> parse(address, variable)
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
      {:ok, %URI{scheme: "http", userinfo: nil, host: host, port: port}} when host not in [nil, ""] and is_integer(port) ->
        {:ok, [connect_options: [proxy: {:http, host, port, []}]]}

      _malformed_or_credentialed ->
        {:error, "the egress proxy in #{variable} is not an http://<host>:<port> address without credentials; " <> @only_way_out}
    end
  end
end
