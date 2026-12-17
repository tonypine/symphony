defmodule SymphonyElixir.Infrastructure.Reachability do
  @moduledoc """
  Whether Symphony answers at a public name from outside: the name is resolved through public DNS
  (Cloudflare's resolver, 1.1.1.1), never this Mac's own resolver, which answers a tailnet name with
  its tailnet address, and Symphony's health path (`/api/v1/health`) is asked over HTTPS at the
  address public DNS gave, the name sent for TLS and as the `Host`, so the answer comes the way
  GitHub's and Linear's deliveries come. It must answer 200 with `{"ok": true}`. A name with a port
  (`machine.tailnet.ts.net:8443`, a Funnel on another port) is asked on that port. A question has 10 seconds in
  all, public DNS and the last byte included: one that takes longer is `Timed out`, and nothing of it is left.
  One that goes wrong (a name DNS can't carry, a defect) is `Not reachable from outside`, with its cause in the log, and
  never ends who asked.

  `check/1` answers `:ok` or the cause the check found, short enough for one line: `No DNS record
  yet`, `DNS points elsewhere` (something other than Symphony answers there), `TLS refused`,
  `Connection refused`, `Timed out`, `Health answered 502`. Tests set `config :symphony_elixir, :address, reachability: [resolve: fun, nameserver:
  {ip, port}, timeout_ms: 500, req_options: [plug: ...]]`; the end-to-end test sets the nameserver and a CA file
  (`req_options: [connect_options: [transport_opts: [cacertfile: path]]]`, added to the name the
  check asks for) at start. It is the app's configuration only, never set through the API or the app.
  """

  require Logger

  @nameserver {{1, 1, 1, 1}, 53}
  @health_path "/api/v1/health"
  # Of a whole question: who asks does other work, and no limit of a step of it ends an answer that never does.
  @timeout_ms 10_000
  @unreachable "Not reachable from outside"

  @doc "The path asked."
  @spec health_path() :: String.t()
  def health_path, do: @health_path

  @doc "Whether Symphony answers at `hostname` from outside, as the moduledoc says."
  @spec check(String.t()) :: :ok | {:error, String.t()}
  def check(hostname) when is_binary(hostname) do
    with {:ok, response} <- request(hostname, @health_path), do: answer(response)
  end

  # In a process of its own, whose end closes what it opened: the sockets to public DNS and to the address. It ends by
  # itself at the limit, whoever asked being there or not, and its end is all that comes of it: it is not linked, so
  # that nothing that goes wrong in it ends who asked.
  defp request(hostname, path) do
    config = Application.get_env(:symphony_elixir, :address, [])[:reachability] || []

    {_pid, ref} =
      spawn_monitor(fn ->
        {:ok, limit} = :timer.kill_after(Keyword.get(config, :timeout_ms, @timeout_ms))
        ending = answered_or_crashed(fn -> resolve_and_ask(hostname, path, config) end)
        {:ok, :cancel} = :timer.cancel(limit)
        exit(ending)
      end)

    receive do
      {:DOWN, ^ref, :process, _pid, {:answered, answer}} -> answer
      {:DOWN, ^ref, :process, _pid, :killed} -> {:error, "Timed out"}
      {:DOWN, ^ref, :process, _pid, {:crashed, reason}} -> not_asked(hostname, reason)
      {:DOWN, ^ref, :process, _pid, reason} -> not_asked(hostname, Exception.format_exit(reason))
    end
  end

  defp answered_or_crashed(ask) do
    {:answered, ask.()}
  catch
    kind, reason -> {:crashed, Exception.format(kind, reason, __STACKTRACE__)}
  end

  defp not_asked(hostname, reason) do
    Logger.error("Address could not be asked from outside hostname=#{hostname} reason=#{reason}")
    {:error, @unreachable}
  end

  defp resolve_and_ask(hostname, path, config) do
    nameserver = Keyword.get(config, :nameserver, @nameserver)
    resolve = Keyword.get(config, :resolve, &resolve(&1, nameserver))

    {name, port} = split(hostname)

    case resolve.(name) do
      [address | _rest] -> ask(name, address <> port <> path, Keyword.get(config, :req_options, []))
      [] -> {:error, "No DNS record yet"}
    end
  end

  @doc "The status `path` is answered with at `hostname` from outside, or the cause it is not, as `check/1` says it."
  @spec status(String.t(), String.t()) :: {:ok, pos_integer()} | {:error, String.t()}
  def status(hostname, path) when is_binary(hostname) and is_binary(path) do
    with {:ok, %Req.Response{status: status}} <- request(hostname, path), do: {:ok, status}
  end

  defp split(hostname) do
    case String.split(hostname, ":") do
      [name, port] -> {name, ":" <> port}
      [name] -> {name, ""}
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
    {connect_options, req_options} = Keyword.pop(req_options, :connect_options, [])

    [
      method: :get,
      url: "https://#{address}",
      connect_options: Keyword.merge([hostname: hostname, timeout: @timeout_ms], connect_options),
      receive_timeout: @timeout_ms,
      retry: false,
      redirect: false
    ]
    |> Keyword.merge(req_options)
    |> Req.request()
    |> case do
      {:ok, response} -> {:ok, response}
      {:error, exception} -> {:error, cause(exception)}
    end
  end

  defp answer(%Req.Response{status: 200, body: %{"ok" => true}}), do: :ok
  # Another server: a page that isn't Symphony's health, or one that has no such path.
  defp answer(%Req.Response{status: status}) when status in [200, 404, 421], do: {:error, "DNS points elsewhere"}
  defp answer(%Req.Response{status: status}), do: {:error, "Health answered #{status}"}

  defp cause(%{reason: {:tls_alert, _alert}}), do: "TLS refused"
  defp cause(%{reason: :econnrefused}), do: "Connection refused"
  defp cause(%{reason: reason}) when reason in [:timeout, :etimedout], do: "Timed out"
  defp cause(%{reason: reason}) when reason in [:closed, :econnreset], do: "TLS refused"
  defp cause(_exception), do: @unreachable
end
