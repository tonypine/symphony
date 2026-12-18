defmodule SymphonyElixirWeb.AgentCommandStreamTest do
  # A host's command stream over the agent channel (SymphonyElixirWeb.AgentCommandStreamController):
  # the agent holds `GET /agent/commands` open and acks each command with `POST /agent/commands/:id/ack`,
  # or declines it with `POST /agent/commands/:id/decline`, as the Go agent (`host_agent/internal/commands`) does.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, post: 3, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.{ControlToken, TicketEvents}
  alias SymphonyElixir.Infrastructure.{Address, CommandStream, Entity, PublicAddress, Store}

  @endpoint SymphonyElixirWeb.Endpoint
  # A short shutdown timeout: the streams a test leaves open would hold the server's stop.
  @server [plug: @endpoint, scheme: :http, ip: :loopback, port: 0, thousand_island_options: [shutdown_timeout: 10]]

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    previous_keep_alive = Application.get_env(:symphony_elixir, :agent_command_stream_keep_alive_ms)

    on_exit(fn ->
      case previous_keep_alive do
        nil -> Application.delete_env(:symphony_elixir, :agent_command_stream_keep_alive_ms)
        value -> Application.put_env(:symphony_elixir, :agent_command_stream_keep_alive_ms, value)
      end
    end)

    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
    server = start_supervised!({Bandit, @server})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    %{"token" => token} = mint() |> json_response(200)

    %{"host_id" => host_id, "agent_credential" => credential} =
      build_conn() |> put_req_header("content-type", "application/json") |> post("/agent/enrol", Jason.encode!(%{token: token, name: "linux-vm"})) |> json_response(200)

    %{port: port, host_id: host_id, credential: credential}
  end

  defp mint do
    token =
      case :persistent_term.get(SymphonyElixirWeb.Plugs.BearerToken, :unresolved) do
        :unresolved -> ControlToken.current()
        token -> token
      end

    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("content-type", "application/json")
    |> post("/api/v1/control/infrastructure/hosts/enrolment_tokens", Jason.encode!(%{owner_id: "pac_owned"}))
  end

  defp ack(id, credential) do
    build_conn() |> put_req_header("authorization", "Bearer " <> credential) |> post("/agent/commands/#{id}/ack", %{})
  end

  defp decline(id, credential, body) do
    build_conn() |> put_req_header("authorization", "Bearer " <> credential) |> post("/agent/commands/#{id}/decline", body)
  end

  test "a declined command is not sent again; a decline needs a reason and a command's id", %{host_id: host_id, credential: credential} do
    {:ok, id} = CommandStream.send(host_id, %{type: "run.stop", run_id: "run-1"})

    assert %{"error" => %{"code" => "missing_reason"}} = decline(id, credential, %{}) |> json_response(422)
    assert %{"error" => %{"code" => "missing_reason"}} = decline(id, credential, %{"reason" => ""}) |> json_response(422)
    assert %{"error" => %{"code" => "invalid_command_id"}} = decline("one", credential, %{"reason" => "gone"}) |> json_response(422)
    assert %{"error" => %{"code" => "invalid_command_id"}} = decline("1x", credential, %{"reason" => "gone"}) |> json_response(422)

    log = capture_log(fn -> assert %{"id" => ^id} = decline(id, credential, %{"reason" => "no runner of the run on this host"}) |> json_response(200) end)
    assert log =~ "The host declined command #{id} (run.stop): no runner of the run on this host"
    assert %{"error" => %{"code" => "not_found"}} = decline(id, credential, %{"reason" => "gone"}) |> json_response(404)
    assert {:ok, []} = CommandStream.connect(host_id, nil)
  end

  test "a run.start declined permanently makes its host refuse runs; a transient decline does not", %{host_id: host_id, credential: credential} do
    alias SymphonyElixir.Infrastructure

    {:ok, transient} = CommandStream.send(host_id, %{type: "run.start", run_id: "run-1", spec: %{"protocol" => 1}})
    assert %{"id" => ^transient} = decline(transient, credential, %{"reason" => "no digest", "permanent" => "yes", "step" => "Pull the run image"}) |> json_response(200)
    assert [host] = Infrastructure.list_hosts()
    assert Infrastructure.run_start_refusal(host) == nil

    # A permanent decline of any other command refuses nothing.
    {:ok, stop} = CommandStream.send(host_id, %{type: "run.stop", run_id: "run-1"})

    capture_log(fn ->
      body = %{"reason" => "gone", "permanent" => true}
      assert %{"id" => ^stop} = decline(stop, credential, body) |> json_response(200)
    end)

    assert [host] = Infrastructure.list_hosts()
    assert Infrastructure.run_start_refusal(host) == nil

    {:ok, permanent} = CommandStream.send(host_id, %{type: "run.start", run_id: "run-2", spec: %{"protocol" => 1}})
    body = %{"reason" => "this host has no runner cache", "permanent" => true, "agent_started_at" => "2026-12-08T10:00:00Z"}
    assert %{"id" => ^permanent} = decline(permanent, credential, body) |> json_response(200)
    assert [host] = Infrastructure.list_hosts()
    assert Infrastructure.run_start_refusal(host) == "this host has no runner cache"
    # The refusal is keyed on the declining agent's start, the run it declined with it.
    assert %{"agent_started_at" => "2026-12-08T10:00:00Z", "run_id" => "run-2"} = host.start_refusal
  end

  test "a run.start declined because the host is full refuses no run after it", %{host_id: host_id, credential: credential} do
    :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: host_id, ticket: %{repo_key: "web", issue_id: "issue-full"}})
    on_exit(fn -> RunStore.delete_run_spec("run-1") end)
    {:ok, id} = CommandStream.send(host_id, %{type: "run.start", run_id: "run-1", spec: %{"protocol" => 1}})

    capture_log(fn ->
      body = %{"reason" => "the host has no place left", "permanent" => false, "code" => "full", "agent_started_at" => "2026-12-08T10:00:00Z"}
      assert %{"id" => ^id} = decline(id, credential, body) |> json_response(200)
    end)

    assert [host] = SymphonyElixir.Infrastructure.list_hosts()
    assert SymphonyElixir.Infrastructure.run_start_refusal(host) == nil
    assert RunStore.get_run_spec("run-1") == nil
    assert [%{payload: %{ended_because: "host_full"}}] = TicketEvents.query("issue-full", types: ["run.finished"])
    assert [%{payload: %{host_id: ^host_id}}] = TicketEvents.query("issue-full", types: ["run.removed"])
  end

  test "a command sent while the agent is disconnected comes on connect, and once acked never again", %{port: port, host_id: host_id, credential: credential} do
    {:ok, id} = CommandStream.send(host_id, %{type: "run.start", run_id: "run-1", spec: %{"protocol" => 1}})

    client = open!(port, credential)
    buffer = recv_until!(client, "\n\n", 1_000)
    assert buffer =~ "id: #{id}\ndata: "
    assert [%{"id" => ^id, "type" => "run.start", "run_id" => "run-1", "spec" => %{"protocol" => 1}}] = commands(buffer)

    assert %{"id" => ^id} = ack(id, credential) |> json_response(200)
    assert %{"error" => %{"code" => "not_found"}} = ack(id, credential) |> json_response(404)
    :gen_tcp.close(elem(client, 0))

    # Sent while connected, it comes at once; the acked one does not come again.
    client = open!(port, credential)
    {:ok, stop} = CommandStream.send(host_id, %{type: "run.stop", run_id: "run-1"})
    buffer = recv_until!(client, "id: #{stop}\n", 1_000)
    assert [%{"id" => ^stop, "type" => "run.stop"}] = commands(buffer)
  end

  test "Last-Event-ID resumes after the last command the agent saw", %{port: port, host_id: host_id, credential: credential} do
    {:ok, first} = CommandStream.send(host_id, %{type: "run.start", run_id: "run-1"})
    {:ok, second} = CommandStream.send(host_id, %{type: "run.start", run_id: "run-2"})

    client = open!(port, credential, [{"last-event-id", Integer.to_string(first)}])
    buffer = recv_until!(client, "\n\n", 1_000)
    assert [%{"id" => ^second}] = commands(buffer)
    :gen_tcp.close(elem(client, 0))

    # A Last-Event-ID that is not a command's id resumes from the first.
    client = open!(port, credential, [{"last-event-id", "yesterday"}])
    buffer = recv_until!(client, "id: #{second}\n", 1_000)
    assert [%{"id" => ^first}, %{"id" => ^second}] = commands(buffer)
  end

  test "an idle stream sends a keep-alive comment", %{port: port, credential: credential} do
    Application.put_env(:symphony_elixir, :agent_command_stream_keep_alive_ms, 20)
    client = open!(port, credential)
    assert recv_until!(client, ": ping\n\n", 1_000) =~ ": ping"
  end

  test "a stream whose agent went away leaves no connection behind", %{port: port, host_id: host_id, credential: credential} do
    client = open!(port, credential)
    wait_until(fn -> CommandStream.connected?(host_id) end)
    :gen_tcp.close(elem(client, 0))

    # A write fails once the closed socket is noticed, and ends the response.
    wait_until(fn ->
      {:ok, _id} = CommandStream.send(host_id, %{type: "run.stop", run_id: "run-#{System.unique_integer([:positive])}"})
      not CommandStream.connected?(host_id)
    end)
  end

  test "a second stream of the same host replaces the first", %{port: port, host_id: host_id, credential: credential} do
    first = open!(port, credential)
    wait_until(fn -> CommandStream.connected?(host_id) end)
    _second = open!(port, credential)

    # The first response ends with the last chunk.
    assert recv_until!(first, "0\r\n\r\n", 1_000)
  end

  test "the stream and the ack need the agent's credential; an id that is not a command's is 422", %{port: port, credential: credential} do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, "GET /agent/commands HTTP/1.1\r\nhost: 127.0.0.1\r\n\r\n")
    assert recv_until!(socket, "\r\n\r\n", 1_000) =~ "HTTP/1.1 401"

    assert %{"error" => %{"code" => "unauthorized"}} = ack(1, "agc_x.y") |> json_response(401)
    assert %{"error" => %{"code" => "invalid_command_id"}} = ack("one", credential) |> json_response(422)
  end

  test "a host Symphony's address waits for has moved once its stream connects at the address's name", %{port: port, host_id: host_id, credential: credential} do
    unless Process.whereis(Address), do: start_supervised!({Address, boot: false})
    hostname = "symphony.tp.dev.br"
    waiting = %{"result" => "moving", "waiting" => [%{"id" => host_id, "name" => "linux-vm"}]}
    consumers = %{"github" => %{"result" => "moved"}, "linear" => %{"result" => "moved"}, "hosts" => waiting}

    {:ok, address, _events} =
      Store.write(fn ->
        attrs = %{via: "cloudflare", hostname: hostname, state: "active", port: 4000, checks: %{}, consumers: consumers}
        address = Entity.new(PublicAddress, attrs, DateTime.utc_now())
        :ok = Store.insert(PublicAddress, address)
        {:ok, address, []}
      end)

    # At another name (the loopback) it hasn't moved; at the address's name it has.
    client = open!(port, credential)
    wait_until(fn -> CommandStream.connected?(host_id) end)
    :sys.get_state(Address)
    assert %{consumers: %{"hosts" => ^waiting}} = Store.read(fn -> Store.get(PublicAddress, address.id) end)
    :gen_tcp.close(elem(client, 0))

    _client = open!(port, credential, host: hostname)
    wait_until(fn -> match?(%{consumers: %{"hosts" => %{"result" => "moved"}}}, Store.read(fn -> Store.get(PublicAddress, address.id) end)) end)
  end

  test "a host is reached at the name and port of its Host header: a Funnel port of the address counts", %{port: port, host_id: host_id, credential: credential} do
    unless Process.whereis(Address), do: start_supervised!({Address, boot: false})
    waiting = %{"result" => "moving", "waiting" => [%{"id" => host_id, "name" => "linux-vm"}]}
    consumers = %{"github" => %{"result" => "moved"}, "linear" => %{"result" => "moved"}, "hosts" => waiting}

    {:ok, address, _events} =
      Store.write(fn ->
        attrs = %{via: "tailscale", hostname: "mac.ts.net:8443", paths: %{"/agent" => 10_000}, state: "active", port: 4000}
        attrs = Map.merge(attrs, %{checks: %{}, consumers: consumers})
        address = Entity.new(PublicAddress, attrs, DateTime.utc_now())
        :ok = Store.insert(PublicAddress, address)
        {:ok, address, []}
      end)

    # The name alone is port 443: not one of the address's.
    client = open!(port, credential, host: "mac.ts.net")
    wait_until(fn -> CommandStream.connected?(host_id) end)
    :sys.get_state(Address)
    assert %{consumers: %{"hosts" => ^waiting}} = Store.read(fn -> Store.get(PublicAddress, address.id) end)
    :gen_tcp.close(elem(client, 0))

    _client = open!(port, credential, host: "MAC.ts.net:10000")
    wait_until(fn -> match?(%{consumers: %{"hosts" => %{"result" => "moved"}}}, Store.read(fn -> Store.get(PublicAddress, address.id) end)) end)
  end

  test "the reached address drops 443, keeps another port, and falls back to the connection's host" do
    # Plug sets the Host header only through the adapter.
    reached = fn headers -> %{Phoenix.ConnTest.build_conn() | req_headers: headers} end
    assert SymphonyElixirWeb.AgentCommandStreamController.reached_at(reached.([{"host", "s.tp.dev.br:443"}])) == "s.tp.dev.br"
    assert SymphonyElixirWeb.AgentCommandStreamController.reached_at(reached.([{"host", "192.168.1.5:4443"}])) == "192.168.1.5:4443"
    conn = %{Phoenix.ConnTest.build_conn() | req_headers: []}
    assert SymphonyElixirWeb.AgentCommandStreamController.reached_at(conn) == conn.host

    # A tailnet name: through Funnel (its header) it is the public address; over the tailnet it isn't.
    funnel = [{"host", "mac.tail1234.ts.net:8443"}, {"tailscale-funnel-request", "?1"}]
    assert SymphonyElixirWeb.AgentCommandStreamController.reached_at(reached.(funnel)) == "mac.tail1234.ts.net:8443"
    assert SymphonyElixirWeb.AgentCommandStreamController.reached_at(reached.([{"host", "mac.tail1234.ts.net"}])) == "tailnet:mac.tail1234.ts.net"
  end

  defp open!(port, credential, headers \\ []) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {host, headers} = Keyword.pop(headers, :host, "127.0.0.1")
    extra = Enum.map_join(headers, fn {key, value} -> "#{key}: #{value}\r\n" end)

    :ok =
      :gen_tcp.send(
        socket,
        "GET /agent/commands HTTP/1.1\r\nhost: #{host}\r\naccept: text/event-stream\r\nauthorization: Bearer #{credential}\r\n#{extra}\r\n"
      )

    [headers, body] = socket |> recv_until!("\r\n\r\n", 5_000) |> String.split("\r\n\r\n", parts: 2)
    assert headers =~ "HTTP/1.1 200"
    assert headers =~ ~r/content-type: text\/event-stream(\r|$)/i
    assert headers =~ ~r/cache-control: no-cache/i
    {socket, body}
  end

  # A stream `open!/3` opened reads on from what came after its headers.
  defp recv_until!({socket, body}, pattern, timeout), do: recv_until!(socket, pattern, body, System.monotonic_time(:millisecond) + timeout)
  defp recv_until!(socket, pattern, timeout), do: recv_until!(socket, pattern, "", System.monotonic_time(:millisecond) + timeout)

  defp recv_until!(socket, pattern, buffer, deadline) do
    if String.contains?(buffer, pattern) do
      buffer
    else
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      case :gen_tcp.recv(socket, 0, remaining) do
        {:ok, data} -> recv_until!(socket, pattern, buffer <> data, deadline)
        {:error, reason} -> flunk("no #{inspect(pattern)} on the stream (#{inspect(reason)}), got: #{inspect(buffer)}")
      end
    end
  end

  defp commands(buffer) do
    ~r/^data: (.*)$/m
    |> Regex.scan(buffer, capture: :all_but_first)
    |> Enum.map(fn [json] -> Jason.decode!(json) end)
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition never held")
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end
end
