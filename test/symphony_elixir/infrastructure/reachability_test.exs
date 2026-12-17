defmodule SymphonyElixir.Infrastructure.ReachabilityTest do
  # The resolver and the request's plug are in the app's environment.
  use ExUnit.Case, async: false

  alias SymphonyElixir.Infrastructure.Reachability

  setup do
    previous = Application.get_env(:symphony_elixir, :address)
    on_exit(fn -> SymphonyElixir.TestSupport.restore_app_env(:address, previous) end)
    :ok
  end

  defp answer(resolved, plug) do
    test = self()

    resolve = fn hostname ->
      send(test, {:resolved, hostname})
      resolved
    end

    Application.put_env(:symphony_elixir, :address, reachability: [resolve: resolve, req_options: [plug: plug]])
  end

  test "Symphony's health, asked at the address public DNS gives, with the name for TLS and the Host" do
    test = self()

    answer(["203.0.113.7"], fn conn ->
      send(test, {:asked, conn.host, conn.request_path})
      Req.Test.json(conn, %{ok: true})
    end)

    assert Reachability.check("symphony.tp.dev.br") == :ok
    assert_received {:resolved, "symphony.tp.dev.br"}
    assert_received {:asked, "203.0.113.7", "/api/v1/health"}
    assert Reachability.health_path() == "/api/v1/health"
  end

  test "connection options from the configuration are added to the name the check asks for" do
    test = self()

    adapter = fn request ->
      send(test, {:connect_options, request.options[:connect_options]})
      {request, Req.Response.new(status: 200, body: %{"ok" => true})}
    end

    req_options = [adapter: adapter, connect_options: [transport_opts: [cacertfile: "/stand-in/ca.pem"]]]
    resolve = fn _name -> ["203.0.113.7"] end
    Application.put_env(:symphony_elixir, :address, reachability: [resolve: resolve, req_options: req_options])

    # Req warns that a function adapter is deprecated; it is the one way to see the connect options.
    ExUnit.CaptureIO.capture_io(:stderr, fn -> assert Reachability.check("symphony.e2e.test") == :ok end)
    assert_received {:connect_options, options}
    assert options[:hostname] == "symphony.e2e.test"
    assert options[:transport_opts] == [cacertfile: "/stand-in/ca.pem"]
  end

  test "any path's status, whatever it is, or the cause there is none" do
    answer(["203.0.113.7"], fn conn -> Plug.Conn.send_resp(conn, if(conn.request_path == "/marker", do: 204, else: 503), "") end)
    assert Reachability.status("shop.tp.dev.br", "/marker") == {:ok, 204}
    assert Reachability.status("shop.tp.dev.br", "/health") == {:ok, 503}
    answer([], fn _conn -> raise "not asked" end)
    assert Reachability.status("shop.tp.dev.br", "/health") == {:error, "No DNS record yet"}
  end

  test "a name with a port is resolved without it, and asked on that port" do
    test = self()

    answer(["203.0.113.7"], fn conn ->
      send(test, {:asked, conn.host, conn.port})
      Req.Test.json(conn, %{ok: true})
    end)

    assert Reachability.check("mac.tail1234.ts.net:8443") == :ok
    assert_received {:resolved, "mac.tail1234.ts.net"}
    assert_received {:asked, "203.0.113.7", 8443}
  end

  test "each failure is the cause the check found, short enough for one line" do
    answer([], fn conn -> Req.Test.json(conn, %{ok: true}) end)
    assert Reachability.check("s.tp.dev.br") == {:error, "No DNS record yet"}

    answer(["203.0.113.7"], fn conn -> conn |> Plug.Conn.put_status(502) |> Req.Test.text("bad gateway") end)
    assert Reachability.check("s.tp.dev.br") == {:error, "Health answered 502"}

    answer(["203.0.113.7"], fn conn -> Req.Test.json(conn, %{ok: false}) end)
    assert Reachability.check("s.tp.dev.br") == {:error, "DNS points elsewhere"}

    answer(["203.0.113.7"], fn conn -> conn |> Plug.Conn.put_status(404) |> Req.Test.text("not found") end)
    assert Reachability.check("s.tp.dev.br") == {:error, "DNS points elsewhere"}

    for {reason, cause} <- [
          econnrefused: "Connection refused",
          timeout: "Timed out",
          closed: "TLS refused",
          tls_alert: "TLS refused",
          nxdomain: "Not reachable from outside"
        ] do
      reason = if reason == :tls_alert, do: {:tls_alert, {:handshake_failure, ~c"refused"}}, else: reason
      answer(["203.0.113.7"], &Req.Test.transport_error(&1, reason))
      assert Reachability.check("s.tp.dev.br") == {:error, cause}
    end

    answer(["203.0.113.7"], fn _conn -> raise "boom" end)
    assert Reachability.check("s.tp.dev.br") == {:error, "Not reachable from outside"}
  end

  # Serves one connection over TLS, handing it to `serve`, and answers the port and the connect options that trust it.
  defp tls_server(serve) do
    chains = %{server_chain: chain(), client_chain: chain()}
    %{server_config: server, client_config: client} = :public_key.pkix_test_data(chains)
    {:ok, listener} = :ssl.listen(0, [active: false, mode: :binary, reuseaddr: true] ++ server)
    {:ok, {_address, port}} = :ssl.sockname(listener)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :ssl.transport_accept(listener)
         {:ok, socket} = :ssl.handshake(socket)
         serve.(socket)
       end}
    )

    {port, transport_opts: [cacerts: client[:cacerts], verify: :verify_none]}
  end

  defp chain, do: %{root: [key: {:rsa, 2048, 65_537}], intermediates: [], peer: [key: {:rsa, 2048, 65_537}]}

  defp keep_sending(socket, test) do
    case :ssl.send(socket, "1\r\nx\r\n") do
      :ok -> Process.sleep(20) && keep_sending(socket, test)
      {:error, reason} -> send(test, {:gone, reason})
    end
  end

  test "a page that never ends is timed out in all, and its connection goes with it" do
    test = self()

    {port, connect_options} =
      tls_server(fn socket ->
        {:ok, _request} = :ssl.recv(socket, 0)
        :ok = :ssl.send(socket, "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n")
        send(test, :sending)
        keep_sending(socket, test)
      end)

    reachability = [resolve: fn _name -> ["127.0.0.1"] end, timeout_ms: 1_000, req_options: [connect_options: connect_options]]
    Application.put_env(:symphony_elixir, :address, reachability: reachability)
    links = Process.info(self(), :links)

    {took, answer} = :timer.tc(fn -> Reachability.status("shop.tp.dev.br:#{port}", "/") end, :millisecond)
    assert answer == {:error, "Timed out"}
    assert took in 900..3_000
    assert_received :sending
    assert_receive {:gone, _closed}, 2_000
    assert Process.info(self(), :links) == links
    refute_received _anything_else
  end

  test "public DNS that never answers is in the same limit, and its socket is closed" do
    {:ok, silent} = :gen_udp.open(0, [:binary, active: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(silent)
    Application.put_env(:symphony_elixir, :address, reachability: [nameserver: {{127, 0, 0, 1}, port}, timeout_ms: 500])
    {took, answer} = :timer.tc(fn -> Reachability.check("shop.tp.dev.br") end, :millisecond)
    assert answer == {:error, "Timed out"}
    assert took in 450..2_000
    assert_received {:udp, ^silent, _address, from_port, _question}
    # Its port is free again, as soon as the system has closed it after the question's end.
    SymphonyElixir.TestSupport.eventually(fn ->
      with({:ok, reopened} <- :gen_udp.open(from_port, ip: {127, 0, 0, 1}), do: :gen_udp.close(reopened)) == :ok
    end)

    :gen_udp.close(silent)
  end

  test "a question that goes wrong is an error to who asked, with its cause in the log, and nothing more" do
    Process.flag(:trap_exit, true)
    links = Process.info(self(), :links)

    # What goes wrong, and what the log says of it.
    wrongs = [
      {fn _name -> raise "a defect" end, "(RuntimeError) a defect"},
      {fn _name -> throw(:a_ball) end, ":a_ball"},
      {fn _name -> exit(:a_call_failed) end, ":a_call_failed"},
      {fn _name -> Process.exit(spawn_link(fn -> Process.sleep(:infinity) end), :a_helper_died) && Process.sleep(:infinity) end, ":a_helper_died"}
    ]

    for {resolve, cause} <- wrongs do
      Application.put_env(:symphony_elixir, :address, reachability: [resolve: resolve])
      log = ExUnit.CaptureLog.capture_log(fn -> assert Reachability.check("s.tp.dev.br") == {:error, "Not reachable from outside"} end)
      assert log =~ "Address could not be asked from outside hostname=s.tp.dev.br reason="
      assert log =~ cause
    end

    # A name DNS can't carry, asked of the real resolver.
    Application.put_env(:symphony_elixir, :address, reachability: [nameserver: {{127, 0, 0, 1}, 9}])
    log = ExUnit.CaptureLog.capture_log(fn -> assert {:error, _cause} = Reachability.status("a..b", "/") end)
    assert log =~ "hostname=a..b reason="

    assert Process.info(self(), :links) == links
    refute_received _anything
  end

  test "a question whose asker is gone ends at its limit all the same" do
    test = self()
    resolve = fn _name -> send(test, {:asking, self()}) && Process.sleep(:infinity) end
    Application.put_env(:symphony_elixir, :address, reachability: [resolve: resolve, timeout_ms: 300])
    asker = spawn(fn -> Reachability.check("s.tp.dev.br") end)
    assert_receive {:asking, question}, 2_000
    ref = Process.monitor(question)
    Process.exit(asker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^question, :killed}, 2_000
  end

  test "a resolver that doesn't answer gives no address" do
    assert Reachability.resolve("symphony.tp.dev.br", {{127, 0, 0, 1}, 9}) == []
    Application.put_env(:symphony_elixir, :address, reachability: [nameserver: {{127, 0, 0, 1}, 9}])
    assert Reachability.check("symphony.tp.dev.br") == {:error, "No DNS record yet"}
  end
end
