defmodule SymphonyElixir.Infrastructure.HostsListener do
  @moduledoc """
  The HTTPS listener hosts reach Symphony at with no Tailscale: on every address of the machine, on
  the port `SYMPHONY_HOSTS_PORT` names (`set_port_from_env/1`, at boot; 4443 when unset, `off` for none),
  under the server certificate Symphony's own authority signs (`SymphonyElixir.Infrastructure.HostsTls`).

  It serves the paths a host or a machine uses and nothing else (`SymphonyElixirWeb.HostPaths`):
  the agent channel with the agent's and the runners' downloads (`/agent`), the onboarding page
  (`/join`) and the Run API with its git endpoint (`/run-api`), the paths Tailscale Serve publishes
  to the tailnet (`SymphonyElixir.Infrastructure.AgentUrl.served_paths/0`). Each is the same route as
  on the loopback HTTP server, and needs the same token or credential; the control API, the
  dashboard and the webhooks are not there.

  A host on the same network (a CI runner, a VM on this machine) reaches it at
  `https://<this machine's address>:<port>/agent` (`agent_url/0`, the address
  `SymphonyElixir.Infrastructure.AgentUrl.resolve/1` falls back to when no address is configured and
  Tailscale names none). Such a host trusts the authority it got at enrolment (`ca_pem_for/1`).

  A port that cannot be bound (another program holds it) is logged and leaves Symphony running
  without the listener: the loopback server and Tailscale go on as before.
  """

  require Logger

  alias SymphonyElixir.Infrastructure.HostsTls

  @default_port 4443
  @name __MODULE__

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}
  end

  @doc """
  Starts the listener on `opts`' `port` (the configured port by default; `false` or nil for none) and
  `ip` (every IPv4 address by default), with the certificate `HostsTls.ensure/2` makes in `opts`'
  `directory`, serving `opts`' `plug` (`SymphonyElixirWeb.HostPaths` by default) under `opts`'
  `name`; `:ignore` when there is no port or it cannot be bound.
  """
  @spec start_link(keyword()) :: Supervisor.on_start() | :ignore
  def start_link(opts \\ []) do
    case Keyword.get_lazy(opts, :port, &configured_port/0) do
      port when is_integer(port) and port >= 0 -> start_listener(port, opts)
      _off -> :ignore
    end
  end

  defp start_listener(port, opts) do
    case HostsTls.ensure(Keyword.get_lazy(opts, :directory, &HostsTls.directory/0)) do
      {:ok, material} ->
        bandit = [
          plug: Keyword.get(opts, :plug, SymphonyElixirWeb.HostPaths),
          scheme: :https,
          ip: Keyword.get(opts, :ip, {0, 0, 0, 0}),
          port: port,
          certfile: material.certfile,
          keyfile: material.keyfile,
          http_2_options: [enabled: false],
          thousand_island_options: [supervisor_options: [name: Keyword.get(opts, :name, @name)]]
        ]

        case start_bandit(bandit) do
          {:ok, pid} ->
            Logger.info("hosts_listener.started port=#{bound_port(pid)} names=#{Enum.join(material.names, ",")}")
            {:ok, pid}

          {:error, reason} ->
            Logger.error("hosts_listener.failed port=#{port} reason=#{inspect(reason)}: hosts reach Symphony only over Tailscale or SYMPHONY_AGENT_URL")
            :ignore
        end

      {:error, reason} ->
        Logger.error("hosts_listener.failed reason=#{inspect(reason)}: Symphony's certificate authority could not be made")
        :ignore
    end
  end

  # A listener that fails to start exits, and its exit would take a caller that does not trap exits
  # down: the caller traps them for the start (OTP then answers the failure and leaves no message),
  # so a port another program holds only logs.
  defp start_bandit(bandit) do
    trapping = Process.flag(:trap_exit, true)

    try do
      Bandit.start_link(bandit)
    after
      Process.flag(:trap_exit, trapping)
    end
  end

  @doc "The port the listener is bound to, or nil when it is not running."
  @spec port(GenServer.server()) :: non_neg_integer() | nil
  def port(server \\ @name) do
    case GenServer.whereis(server) do
      nil -> nil
      pid -> bound_port(pid)
    end
  end

  defp bound_port(pid) do
    case ThousandIsland.listener_info(pid) do
      {:ok, {_ip, port}} -> port
      _none -> nil
    end
  catch
    :exit, _reason -> nil
  end

  @doc """
  The agent channel's address on this listener: `https://<address>:<port>/agent`, the address this
  machine's first network interface holds that is not loopback, link-local or a bridge to VMs and
  containers (`address/1`); nil when the listener is not running or the machine has no such address.
  """
  @spec agent_url(GenServer.server(), {:ok, list()} | {:error, term()}) :: String.t() | nil
  def agent_url(server \\ @name, interfaces \\ :inet.getifaddrs()) do
    with port when is_integer(port) <- port(server),
         address when is_binary(address) <- address(interfaces) do
      "https://#{address}:#{port}/agent"
    end
  end

  @doc """
  This machine's address on its network: the first IPv4 address, in `:inet.getifaddrs/0`'s order, of
  an interface that is up, not loopback, not link-local (169.254/16), and not a bridge to the VMs
  or containers it runs (`bridge*`, `docker*`, `br-*`, `veth*`, `vmnet*`, `utun*`, `tailscale*`).
  """
  @spec address({:ok, list()} | {:error, term()}) :: String.t() | nil
  def address({:ok, interfaces}) do
    Enum.find_value(interfaces, fn {name, options} ->
      if network?(name, Keyword.get(options, :flags, [])), do: Enum.find_value(options, &network_address/1)
    end)
  end

  def address({:error, _reason}), do: nil

  defp network?(name, flags), do: :up in flags and :loopback not in flags and not bridge?(List.to_string(name))

  defp network_address({:addr, {169, 254, _, _}}), do: nil
  defp network_address({:addr, {_, _, _, _} = ip}), do: ip |> :inet.ntoa() |> List.to_string()
  defp network_address(_other), do: nil

  defp bridge?(name), do: Enum.any?(~w(bridge docker br- veth vmnet utun tailscale), &String.starts_with?(name, &1))

  @doc """
  The authority a host must trust to reach `agent_url`: Symphony's own (PEM) when the address is
  this listener's (an `https://` address on its port whose host its certificate names), nil for any
  other address (Tailscale's, or a public name with a public certificate, which hosts trust as it is).
  """
  @spec ca_pem_for(String.t() | nil, keyword()) :: String.t() | nil
  def ca_pem_for(agent_url, opts \\ []) do
    port = Keyword.get_lazy(opts, :port, fn -> port(Keyword.get(opts, :server, @name)) end)
    names = Keyword.get_lazy(opts, :names, &HostsTls.machine_names/0)

    case URI.parse(agent_url || "") do
      %URI{scheme: "https", host: host, port: ^port} when is_integer(port) ->
        if host in names, do: HostsTls.ca_pem(Keyword.get_lazy(opts, :directory, &HostsTls.directory/0))

      _other ->
        nil
    end
  end

  @doc """
  Configures the listener's port from `SYMPHONY_HOSTS_PORT` (`value`): a number, or `off` for no
  listener. Unset or blank leaves the configuration as it is (#{@default_port} when nothing set it);
  anything else is refused, naming the variable.
  """
  @spec set_port_from_env(String.t() | nil) :: :ok | {:error, String.t()}
  def set_port_from_env(value \\ System.get_env("SYMPHONY_HOSTS_PORT")) do
    case String.trim(value || "") do
      "" -> :ok
      "off" -> put_port(false)
      text -> parse_port(text)
    end
  end

  defp parse_port(text) do
    case Integer.parse(text) do
      {port, ""} when port in 0..65_535 -> put_port(port)
      _not_a_port -> {:error, "SYMPHONY_HOSTS_PORT is #{inspect(text)}; it takes a port number, or off for no HTTPS listener for hosts"}
    end
  end

  defp put_port(port) do
    config = Application.get_env(:symphony_elixir, :host_agent, [])
    Application.put_env(:symphony_elixir, :host_agent, Keyword.put(config, :tls_port, port))
  end

  defp configured_port do
    :symphony_elixir |> Application.get_env(:host_agent, []) |> Keyword.get(:tls_port, @default_port)
  end
end
