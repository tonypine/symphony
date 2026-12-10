defmodule SymphonyElixirWeb.OnboardingControllerTest do
  # The page a machine opens to join (SymphonyElixirWeb.OnboardingController) and the installer it
  # downloads: steps and a link, no secret, and the Mac app's design system only.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, response: 2]
  import Plug.Conn, only: [get_resp_header: 2]

  alias SymphonyElixir.Infrastructure.{HostsListener, HostsTls}
  alias SymphonyElixirWeb.OnboardingController

  @endpoint SymphonyElixirWeb.Endpoint
  @tokens Path.expand("../../../docs/design/catalog/tokens.css", __DIR__)

  setup do
    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})

    previous = Application.get_env(:symphony_elixir, :host_agent)
    on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
    :ok
  end

  test "GET /join serves the steps and the installer link, and holds no token or code" do
    conn = build_conn() |> get("/join")
    page = response(conn, 200)
    assert ["text/html" <> _rest] = get_resp_header(conn, "content-type")

    assert page =~ "Add this machine to Symphony"
    assert page =~ ~s(href="/join/windows/installer.exe")
    assert page =~ "Type the code from Symphony"
    refute String.replace(page, File.read!(@tokens), "") =~ ~r/sec_|agc_|token|code:/i
  end

  test "the page carries the catalog's tokens.css as it is, and no colour or size of its own" do
    page = build_conn() |> get("/join") |> response(200)
    assert String.contains?(page, File.read!(@tokens))

    style = OnboardingController.style()
    assert style =~ "var(--"
    refute style =~ ~r/#[0-9a-fA-F]{3,8}\b/, "a hex colour"
    refute style =~ ~r/\b(rgb|rgba|hsl|hsla|oklch|color-mix)\(/, "a colour function"
    refute style =~ ~r/\b\d+(\.\d+)?(px|rem|em|pt|%|vh|vw|ms|s)\b/, "a size or time"
  end

  @tag :tmp_dir
  test "the installer is served with Symphony's address after it; refused when not built", %{tmp_dir: tmp_dir} do
    Application.put_env(:symphony_elixir, :host_agent, url: "https://symphony.test/agent", binary_dir: tmp_dir)
    assert build_conn() |> get("/join/windows/installer.exe") |> response(404) =~ "not built"

    File.write!(Path.join(tmp_dir, "symphony-agent-installer-windows-amd64.exe"), "MZ-marker")
    conn = build_conn() |> get("/join/windows/installer.exe")
    url = "https://symphony.test/agent"
    assert response(conn, 200) == "MZ-marker" <> url <> <<byte_size(url)::32-big>> <> "SYMPHONY-ADDRESS"
    assert ["application/octet-stream"] = get_resp_header(conn, "content-type")
    assert [~s(attachment; filename="symphony-agent-installer.exe")] = get_resp_header(conn, "content-disposition")

    Application.put_env(:symphony_elixir, :host_agent, url: nil, tailscale_cli: "/nonexistent/tailscale", binary_dir: tmp_dir)
    assert build_conn() |> get("/join/windows/installer.exe") |> response(503) =~ "SYMPHONY_AGENT_URL"
  end

  @tag :tmp_dir
  test "under Symphony's own certificate authority, the installer carries it before the address and the page offers it", %{tmp_dir: tmp_dir} do
    # No own authority (a public name): no CA block, no certificate group, no ca.pem.
    Application.put_env(:symphony_elixir, :host_agent, url: "https://symphony.test/agent", binary_dir: tmp_dir)
    refute build_conn() |> get("/join") |> response(200) =~ "Symphony's certificate"
    assert build_conn() |> get("/join/ca.pem") |> response(404) =~ "public certificate"

    start_supervised!({HostsListener, port: 0, ip: {127, 0, 0, 1}})
    url = "https://localhost:#{HostsListener.port()}/agent"
    ca_pem = HostsTls.ca_pem()
    Application.put_env(:symphony_elixir, :host_agent, url: url, binary_dir: tmp_dir)
    File.write!(Path.join(tmp_dir, "symphony-agent-installer-windows-amd64.exe"), "MZ")

    assert build_conn() |> get("/join/windows/installer.exe") |> response(200) ==
             "MZ" <> ca_pem <> <<byte_size(ca_pem)::32-big>> <> "SYMPHONY-CA" <> url <> <<byte_size(url)::32-big>> <> "SYMPHONY-ADDRESS"

    page = build_conn() |> get("/join") |> response(200)
    assert page =~ "Symphony's certificate"
    assert page =~ "SHA-256 " <> HostsTls.fingerprint(ca_pem)
    assert page =~ ~s(href="/join/ca.pem")

    conn = build_conn() |> get("/join/ca.pem")
    assert response(conn, 200) == ca_pem
    assert ["application/x-pem-file"] = get_resp_header(conn, "content-type")
  end
end
