defmodule SymphonyElixir.Infrastructure.AgentUrl do
  @moduledoc """
  The address a host's agent reaches Symphony's agent channel at (`/agent`), the one cloud-init
  carries (`SymphonyElixir.Infrastructure.enrolment_user_data/2`).

  Symphony runs on the person's Mac, so a host reaches it over the tailnet: Tailscale Serve
  publishes the `/agent` path to the tailnet only, never to the internet. The address is Serve's:
  `https://<this machine's tailnet name>/agent`, read from `tailscale status --json`. A caller that knows better passes the address itself
  (`SymphonyElixir.Infrastructure.mint_enrolment_token/2`'s `agent_url`); tests set it under
  `:host_agent` `url` in the app's environment, or the Tailscale CLI it asks under `tailscale_cli`.
  """

  @typedoc "Runs a command with its arguments: `{output, exit status}`, as `System.cmd/3`."
  @type runner :: (String.t(), [String.t()] -> {String.t(), non_neg_integer()})

  @app_cli "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

  @doc "The agent channel's address, or nil when no address is configured and Tailscale names none."
  @spec resolve(runner()) :: String.t() | nil
  def resolve(runner \\ &run/2) do
    config = Application.get_env(:symphony_elixir, :host_agent, [])

    case config[:url] do
      url when is_binary(url) and url != "" -> url
      _none -> tailscale_url(config[:tailscale_cli], runner)
    end
  end

  defp tailscale_url(configured, runner) do
    found = if configured, do: existing(configured), else: System.find_executable("tailscale") || existing(@app_cli)

    with cli when is_binary(cli) <- found,
         {output, 0} <- runner.(cli, ["status", "--json"]),
         {:ok, %{"Self" => %{"DNSName" => dns}}} when is_binary(dns) and dns != "" <- Jason.decode(output) do
      "https://" <> String.trim_trailing(dns, ".") <> "/agent"
    else
      _none -> nil
    end
  end

  defp existing(path), do: if(File.exists?(path), do: path)

  defp run(cli, args), do: System.cmd(cli, args, stderr_to_stdout: true)
end
