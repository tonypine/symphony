defmodule SymphonyElixir.Infrastructure.HostsListenerTest do
  # Changes the app's `:host_agent` environment and binds ports: not async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.Infrastructure.{HostsListener, HostsTls}
  alias SymphonyElixirWeb.HostPaths

  @moduletag :tmp_dir

  defmodule StubEndpoint do
    @moduledoc false
    def init(opts), do: opts
    def call(conn, _opts), do: Plug.Conn.send_resp(conn, 200, "endpoint " <> conn.request_path)
  end

  setup do
    previous = Application.get_env(:symphony_elixir, :host_agent)
    on_exit(fn -> Application.put_env(:symphony_elixir, :host_agent, previous) end)
  end

  defp start(dir, name) do
    options = [port: 0, ip: {127, 0, 0, 1}, directory: dir, name: name, plug: {HostPaths, endpoint: StubEndpoint}]
    start_supervised!({HostsListener, options})
  end

  defp get(port, path, dir) do
    Req.get!("https://localhost:#{port}#{path}",
      retry: false,
      connect_options: [transport_opts: [cacertfile: Path.join(dir, "ca.pem")]]
    )
  end

  test "serves the paths hosts use over HTTPS under Symphony's own authority, and nothing else", %{tmp_dir: dir} do
    name = :"hosts_listener_#{System.unique_integer([:positive])}"
    log = capture_log(fn -> start(dir, name) end)
    port = HostsListener.port(name)
    assert is_integer(port) and port > 0
    assert log =~ "hosts_listener.started port=#{port}"

    for path <- ["/agent/manifest", "/join", "/run-api/run_1/reports"] do
      response = get(port, path, dir)
      assert {response.status, response.body} == {200, "endpoint " <> path}
    end

    for path <- ["/api/v1/state", "/", "/agents"] do
      response = get(port, path, dir)
      assert response.status == 404
      assert response.body["error"]["code"] == "not_found"
    end

    # A client that trusts only the system's authorities does not reach it.
    assert {:error, _reason} = Req.get("https://localhost:#{port}/agent/manifest", retry: false)
  end

  test "no port, or a port it cannot bind: no listener, and Symphony goes on", %{tmp_dir: dir} do
    assert HostsListener.start_link(port: false) == :ignore
    assert HostsListener.start_link(port: nil) == :ignore
    Application.put_env(:symphony_elixir, :host_agent, tls_port: false)
    assert HostsListener.start_link() == :ignore

    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, taken} = :inet.port(socket)

    log =
      capture_log(fn ->
        options = [port: taken, ip: {127, 0, 0, 1}, directory: dir, name: :hosts_listener_taken]
        assert HostsListener.start_link(options) == :ignore
      end)

    assert log =~ "hosts_listener.failed port=#{taken}"
    :gen_tcp.close(socket)

    file = Path.join(dir, "file")
    File.write!(file, "")
    log = capture_log(fn -> assert HostsListener.start_link(port: 0, directory: Path.join(file, "tls")) == :ignore end)
    assert log =~ "certificate authority could not be made"
  end

  test "not running: no port and no address" do
    assert HostsListener.port(:hosts_listener_not_running) == nil
    assert HostsListener.agent_url(:hosts_listener_not_running) == nil
    # The app's own, which tests do not start.
    assert HostsListener.port() == nil
  end

  test "a process under the name that is no listener has no port" do
    empty = {Supervisor, :start_link, [[], [strategy: :one_for_one, name: :hosts_listener_empty]]}
    start_supervised!(%{id: :empty, start: empty})
    assert HostsListener.port(:hosts_listener_empty) == nil

    start_supervised!(%{id: :agent, start: {Agent, :start_link, [fn -> nil end, [name: :hosts_listener_agent]]}})
    capture_log(fn -> assert HostsListener.port(:hosts_listener_agent) == nil end)
  end

  test "the agent channel's address is on the machine's network address and the listener's port", %{tmp_dir: dir} do
    name = :"hosts_listener_#{System.unique_integer([:positive])}"
    capture_log(fn -> start(dir, name) end)
    port = HostsListener.port(name)
    interfaces = {:ok, [{~c"en0", [flags: [:up], addr: {192, 168, 1, 5}]}]}

    assert HostsListener.agent_url(name, interfaces) == "https://192.168.1.5:#{port}/agent"
    assert HostsListener.agent_url(name, {:ok, []}) == nil
    assert is_binary(HostsListener.agent_url(name)) or HostsListener.agent_url(name) == nil
  end

  test "the machine's address: up, not loopback, link-local or a bridge" do
    interfaces =
      {:ok,
       [
         {~c"lo0", [flags: [:up, :loopback], addr: {127, 0, 0, 1}]},
         {~c"bridge100", [flags: [:up], addr: {192, 168, 64, 1}]},
         {~c"docker0", [flags: [:up], addr: {172, 17, 0, 1}]},
         {~c"utun3", [flags: [:up], addr: {100, 64, 0, 1}]},
         {~c"en1", [flags: [], addr: {10, 0, 0, 9}]},
         {~c"en5", [flags: [:up], addr: {169, 254, 3, 4}, addr: {0xFE80, 0, 0, 0, 0, 0, 0, 1}]},
         {~c"en0", [flags: [:up, :running], addr: {0xFD00, 0, 0, 0, 0, 0, 0, 5}, addr: {192, 168, 1, 5}]}
       ]}

    assert HostsListener.address(interfaces) == "192.168.1.5"
    assert HostsListener.address({:ok, [{~c"lo0", [flags: [:up, :loopback], addr: {127, 0, 0, 1}]}]}) == nil
    assert HostsListener.address({:error, :enotsup}) == nil
  end

  test "the authority goes with an address only when it is this listener's", %{tmp_dir: dir} do
    {:ok, %{ca_pem: ca_pem}} = HostsTls.ensure(dir, ["mac.local", "192.168.1.5"])
    opts = [port: 4443, names: ["mac.local", "192.168.1.5"], directory: dir]

    assert HostsListener.ca_pem_for("https://192.168.1.5:4443/agent", opts) == ca_pem
    assert HostsListener.ca_pem_for("https://mac.local:4443/agent", opts) == ca_pem
    # A public name with a public certificate, Tailscale's address, another port, plain HTTP.
    assert HostsListener.ca_pem_for("https://symphony.tp.dev.br/agent", opts) == nil
    assert HostsListener.ca_pem_for("https://mac.tail1234.ts.net/agent", opts) == nil
    assert HostsListener.ca_pem_for("https://192.168.1.5:8443/agent", opts) == nil
    assert HostsListener.ca_pem_for("http://192.168.1.5:4443/agent", opts) == nil
    assert HostsListener.ca_pem_for(nil, opts) == nil
    # No listener running: no port to match.
    assert HostsListener.ca_pem_for("https://192.168.1.5:4443/agent", server: :hosts_listener_not_running) == nil
  end

  test "SYMPHONY_HOSTS_PORT sets the port, off turns the listener off, and anything else is refused" do
    Application.put_env(:symphony_elixir, :host_agent, url: "https://mac.example/agent")

    assert HostsListener.set_port_from_env(nil) == :ok
    # Read from the process environment, where tests set no SYMPHONY_HOSTS_PORT.
    assert HostsListener.set_port_from_env() == :ok
    assert HostsListener.set_port_from_env(" ") == :ok
    assert Application.get_env(:symphony_elixir, :host_agent) == [url: "https://mac.example/agent"]

    assert HostsListener.set_port_from_env("8443") == :ok
    assert Application.get_env(:symphony_elixir, :host_agent)[:tls_port] == 8443
    assert Application.get_env(:symphony_elixir, :host_agent)[:url] == "https://mac.example/agent"

    assert HostsListener.set_port_from_env("off") == :ok
    assert Application.get_env(:symphony_elixir, :host_agent)[:tls_port] == false

    assert {:error, message} = HostsListener.set_port_from_env("https")
    assert message =~ "SYMPHONY_HOSTS_PORT"
    assert {:error, _message} = HostsListener.set_port_from_env("70000")
  end

  test "the child spec starts the listener under a supervisor" do
    assert %{id: HostsListener, type: :supervisor, start: {HostsListener, :start_link, [[port: false]]}} =
             HostsListener.child_spec(port: false)
  end
end
