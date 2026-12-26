defmodule SymphonyElixirWeb.StreamControllerTest do
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest

  alias SymphonyElixir.{DirectorQueue, Pauses, Questions, TicketEvents, TransitionGuard}
  alias SymphonyElixirWeb.{ControlApiController, ObservabilityPubSub, StreamController}

  @endpoint SymphonyElixirWeb.Endpoint
  @repo_key "repo-a"
  @issue_id "issue-1"
  # A short shutdown timeout: the streams a test leaves open would hold the server's stop.
  @server [plug: @endpoint, scheme: :http, ip: :loopback, port: 0, thousand_island_options: [shutdown_timeout: 10]]

  defmodule StubOrchestrator do
    use GenServer

    def start_link(reply), do: GenServer.start_link(__MODULE__, reply)

    @impl true
    def init(reply), do: {:ok, reply}

    @impl true
    def handle_call(_msg, _from, reply), do: {:reply, reply, reply}
  end

  # The stream never ends on its own, so it is read over a real socket from a server on a free port.
  setup do
    :ok = RunStore.clear()
    previous_keep_alive = Application.get_env(:symphony_elixir, :stream_keep_alive_ms)

    on_exit(fn ->
      case previous_keep_alive do
        nil -> Application.delete_env(:symphony_elixir, :stream_keep_alive_ms)
        value -> Application.put_env(:symphony_elixir, :stream_keep_alive_ms, value)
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
    :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: @issue_id, issue_identifier: "TP-1"})
    {:ok, port: port}
  end

  test "an event written to a ticket reaches a connected client within a second", %{port: port} do
    client = open!(port)

    {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "live"})
    started = System.monotonic_time(:millisecond)
    buffer = recv_until!(client, "id: #{event.id}\n", 1_000)
    assert System.monotonic_time(:millisecond) - started < 1_000

    assert [notice] = notices(buffer)

    assert notice == %{
             "repo_key" => @repo_key,
             "issue_id" => @issue_id,
             "issue_identifier" => "TP-1",
             "event_id" => event.id,
             "type" => "note",
             "at" => DateTime.to_iso8601(event.at)
           }

    assert buffer =~ "event: ticket\nid: #{event.id}\ndata: {"
  end

  @tag :tmp_dir
  test "the Director's stop of a running ticket sends a notice naming that ticket", %{port: port, tmp_dir: tmp_dir} do
    client = open!(port)
    stopped = %{stopped: true, issue_id: @issue_id, issue_identifier: "TP-1", repo_key: @repo_key, session_id: "s-1"}
    {:ok, orchestrator} = StubOrchestrator.start_link({:ok, stopped})
    params = %{"issue_identifier" => "TP-1"}

    conn =
      build_conn(:post, "/api/v1/control/stop", params)
      |> Phoenix.Controller.put_view(SymphonyElixirWeb.ErrorJSON)
      |> Plug.Conn.assign(:orchestrator, orchestrator)
      |> Plug.Conn.assign(:audit_log, dir: tmp_dir)
      |> Map.merge(%{params: params, body_params: params})
      |> ControlApiController.stop(params)

    assert conn.status == 200
    buffer = recv_until!(client, "\"type\":\"person.action\"", 1_000)
    assert [%{"issue_identifier" => "TP-1", "issue_id" => @issue_id, "type" => "person.action"}] = notices(buffer)
  end

  test "a pause or question change on the record sends the ticket's notice within a second (TP-1242)", %{port: port} do
    client = open!(port, "?issue_identifier=TP-1")
    ticket = {:ticket, @repo_key, @issue_id}

    started = System.monotonic_time(:millisecond)
    {:ok, _pause} = Pauses.set(ticket, Pauses.ticket_reason(:dependency, "TP-9"))
    buffer = recv_until!(client, "\"type\":\"pause.set\"", 1_000)
    assert System.monotonic_time(:millisecond) - started < 1_000
    assert [%{"issue_identifier" => "TP-1", "issue_id" => @issue_id, "type" => "pause.set"}] = notices(buffer)

    started = System.monotonic_time(:millisecond)
    {:ok, question} = Questions.ask(ticket, TransitionGuard.block_report_question("TP-1"))
    buffer = recv_until!(client, "\"type\":\"question.asked\"", 1_000)
    assert System.monotonic_time(:millisecond) - started < 1_000
    assert "question.asked" in Enum.map(notices(buffer), & &1["type"])

    started = System.monotonic_time(:millisecond)
    {:ok, _answered} = Questions.answer(ticket, question.id, "1")
    buffer = recv_until!(client, "\"type\":\"question.answered\"", 1_000)
    assert System.monotonic_time(:millisecond) - started < 1_000
    assert "question.answered" in Enum.map(notices(buffer), & &1["type"])
  end

  test "repo_key and issue_identifier keep only that ticket's notices", %{port: port} do
    :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: "issue-2", issue_identifier: "TP-2"})
    :ok = RunStore.put_ticket_state(%{repo_key: "repo-b", issue_id: "issue-b", issue_identifier: "TP-1"})
    filtered = open!(port, "?repo_key=#{@repo_key}&issue_identifier=TP-1")
    everything = open!(port, "?repo_key=%20&issue_identifier=")

    {:ok, other_ticket} = TicketEvents.record(@repo_key, "issue-2", "note", %{text: "other ticket"})
    {:ok, other_repo} = TicketEvents.record("repo-b", "issue-b", "note", %{text: "other repo"})
    {:ok, wanted} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "wanted"})

    # Notices reach the stream in the order they were written, so the earlier ones came first if at all.
    assert [%{"event_id" => event_id}] = filtered |> recv_until!("id: #{wanted.id}\n", 1_000) |> notices()
    assert event_id == wanted.id

    assert everything |> recv_until!("id: #{wanted.id}\n", 1_000) |> notices() |> Enum.map(& &1["event_id"]) ==
             [other_ticket.id, other_repo.id, wanted.id]
  end

  @tag :tmp_dir
  test "TP-1629: a queue move and a slot count change send a queue notice to every stream within a second; ticket notices are unchanged",
       %{port: port, tmp_dir: tmp_dir} do
    :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: "issue-2", issue_identifier: "TP-2", phase: "Todo"})
    :ok = RunStore.update_ticket_state(@issue_id, %{phase: "Todo"})
    file = Path.join(tmp_dir, "symphony.yml")
    File.write!(file, "execution:\n  concurrency:\n    max_total: 2\n")
    # The queue is global: a stream kept to another ticket gets its notices too.
    filtered = open!(port, "?repo_key=other&issue_identifier=TP-9")
    everything = open!(port)

    started = System.monotonic_time(:millisecond)
    {:ok, _moved} = DirectorQueue.move("TP-2", :top, orchestrator: :no_orchestrator)

    for client <- [filtered, everything] do
      buffer = recv_until!(client, "\"change\":\"order\"", 1_000)
      assert System.monotonic_time(:millisecond) - started < 1_000
      assert buffer =~ "event: queue\ndata: {"
      assert [%{"change" => "order", "issue_id" => "issue-2", "issue_identifier" => "TP-2", "at" => at}] = notices(buffer)
      assert {:ok, _at, 0} = DateTime.from_iso8601(at)
    end

    started = System.monotonic_time(:millisecond)
    {:ok, _slots} = DirectorQueue.set_slots(3, file: file, orchestrator: :no_orchestrator)

    for client <- [filtered, everything] do
      buffer = recv_until!(client, "\"change\":\"slots\"", 1_000)
      assert System.monotonic_time(:millisecond) - started < 1_000
      assert [%{"change" => "slots", "count" => 3}] = notices(buffer)
    end

    # A refused write sends none; a ticket's notice still comes as it always did.
    {:error, {:invalid, _message}} = DirectorQueue.set_slots(9, file: file, orchestrator: :no_orchestrator)
    {:ok, event} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "live"})
    buffer = recv_until!(everything, "id: #{event.id}\n", 1_000)
    refute buffer =~ "event: queue"
    assert buffer =~ "event: ticket\nid: #{event.id}\ndata: {"
    assert [%{"event_id" => event_id, "type" => "note", "issue_identifier" => "TP-1"}] = notices(buffer)
    assert event_id == event.id
  end

  test "TP-1638: a ticket done in its slot, the slot passed to an epic's next sub-ticket and a slot freed each reach every stream as sent",
       %{port: port} do
    client = open!(port, "?issue_identifier=TP-9")

    notices = [
      %{issue_id: "a", issue_identifier: "MT-A", by: "done", slot: 1, freed: false, held_by: "MT-E"},
      %{issue_id: "b", issue_identifier: "MT-B", by: "pass", slot: 1, through: "MT-E"},
      %{issue_id: "h", issue_identifier: "MT-H", by: "done", slot: 2, freed: true},
      %{issue_id: "t", issue_identifier: "MT-T", by: "take", slot: 2}
    ]

    for notice <- notices, do: ObservabilityPubSub.broadcast_queue_change("slots", notice)

    buffer = recv_until!(client, "\"issue_identifier\":\"MT-T\"", 1_000)

    assert [
             %{"change" => "slots", "by" => "done", "issue_identifier" => "MT-A", "freed" => false, "held_by" => "MT-E", "slot" => 1},
             %{"change" => "slots", "by" => "pass", "issue_identifier" => "MT-B", "through" => "MT-E", "slot" => 1},
             %{"change" => "slots", "by" => "done", "issue_identifier" => "MT-H", "freed" => true, "slot" => 2},
             %{"change" => "slots", "by" => "take", "issue_identifier" => "MT-T", "slot" => 2}
           ] = notices(buffer)
  end

  test "an idle stream stays open with a keep-alive line at the interval", %{port: port} do
    assert StreamController.keep_alive_ms() == 15_000
    Application.put_env(:symphony_elixir, :stream_keep_alive_ms, 200)
    client = open!(port)
    opened = System.monotonic_time(:millisecond)

    first = recv_until!(client, ": keep-alive\n\n", 5_000)
    assert System.monotonic_time(:millisecond) - opened >= 150
    second = recv_until!(client, ": keep-alive\n\n", 5_000)
    assert System.monotonic_time(:millisecond) - opened >= 350

    assert notices(first <> second) == []
  end

  test "a client that goes away ends the response and leaves no subscriber", %{port: port} do
    Application.put_env(:symphony_elixir, :stream_keep_alive_ms, 20)
    # The stream of the test before this one may still be on its way out when this one opens.
    earlier = subscribers(ObservabilityPubSub.ticket_events_topic())
    client = open!(port)
    recv_until!(client, ": keep-alive\n\n", 5_000)

    assert [stream] = subscribers(ObservabilityPubSub.ticket_events_topic()) -- earlier
    assert stream in subscribers(ObservabilityPubSub.queue_topic())
    ref = Process.monitor(stream)
    :ok = :gen_tcp.close(client)

    assert_receive {:DOWN, ^ref, :process, ^stream, _reason}, 5_000
    refute stream in subscribers(ObservabilityPubSub.ticket_events_topic())
    refute stream in subscribers(ObservabilityPubSub.queue_topic())
  end

  defp subscribers(topic), do: for({pid, _value} <- Registry.lookup(SymphonyElixir.PubSub, topic), do: pid)

  test "other methods are not allowed" do
    assert %{"error" => %{"code" => "method_not_allowed"}} = json_response(post(build_conn(), "/api/v1/stream"), 405)
  end

  # Opens the stream and reads past its response headers.
  defp open!(port, query \\ "") do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, "GET /api/v1/stream#{query} HTTP/1.1\r\nhost: 127.0.0.1\r\naccept: text/event-stream\r\n\r\n")
    headers = recv_until!(socket, "\r\n\r\n", 5_000)
    assert headers =~ "HTTP/1.1 200"
    assert headers =~ ~r/content-type: text\/event-stream\r\n/i
    assert headers =~ ~r/cache-control: no-cache/i
    socket
  end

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

  defp notices(buffer) do
    ~r/^data: (.*)$/m
    |> Regex.scan(buffer, capture: :all_but_first)
    |> Enum.map(fn [json] -> Jason.decode!(json) end)
  end
end
