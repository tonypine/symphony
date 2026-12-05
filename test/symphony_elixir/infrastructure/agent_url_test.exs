defmodule SymphonyElixir.Infrastructure.AgentUrlTest do
  # Changes the app's `:host_agent` environment: not async.
  use ExUnit.Case, async: false

  alias SymphonyElixir.Infrastructure.AgentUrl

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    previous = Application.get_env(:symphony_elixir, :host_agent)
    on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
    cli = Path.join(tmp_dir, "tailscale")
    File.write!(cli, "")
    %{cli: cli}
  end

  defp status(dns), do: {Jason.encode!(%{"Self" => %{"DNSName" => dns}}), 0}

  test "a configured address wins, and Tailscale is never asked" do
    Application.put_env(:symphony_elixir, :host_agent, url: "https://mac.example/agent")
    assert AgentUrl.resolve(fn _cli, _args -> flunk("asked Tailscale") end) == "https://mac.example/agent"
  end

  test "else the tailnet name of this machine, without its trailing dot", %{cli: cli} do
    Application.put_env(:symphony_elixir, :host_agent, url: "", tailscale_cli: cli)
    test = self()

    runner = fn given, args ->
      send(test, {:ran, given, args})
      status("mac.tail1234.ts.net.")
    end

    assert AgentUrl.resolve(runner) == "https://mac.tail1234.ts.net/agent"
    assert_received {:ran, ^cli, ["status", "--json"]}
  end

  test "nil when the CLI is missing, fails, answers no name or answers no JSON", %{cli: cli} do
    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: "/nonexistent/tailscale")
    assert AgentUrl.resolve(fn _cli, _args -> flunk("ran a missing CLI") end) == nil

    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)
    assert AgentUrl.resolve(fn _cli, _args -> {"stopped", 1} end) == nil
    assert AgentUrl.resolve(fn _cli, _args -> status("") end) == nil
    assert AgentUrl.resolve(fn _cli, _args -> {"not json", 0} end) == nil
  end

  test "the default runner is System.cmd", %{tmp_dir: tmp_dir} do
    cli = Path.join(tmp_dir, "fake-tailscale")
    File.write!(cli, "#!/bin/sh\necho '{\"Self\":{\"DNSName\":\"box.ts.net.\"}}'\n")
    File.chmod!(cli, 0o755)
    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)

    assert AgentUrl.resolve() == "https://box.ts.net/agent"
  end

  test "with nothing configured it looks for the CLI on the path, then the app's" do
    Application.put_env(:symphony_elixir, :host_agent, [])
    resolved = AgentUrl.resolve(fn _cli, _args -> status("mac.ts.net.") end)
    assert resolved in [nil, "https://mac.ts.net/agent"]
  end
end
