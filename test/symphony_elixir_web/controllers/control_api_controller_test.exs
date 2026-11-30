defmodule SymphonyElixirWeb.ControlApiControllerTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias SymphonyElixir.{AuditLog, RunStore}
  alias SymphonyElixir.TicketEvents.Brief
  alias SymphonyElixirWeb.{ControlApiController, Router}

  defmodule StubOrchestrator do
    use GenServer

    def start_link(replies), do: GenServer.start_link(__MODULE__, replies)

    @impl true
    def init(replies), do: {:ok, replies}

    @impl true
    def handle_call(msg, _from, %{calls: calls, replies: [reply | rest]} = state) do
      {:reply, reply, %{state | calls: calls ++ [msg], replies: rest}}
    end

    def handle_call(msg, _from, %{calls: calls, replies: []} = state) do
      {:reply, {:error, :no_canned_reply}, %{state | calls: calls ++ [msg]}}
    end
  end

  defp start_stub(replies) do
    {:ok, pid} = GenServer.start_link(StubOrchestrator, %{calls: [], replies: replies})
    pid
  end

  defp calls(pid), do: :sys.get_state(pid).calls

  defp build_conn(method, path, params \\ %{}) do
    body = if params == %{}, do: "", else: Jason.encode!(params)

    conn(method, path, body)
    |> put_req_header("content-type", "application/json")
    |> Map.put(:body_params, params)
    |> Map.put(:params, params)
  end

  defp send_to(conn, action, orchestrator_pid, params) do
    conn
    |> Phoenix.Controller.put_view(SymphonyElixirWeb.ErrorJSON)
    |> Plug.Conn.assign(:orchestrator, orchestrator_pid)
    |> Map.put(:params, params)
    |> Map.put(:body_params, params)
    |> then(&apply(ControlApiController, action, [&1, params]))
  end

  defp json_body(conn), do: Jason.decode!(conn.resp_body)

  test "POST /control/pause returns the orchestrator payload" do
    pid = start_stub([{:ok, %{paused: true, reason: "deploy window"}}])

    conn =
      build_conn(:post, "/api/v1/control/pause", %{"reason" => "deploy window"})
      |> send_to(:pause, pid, %{"reason" => "deploy window"})

    assert conn.status == 200
    assert json_body(conn) == %{"paused" => true, "reason" => "deploy window"}
    assert calls(pid) == [{:pause_dispatch, "deploy window"}]
  end

  test "POST /control/pause returns Symphony's pause with its reasons, as the menu bar app reads it" do
    update = %{kind: :build, waits_on: %{version: "0.0.1.42"}, text: "updating to v0.0.1.42", set_at: ~U[2026-10-30 12:00:00Z]}
    pause = SymphonyElixir.Pauses.normalize(%{subject: :symphony, reasons: [update]})
    pid = start_stub([{:ok, SymphonyElixir.Pauses.dispatch_status(pause)}])

    conn = send_to(build_conn(:post, "/api/v1/control/pause"), :pause, pid, %{"reason" => "updating to v0.0.1.42"})

    assert json_body(conn) == %{
             "paused" => true,
             "reason" => "updating to v0.0.1.42",
             "paused_at" => "2026-10-30T12:00:00Z",
             "reasons" => [%{"kind" => "build", "text" => "updating to v0.0.1.42", "since" => "2026-10-30T12:00:00Z", "waits_on" => %{"version" => "0.0.1.42"}}]
           }

    assert calls(pid) == [{:pause_dispatch, "updating to v0.0.1.42"}]
  end

  test "POST /control/pause accepts a missing reason" do
    pid = start_stub([{:ok, %{paused: true}}])

    conn = send_to(build_conn(:post, "/api/v1/control/pause"), :pause, pid, %{})

    assert conn.status == 200
    assert calls(pid) == [{:pause_dispatch, nil}]
  end

  test "POST /control/resume calls resume_dispatch" do
    pid = start_stub([{:ok, %{paused: false}}])

    conn = send_to(build_conn(:post, "/api/v1/control/resume"), :resume, pid, %{})

    assert conn.status == 200
    assert calls(pid) == [:resume_dispatch]
  end

  test "POST /control/resume with kind build and a version lifts only that update's pause" do
    person = %{kind: :person, waits_on: %{action: "unblock"}, text: "Agent tools crash in this build", set_at: ~U[2026-11-17 12:00:00Z]}
    pause = SymphonyElixir.Pauses.normalize(%{subject: :symphony, reasons: [person]})
    pid = start_stub([{:ok, SymphonyElixir.Pauses.dispatch_status(pause)}])
    params = %{"kind" => "build", "version" => " 0.0.1.956 "}

    conn = send_to(build_conn(:post, "/api/v1/control/resume", params), :resume, pid, params)

    assert conn.status == 200
    assert %{"paused" => true, "reason" => "Agent tools crash in this build"} = json_body(conn)
    assert calls(pid) == [{:resume_dispatch, {:build, "0.0.1.956"}}]
  end

  test "POST /control/update_ready tells Symphony the update is ready and answers with it as the state reports it" do
    window = %{version: "0.0.1.1056", phase: :waiting, ready_at: ~U[2026-11-21 14:17:02Z], holding_since: nil}
    pid = start_stub([{:ok, window}])
    params = %{"version" => " 0.0.1.1056 "}

    conn = send_to(build_conn(:post, "/api/v1/control/update_ready", params), :update_ready, pid, params)

    assert conn.status == 200
    assert json_body(conn) == %{"version" => "0.0.1.1056", "phase" => "waiting", "ready_at" => "2026-11-21T14:17:02Z", "holding_since" => nil}
    assert calls(pid) == [{:update_ready, "0.0.1.1056"}]
  end

  test "POST /control/update_ready refuses a missing version and one that isn't a release's" do
    pid = start_stub([])

    conn = send_to(build_conn(:post, "/api/v1/control/update_ready"), :update_ready, pid, %{})
    assert conn.status == 422
    assert json_body(conn)["error"]["code"] == "invalid_update"

    conn = send_to(build_conn(:post, "/api/v1/control/update_ready"), :update_ready, pid, %{"version" => "latest"})
    assert conn.status == 422
    assert json_body(conn)["error"]["message"] =~ "not latest"
    assert calls(pid) == []
  end

  # c9 (TP-1590): the app stops Symphony only once it is handed over, never with a Conductor turn mid-run.
  test "POST /control/handover waits while a Conductor turn runs and is given once none does" do
    gate = start_supervised!({SymphonyElixir.ConductorGate, name: :"handover-gate-#{System.unique_integer([:positive])}"})
    handover = fn -> build_conn(:post, "/api/v1/control/handover") |> Plug.Conn.assign(:conductor_gate, gate) |> send_to(:handover, self(), %{}) end

    test = self()
    turn = spawn(fn -> SymphonyElixir.ConductorGate.run(gate, fn -> send(test, :entered) && receive(do: (:end -> :ok)) end) && send(test, :left) end)
    assert_receive :entered

    conn = handover.()
    assert conn.status == 409
    assert %{"handover" => false, "conductor_runs" => 1, "error" => %{"code" => "conductor_running", "message" => "1 Conductor run is still running"}} = json_body(conn)

    send(turn, :end)
    assert_receive :left
    conn = handover.()
    assert conn.status == 200
    assert json_body(conn) == %{"handover" => true, "conductor_runs" => 0}
    assert SymphonyElixir.ConductorGate.enter(gate) == :closed
  end

  test "POST /control/handover names several Conductor runs" do
    gate = start_supervised!({SymphonyElixir.ConductorGate, name: :"handover-gate-#{System.unique_integer([:positive])}"})
    test = self()

    turns =
      for _n <- 1..2 do
        spawn(fn -> SymphonyElixir.ConductorGate.run(gate, fn -> send(test, :entered) && receive(do: (:end -> :ok)) end) end)
      end

    assert_receive :entered
    assert_receive :entered

    conn = build_conn(:post, "/api/v1/control/handover") |> Plug.Conn.assign(:conductor_gate, gate) |> send_to(:handover, self(), %{})
    assert json_body(conn)["error"]["message"] == "2 Conductor runs are still running"
    Enum.each(turns, &send(&1, :end))
  end

  test "POST /control/resume with kind person lifts only the Director's pause" do
    pid = start_stub([{:ok, %{paused: false}}])
    params = %{"kind" => "person"}

    conn = send_to(build_conn(:post, "/api/v1/control/resume", params), :resume, pid, params)

    assert conn.status == 200
    assert calls(pid) == [{:resume_dispatch, :person}]
  end

  test "POST /control/resume refuses a build without its version and a kind it can't lift" do
    pid = start_stub([])

    conn = send_to(build_conn(:post, "/api/v1/control/resume"), :resume, pid, %{"kind" => "build"})
    assert conn.status == 422
    assert json_body(conn)["error"]["code"] == "invalid_resume"

    conn = send_to(build_conn(:post, "/api/v1/control/resume"), :resume, pid, %{"kind" => "environment"})
    assert conn.status == 422
    assert json_body(conn)["error"]["message"] == "Resume lifts a pause of kind build or person, not environment"
    assert calls(pid) == []
  end

  test "POST /control/resume with only a usage limit's reason answers 409 nothing_to_resume, naming it" do
    limit = %{kind: :environment, text: "Claude's 5-hour limit until 20:02 UTC-3", since: ~U[2026-11-11 20:03:00Z], waits_on: %{condition: "usage_limit:anthropic:all"}}
    pid = start_stub([{:error, {:nothing_to_resume, [limit]}}])

    conn = send_to(build_conn(:post, "/api/v1/control/resume"), :resume, pid, %{})

    assert conn.status == 409

    assert json_body(conn)["error"] == %{
             "code" => "nothing_to_resume",
             "message" =>
               "Nothing to resume: no pause of yours or an update's holds Symphony. It waits on Claude's 5-hour limit until 20:02 UTC-3. " <>
                 "Try Now checks a usage limit before its reset.",
             "reasons" => [
               %{
                 "kind" => "environment",
                 "text" => "Claude's 5-hour limit until 20:02 UTC-3",
                 "since" => "2026-11-11T20:03:00Z",
                 "waits_on" => %{"condition" => "usage_limit:anthropic:all"}
               }
             ]
           }

    assert calls(pid) == [:resume_dispatch]
  end

  test "POST /control/resume names an environment's reason without offering Try Now" do
    pid = start_stub([{:error, {:nothing_to_resume, [%{kind: :environment, text: nil, waits_on: %{condition: "github_down"}}]}}])

    conn = send_to(build_conn(:post, "/api/v1/control/resume"), :resume, pid, %{})

    assert conn.status == 409
    assert json_body(conn)["error"]["message"] == "Nothing to resume: no pause of yours or an update's holds Symphony."
  end

  test "POST /control/resume with a condition is Try Now on that usage limit" do
    pid = start_stub([{:ok, %{paused: false, usage_limit: %{phase: :canary}}}])
    params = %{"condition" => "usage_limit:anthropic:all"}

    conn = send_to(build_conn(:post, "/api/v1/control/resume", params), :resume, pid, params)

    assert conn.status == 200
    assert json_body(conn) == %{"paused" => false, "usage_limit" => %{"phase" => "canary"}}
    assert calls(pid) == [{:try_usage_limit_now, "usage_limit:anthropic:all"}]
  end

  test "POST /control/resume with a condition no hold waits on is 404, and a headroom hold's is 409" do
    pid = start_stub([{:error, {:usage_limit_not_found, "usage_limit:openai:all"}}, {:error, {:usage_limit_headroom, "usage_limit:anthropic:all"}}])

    conn = send_to(build_conn(:post, "/api/v1/control/resume"), :resume, pid, %{"condition" => "usage_limit:openai:all"})
    assert conn.status == 404
    assert json_body(conn)["error"]["code"] == "usage_limit_not_found"

    conn = send_to(build_conn(:post, "/api/v1/control/resume"), :resume, pid, %{"condition" => " usage_limit:anthropic:all "})
    assert conn.status == 409
    assert json_body(conn)["error"]["code"] == "usage_limit_headroom"
    assert calls(pid) == [{:try_usage_limit_now, "usage_limit:openai:all"}, {:try_usage_limit_now, "usage_limit:anthropic:all"}]
  end

  test "POST /control/force is no longer a route, and the controller has no force action" do
    assert %{route: "/*path", plug_opts: :not_found} =
             Phoenix.Router.route_info(SymphonyElixirWeb.Router, "POST", "/api/v1/control/force", "localhost")

    Code.ensure_loaded!(SymphonyElixirWeb.ControlApiController)
    refute function_exported?(SymphonyElixirWeb.ControlApiController, :force, 2)
  end

  test "POST /control/stop requires issue_identifier" do
    pid = start_stub([])

    conn = send_to(build_conn(:post, "/api/v1/control/stop"), :stop, pid, %{})

    assert conn.status == 422
    assert json_body(conn)["error"]["code"] == "invalid_request"
    assert calls(pid) == []
  end

  test "POST /control/stop forwards the issue identifier" do
    pid = start_stub([{:ok, %{stopped: "ACME-123"}}])

    conn =
      send_to(
        build_conn(:post, "/api/v1/control/stop", %{"issue_identifier" => "ACME-123"}),
        :stop,
        pid,
        %{"issue_identifier" => "ACME-123"}
      )

    assert conn.status == 200
    assert calls(pid) == [{:stop_running, "ACME-123", [free_slot: true]}]
  end

  describe "POST /control/stop audit record" do
    @describetag :tmp_dir

    defp stop_with_audit(reply, audit_dir) do
      pid = start_stub([reply])

      build_conn(:post, "/api/v1/control/stop", %{"issue_identifier" => "ACME-7"})
      |> Plug.Conn.assign(:audit_log, dir: audit_dir)
      |> send_to(:stop, pid, %{"issue_identifier" => "ACME-7"})
    end

    test "records run_stopped when a run stopped, and the Director's stop on the ticket's events", %{tmp_dir: tmp_dir} do
      issue_id = "issue-#{System.unique_integer([:positive])}"
      reply = {:ok, %{stopped: true, issue_id: issue_id, issue_identifier: "ACME-7", repo_key: "web", session_id: "s-7"}}

      conn = stop_with_audit(reply, tmp_dir)

      assert conn.status == 200
      assert json_body(conn) == %{"stopped" => true, "issue_id" => issue_id, "issue_identifier" => "ACME-7", "repo_key" => "web", "session_id" => "s-7"}
      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "run_stopped")

      assert [%{"issue_id" => ^issue_id, "issue_identifier" => "ACME-7", "repo_key" => "web", "session_id" => "s-7"}] =
               Enum.to_list(stream)

      assert [%{type: "person.action", payload: %{action: "stop"}, actor: %{kind: :person, name: "the Director"}} = event] =
               RunStore.list_ticket_events(issue_id, [])

      assert event.summary.title == "The Director stopped the run"
    end

    test "records nothing when no run was stopped", %{tmp_dir: tmp_dir} do
      conn = stop_with_audit({:ok, %{stopped: false, issue_id: "ACME-7"}}, tmp_dir)

      assert conn.status == 200
      {:ok, stream} = AuditLog.query(dir: tmp_dir)
      assert Enum.to_list(stream) == []
      assert RunStore.list_ticket_events("ACME-7", []) == []
    end

    test "still answers when the record can't be written", %{tmp_dir: tmp_dir} do
      blocker = Path.join(tmp_dir, "blocker")
      File.write!(blocker, "")
      issue_id = "issue-#{System.unique_integer([:positive])}"
      reply = {:ok, %{stopped: true, issue_id: issue_id, issue_identifier: "ACME-7", session_id: "s-7"}}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn = stop_with_audit(reply, Path.join(blocker, "audit"))
          assert conn.status == 200
        end)

      assert log =~ "Failed to record run_stopped audit event: issue_identifier=ACME-7"
    end

    test "still answers, with the audit record, when the event can't be written", %{tmp_dir: tmp_dir} do
      reply = {:ok, %{stopped: true, issue_id: "issue-7", issue_identifier: "ACME-7", repo_key: "  ", session_id: "s-7"}}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn = stop_with_audit(reply, tmp_dir)
          assert conn.status == 200
        end)

      assert log =~ "Failed to record the person.action event on issue_id=issue-7"
      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "run_stopped")
      assert [%{"issue_id" => "issue-7"}] = Enum.to_list(stream)
    end
  end

  describe "POST /control/note" do
    @describetag :tmp_dir

    setup do
      n = System.unique_integer([:positive])
      ticket = %{repo_key: "notes-#{n}", issue_id: "issue-#{n}", issue_identifier: "SHOP-#{n}"}
      :ok = RunStore.put_ticket_state(ticket)
      %{ticket: ticket}
    end

    defp post_note(params, audit_dir) do
      build_conn(:post, "/api/v1/control/note", params)
      |> Plug.Conn.assign(:audit_log, dir: audit_dir)
      |> send_to(:note, start_stub([]), params)
    end

    defp note_params(ticket, text), do: %{"repo_key" => ticket.repo_key, "issue_identifier" => ticket.issue_identifier, "text" => text}

    defp audit_records(dir) do
      {:ok, stream} = AuditLog.query(dir: dir, event_type: "director_note")
      Enum.to_list(stream)
    end

    test "records each message as its own event, answers it as the feed shows it, and the ticket summary lists it under Messages",
         %{ticket: ticket, tmp_dir: tmp_dir} do
      conn = post_note(note_params(ticket, "  Keep the export button where it is.\n"), tmp_dir)

      assert conn.status == 200

      assert %{"event" => %{"id" => event_id, "type" => "message.sent", "actor" => %{"kind" => "person", "name" => "the Director"}} = event} =
               json_body(conn)

      assert event["payload"] == %{"text" => "Keep the export button where it is."}
      assert event["summary"] == %{"title" => "You wrote", "detail" => "Keep the export button where it is."}
      assert event["read"] == nil

      assert [%{id: ^event_id, type: "message.sent", actor: %{kind: :person, name: "the Director"}}] =
               RunStore.list_ticket_events(ticket.issue_id, [])

      assert [%{"event_id" => ^event_id, "issue_identifier" => identifier, "repo_key" => repo_key, "text" => "Keep the export button where it is."}] =
               audit_records(tmp_dir)

      assert {identifier, repo_key} == {ticket.issue_identifier, ticket.repo_key}

      # A second message is a second event: none replaces the first.
      assert post_note(note_params(ticket, "And the colour."), tmp_dir).status == 200

      assert ticket.issue_id |> RunStore.list_ticket_events([]) |> Enum.map(&{&1.type, &1.payload.text}) == [
               {"message.sent", "Keep the export button where it is."},
               {"message.sent", "And the colour."}
             ]

      # Later runs read them in the summary of the ticket's history.
      assert {:ok, %{text: text}} = Brief.render(ticket.issue_id)
      assert text =~ ~r/Messages \(2\):\n- \S+, the Director wrote \(not read by a run yet\): Keep the export button where it is\.\n/
    end

    test "POST /control/message is the same call, and on a groomed ticket it starts the Conductor's turn", %{ticket: ticket, tmp_dir: tmp_dir} do
      assert Phoenix.Router.route_info(SymphonyElixirWeb.Router, "POST", "/api/v1/control/message", "localhost").plug_opts == :message
      assert Phoenix.Router.route_info(SymphonyElixirWeb.Router, "POST", "/api/v1/control/note", "localhost").plug_opts == :note
      test = self()
      on = %SymphonyElixir.Config.Schema.Conductor{enabled: true}
      no_grooming = %{on | junctions: on.junctions -- ["grooming"]}

      post_message = fn text, settings ->
        build_conn(:post, "/api/v1/control/message", note_params(ticket, text))
        |> Plug.Conn.assign(:audit_log, dir: tmp_dir)
        |> Plug.Conn.assign(:conductor_message, settings: settings, start: fn _task -> send(test, :conductor_started) end)
        |> send_to(:message, start_stub([]), note_params(ticket, text))
      end

      # No plan yet and Grooming off: the next run reads the message, and no turn starts.
      conn = post_message.("Keep the export button.", no_grooming)
      assert %{"event" => %{"type" => "message.sent", "payload" => %{"text" => "Keep the export button."}}} = json_body(conn)
      refute_received :conductor_started

      plan = %{shape: "single", layers: ["engine"], summary: "s", text: "t", size: %{tokens: 1, runs: 1}, reason: "Grooming", by: "grooming"}
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(ticket.repo_key, ticket.issue_id, Map.put(plan, :checks, [%{id: "c1", kind: "outcome", statement: "s", proof: "test"}]))

      conn = post_message.("And the colour.", on)
      assert conn.status == 200
      assert %{"event" => %{"type" => "message.sent", "read" => nil}} = json_body(conn)
      assert_received :conductor_started
      assert length(audit_records(tmp_dir)) == 2
    end

    # TP-1700 c6: a message through the control API is how a filed ticket's ask changes: it is
    # recorded, reaches the Conductor, and its answer records the message as the ask.
    test "POST /control/message reaches the Conductor, whose answer can make the message the ticket's ask", %{tmp_dir: tmp_dir} do
      n = System.unique_integer([:positive])
      ticket = %{repo_key: "default", issue_id: "issue-ask-#{n}", issue_identifier: "SHOP-A#{n}", phase: "In Progress", title: "Export"}
      :ok = RunStore.put_ticket_state(ticket)
      checks = [%{id: "c1", kind: "outcome", statement: "The button stays.", proof: "test"}]
      size = %{tokens: 1, runs: 1}
      plan = %{shape: "single", layers: ["engine"], summary: "s", text: "t", size: size, reason: "Grooming", by: "grooming", checks: checks}
      {:ok, _ask} = SymphonyElixir.TicketPlan.record_ask(ticket.repo_key, ticket.issue_id, "Keep the export button.")
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(ticket.repo_key, ticket.issue_id, plan)

      answered = %{
        "reason" => "The person wants the colour kept too.",
        "shape" => "single",
        "layers" => ["engine"],
        "summary" => "The button and its colour stay.",
        "text" => "t",
        "checks" => [%{"id" => "c1", "kind" => "outcome", "statement" => "The button stays.", "proof" => "test"}],
        "size" => %{"tokens" => 1, "runs" => 1}
      }

      reply = Jason.encode!(%{"update" => "Noted: the colour stays too.", "ask" => true, "plan" => answered})
      turn = fn _plan, _issue, _run_id, _prompt -> {:ok, [reply], 900} end
      on = %SymphonyElixir.Config.Schema.Conductor{enabled: true}
      params = note_params(ticket, "And keep its colour.")

      conn =
        build_conn(:post, "/api/v1/control/message", params)
        |> Plug.Conn.assign(:audit_log, dir: tmp_dir)
        |> Plug.Conn.assign(:conductor_message, settings: on, turn: turn, start: fn task -> task.() end, running: fn _id -> nil end)
        |> send_to(:message, start_stub([]), params)

      assert %{"event" => %{"id" => message_id, "type" => "message.sent"}} = json_body(conn)
      assert %{text: "And keep its colour.", source: "message"} = List.last(SymphonyElixir.TicketPlan.ask(ticket.issue_id))
      assert [%{parent: ^message_id}] = RunStore.list_ticket_events(ticket.issue_id, types: ["conductor.update"])
    end

    test "refuses empty and over-bound text with 400 and writes nothing", %{ticket: ticket, tmp_dir: tmp_dir} do
      for {text, message} <- [
            {"", "A note needs text"},
            {"   \n ", "A note needs text"},
            {nil, "A note needs text"},
            {42, "A note needs text"},
            {String.duplicate("é", 100_001), "A note holds at most 100,000 characters; this one has 100,001"}
          ] do
        conn = post_note(note_params(ticket, text), tmp_dir)

        assert conn.status == 400
        assert json_body(conn)["error"] == %{"code" => "invalid_note", "message" => message}
      end

      assert RunStore.list_ticket_events(ticket.issue_id, []) == []
      assert audit_records(tmp_dir) == []

      # A message is as long as an ask: the 5,296 characters of TP-1597's are one message, word for word,
      # and so is the bound itself.
      long = String.duplicate("é", 5_296)
      assert %{"event" => %{"payload" => %{"text" => ^long}}} = json_body(post_note(note_params(ticket, long), tmp_dir))
      assert post_note(note_params(ticket, String.duplicate("é", 100_000)), tmp_dir).status == 200
    end

    test "an unknown ticket is 404, and a request without the ticket is 422; neither writes", %{ticket: ticket, tmp_dir: tmp_dir} do
      conn = post_note(%{note_params(ticket, "Hello") | "issue_identifier" => "SHOP-0"}, tmp_dir)

      assert conn.status == 404
      assert json_body(conn)["error"] == %{"code" => "ticket_not_found", "message" => "No ticket SHOP-0 in #{ticket.repo_key}"}

      for params <- [%{"text" => "Hello"}, Map.delete(note_params(ticket, "Hello"), "repo_key"), %{note_params(ticket, "Hello") | "issue_identifier" => " "}] do
        conn = post_note(params, tmp_dir)
        assert conn.status == 422
        assert json_body(conn)["error"]["code"] == "invalid_request"
      end

      assert RunStore.list_ticket_events(ticket.issue_id, []) == []
      assert audit_records(tmp_dir) == []
    end

    test "is refused without the control token, like the other control routes", %{ticket: ticket} do
      for path <- ["/api/v1/control/note", "/api/v1/control/stop"] do
        conn =
          conn(:post, path, Jason.encode!(note_params(ticket, "Hello")))
          |> put_req_header("content-type", "application/json")
          |> Router.call(Router.init([]))

        assert conn.status == 401
      end

      assert RunStore.list_ticket_events(ticket.issue_id, []) == []
    end

    test "still answers the written note when its audit record can't be written", %{ticket: ticket, tmp_dir: tmp_dir} do
      blocker = Path.join(tmp_dir, "blocker")
      File.write!(blocker, "")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          conn = post_note(note_params(ticket, "Hello"), Path.join(blocker, "audit"))
          assert conn.status == 200
        end)

      assert log =~ "Failed to record director_note audit event: issue_identifier=#{ticket.issue_identifier}"
      assert [%{type: "message.sent"}] = RunStore.list_ticket_events(ticket.issue_id, [])
    end
  end

  describe "POST /control/repos/:repo_key/pause and resume (TP-1237)" do
    @describetag :tmp_dir

    defp repository_action(action, replies, params, audit_dir) do
      pid = start_stub(replies)

      conn =
        build_conn(:post, "/api/v1/control/repos/#{params["repo_key"]}/#{action}", params)
        |> Plug.Conn.assign(:audit_log, dir: audit_dir)
        |> send_to(:"#{action}_repository", pid, params)

      {conn, calls(pid)}
    end

    defp repository_pause(text) do
      reason = %{kind: :person, waits_on: %{action: "unblock"}, text: text, set_by: %{kind: :person, name: "Director"}, set_at: ~U[2026-10-30 12:00:00Z]}
      SymphonyElixir.Pauses.normalize(%{subject: {:repository, "hub"}, reasons: [reason]})
    end

    test "pause writes the Director's reason on the repository, answers its pause and records it", %{tmp_dir: tmp_dir} do
      reply = {:ok, %{repo_key: "hub", pause: repository_pause("focusing on Symphony this week")}}
      params = %{"repo_key" => "hub", "reason" => " focusing on Symphony this week "}

      {conn, calls} = repository_action("pause", [reply], params, tmp_dir)

      assert conn.status == 200
      assert calls == [{:pause_repository, "hub", "focusing on Symphony this week"}]

      assert %{
               "repository" => %{
                 "repo_key" => "hub",
                 "paused" => true,
                 "pause" => %{"since" => "2026-10-30T12:00:00Z", "reasons" => [%{"kind" => "person", "text" => "focusing on Symphony this week", "releasable" => true}]}
               }
             } = json_body(conn)

      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "repository_paused")
      assert [%{"repo_key" => "hub", "reason" => "focusing on Symphony this week"}] = Enum.to_list(stream)
    end

    test "resume clears it, answers the repository unpaused and records it", %{tmp_dir: tmp_dir} do
      {conn, calls} = repository_action("resume", [{:ok, %{repo_key: "hub", pause: nil}}], %{"repo_key" => "hub"}, tmp_dir)

      assert conn.status == 200
      assert calls == [{:resume_repository, "hub"}]
      assert json_body(conn) == %{"repository" => %{"repo_key" => "hub", "paused" => false, "pause" => nil}}
      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "repository_resumed")
      assert [%{"repo_key" => "hub"}] = Enum.to_list(stream)
    end

    test "a repository Symphony isn't configured with is 404 and records nothing", %{tmp_dir: tmp_dir} do
      {conn, _calls} = repository_action("pause", [{:error, :repository_not_found}], %{"repo_key" => "nope"}, tmp_dir)

      assert conn.status == 404
      assert json_body(conn)["error"] == %{"code" => "repository_not_found", "message" => "Symphony has no repository nope"}
      {:ok, stream} = AuditLog.query(dir: tmp_dir)
      assert Enum.to_list(stream) == []
    end

    test "an unavailable orchestrator is 503 and an unexpected error 500", %{tmp_dir: tmp_dir} do
      pid = start_stub([])
      GenServer.stop(pid)
      params = %{"repo_key" => "hub"}

      conn = build_conn(:post, "/api/v1/control/repos/hub/resume", params) |> send_to(:resume_repository, pid, params)
      assert conn.status == 503

      ExUnit.CaptureLog.capture_log(fn ->
        {conn, _calls} = repository_action("resume", [{:error, :boom}], params, tmp_dir)
        assert conn.status == 500
      end)
    end

    test "still answers when the audit record can't be written", %{tmp_dir: tmp_dir} do
      blocker = Path.join(tmp_dir, "blocker")
      File.write!(blocker, "")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {conn, _calls} = repository_action("resume", [{:ok, %{repo_key: "hub", pause: nil}}], %{"repo_key" => "hub"}, Path.join(blocker, "audit"))
          assert conn.status == 200
        end)

      assert log =~ "Failed to record repository_resumed audit event: repo_key=hub"
    end

    test "is refused without the control token, like the other control routes" do
      for action <- ["pause", "resume"] do
        conn =
          conn(:post, "/api/v1/control/repos/hub/#{action}", Jason.encode!(%{"reason" => "x"}))
          |> put_req_header("content-type", "application/json")
          |> Router.call(Router.init([]))

        assert conn.status == 401
      end
    end
  end

  describe "POST /control/providers/:provider/pause and resume (TP-1532)" do
    @describetag :tmp_dir

    defp provider_action(action, replies, provider, audit_dir) do
      pid = start_stub(replies)
      params = %{"provider" => provider}

      conn =
        build_conn(:post, "/api/v1/control/providers/#{provider}/#{action}", params)
        |> Plug.Conn.assign(:audit_log, dir: audit_dir)
        |> send_to(:"#{action}_provider", pid, params)

      {conn, calls(pid)}
    end

    test "pause needs no reason, answers the provider's pause and records it", %{tmp_dir: tmp_dir} do
      reason = %{kind: :person, waits_on: %{action: "unblock"}, text: "You paused Anthropic", set_by: %{kind: :person, name: "Director"}, set_at: ~U[2026-11-18 10:00:00Z]}
      pause = SymphonyElixir.Pauses.normalize(%{subject: {:provider, "anthropic"}, reasons: [reason]})

      {conn, calls} = provider_action("pause", [{:ok, %{provider: "anthropic", pause: pause}}], "anthropic", tmp_dir)

      assert conn.status == 200
      assert calls == [{:pause_provider, "anthropic"}]

      assert %{
               "provider" => %{
                 "provider" => "anthropic",
                 "name" => "Anthropic",
                 "paused" => true,
                 "pause" => %{"since" => "2026-11-18T10:00:00Z", "reasons" => [%{"kind" => "person", "text" => "You paused Anthropic", "releasable" => true}]}
               }
             } = json_body(conn)

      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "provider_paused")
      assert [%{"provider" => "anthropic"}] = Enum.to_list(stream)
    end

    test "resume clears it, answers the provider unpaused and records it", %{tmp_dir: tmp_dir} do
      {conn, calls} = provider_action("resume", [{:ok, %{provider: "opencode-go", pause: nil}}], "opencode-go", tmp_dir)

      assert conn.status == 200
      assert calls == [{:resume_provider, "opencode-go"}]
      assert json_body(conn) == %{"provider" => %{"provider" => "opencode-go", "name" => "OpenCode Go", "paused" => false, "pause" => nil}}
      {:ok, stream} = AuditLog.query(dir: tmp_dir, event_type: "provider_resumed")
      assert [%{"provider" => "opencode-go"}] = Enum.to_list(stream)
    end

    test "an unknown provider is 404 naming it, and records nothing", %{tmp_dir: tmp_dir} do
      {conn, _calls} = provider_action("pause", [{:error, {:provider_not_found, "acme"}}], "acme", tmp_dir)

      assert conn.status == 404
      assert json_body(conn)["error"] == %{"code" => "provider_not_found", "message" => "Symphony knows no provider acme"}
      {:ok, stream} = AuditLog.query(dir: tmp_dir)
      assert Enum.to_list(stream) == []
    end

    test "an unavailable orchestrator is 503", %{tmp_dir: tmp_dir} do
      {conn, _calls} = provider_action("resume", [:unavailable], "anthropic", tmp_dir)
      assert conn.status == 503
    end

    test "still answers when the audit record can't be written", %{tmp_dir: tmp_dir} do
      blocker = Path.join(tmp_dir, "blocker")
      File.write!(blocker, "")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          {conn, _calls} = provider_action("resume", [{:ok, %{provider: "anthropic", pause: nil}}], "anthropic", Path.join(blocker, "audit"))
          assert conn.status == 200
        end)

      assert log =~ "Failed to record provider_resumed audit event: provider=anthropic"
    end

    test "is refused without the control token, like the other control routes" do
      for action <- ["pause", "resume"] do
        conn =
          conn(:post, "/api/v1/control/providers/anthropic/#{action}", "{}")
          |> put_req_header("content-type", "application/json")
          |> Router.call(Router.init([]))

        assert conn.status == 401
      end
    end
  end

  test "POST /control/dispatch_pr forwards target and intent" do
    pid = start_stub([{:ok, %{pull_request_url: "https://example/pr/1"}}])

    conn =
      send_to(
        build_conn(:post, "/api/v1/control/dispatch_pr", %{"target" => "https://example/pr/1", "intent" => "fix conflicts"}),
        :dispatch_pr,
        pid,
        %{"target" => "https://example/pr/1", "intent" => "fix conflicts"}
      )

    assert conn.status == 200
    assert calls(pid) == [{:dispatch_pr, "https://example/pr/1", [intent: "fix conflicts"]}]
  end

  test "POST /control/dispatch_pr omits empty intent" do
    pid = start_stub([{:ok, %{pull_request_url: "https://example/pr/2"}}])

    conn =
      send_to(
        build_conn(:post, "/api/v1/control/dispatch_pr"),
        :dispatch_pr,
        pid,
        %{"target" => "https://example/pr/2", "intent" => ""}
      )

    assert conn.status == 200
    assert calls(pid) == [{:dispatch_pr, "https://example/pr/2", []}]
  end

  test "POST /control/dispatch_pr on a paused provider is 409 naming it" do
    pid = start_stub([{:error, {:provider_paused, "anthropic"}}])
    params = %{"target" => "https://example/pr/3"}

    conn = send_to(build_conn(:post, "/api/v1/control/dispatch_pr", params), :dispatch_pr, pid, params)

    assert conn.status == 409
    assert json_body(conn)["error"] == %{"code" => "provider_paused", "message" => "You paused Anthropic; resume it to start a run on it"}
  end

  test "POST /control/dispatch_pr requires target" do
    pid = start_stub([])

    conn = send_to(build_conn(:post, "/api/v1/control/dispatch_pr"), :dispatch_pr, pid, %{})

    assert conn.status == 422
    assert calls(pid) == []
  end

  test "returns 503 when the orchestrator is unavailable" do
    pid = start_stub([])
    GenServer.stop(pid)

    conn =
      send_to(
        build_conn(:post, "/api/v1/control/resume"),
        :resume,
        pid,
        %{}
      )

    assert conn.status == 503
    assert json_body(conn)["error"]["code"] == "orchestrator_unavailable"
  end

  test "maps :invalid_issue_id from orchestrator to 422" do
    pid = start_stub([{:error, :invalid_issue_id}])

    conn =
      send_to(
        build_conn(:post, "/api/v1/control/stop", %{"issue_identifier" => "?"}),
        :stop,
        pid,
        %{"issue_identifier" => "?"}
      )

    assert conn.status == 422
  end

  test "maps unexpected orchestrator errors to 500" do
    pid = start_stub([{:error, :boom}])

    conn = send_to(build_conn(:post, "/api/v1/control/resume"), :resume, pid, %{})

    assert conn.status == 500
    assert json_body(conn)["error"]["code"] == "orchestrator_error"
  end
end
