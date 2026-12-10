defmodule SymphonyElixir.Infrastructure.Reachability do
  @moduledoc """
  Whether Symphony answers at a public name from outside: the name is resolved through public DNS
  (Cloudflare's resolver, 1.1.1.1), never this Mac's own resolver, which answers a tailnet name with
  its tailnet address, and Symphony's health path (`/api/v1/health`) is asked over HTTPS at the
  address public DNS gave, the name sent for TLS and as the `Host`, so the answer comes the way
  GitHub's and Linear's deliveries come. It must answer 200 with `{"ok": true}`.

  `check/2` answers `:ok` or a sentence that says what failed (no public DNS record, no connection,
  another answer). Tests set `config :symphony_elixir, :address, reachability: [resolve: fun, nameserver:
  {ip, port}, req_options: [plug: ...]]`.
  """

  @nameserver {{1, 1, 1, 1}, 53}
  @health_path "/api/v1/health"
  @timeout_ms 10_000

  @doc "The path asked."
  @spec health_path() :: String.t()
  def health_path, do: @health_path

  @doc "Whether Symphony answers at `hostname` from outside, as the moduledoc says."
  @spec check(String.t()) :: :ok | {:error, String.t()}
  def check(hostname) when is_binary(hostname) do
    config = Application.get_env(:symphony_elixir, :address, [])[:reachability] || []
    nameserver = Keyword.get(config, :nameserver, @nameserver)
    resolve = Keyword.get(config, :resolve, &resolve(&1, nameserver))

    case resolve.(hostname) do
      [address | _rest] -> ask(hostname, address, Keyword.get(config, :req_options, []))
      [] -> {:error, "Public DNS has no address for #{hostname} yet."}
    end
  end

  @doc "The IPv4 addresses `nameserver` (public DNS: 1.1.1.1) gives `hostname`, as strings."
  @spec resolve(String.t(), {:inet.ip_address(), :inet.port_number()}) :: [String.t()]
  def resolve(hostname, nameserver) do
    hostname
    |> String.to_charlist()
    |> :inet_res.lookup(:in, :a, nameservers: [nameserver], timeout: @timeout_ms)
    |> Enum.map(&(&1 |> :inet.ntoa() |> to_string()))
  end

  defp ask(hostname, address, req_options) do
    [
      method: :get,
      url: "https://#{address}#{@health_path}",
      connect_options: [hostname: hostname, timeout: @timeout_ms],
      receive_timeout: @timeout_ms,
      retry: false,
      redirect: false
    ]
    |> Keyword.merge(req_options)
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: 200, body: %{"ok" => true}}} -> :ok
      {:ok, %Req.Response{status: status}} -> {:error, "#{hostname} answered from outside with #{status}, not Symphony's health."}
      {:error, _exception} -> {:error, "#{hostname} couldn't be reached from outside."}
    end
  rescue
    _exception -> {:error, "#{hostname} couldn't be reached from outside."}
  end
end
