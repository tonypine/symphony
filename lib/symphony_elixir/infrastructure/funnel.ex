defmodule SymphonyElixir.Infrastructure.Funnel do
  @moduledoc """
  Tailscale Funnel, which Symphony runs when its public address is the tailnet's name of this Mac
  (`SymphonyElixir.Infrastructure.Address`): the Tailscale CLI publishes each public path on that
  name's HTTPS port (443) to the same path on Symphony's loopback port, and Funnel opens the port to
  the internet.

  Funnel shares the port with Tailscale Serve (`SymphonyElixir.Infrastructure.AgentUrl`), so the
  paths Serve publishes to the tailnet are public while Funnel is on. `up/3` adds each path Funnel
  lacks with `tailscale funnel --bg --set-path` and reads the configuration back; `down/3` removes
  the paths Serve does not publish and has Serve publish its own again, which turns Funnel off on the
  port; `on?/3` reads whether Funnel is on with every path. Tailscale must run on this Mac; Funnel
  also only serves ports 443, 8443 and 10000 (`ports/0`), and the tailnet's policy must allow it.

  Each failure is a sentence (`up/3`, `down/3`), never the CLI's output: the CLI is found as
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

  @doc "The ports Funnel can serve on."
  @spec ports() :: [pos_integer()]
  def ports, do: @ports

  @doc "This Mac's name on the tailnet (`machine.tailnet.ts.net`), or why there is none."
  @spec hostname(runner()) :: {:ok, String.t()} | {:error, String.t()}
  def hostname(runner \\ cli_runner()) do
    with {:ok, cli} <- cli(), do: tailnet_name(cli, runner)
  end

  @doc """
  Publishes each of `paths` on the tailnet name's port 443 to the same path on `port`, with Funnel
  on, then reads it back; answers the name.
  """
  @spec up(pos_integer(), [String.t()], runner()) :: {:ok, String.t()} | {:error, String.t()}
  def up(port, paths, runner \\ cli_runner()) do
    with {:ok, cli} <- cli(),
         {:ok, dns} <- tailnet_name(cli, runner),
         {:ok, config} <- config(cli, runner),
         :ok <- add_missing(cli, port, paths, dns, config, runner),
         {:ok, config} <- config(cli, runner) do
      if funnel_on?(config, dns, port, paths), do: {:ok, dns}, else: {:error, "Tailscale didn't turn Funnel on for every path."}
    end
  end

  @doc "Whether Funnel is on, on the tailnet name's port 443, with each of `paths` to `port`."
  @spec on?(pos_integer(), [String.t()], runner()) :: boolean()
  def on?(port, paths, runner \\ cli_runner()) do
    with {:ok, cli} <- cli(),
         {:ok, dns} <- tailnet_name(cli, runner),
         {:ok, config} <- config(cli, runner) do
      funnel_on?(config, dns, port, paths)
    else
      _none -> false
    end
  end

  @doc """
  The tailnet name Funnel makes public on port 443, however it was turned on (by Symphony, or by
  hand); `:none` when Funnel is off there or Tailscale can't say.
  """
  @spec public_name(runner()) :: {:ok, String.t()} | :none
  def public_name(runner) do
    with {:ok, cli} <- cli(),
         {:ok, dns} <- tailnet_name(cli, runner),
         {:ok, config} <- config(cli, runner),
         true <- allowed?(config, dns) do
      {:ok, dns}
    else
      _off -> :none
    end
  end

  @doc """
  Takes Funnel off: removes each of `paths` Serve does not publish (`AgentUrl.served_paths/0`) and
  has Serve publish its own paths to `port` again, which keeps them on the tailnet only.
  """
  @spec down(pos_integer(), [String.t()], runner()) :: :ok | {:error, String.t()}
  def down(port, paths, runner \\ cli_runner()) do
    served = AgentUrl.served_paths()

    with {:ok, cli} <- cli(),
         :ok <- each(paths -- served, &["serve", "--bg", "--yes", "--set-path", &1, "off"], cli, runner) do
      each(served, &["serve", "--bg", "--yes", "--set-path", &1, target(port, &1)], cli, runner)
    end
  end

  defp add_missing(cli, port, paths, dns, config, runner) do
    handlers = handlers(config, dns)
    missing = Enum.reject(paths, &(handlers[&1] == %{"Proxy" => target(port, &1)}))
    # A path Serve has but Funnel doesn't is public once Funnel is on: any one command turns it on.
    commands = if missing == [] and not allowed?(config, dns), do: [hd(paths)], else: missing
    each(commands, &["funnel", "--bg", "--yes", "--set-path", &1, target(port, &1)], cli, runner)
  end

  defp each(paths, args, cli, runner) do
    Enum.reduce_while(paths, :ok, fn path, :ok ->
      case runner.(cli, args.(path)) do
        {_output, 0} -> {:cont, :ok}
        {output, _status} -> {:halt, {:error, failure(output)}}
      end
    end)
  end

  defp funnel_on?(config, dns, port, paths) do
    handlers = handlers(config, dns)
    allowed?(config, dns) and Enum.all?(paths, &(handlers[&1] == %{"Proxy" => target(port, &1)}))
  end

  defp allowed?(config, dns), do: get_in(config, ["AllowFunnel", "#{dns}:#{@https_port}"]) == true
  defp handlers(config, dns), do: get_in(config, ["Web", "#{dns}:#{@https_port}", "Handlers"]) || %{}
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
      _none -> {:error, "Tailscale isn't running on this Mac."}
    end
  end

  # The CLI's words for the failures a person can fix, else a sentence that says which command failed.
  defp failure(output) do
    cond do
      output =~ ~r/funnel/i and output =~ ~r/not (enabled|available|allowed)|nodeAttr|policy|admin console/i ->
        "Funnel isn't allowed for this Mac: allow it in the tailnet's policy, in Tailscale's admin console."

      output =~ ~r/not running|stopped|NeedsLogin|logged out/i ->
        "Tailscale isn't running on this Mac."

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

    if path, do: {:ok, path}, else: {:error, "Tailscale isn't installed on this Mac."}
  end

  defp existing(path), do: if(File.exists?(path), do: path)

  defp run(cli, args), do: System.cmd(cli, args, stderr_to_stdout: true)
end
