defmodule SymphonyElixir.Infrastructure.Funnel do
  @moduledoc """
  Tailscale Funnel, which Symphony runs when its public address is the tailnet's name of this Mac
  (`SymphonyElixir.Infrastructure.Address`): the Tailscale CLI publishes each public path on one of
  that name's HTTPS ports to the same path on Symphony's loopback port, and Funnel opens the port to
  the internet. The port is 443, unless the address is one Funnel had on another port when Symphony
  adopted it: the address is then the name with its port (`machine.tailnet.ts.net:8443`,
  `address/2`, `split/1`), and each function below takes that port (`https_port`).

  Funnel shares the port with Tailscale Serve (`SymphonyElixir.Infrastructure.AgentUrl`), so the
  paths Serve publishes to the tailnet are public while Funnel is on. `up/3` adds each path Funnel
  lacks with `tailscale funnel --bg --set-path` and reads the configuration back; `down/3` removes
  the paths Serve does not publish and has Serve publish its own again, which turns Funnel off on the
  port; `on?/4` reads whether Funnel is on with every path. Funnel makes public every route on its
  port, so Symphony never turns it on for a port where Serve has a route it didn't add (one that
  isn't a public path to Symphony's port, such as a tailnet-only `/` to another server):
  `free_port/3` picks a port without one, and `up/4` refuses, naming the route. On a port other than 443, Serve publishes
  nothing of its own, so `down/4` only removes the paths. Tailscale must run on this Mac; Funnel
  also only serves ports 443, 8443 and 10000 (`ports/0`), and the tailnet's policy must allow it.

  Each failure is a sentence (`up/4`, `down/4`), never the CLI's output: the CLI is found as
  `AgentUrl` finds it (`:host_agent` `tailscale_cli`, else `tailscale` on the path, else the app's).
  """

  alias SymphonyElixir.Infrastructure.AgentUrl

  @typedoc "Runs a command with its arguments: `{output, exit status}`, as `System.cmd/3`."
  @type runner :: (String.t(), [String.t()] -> {String.t(), non_neg_integer()})

  @app_cli "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
  @https_port 443
  @ports [443, 8443, 10_000]

  @doc "The runner that asks the Tailscale CLI itself."
  @spec cli_runner() :: runner()
  def cli_runner, do: &run/2

  @doc "How the sentences name the machine Symphony runs on: `this Mac` on macOS, else `this machine`."
  @spec this_machine({atom(), atom()}) :: String.t()
  def this_machine(os \\ :os.type()), do: if(os == {:unix, :darwin}, do: "this Mac", else: "this machine")

  @doc "The ports Funnel can serve on."
  @spec ports() :: [pos_integer()]
  def ports, do: @ports

  @doc "The address of a Funnel on `https_port` of the tailnet name `dns`: the name alone on 443, else with its port."
  @spec address(String.t(), pos_integer()) :: String.t()
  def address(dns, @https_port), do: dns
  def address(dns, https_port), do: "#{dns}:#{https_port}"

  @doc "The tailnet name and the HTTPS port of an address (`address/2`)."
  @spec split(String.t()) :: {String.t(), pos_integer()}
  def split(address) do
    case String.split(address, ":") do
      [dns, port] -> {dns, String.to_integer(port)}
      [dns] -> {dns, @https_port}
    end
  end

  @doc "This Mac's name on the tailnet (`machine.tailnet.ts.net`), or why there is none."
  @spec hostname(runner()) :: {:ok, String.t()} | {:error, String.t()}
  def hostname(runner \\ cli_runner()) do
    with {:ok, cli} <- cli(), do: tailnet_name(cli, runner)
  end

  @doc """
  The first of `ports/0` Symphony can turn Funnel on for with `paths` to `port`: one where Funnel is
  on already, or where Serve has no route Symphony didn't add. Refused, naming the routes, when there
  is none.
  """
  @spec free_port(pos_integer(), [String.t()], runner()) :: {:ok, pos_integer()} | {:error, String.t()}
  def free_port(port, paths, runner \\ cli_runner()) do
    with {:ok, cli} <- cli(),
         {:ok, dns} <- tailnet_name(cli, runner),
         {:ok, config} <- config(cli, runner) do
      case Enum.find(@ports, &(allowed?(config, {dns, &1}) or foreign(config, {dns, &1}, port, paths) == [])) do
        nil -> {:error, "No Funnel port is free: " <> Enum.map_join(@ports, "; ", &routes_sentence(config, {dns, &1}, port, paths)) <> "."}
        https_port -> {:ok, https_port}
      end
    end
  end

  @doc """
  Publishes each of `paths` on the tailnet name's `https_port` to the same path on `port`, with
  Funnel on, then reads it back; answers the name. Refused while Funnel is off there and Serve has a
  route there Symphony didn't add, which Funnel would make public.
  """
  @spec up(pos_integer(), [String.t()], runner(), pos_integer()) :: {:ok, String.t()} | {:error, String.t()}
  def up(port, paths, runner \\ cli_runner(), https_port \\ @https_port) do
    with {:ok, cli} <- cli(),
         {:ok, dns} <- tailnet_name(cli, runner),
         {:ok, config} <- config(cli, runner),
         :ok <- no_foreign_route(config, {dns, https_port}, port, paths),
         :ok <- add_missing(cli, {dns, https_port}, port, paths, config, runner),
         {:ok, config} <- config(cli, runner) do
      if funnel_on?(config, {dns, https_port}, port, paths), do: {:ok, dns}, else: {:error, "Tailscale didn't turn Funnel on for every path."}
    end
  end

  @doc "Whether Funnel is on, on the tailnet name's `https_port`, with each of `paths` to `port`."
  @spec on?(pos_integer(), [String.t()], runner(), pos_integer()) :: boolean()
  def on?(port, paths, runner \\ cli_runner(), https_port \\ @https_port) do
    with {:ok, cli} <- cli(),
         {:ok, dns} <- tailnet_name(cli, runner),
         {:ok, config} <- config(cli, runner) do
      funnel_on?(config, {dns, https_port}, port, paths)
    else
      _none -> false
    end
  end

  @doc """
  What Funnel makes public of Symphony, however it was turned on (by Symphony, or by hand), possibly
  over several ports: the `address` is the first of `ports/0` where Funnel is on and a path serves
  one of `webhook_paths` from Symphony's loopback `port` (a path of its own, or one above it, `/`
  among them), as `address/2` writes it; `paths` holds the port each of `public_paths` is published
  on, the address's port for one Funnel publishes nowhere. `:none` when no port serves the webhook
  paths, or Tailscale can't say.
  """
  @spec public_layout(runner(), pos_integer(), [String.t()], [String.t()]) ::
          {:ok, %{address: String.t(), paths: %{String.t() => pos_integer()}}} | :none
  def public_layout(runner, port, public_paths, webhook_paths) do
    with {:ok, cli} <- cli(),
         {:ok, dns} <- tailnet_name(cli, runner),
         {:ok, config} <- config(cli, runner),
         https_port when is_integer(https_port) <- Enum.find(@ports, &serves?(config, {dns, &1}, port, webhook_paths)) do
      paths = Map.new(public_paths, fn path -> {path, Enum.find(@ports, https_port, &serves?(config, {dns, &1}, port, [path]))} end)
      {:ok, %{address: address(dns, https_port), paths: paths}}
    else
      _off -> :none
    end
  end

  defp serves?(config, at, port, paths) do
    allowed?(config, at) and Enum.any?(handlers(config, at), fn {mount, handler} -> Enum.any?(paths, &under?(&1, mount)) and to_symphony?(handler, port) end)
  end

  defp under?(path, mount), do: path == mount or String.starts_with?(path, String.trim_trailing(mount, "/") <> "/")
  defp to_symphony?(%{"Proxy" => target}, port), do: String.starts_with?(target, "http://127.0.0.1:#{port}/") or target == "http://127.0.0.1:#{port}"
  defp to_symphony?(_handler, _port), do: false

  @doc """
  Takes Funnel off `https_port`: removes each of `paths` Serve has and does not publish
  (`AgentUrl.served_paths/0`, on 443 only), and has Serve publish its own paths to `port` again, which
  keeps them on the tailnet only. A wider mount to Symphony that holds one of `paths` (`/`, turned on
  by hand and adopted) is never left public: Serve publishes it again to where it pointed, on the
  tailnet only.
  """
  @spec down(pos_integer(), [String.t()], runner(), pos_integer()) :: :ok | {:error, String.t()}
  def down(port, paths, runner \\ cli_runner(), https_port \\ @https_port) do
    served = if https_port == @https_port, do: AgentUrl.served_paths(), else: []
    on = https_flag(https_port)

    with {:ok, cli} <- cli(),
         {:ok, dns} <- tailnet_name(cli, runner),
         {:ok, config} <- config(cli, runner),
         handlers = handlers(config, {dns, https_port}),
         present = Enum.filter(paths -- served, &Map.has_key?(handlers, &1)),
         :ok <- each(present, &(["serve", "--bg", "--yes"] ++ on ++ ["--set-path", &1, "off"]), cli, runner),
         tailnet_only = fn {mount, to} -> ["serve", "--bg", "--yes"] ++ on ++ ["--set-path", mount, to] end,
         :ok <- each(wider(handlers, port, paths), tailnet_only, cli, runner) do
      each(served, &["serve", "--bg", "--yes", "--set-path", &1, target(port, &1)], cli, runner)
    end
  end

  # The mounts to Symphony that hold one of `paths` without being one: `/` turned on by hand.
  defp wider(handlers, port, paths) do
    for {mount, %{"Proxy" => to} = handler} <- handlers, mount not in paths, Enum.any?(paths, &under?(&1, mount)), to_symphony?(handler, port), do: {mount, to}
  end

  # Routes on the port that are neither one of `paths` nor one Symphony has Serve publish
  # (`AgentUrl.served_paths/0`), to the same path on Symphony's `port`.
  defp foreign(config, at, port, paths) do
    ours = paths ++ AgentUrl.served_paths()
    for {mount, handler} <- Enum.sort(handlers(config, at)), not (mount in ours and handler == %{"Proxy" => target(port, mount)}), do: {mount, handler}
  end

  defp no_foreign_route(config, {_dns, https_port} = at, port, paths) do
    if allowed?(config, at) or foreign(config, at, port, paths) == [],
      do: :ok,
      else: {:error, "Funnel stays off port #{https_port}: " <> routes_sentence(config, at, port, paths) <> ", which Funnel would make public."}
  end

  defp routes_sentence(config, {_dns, https_port} = at, port, paths) do
    routes = Enum.map_join(foreign(config, at, port, paths), ", ", fn {mount, handler} -> "#{mount} (to #{handled_by(handler)})" end)
    "Tailscale Serve publishes #{routes} on #{https_port}"
  end

  defp handled_by(%{"Proxy" => target}), do: target
  defp handled_by(_handler), do: "Serve itself"

  defp add_missing(cli, {_dns, https_port} = at, port, paths, config, runner) do
    handlers = handlers(config, at)
    missing = Enum.reject(paths, &(handlers[&1] == %{"Proxy" => target(port, &1)}))
    # A path Serve has but Funnel doesn't is public once Funnel is on: any one command turns it on.
    commands = if missing == [] and not allowed?(config, at), do: [hd(paths)], else: missing
    each(commands, &(["funnel", "--bg", "--yes"] ++ https_flag(https_port) ++ ["--set-path", &1, target(port, &1)]), cli, runner)
  end

  defp https_flag(@https_port), do: []
  defp https_flag(https_port), do: ["--https=#{https_port}"]

  defp each(paths, args, cli, runner) do
    Enum.reduce_while(paths, :ok, fn path, :ok ->
      case runner.(cli, args.(path)) do
        {_output, 0} -> {:cont, :ok}
        {output, _status} -> {:halt, {:error, failure(output)}}
      end
    end)
  end

  defp funnel_on?(config, at, port, paths) do
    handlers = handlers(config, at)
    allowed?(config, at) and Enum.all?(paths, &(handlers[&1] == %{"Proxy" => target(port, &1)}))
  end

  defp allowed?(config, {dns, https_port}), do: get_in(config, ["AllowFunnel", "#{dns}:#{https_port}"]) == true
  defp handlers(config, {dns, https_port}), do: get_in(config, ["Web", "#{dns}:#{https_port}", "Handlers"]) || %{}
  defp target(port, path), do: "http://127.0.0.1:#{port}#{path}"

  defp config(cli, runner) do
    with {output, 0} <- runner.(cli, ["serve", "status", "--json"]),
         {:ok, config} when is_map(config) <- Jason.decode(output) do
      {:ok, config}
    else
      {output, status} when is_integer(status) -> {:error, failure(output)}
      _not_json -> {:error, "Tailscale's Funnel configuration couldn't be read."}
    end
  end

  defp tailnet_name(cli, runner) do
    with {output, 0} <- runner.(cli, ["status", "--json"]),
         {:ok, %{"Self" => %{"DNSName" => dns}}} when is_binary(dns) and dns != "" <- Jason.decode(output) do
      {:ok, String.trim_trailing(dns, ".")}
    else
      _none -> {:error, "Tailscale isn't running on #{this_machine()}."}
    end
  end

  # The CLI's words for the failures a person can fix, else a sentence that says which command failed.
  defp failure(output) do
    cond do
      output =~ ~r/funnel/i and output =~ ~r/not (enabled|available|allowed)|nodeAttr|policy|admin console/i ->
        "Funnel isn't allowed for #{this_machine()}: allow it in the tailnet's policy, in Tailscale's admin console."

      output =~ ~r/not running|stopped|NeedsLogin|logged out/i ->
        "Tailscale isn't running on #{this_machine()}."

      true ->
        "Tailscale refused to change Funnel."
    end
  end

  defp cli do
    path =
      case Application.get_env(:symphony_elixir, :host_agent, [])[:tailscale_cli] do
        nil -> System.find_executable("tailscale") || existing(@app_cli)
        configured -> existing(configured)
      end

    if path, do: {:ok, path}, else: {:error, "Tailscale isn't installed on #{this_machine()}."}
  end

  defp existing(path), do: if(File.exists?(path), do: path)

  defp run(cli, args), do: System.cmd(cli, args, stderr_to_stdout: true)
end
