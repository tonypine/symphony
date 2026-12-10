defmodule SymphonyElixir.Infrastructure.FunnelTest do
  # The Tailscale CLI's path is in the app's environment.
  use ExUnit.Case, async: false

  alias SymphonyElixir.FakeTailscale
  alias SymphonyElixir.Infrastructure.Funnel

  @dns "mac.tail1234.ts.net"
  @paths ["/api/v1/github/webhook", "/agent"]

  setup do
    previous = Application.get_env(:symphony_elixir, :host_agent)
    cli = Path.join(System.tmp_dir!(), "fake-tailscale-#{System.unique_integer([:positive])}")
    File.write!(cli, "")
    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)

    on_exit(fn ->
      File.rm(cli)
      if previous, do: Application.put_env(:symphony_elixir, :host_agent, previous), else: Application.delete_env(:symphony_elixir, :host_agent)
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

  test "each failure is a sentence", %{fake: fake, runner: runner} do
    FakeTailscale.fail(fake, ["funnel"], "Funnel not available; \"funnel\" node attribute not set. See https://tailscale.com/s/no-funnel.")
    assert Funnel.up(4000, @paths, runner) == {:error, "Funnel isn't allowed for this Mac: allow it in the tailnet's policy, in Tailscale's admin console."}

    FakeTailscale.fail(fake, ["funnel"], "something else")
    assert Funnel.up(4000, @paths, runner) == {:error, "Tailscale refused to change Funnel."}
    FakeTailscale.fail(fake, ["serve", "--bg"], "NeedsLogin")
    assert Funnel.down(4000, @paths, runner) == {:error, "Tailscale isn't running on this Mac."}

    FakeTailscale.fail(fake, ["serve", "status"], "boom")
    assert Funnel.up(4000, @paths, runner) == {:error, "Tailscale refused to change Funnel."}
    refute Funnel.on?(4000, @paths, runner)

    FakeTailscale.running(fake, false)
    assert Funnel.hostname(runner) == {:error, "Tailscale isn't running on this Mac."}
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
    assert Funnel.up(4000, @paths) == {:error, "Tailscale isn't running on this Mac."}
    assert Funnel.down(4000, @paths) == {:error, "Tailscale isn't running on this Mac."}

    # With no CLI configured, the one on the path or the app's is asked.
    Application.put_env(:symphony_elixir, :host_agent, [])
    assert {:error, _not_running_or_not_installed} = Funnel.hostname(fn _cli, _args -> {"", 1} end)
  end

  test "no Tailscale CLI on this Mac", %{runner: runner} do
    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: "/nonexistent/tailscale")
    assert Funnel.hostname(runner) == {:error, "Tailscale isn't installed on this Mac."}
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
