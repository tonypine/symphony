defmodule SymphonyElixir.Infrastructure.AgentUrl do
  @moduledoc """
  The address a host's agent reaches Symphony's agent channel at (`/agent`), the one cloud-init
  carries (`SymphonyElixir.Infrastructure.enrolment_user_data/2`).

  A host reaches Symphony at one of three addresses, in this order: the one configured (below);
  Tailscale's, when this machine is on a tailnet; else Symphony's own HTTPS listener on this
  machine's network address (`SymphonyElixir.Infrastructure.HostsListener`), whose certificate the
  host trusts through the authority it got at enrolment. Tailscale is not required.

  On the person's Mac with Tailscale, a host reaches it over the tailnet: Tailscale Serve
  publishes the paths hosts use to the tailnet only, never to the internet. The address is Serve's:
  `https://<this machine's tailnet name>/agent`, read from `tailscale status --json`. A caller that
  knows better passes the address itself (`SymphonyElixir.Infrastructure.mint_enrolment_token/2`'s
  `agent_url`); tests set it under `:host_agent` `url` in the app's environment, or the Tailscale
  CLI it asks under `tailscale_cli`. A Symphony started without the Mac app, on a machine with no
  Tailscale (a Linux server, CI), names its address in `SYMPHONY_AGENT_URL`, which the release reads
  at boot (`set_url_from_env/1`) into that same `url`.

  At start (a task after the HTTP server, `child_spec/1`), `publish/2` has Serve publish every path
  a host or a machine uses on that address (`served_paths/0`): the agent channel with the agent's
  and the runners' downloads (`/agent`), the onboarding page (`/join`) and the Run API with its git
  endpoint (`/run-api`), each to the same path on the HTTP server's loopback port. A path Serve
  already publishes there is left as it is, and nothing else Serve publishes is touched. A
  configured address is the caller's to publish: Tailscale is not asked then.
  """

  require Logger

  alias SymphonyElixir.HttpServer
  alias SymphonyElixir.Infrastructure.HostsListener

  @typedoc "Runs a command with its arguments: `{output, exit status}`, as `System.cmd/3`."
  @type runner :: (String.t(), [String.t()] -> {String.t(), non_neg_integer()})

  @typedoc "How a publish ended: the agent channel's address, why it was skipped, or why it failed."
  @type outcome :: {:ok, String.t()} | {:skipped, String.t()} | {:error, term()}

  @app_cli "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
  @url_env "SYMPHONY_AGENT_URL"
  @served_paths ["/agent", "/join", "/run-api"]

  @doc "The paths of the address Tailscale Serve publishes to the tailnet for hosts and machines."
  @spec served_paths() :: [String.t()]
  def served_paths, do: @served_paths

  @doc """
  Configures the agent channel's address from `SYMPHONY_AGENT_URL` (`value`), as the moduledoc
  says: an `http://` or `https://` address with a host, `/agent` added when it does not end in it.
  Unset or blank leaves the configuration as it is; anything else is refused, naming the variable.
  """
  @spec set_url_from_env(String.t() | nil) :: :ok | {:error, String.t()}
  def set_url_from_env(value \\ System.get_env(@url_env)) do
    case String.trim(value || "") do
      "" ->
        :ok

      url ->
        case URI.new(url) do
          {:ok, %URI{scheme: scheme, host: host}} when scheme in ["http", "https"] and host not in [nil, ""] ->
            Application.put_env(:symphony_elixir, :host_agent, Keyword.put(config(), :url, agent_path(url)))

          _not_an_address ->
            {:error, "#{@url_env} is #{inspect(url)}; it takes the http:// or https:// address hosts reach Symphony at"}
        end
    end
  end

  defp agent_path(url) do
    url = String.trim_trailing(url, "/")
    if String.ends_with?(url, "/agent"), do: url, else: url <> "/agent"
  end

  @doc """
  The agent channel's address: the configured one; else Tailscale's; else Symphony's own HTTPS
  listener's on this machine's network address (`own_url`, `HostsListener.agent_url/0` by default);
  nil when there is none of them.
  """
  @spec resolve(runner(), (-> String.t() | nil)) :: String.t() | nil
  def resolve(runner \\ &run/2, own_url \\ &HostsListener.agent_url/0) do
    config = config()

    case config[:url] do
      url when is_binary(url) and url != "" -> url
      _none -> tailscale_url(cli(config), runner) || own_url.()
    end
  end

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {Task, :start_link, [fn -> log(publish(Keyword.get_lazy(opts, :port, &HttpServer.bound_port/0))) end]},
      restart: :temporary
    }
  end

  @doc """
  Has Tailscale Serve publish `served_paths/0` on the tailnet address to `port` on the loopback, as
  the moduledoc says, then reads them back; answers the agent channel's address.
  """
  @spec publish(non_neg_integer() | nil, runner()) :: outcome()
  def publish(port, runner \\ &run/2) do
    config = config()

    cond do
      is_binary(config[:url]) and config[:url] != "" -> {:skipped, "the agent channel's address is configured: #{config[:url]}"}
      not (is_integer(port) and port > 0) -> {:skipped, "the HTTP server listens on no port"}
      true -> publish_on_tailnet(cli(config), port, runner)
    end
  end

  defp publish_on_tailnet(nil, _port, _runner), do: {:error, :no_tailscale_cli}

  defp publish_on_tailnet(cli, port, runner) do
    with {:ok, dns} <- tailnet_name(cli, runner),
         {:ok, handlers} <- handlers(cli, dns, runner),
         :ok <- serve_missing(cli, port, handlers, runner),
         {:ok, handlers} <- handlers(cli, dns, runner) do
      case missing(handlers, port) do
        [] -> {:ok, "https://" <> dns <> "/agent"}
        paths -> {:error, {:not_published, paths}}
      end
    end
  end

  defp serve_missing(cli, port, handlers, runner) do
    Enum.reduce_while(missing(handlers, port), :ok, fn path, :ok ->
      case runner.(cli, ["serve", "--bg", "--set-path", path, target(port, path)]) do
        {_output, 0} -> {:cont, :ok}
        {output, status} -> {:halt, {:error, {:serve_failed, path, status, String.trim(output)}}}
      end
    end)
  end

  defp missing(handlers, port), do: Enum.reject(@served_paths, &(handlers[&1] == %{"Proxy" => target(port, &1)}))

  defp target(port, path), do: "http://127.0.0.1:#{port}#{path}"

  # The handlers Serve has on the address's HTTPS port (443), by path.
  defp handlers(cli, dns, runner) do
    with {output, 0} <- runner.(cli, ["serve", "status", "--json"]),
         {:ok, status} when is_map(status) <- Jason.decode(output) do
      {:ok, get_in(status, ["Web", dns <> ":443", "Handlers"]) || %{}}
    else
      {output, status} when is_integer(status) -> {:error, {:serve_status_failed, status, String.trim(output)}}
      _not_json -> {:error, :serve_status_unreadable}
    end
  end

  defp tailscale_url(cli, runner) do
    case tailnet_name(cli, runner) do
      {:ok, dns} -> "https://" <> dns <> "/agent"
      {:error, _reason} -> nil
    end
  end

  defp tailnet_name(nil, _runner), do: {:error, :no_tailscale_cli}

  defp tailnet_name(cli, runner) do
    with {output, 0} <- runner.(cli, ["status", "--json"]),
         {:ok, %{"Self" => %{"DNSName" => dns}}} when is_binary(dns) and dns != "" <- Jason.decode(output) do
      {:ok, String.trim_trailing(dns, ".")}
    else
      _none -> {:error, :no_tailnet_name}
    end
  end

  defp config, do: Application.get_env(:symphony_elixir, :host_agent, [])

  defp cli(config) do
    case config[:tailscale_cli] do
      nil -> System.find_executable("tailscale") || existing(@app_cli)
      configured -> existing(configured)
    end
  end

  defp existing(path), do: if(File.exists?(path), do: path)

  defp run(cli, args), do: System.cmd(cli, args, stderr_to_stdout: true)

  defp log({:ok, url}), do: Logger.info("agent_url.published url=#{url} paths=#{Enum.join(@served_paths, ",")}")
  defp log({:skipped, why}), do: Logger.info("agent_url.publish_skipped reason=#{inspect(why)}")

  defp log({:error, reason}) do
    Logger.error(
      "agent_url.publish_failed reason=#{inspect(reason)}: hosts can't reach Symphony at its tailnet address " <>
        "until Tailscale Serve publishes #{Enum.join(@served_paths, ", ")}"
    )
  end
end
