defmodule SymphonyElixirWeb.OnboardingControllerTest do
  # The page a machine opens to join (SymphonyElixirWeb.OnboardingController) and the installer it
  # downloads: steps and a link, no secret, and the Mac app's design system only.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, response: 2]
  import Plug.Conn, only: [get_resp_header: 2]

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
    assert build_conn() |> get("/join/windows/installer.exe") |> response(503) =~ "start Tailscale"
  end
end
