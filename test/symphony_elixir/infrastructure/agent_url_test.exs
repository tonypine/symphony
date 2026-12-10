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

  test "SYMPHONY_AGENT_URL configures the address, with /agent added once, and keeps the rest" do
    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: "/nonexistent/tailscale")

    assert AgentUrl.set_url_from_env("https://ci.example:8443/") == :ok
    config = Application.get_env(:symphony_elixir, :host_agent)
    assert {config[:url], config[:tailscale_cli]} == {"https://ci.example:8443/agent", "/nonexistent/tailscale"}
    assert AgentUrl.resolve(fn _cli, _args -> flunk("asked Tailscale") end) == "https://ci.example:8443/agent"

    assert AgentUrl.set_url_from_env("http://127.0.0.1:4000/agent") == :ok
    assert AgentUrl.resolve() == "http://127.0.0.1:4000/agent"
    assert {:skipped, _configured} = AgentUrl.publish(4000, fn _cli, _args -> flunk("asked Tailscale") end)
  end

  test "SYMPHONY_AGENT_URL unset or blank changes nothing; not an address is refused, naming it" do
    Application.put_env(:symphony_elixir, :host_agent, url: "https://mac.example/agent")

    assert AgentUrl.set_url_from_env(nil) == :ok
    # Read from the process environment, where tests set no SYMPHONY_AGENT_URL.
    assert AgentUrl.set_url_from_env() == :ok
    assert AgentUrl.set_url_from_env("  ") == :ok
    assert {:error, message} = AgentUrl.set_url_from_env("ci.example")
    assert message =~ "SYMPHONY_AGENT_URL"
    assert {:error, _message} = AgentUrl.set_url_from_env("ftp://ci.example")
    assert Application.get_env(:symphony_elixir, :host_agent) == [url: "https://mac.example/agent"]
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

  test "else Symphony's own HTTPS listener's address, with Tailscale missing or naming none", %{cli: cli} do
    own = fn -> "https://192.168.1.5:4443/agent" end
    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: "/nonexistent/tailscale")
    assert AgentUrl.resolve(fn _cli, _args -> flunk("ran a missing CLI") end, own) == "https://192.168.1.5:4443/agent"

    Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)
    assert AgentUrl.resolve(fn _cli, _args -> {"stopped", 1} end, own) == "https://192.168.1.5:4443/agent"
    assert AgentUrl.resolve(fn _cli, _args -> status("mac.ts.net.") end, own) == "https://mac.ts.net/agent"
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

  describe "publish/2" do
    defp serve_status(handlers) do
      {Jason.encode!(%{"Web" => %{"mac.ts.net:443" => %{"Handlers" => handlers}, "mac.ts.net:8443" => %{"Handlers" => %{}}}}), 0}
    end

    defp proxy(port, path), do: %{"Proxy" => "http://127.0.0.1:#{port}#{path}"}

    # A Tailscale whose Serve keeps the handlers set with `serve --bg --set-path`, starting from given.
    defp tailscale(given, test) do
      {:ok, handlers} = Agent.start_link(fn -> given end)

      fn _cli, args ->
        send(test, {:ran, args})

        case args do
          ["status", "--json"] -> status("mac.ts.net.")
          ["serve", "status", "--json"] -> serve_status(Agent.get(handlers, & &1))
          ["serve", "--bg", "--set-path", path, target] -> Agent.update(handlers, &Map.put(&1, path, %{"Proxy" => target})) && {"", 0}
        end
      end
    end

    test "the paths hosts use: the agent channel and its downloads, the onboarding page and the Run API" do
      assert AgentUrl.served_paths() == ["/agent", "/join", "/run-api"]
    end

    test "publishes every path missing on the tailnet address, to the same path on the port, and touches nothing else", %{cli: cli} do
      Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)
      runner = tailscale(%{"/" => proxy(8090, ""), "/agent" => proxy(4000, "/agent"), "/join" => proxy(3999, "/join")}, self())

      assert AgentUrl.publish(4000, runner) == {:ok, "https://mac.ts.net/agent"}
      assert_received {:ran, ["serve", "--bg", "--set-path", "/join", "http://127.0.0.1:4000/join"]}
      assert_received {:ran, ["serve", "--bg", "--set-path", "/run-api", "http://127.0.0.1:4000/run-api"]}
      refute_received {:ran, ["serve", "--bg", "--set-path", "/agent", _target]}
      refute_received {:ran, ["serve", "--bg", "--set-path", "/", _target]}
    end

    test "with every path published it sets nothing", %{cli: cli} do
      Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)
      runner = tailscale(Map.new(AgentUrl.served_paths(), &{&1, proxy(4000, &1)}), self())

      assert AgentUrl.publish(4000, runner) == {:ok, "https://mac.ts.net/agent"}
      refute_received {:ran, ["serve", "--bg" | _rest]}
    end

    test "a path Serve does not keep, a refused serve or an unreadable status is a failure that names it", %{cli: cli} do
      Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)

      forgetful = fn
        _cli, ["status", "--json"] -> status("mac.ts.net.")
        _cli, ["serve", "status", "--json"] -> serve_status(%{"/agent" => proxy(4000, "/agent")})
        _cli, ["serve", "--bg" | _rest] -> {"", 0}
      end

      assert AgentUrl.publish(4000, forgetful) == {:error, {:not_published, ["/join", "/run-api"]}}

      refused = fn
        _cli, ["serve", "--bg" | _rest] -> {"Access denied: serve config denied\n", 1}
        cli, args -> forgetful.(cli, args)
      end

      assert AgentUrl.publish(4000, refused) == {:error, {:serve_failed, "/join", 1, "Access denied: serve config denied"}}

      assert AgentUrl.publish(4000, fn
               _cli, ["status", "--json"] -> status("mac.ts.net.")
               _cli, ["serve", "status", "--json"] -> {"not running\n", 1}
             end) == {:error, {:serve_status_failed, 1, "not running"}}

      assert AgentUrl.publish(4000, fn
               _cli, ["status", "--json"] -> status("mac.ts.net.")
               _cli, ["serve", "status", "--json"] -> {"[]", 0}
             end) == {:error, :serve_status_unreadable}

      assert AgentUrl.publish(4000, fn _cli, _args -> {"stopped", 1} end) == {:error, :no_tailnet_name}
    end

    test "with no Tailscale CLI it fails; with a configured address or no port it skips, asking nothing" do
      Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: "/nonexistent/tailscale")
      assert AgentUrl.publish(4000, fn _cli, _args -> flunk("ran a missing CLI") end) == {:error, :no_tailscale_cli}
      assert {:skipped, _why} = AgentUrl.publish(nil, fn _cli, _args -> flunk("asked Tailscale") end)

      Application.put_env(:symphony_elixir, :host_agent, url: "https://mac.example/agent")
      assert {:skipped, "the agent channel's address is configured: https://mac.example/agent"} = AgentUrl.publish(4000, fn _cli, _args -> flunk("asked Tailscale") end)
    end

    test "the start task publishes on the port it is given and logs how it ended", %{cli: cli} do
      Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)
      File.write!(cli, "#!/bin/sh\necho stopped; exit 1\n")
      File.chmod!(cli, 0o755)

      for {env, port, line} <- [
            {[tailscale_cli: cli], 4000, "agent_url.publish_failed reason=:no_tailnet_name"},
            {[url: "https://mac.example/agent"], 4000, "agent_url.publish_skipped"}
          ] do
        Application.put_env(:symphony_elixir, :host_agent, env)

        log =
          ExUnit.CaptureLog.capture_log(fn ->
            %{start: {Task, :start_link, [fun]}} = AgentUrl.child_spec(port: port)
            fun.()
          end)

        assert log =~ line
      end

      handlers = Map.new(AgentUrl.served_paths(), &{&1, proxy(4000, &1)})
      serve = Jason.encode!(%{"Web" => %{"mac.ts.net:443" => %{"Handlers" => handlers}}})

      File.write!(cli, """
      #!/bin/sh
      case "$1" in
      status) echo '{"Self":{"DNSName":"mac.ts.net."}}' ;;
      serve) echo '#{serve}' ;;
      esac
      """)

      Application.put_env(:symphony_elixir, :host_agent, tailscale_cli: cli)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          %{start: {Task, :start_link, [fun]}, restart: :temporary} = AgentUrl.child_spec(port: 4000)
          fun.()
        end)

      assert log =~ "agent_url.published url=https://mac.ts.net/agent paths=/agent,/join,/run-api"
      assert %{id: AgentUrl} = AgentUrl.child_spec([])
    end
  end
end
