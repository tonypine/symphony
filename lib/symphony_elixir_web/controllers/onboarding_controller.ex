defmodule SymphonyElixirWeb.OnboardingController do
  @moduledoc """
  The page a machine opens to join Symphony, and the installer it downloads from there.

      GET /join                           -> the page: its steps and the installer's link
      GET /join/windows/installer.exe     -> the Windows installer, with Symphony's address after it
      GET /join/ca.pem                    -> Symphony's own certificate authority, when hosts reach it under it

  The page holds no token and no code: the person types the pairing code Settings › Infrastructure's
  Add a machine… shows into the installer's own window, which sends it through the agent's setup
  page once the agent is installed. The installer is unsigned (Windows' SmartScreen asks: More info ›
  Run anyway), asks for administrator rights through UAC, and carries the agent channel's address
  (`SymphonyElixir.Infrastructure.AgentUrl`), which is no secret.

  When hosts reach Symphony at its own HTTPS listener (`SymphonyElixir.Infrastructure.HostsListener`),
  the browser opens this page under a certificate it does not trust, and warns. The installer then
  carries Symphony's certificate authority beside the address (`AgentBinary.installer_with_address/3`),
  so the installer and the agent trust Symphony with no change to the machine's own trust; the page
  shows the authority's SHA-256 and offers it (`/join/ca.pem`) for a person who wants to compare it
  with the certificate the browser was shown, or to trust it in the browser.

  The page follows the Mac app's design system: `docs/design/catalog/tokens.css`, embedded as it is,
  gives every colour, type, radius and space, and the page's own rules copy the catalog's Settings
  group and row, Button and status dot with those tokens only. Light and dark follow the system.
  """

  use Phoenix.Controller, formats: [:html]

  alias Plug.Conn
  alias SymphonyElixir.Infrastructure.{AgentBinary, AgentUrl, HostsListener, HostsTls}

  @tokens_path Path.expand("../../../docs/design/catalog/tokens.css", __DIR__)
  @external_resource @tokens_path
  @tokens File.read!(@tokens_path)

  # The catalog's Settings group and row, Button and status dot, in its tokens only.
  @style """
  body { margin: 0; background: var(--surface-window); background-image: var(--backdrop-glow); color: var(--text-primary); font: var(--type-body); }
  main { max-width: var(--measure); margin: 0 auto; padding: var(--space-10) var(--space-6); display: grid; gap: var(--space-6); }
  h1 { margin: 0; font: var(--type-title); letter-spacing: var(--tracking-display); }
  .group { display: grid; gap: var(--space-2); }
  .group > h2 { margin: 0 var(--space-4); font: var(--type-caption); font-variant: all-small-caps; letter-spacing: var(--tracking-label); color: var(--text-secondary); }
  .card { background: var(--surface-content); border-radius: var(--radius-card); box-shadow: var(--elevation-1); overflow: hidden; }
  .row { display: flex; align-items: center; gap: var(--space-3); min-height: var(--control-lg); padding: var(--space-2) var(--space-4); }
  .row + .row { border-top: thin solid var(--stroke-separator); }
  .row .label { flex: 1 1 auto; font: var(--type-row-title); }
  .row .step { font: var(--type-row-title); color: var(--text-tertiary); font-variant-numeric: tabular-nums; }
  .dot { display: inline-block; width: var(--space-2); height: var(--space-2); border-radius: var(--radius-capsule); background: var(--status-working); }
  .btn { display: inline-flex; align-items: center; height: var(--control-md); padding: 0 var(--space-3); border-radius: var(--radius-control-md); font: var(--type-row-title); text-decoration: none; white-space: nowrap; }
  .btn-primary { color: var(--text-on-accent); background: var(--accent-fill); box-shadow: var(--accent-glow); }
  .btn-primary:hover { background: var(--accent-fill-hover); }
  .fingerprint { font: var(--type-mono); color: var(--text-secondary); overflow-wrap: anywhere; }
  .btn:focus-visible { outline: var(--focus-ring-width) solid var(--focus-ring-color); outline-offset: var(--focus-ring-offset); }
  """

  @page """
  <!doctype html>
  <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Add this machine to Symphony</title>
  <style>
  #{@tokens}
  #{@style}</style></head>
  <body><main>
  <h1>Add this machine to Symphony</h1>
  <section class="group"><h2>Windows</h2><div class="card">
  <div class="row"><span class="step">1</span><span class="label">Download the installer</span><a class="btn btn-primary" href="/join/windows/installer.exe" download>Download</a></div>
  <div class="row"><span class="step">2</span><span class="label">Open it: More info › Run anyway, then Yes</span></div>
  <div class="row"><span class="step">3</span><span class="label">Type the code from Symphony's Add a machine…</span><span class="dot"></span></div>
  </div></section>
  <!--certificate-->
  </main></body></html>
  """

  @doc "The page's own style rules, beside the tokens: what the test scans for literals."
  @spec style() :: String.t()
  def style, do: @style

  @spec show(Conn.t(), map()) :: Conn.t()
  def show(conn, _params) do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(200, String.replace(@page, "<!--certificate-->", certificate_group(ca_pem())))
  end

  # Symphony's certificate authority, when hosts reach it under it: its SHA-256 and its download.
  defp certificate_group(nil), do: ""

  defp certificate_group(ca_pem) do
    ~s(<section class="group"><h2>Symphony's certificate</h2><div class="card">) <>
      ~s(<div class="row"><span class="label fingerprint">SHA-256 #{HostsTls.fingerprint(ca_pem)}</span>) <>
      ~s(<a class="btn btn-primary" href="/join/ca.pem" download>Download</a></div></div></section>)
  end

  @spec windows_installer(Conn.t(), map()) :: Conn.t()
  def windows_installer(conn, _params) do
    with {:ok, path} <- AgentBinary.installer_path(),
         agent_url when is_binary(agent_url) <- AgentUrl.resolve() do
      conn
      |> put_resp_content_type("application/octet-stream", nil)
      |> put_resp_header("content-disposition", ~s(attachment; filename="symphony-agent-installer.exe"))
      |> send_resp(200, AgentBinary.installer_with_address(path, agent_url, HostsListener.ca_pem_for(agent_url)))
    else
      {:error, :not_built} -> refuse(conn, 404, "The installer is not built on this Symphony.")
      nil -> refuse(conn, 503, "Symphony has no address a machine can reach it at: start Tailscale on this Mac, or set SYMPHONY_AGENT_URL.")
    end
  end

  @spec certificate_authority(Conn.t(), map()) :: Conn.t()
  def certificate_authority(conn, _params) do
    case ca_pem() do
      nil ->
        refuse(conn, 404, "Hosts reach this Symphony under a public certificate: there is no certificate authority of its own to trust.")

      ca_pem ->
        conn
        |> put_resp_content_type("application/x-pem-file", nil)
        |> put_resp_header("content-disposition", ~s(attachment; filename="symphony-ca.pem"))
        |> send_resp(200, ca_pem)
    end
  end

  defp ca_pem, do: HostsListener.ca_pem_for(AgentUrl.resolve())

  defp refuse(conn, status, message) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, message)
  end
end
