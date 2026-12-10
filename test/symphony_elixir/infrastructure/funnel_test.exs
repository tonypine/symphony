defmodule SymphonyElixir.Infrastructure.FunnelTest do
  # The Tailscale CLI's path is in the app's environment.
  use ExUnit.Case, async: false

  alias SymphonyElixir.FakeTailscale
  alias SymphonyElixir.Infrastructure.Funnel

  @dns "mac.tail1234.ts.net"
  # How the sentences name the machine the tests run on.
  @machine SymphonyElixir.Infrastructure.Funnel.this_machine()
  @paths ["/api/v1/github/webhook", "/agent"]

  setup do
    previous = Application.get_env(:symphony_elixir, :host_agent)
    cli = Path.join(System.tmp_dir!(), "fake-tailscale-#{System.unique_integer([:positive])}")
    File.write!(cli, "")
    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)

    on_exit(fn ->
      File.rm(cli)
      SymphonyElixir.TestSupport.restore_app_env(:host_agent, previous)
    end)

    fake = FakeTailscale.start(@dns)
    %{fake: fake, runner: FakeTailscale.runner(fake)}
  end

  test "up publishes each path on port 443 with Funnel on, and reads it back", %{fake: fake, runner: runner} do
    assert Funnel.hostname(runner) == {:ok, @dns}
    refute Funnel.on?(4000, @paths, runner)

    assert Funnel.up(4000, @paths, runner) == {:ok, @dns}
    assert FakeTailscale.funnel?(fake)
    assert FakeTailscale.handlers(fake) == %{"/api/v1/github/webhook" => "http://127.0.0.1:4000/api/v1/github/webhook", "/agent" => "http://127.0.0.1:4000/agent"}
    assert_received {:tailscale, ["funnel", "--bg", "--yes", "--set-path", "/api/v1/github/webhook", "http://127.0.0.1:4000/api/v1/github/webhook"]}
    assert Funnel.on?(4000, @paths, runner)
    # Another port is another target.
    refute Funnel.on?(4001, @paths, runner)
  end

  test "up again changes nothing; paths Serve already has only need Funnel turned on", %{fake: fake, runner: runner} do
    {:ok, @dns} = Funnel.up(4000, @paths, runner)
    flush()
    assert Funnel.up(4000, @paths, runner) == {:ok, @dns}
    refute_received {:tailscale, ["funnel" | _rest]}

    # Serve publishes them to the tailnet only: one funnel command opens the port.
    :ok = Funnel.down(4000, ["/api/v1/github/webhook"], runner)
    runner.("cli", ["serve", "--bg", "--yes", "--set-path", "/api/v1/github/webhook", "http://127.0.0.1:4000/api/v1/github/webhook"])
    refute FakeTailscale.funnel?(fake)
    flush()
    assert Funnel.up(4000, @paths, runner) == {:ok, @dns}
    assert_received {:tailscale, ["funnel", "--bg", "--yes", "--set-path", "/api/v1/github/webhook", _target]}
    assert FakeTailscale.funnel?(fake)
  end

  test "down removes the paths Serve doesn't publish and has Serve publish its own, which turns Funnel off", %{fake: fake, runner: runner} do
    {:ok, @dns} = Funnel.up(4000, @paths, runner)
    assert Funnel.down(4000, @paths, runner) == :ok
    refute FakeTailscale.funnel?(fake)
    handlers = FakeTailscale.handlers(fake)
    refute Map.has_key?(handlers, "/api/v1/github/webhook")
    assert handlers["/agent"] == "http://127.0.0.1:4000/agent"
    assert handlers["/run-api"] == "http://127.0.0.1:4000/run-api"
  end

  test "down never leaves a wider mount to Symphony public: a Funnel of / turned on by hand goes back to the tailnet only", %{fake: fake, runner: runner} do
    runner.("cli", ["funnel", "--bg", "--yes", "--set-path", "/", "http://127.0.0.1:4000"])
    # Another server's mount on the port is left as it is.
    runner.("cli", ["funnel", "--bg", "--yes", "--set-path", "/docs", "http://127.0.0.1:8090"])
    assert FakeTailscale.funnel?(fake)

    assert Funnel.down(4000, @paths, runner) == :ok
    refute FakeTailscale.funnel?(fake)
    handlers = FakeTailscale.handlers(fake)
    assert handlers["/"] == "http://127.0.0.1:4000"
    assert handlers["/docs"] == "http://127.0.0.1:8090"
    # No path that wasn't there was asked to go.
    refute_received {:tailscale, ["serve", "--bg", "--yes", "--set-path", "/api/v1/github/webhook", "off"]}
  end

  test "on another port: --https says which, and down only removes Symphony's paths there", %{fake: fake, runner: runner} do
    assert Funnel.up(4000, @paths, runner, 8443) == {:ok, @dns}
    assert_received {:tailscale, ["funnel", "--bg", "--yes", "--https=8443", "--set-path", "/api/v1/github/webhook", _target]}
    assert FakeTailscale.funnel?(fake, 8443)
    refute FakeTailscale.funnel?(fake)
    assert Funnel.on?(4000, @paths, runner, 8443)
    refute Funnel.on?(4000, @paths, runner)

    assert Funnel.down(4000, @paths, runner, 8443) == :ok
    assert_received {:tailscale, ["serve", "--bg", "--yes", "--https=8443", "--set-path", "/agent", "off"]}
    assert FakeTailscale.handlers(fake, 8443) == %{}
    # Serve's own paths aren't put back there: they live on 443.
    assert FakeTailscale.handlers(fake) == %{}
  end

  test "Funnel never goes on for a port where Serve has a route Symphony didn't add", %{fake: fake, runner: runner} do
    # A tailnet-only server on 443, as Tony has.
    {_output, 0} = runner.("cli", ["serve", "--bg", "--yes", "--set-path", "/", "http://127.0.0.1:8090"])

    assert Funnel.up(4000, @paths, runner) ==
             {:error, "Funnel stays off port 443: Tailscale Serve publishes / (to http://127.0.0.1:8090) on 443, which Funnel would make public."}

    refute FakeTailscale.funnel?(fake)
    refute_received {:tailscale, ["funnel" | _rest]}

    # Another port is free; Symphony's own Serve paths to its port don't count against one.
    assert Funnel.free_port(4000, @paths, runner) == {:ok, 8443}
    {_output, 0} = runner.("cli", ["serve", "--bg", "--yes", "--https=8443", "--set-path", "/agent", "http://127.0.0.1:4000/agent"])
    assert Funnel.free_port(4000, @paths, runner) == {:ok, 8443}

    # A port where Funnel is on already is Symphony's to use.
    {_output, 0} = runner.("cli", ["serve", "--bg", "--yes", "--https=8443", "--set-path", "/x", "text:hi"])
    {_output, 0} = runner.("cli", ["serve", "--bg", "--yes", "--https=10000", "--set-path", "/y", "http://127.0.0.1:9000"])

    assert Funnel.free_port(4000, @paths, runner) ==
             {:error,
              "No Funnel port is free: Tailscale Serve publishes / (to http://127.0.0.1:8090) on 443; " <>
                "Tailscale Serve publishes /x (to Serve itself) on 8443; Tailscale Serve publishes /y (to http://127.0.0.1:9000) on 10000."}

    {_output, 0} = runner.("cli", ["funnel", "--bg", "--yes", "--https=10000", "--set-path", "/agent", "http://127.0.0.1:4000/agent"])
    assert Funnel.free_port(4000, @paths, runner) == {:ok, 10_000}

    FakeTailscale.running(fake, false)
    assert Funnel.free_port(4000, @paths, runner) == {:error, "Tailscale isn't running on #{@machine}."}
  end

  test "an address is the tailnet name, with its port when it isn't 443" do
    assert Funnel.address(@dns, 443) == @dns
    assert Funnel.address(@dns, 8443) == @dns <> ":8443"
    assert Funnel.split(@dns) == {@dns, 443}
    assert Funnel.split(@dns <> ":10000") == {@dns, 10_000}
    assert Funnel.this_machine({:unix, :darwin}) == "this Mac"
    assert Funnel.this_machine({:unix, :linux}) == "this machine"
  end

  test "the layout of a Funnel turned on by hand: the webhook port is the address, each other path where it is", %{runner: runner} do
    public = ["/api/v1/github/webhook", "/api/v1/linear/webhook", "/api/v1/health", "/agent", "/join"]
    webhooks = Enum.take(public, 2)
    assert Funnel.public_layout(runner, 4000, public, webhooks) == :none

    # Tony's: the webhooks on 8443, the hosts' paths on 10000, 443 for the tailnet only (to another server).
    for path <- webhooks, do: runner.("cli", ["funnel", "--bg", "--yes", "--https=8443", "--set-path", path, "http://127.0.0.1:4000" <> path])
    runner.("cli", ["funnel", "--bg", "--yes", "--https=10000", "--set-path", "/agent", "http://127.0.0.1:4000/agent"])
    runner.("cli", ["serve", "--bg", "--yes", "--set-path", "/", "http://127.0.0.1:8090"])

    assert Funnel.public_layout(runner, 4000, public, webhooks) ==
             {:ok,
              %{
                address: @dns <> ":8443",
                paths: %{
                  "/api/v1/github/webhook" => 8443,
                  "/api/v1/linear/webhook" => 8443,
                  "/api/v1/health" => 8443,
                  "/agent" => 10_000,
                  "/join" => 8443
                }
              }}

    # Another port of Symphony's isn't Symphony's: nothing is adopted.
    assert Funnel.public_layout(runner, 4001, public, webhooks) == :none
  end

  test "a Funnel on 443 that serves everything from Symphony's root is the address on 443", %{runner: runner} do
    runner.("cli", ["funnel", "--bg", "--yes", "--set-path", "/", "http://127.0.0.1:4000"])
    assert {:ok, %{address: @dns, paths: %{"/agent" => 443}}} = Funnel.public_layout(runner, 4000, ["/agent", "/api/v1/github/webhook"], ["/api/v1/github/webhook"])
    runner.("cli", ["serve", "--bg", "--yes", "--set-path", "/", "off"])
    runner.("cli", ["funnel", "--bg", "--yes", "--set-path", "/agent", "text:hello"])
    assert Funnel.public_layout(runner, 4000, ["/agent"], ["/agent"]) == :none
  end

  test "each failure is a sentence", %{fake: fake, runner: runner} do
    FakeTailscale.fail(fake, ["funnel"], "Funnel not available; \"funnel\" node attribute not set. See https://tailscale.com/s/no-funnel.")
    assert Funnel.up(4000, @paths, runner) == {:error, "Funnel isn't allowed for #{@machine}: allow it in the tailnet's policy, in Tailscale's admin console."}

    FakeTailscale.fail(fake, ["funnel"], "something else")
    assert Funnel.up(4000, @paths, runner) == {:error, "Tailscale refused to change Funnel."}
    FakeTailscale.fail(fake, ["serve", "--bg"], "NeedsLogin")
    assert Funnel.down(4000, @paths, runner) == {:error, "Tailscale isn't running on #{@machine}."}

    FakeTailscale.fail(fake, ["serve", "status"], "boom")
    assert Funnel.up(4000, @paths, runner) == {:error, "Tailscale refused to change Funnel."}
    refute Funnel.on?(4000, @paths, runner)

    FakeTailscale.running(fake, false)
    assert Funnel.hostname(runner) == {:error, "Tailscale isn't running on #{@machine}."}
    refute Funnel.on?(4000, @paths, runner)
  end

  test "a configuration that can't be read, or that doesn't take" do
    unreadable = fn _cli, args -> if args == ["status", "--json"], do: {~s({"Self":{"DNSName":"#{@dns}."}}), 0}, else: {"not json", 0} end
    assert Funnel.up(4000, @paths, unreadable) == {:error, "Tailscale's Funnel configuration couldn't be read."}

    # The CLI says yes but Funnel stays off.
    deaf = fn _cli, args ->
      case args do
        ["status", "--json"] -> {~s({"Self":{"DNSName":"#{@dns}."}}), 0}
        ["serve", "status", "--json"] -> {"{}", 0}
        _change -> {"", 0}
      end
    end

    assert Funnel.up(4000, @paths, deaf) == {:error, "Tailscale didn't turn Funnel on for every path."}
  end

  test "by default it asks the Tailscale CLI itself", %{fake: _fake} do
    dir = Path.join(System.tmp_dir!(), "funnel-cli-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    cli = Path.join(dir, "tailscale")
    File.write!(cli, ~s(#!/bin/sh\nif [ "$1" = status ]; then echo '{"Self":{"DNSName":"#{@dns}."}}'; exit 0; fi\necho "NeedsLogin"; exit 1\n))
    File.chmod!(cli, 0o755)
    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)

    assert Funnel.hostname() == {:ok, @dns}
    refute Funnel.on?(4000, @paths)
    assert Funnel.up(4000, @paths) == {:error, "Tailscale isn't running on #{@machine}."}
    assert Funnel.down(4000, @paths) == {:error, "Tailscale isn't running on #{@machine}."}
    assert Funnel.free_port(4000, @paths) == {:error, "Tailscale isn't running on #{@machine}."}

    # With no CLI configured, the one on the path or the app's is asked.
    Application.put_env(:symphony_elixir, :host_agent, [])
    assert {:error, _not_running_or_not_installed} = Funnel.hostname(fn _cli, _args -> {"", 1} end)
  end

  test "no Tailscale CLI on this Mac", %{runner: runner} do
    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: "/nonexistent/tailscale")
    assert Funnel.hostname(runner) == {:error, "Tailscale isn't installed on #{@machine}."}
    assert Funnel.ports() == [443, 8443, 10_000]
  end

  defp flush do
    receive do
      {:tailscale, _args} -> flush()
    after
      0 -> :ok
    end
  end
end
