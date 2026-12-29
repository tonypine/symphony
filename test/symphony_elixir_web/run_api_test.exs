defmodule SymphonyElixirWeb.RunApiTest do
  # The Run API (SymphonyElixirWeb.RunApiController): a runner posts its reports with its run token.
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, put: 3, json_response: 2, response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.Conductor.{Facts, Message}
  alias SymphonyElixir.{DirectorMoves, Inbox, Paths, PathUnlock, Pauses, Questions, RunStore}
  alias SymphonyElixir.{TicketEvents, TicketPlan, TicketSignals}
  alias SymphonyElixir.Infrastructure.CommandStream
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.RemoteRuns.{Control, RunQuestions, RunToken, SavedWork, ToolCalls, TransferLimits}
  alias SymphonyElixirWeb.ControlApiController
  alias SymphonyElixirWeb.Plugs.{RawBodyReader, RunCredential}

  @endpoint SymphonyElixirWeb.Endpoint
  @issue_id "issue-1"

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)

    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})

    :ok = RunStore.put_run(%{repo_key: "symphony", run_id: "run-1", issue_id: @issue_id, started_at: DateTime.utc_now()})
    {token, _digest} = RunToken.mint("run-1")
    %{token: token}
  end

  defp report(seq), do: %{"seq" => seq, "type" => "agent.event", "payload" => %{"run_id" => "run-1", "kind" => "message", "text" => "seq #{seq}"}}

  defp post_reports(body, token, run_id \\ "run-1") do
    conn = put_req_header(build_conn(), "content-type", "application/json")
    conn = if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn
    post(conn, "/run-api/#{run_id}/reports", Jason.encode!(body))
  end

  defp batch(seqs, protocol \\ 1), do: %{"protocol" => protocol, "reports" => Enum.map(seqs, &report/1)}
  defp applied, do: [types: ["agent.event"], limit: :all] |> then(&TicketEvents.query(@issue_id, &1)) |> length()

  test "reports 1, 2, 3 and then 2, 3, 4 apply 4 once and answer applied through 4", %{token: token} do
    assert post_reports(batch([1, 2, 3]), token) |> json_response(200) == %{"applied_through" => 3}
    assert post_reports(batch([2, 3, 4]), token) |> json_response(200) == %{"applied_through" => 4}
    assert applied() == 4
  end

  test "the Run API lives under a prefix of its own, which Tailscale Serve publishes alone: the old path is not it", %{token: token} do
    conn = build_conn() |> put_req_header("content-type", "application/json") |> put_req_header("authorization", "Bearer " <> token)
    assert post(conn, "/api/v1/runs/run-1/reports", Jason.encode!(batch([1]))).status == 404
    assert applied() == 0
    assert post_reports(batch([1]), token) |> json_response(200) == %{"applied_through" => 1}
  end

  test "reports 1 and 3 answer applied through 1 and do not apply 3", %{token: token} do
    assert post_reports(batch([1, 3]), token) |> json_response(200) == %{"applied_through" => 1}
    assert applied() == 1
  end

  test "the previous protocol is accepted and a newer one is 426", %{token: token} do
    assert post_reports(batch([1], 0), token) |> json_response(200) == %{"applied_through" => 1}
    assert %{"error" => %{"code" => "upgrade_required"}} = post_reports(batch([2], 2), token) |> json_response(426)
    assert applied() == 1
  end

  test "a runner of the previous protocol reporting across Symphony's restart has every report applied once, its end included", %{token: token} do
    spec = %{ticket: %{repo_key: "symphony", issue_id: @issue_id, identifier: "SY-1"}, kind: "implementation", steps: []}
    :ok = RunStore.put_run_spec("run-1", spec)
    assert post_reports(batch([1, 2], 0), token) |> json_response(200) == %{"applied_through" => 2}

    # Symphony restarts (an app update): the endpoint comes back with nothing in memory, the run's
    # spec, token and how far its reports were applied are read from the store.
    :ok = stop_supervised(SymphonyElixirWeb.Endpoint)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})

    finished = %{"seq" => 4, "type" => "run.finished", "payload" => %{"outcome" => "failed", "error" => "The checks failed."}}
    body = %{"protocol" => 0, "reports" => Enum.map([2, 3], &report/1) ++ [finished]}
    assert post_reports(body, token) |> json_response(200) == %{"applied_through" => 4}

    assert applied() == 3
    assert [%{payload: %{run_id: "run-1", outcome: "failed"}}] = TicketEvents.query(@issue_id, types: ["run.finished"])
    assert RunStore.get_run_spec("run-1") == nil
    assert RunToken.verify("run-1", token) == :error
  end

  test "a revoked token gets 401, as do a missing, wrong and another run's token", %{token: token} do
    {other, _digest} = RunToken.mint("run-2")

    assert post_reports(batch([1]), nil) |> json_response(401)
    assert post_reports(batch([1]), "srt_wrong") |> json_response(401)
    assert post_reports(batch([1]), other) |> json_response(401)

    RunToken.revoke("run-1")
    assert %{"error" => %{"code" => "unauthorized"}} = post_reports(batch([1]), token) |> json_response(401)
    assert applied() == 0
  end

  test "a token the store cannot be read for is 503, to be asked again, never 401", %{token: token} do
    refused = fn -> post_reports(batch([1]), token) |> json_response(503) end
    assert %{"error" => %{"code" => "unavailable"}} = run_store_table_unreadable(:symphony_run_store_totals, refused)
    assert post_reports(batch([1]), token) |> json_response(200)
  end

  test "a type a runner may not report is 422 with the seq and the reason, and none of the batch is applied", %{token: token} do
    forged = %{"seq" => 2, "type" => "verdict.recorded", "payload" => %{"kind" => "qa", "outcome" => "pass"}}
    body = %{"protocol" => 1, "reports" => [report(1), forged]}

    assert %{"error" => %{"code" => "invalid_reports", "reports" => [%{"seq" => 2, "reasons" => [reason]}]}} = post_reports(body, token) |> json_response(422)
    assert reason =~ "not one a runner may report"
    assert applied() == 0
  end

  test "the run id in a runner's event is the path's, not the body's", %{token: token} do
    finished = %{"seq" => 1, "type" => "run.finished", "payload" => %{"run_id" => "run-other", "outcome" => "passed"}}

    assert post_reports(%{"protocol" => 1, "reports" => [finished]}, token) |> json_response(200) == %{"applied_through" => 1}
    assert [%{payload: %{run_id: "run-1"}}] = TicketEvents.query(@issue_id, types: ["run.finished"])
  end

  test "a bad artifact, extension or head sha is 422 and nothing is applied", %{token: token} do
    bad = fn fields -> post_reports(%{"protocol" => 1, "reports" => [report(1), Map.merge(report(2), fields)]}, token) |> json_response(422) end

    bad.(%{"artifact" => "***"})
    bad.(%{"artifact" => Base.encode64("x"), "artifact_meta" => %{"extension" => "/x"}})
    bad.(%{"head_sha" => "abc"})
    assert applied() == 0
  end

  test "a store that cannot keep an artifact is 503 with where to resend from, and the seq does not advance", %{token: token} do
    artifacts_dir = Paths.artifacts_dir()
    File.rm_rf!(artifacts_dir)
    File.mkdir_p!(Path.dirname(artifacts_dir))
    File.write!(artifacts_dir, "not a directory")
    on_exit(fn -> File.rm_rf(artifacts_dir) end)

    body = %{"protocol" => 1, "reports" => [report(1), Map.put(report(2), "artifact", Base.encode64("out")), report(3)]}

    assert %{"error" => %{"code" => "unavailable", "applied_through" => 1}} = post_reports(body, token) |> json_response(503)
    assert applied() == 1

    File.rm!(artifacts_dir)
    assert post_reports(body, token) |> json_response(200) == %{"applied_through" => 3}
    assert applied() == 3
  end

  test "a report carrying an artifact past Plug.Parsers' 8 MB is taken; the raised limit is the reports route's only", %{token: token} do
    big = Base.encode64(String.duplicate("x", 7_000_000))
    body = %{"protocol" => 1, "reports" => [Map.put(report(1), "artifact", big)]}

    assert post_reports(body, token) |> json_response(200) == %{"applied_through" => 1}
    assert RawBodyReader.reports_max_bytes() == div(52_428_800 * 4, 3) + 4 + 2_000_000
    # Never past what one request through Cloudflare carries.
    assert RawBodyReader.reports_max_bytes() <= TransferLimits.body_max_bytes()

    conn = build_conn() |> put_req_header("content-type", "application/json") |> put_req_header("authorization", "Bearer " <> token)
    assert_raise Plug.Parsers.RequestTooLargeError, fn -> post(conn, "/run-api/run-1/questions", Jason.encode!(body)) end

    # The ledger tool's call carries the files a run attaches, so it is taken as large; no other tool's is.
    files = %{"type" => "note", "payload" => %{"text" => "x"}, "artifact_files" => [%{"name" => "out.txt", "bytes" => big}]}
    assert %{"error" => %{"code" => "not_found"}} = post(conn, "/run-api/run-1/tools/ticket_record", Jason.encode!(files)) |> json_response(404)
    assert_raise Plug.Parsers.RequestTooLargeError, fn -> post(conn, "/run-api/run-1/tools/linear_add_comment", Jason.encode!(files)) end
  end

  test "the plug takes no options" do
    assert RunCredential.init([]) == []
  end

  test "a malformed body is 422 and a run Symphony has no record of is 404", %{token: token} do
    assert post_reports(%{"protocol" => 1}, token) |> json_response(422)
    assert post_reports(%{"protocol" => 1, "reports" => [%{"seq" => 0, "type" => "agent.event", "payload" => %{}}]}, token) |> json_response(422)
    assert post_reports(%{"protocol" => 1, "reports" => ["not a report"]}, token) |> json_response(422)

    {unrecorded, _digest} = RunToken.mint("run-9")
    assert post_reports(batch([1]), unrecorded, "run-9") |> json_response(404)
  end

  describe "questions and forwarded tools" do
    setup do
      repo_key = Config.repo_key!()
      # The command stream outlives a test: each test's host is its own.
      host_id = "hst_#{System.unique_integer([:positive])}"
      :ok = put_ticket_record(@issue_id, repo_key)
      :ok = RunStore.update_ticket_state(@issue_id, %{issue_identifier: "SY-1", phase: "In Progress"})
      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix the parser", state: "In Progress", labels: []}
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_issues) end)

      :ok =
        RunStore.put_run_spec("run-1", %{
          run_id: "run-1",
          kind: "implementation",
          ticket: %{repo_key: repo_key, issue_id: @issue_id, identifier: "SY-1"},
          repo: %{git_url: "unused", base_commit: "unused", branch: "auto/SY-1"},
          steps: [],
          host_id: host_id
        })

      %{repo_key: repo_key, host_id: host_id}
    end

    defp post_json(path, body, token) do
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> token)
      |> post("/run-api/run-1" <> path, Jason.encode!(body))
    end

    defp question_body(extra \\ %{}) do
      Map.merge(
        %{
          "step_id" => "code",
          "title" => "Keep the old parser",
          "question" => "Should the new parser replace the old one now, or run beside it for a week?",
          "why" => "The new parser reads every file the old one reads. Two files in the samples read differently.",
          "if_unanswered" => "SY-1 waits on this step and the run keeps its session open.",
          "recommendation_reason" => "Running both for a week shows any other difference before the old one goes.",
          "options" => [
            %{"label" => "Run both for a week", "effect" => "Both parsers run and the differences are logged.", "recommended" => true},
            %{
              "label" => "Replace it now",
              "effect" => "The old parser is removed in this change.",
              "tradeoffs" => [%{"kind" => "risk", "text" => "A difference the samples miss reaches the users."}]
            }
          ]
        },
        extra
      )
    end

    defp decide(identifier, question_id, answer) do
      server = :"run_api_moves_#{System.unique_integer([:positive])}"
      start_supervised!({DirectorMoves, name: server})
      params = %{"issue_identifier" => identifier, "question_id" => question_id, "picks" => [%{"question" => "q", "answer" => answer}]}

      conn =
        build_conn()
        |> Plug.Conn.assign(:director_moves, server: server)
        |> Map.put(:body_params, params)
        |> ControlApiController.decide(params)

      {conn.status, Jason.decode!(conn.resp_body)}
    end

    test "a question lands in the Inbox, and the Director's answer goes down the host's command stream", %{token: token, repo_key: repo_key, host_id: host_id} do
      {:ok, []} = Control.connect(host_id, nil)

      assert %{"question_id" => question_id, "answer" => nil} = post_json("/questions", question_body(), token) |> json_response(200)
      # A resent question is the same one.
      assert %{"question_id" => ^question_id, "answer" => nil} = post_json("/questions", question_body(), token) |> json_response(200)

      assert [%{id: ^question_id, step: "code", asked_by: %{kind: :run, run_id: "run-1"}}] = Questions.open({:ticket, repo_key, @issue_id})
      assert Enum.any?(Inbox.rows(), &(&1.issue_id == @issue_id and &1.review.question_id == question_id))

      assert {200, %{"move" => "decide"}} = decide("SY-1", question_id, "Replace it now")
      assert_receive {CommandStream, :command, %{type: "answer", run_id: "run-1", question_id: ^question_id, answer: answer}}

      assert answer == %{
               text: "Replace it now",
               option: 2,
               label: "Replace it now",
               question: question_body()["question"],
               question_id: question_id,
               delivery_id: question_id,
               was: nil,
               path_unlocks: []
             }
    end

    test "an answer the host's agent did not ack is sent again when its stream connects after a restart, and once acked never again",
         %{token: token, host_id: host_id} do
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)
      assert {200, %{"move" => "decide"}} = decide("SY-1", question_id, "Replace it now")

      # The buffer is in memory: a restart loses it, and the stored answer is sent again on connect.
      restart_command_stream()
      assert {:ok, []} = Control.connect(host_id, nil)
      assert_receive {CommandStream, :command, %{id: id, type: "answer", run_id: "run-1", question_id: ^question_id} = command}
      assert command.answer.option == 2

      # Connecting again while it is still unacked keeps it once.
      assert {:ok, [%{id: ^id}]} = Control.connect(host_id, nil)
      refute_receive {CommandStream, :command, _command}

      assert {:ok, %{id: ^id}} = Control.acknowledge(host_id, id)
      assert {:error, :not_found} = Control.acknowledge(host_id, id)
      restart_command_stream()
      assert {:ok, []} = Control.connect(host_id, nil)
      refute_receive {CommandStream, :command, _command}
    end

    test "a connect whose runs on hosts cannot be read is still connected, sends nothing and says so", %{host_id: host_id} do
      log = capture_log(fn -> assert {:ok, []} = run_specs_unreadable(fn -> Control.connect(host_id, nil) end) end)

      assert log =~ "Answers to the runs on host #{host_id} were not sent on its connect"
      refute_receive {CommandStream, :command, _command}
    end

    test "an answer given while the run's spec named no host is sent once its host's stream connects", %{token: token, host_id: host_id} do
      spec = RunStore.get_run_spec("run-1")
      :ok = RunStore.put_run_spec("run-1", Map.delete(spec, :host_id))
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)
      capture_log(fn -> assert {200, %{"move" => "decide"}} = decide("SY-1", question_id, "Run both for a week") end)

      # Another host's stream gets nothing.
      assert {:ok, []} = Control.connect("hst_other_#{System.unique_integer([:positive])}", nil)
      refute_receive {CommandStream, :command, _command}

      :ok = RunStore.put_run_spec("run-1", spec)
      assert {:ok, []} = Control.connect(host_id, nil)
      assert_receive {CommandStream, :command, %{type: "answer", question_id: ^question_id, answer: %{option: 1, label: "Run both for a week"}}}
    end

    defp pending_steer(repo_key, text) do
      asked_by = %{junction: "during_run", run_id: "run-1"}
      %{text: text, when: "next_turn", trigger: "step_failed", repo_key: repo_key, issue_id: @issue_id, asked_by: asked_by}
    end

    defp steers, do: [types: ["conductor.steer"], limit: :all] |> then(&TicketEvents.query(@issue_id, &1)) |> Enum.map(& &1.payload)

    test "a steer the host's agent did not answer is sent again at startup and when its stream connects after a restart, and recorded once acked",
         %{repo_key: repo_key, host_id: host_id} do
      assert :ok = Control.send_steer("run-1", pending_steer(repo_key, "Read the build error first."))

      # The command stream is in memory: a restart loses the steer, and startup sends it again from the store.
      restart_command_stream()
      assert :ok = Control.resend_pending_steers()
      assert {:ok, [%{type: "run.steer", run_id: "run-1", steer_id: steer_id, text: "Read the build error first."} = command]} = Control.connect(host_id, nil)
      assert Map.keys(command) |> Enum.sort() == [:id, :run_id, :steer_id, :text, :type]
      # Sent again on connect while it waits, it is kept once.
      refute_receive {CommandStream, :command, _command}

      # Restarted again with no startup pass, the connect sends it.
      restart_command_stream()
      assert {:ok, []} = Control.connect(host_id, nil)
      assert_receive {CommandStream, :command, %{id: id, type: "run.steer", steer_id: ^steer_id}}
      assert steers() == []

      assert {:ok, %{id: ^id}} = Control.acknowledge(host_id, id)
      assert [%{text: "Read the build error first.", delivered: %{how: "next_turn"}}] = steers()

      # Acked, it is sent no more; acked again (a lost ack), it is recorded once.
      restart_command_stream()
      assert :ok = Control.resend_pending_steers()
      assert {:ok, []} = Control.connect(host_id, nil)
      refute_receive {CommandStream, :command, _command}
      {:ok, again} = CommandStream.send(host_id, %{type: "run.steer", run_id: "run-1", steer_id: steer_id, text: "Read the build error first."})
      assert {:ok, _command} = Control.acknowledge(host_id, again)
      {:ok, again} = CommandStream.send(host_id, %{type: "run.steer", run_id: "run-1", steer_id: steer_id, text: "Read the build error first."})
      assert {:ok, _command} = Control.decline(host_id, again, "no runner of the run on this host")
      assert length(steers()) == 1
    end

    test "a steer pending for a run that ended while Symphony was stopped is recorded undelivered at startup, saying so", %{repo_key: repo_key} do
      assert :ok = Control.send_steer("run-1", pending_steer(repo_key, "Keep the parser."))
      spec = RunStore.get_run_spec("run-1")
      :ok = RunStore.delete_run_spec("run-1")

      restart_command_stream()
      assert :ok = Control.resend_pending_steers()
      assert [%{text: "Keep the parser.", undelivered: "the run ended before its runner took it"} = steer] = steers()
      refute Map.has_key?(steer, :delivered)
      assert Enum.any?(notes(), &(&1 =~ "`steer` was not delivered: the run ended before its runner took it"))

      # Nothing pends any more; a steer with no Conductor turn behind it is recorded with no note.
      :ok = RunStore.put_run_spec("run-1", spec)
      assert :ok = Control.send_steer("run-1", Map.delete(pending_steer(repo_key, "Keep the lexer."), :asked_by))
      assert :ok = Control.drop_pending_steers("run-1")
      assert :ok = Control.drop_pending_steers("run-1")
      assert [_parser, %{text: "Keep the lexer.", undelivered: _why}] = steers()
      assert length(Enum.filter(notes(), &(&1 =~ "`steer` was not delivered"))) == 1
    end

    defp notes, do: for(%{type: "note", payload: %{text: text}} <- Facts.events(@issue_id), do: text)

    test "a steer the store cannot keep is refused, and pending steers it cannot read are logged", %{repo_key: repo_key, host_id: host_id} do
      steer = pending_steer(repo_key, "x")
      assert {:refused, "Symphony could not keep it: " <> _reason} = run_specs_unreadable(fn -> Control.send_steer("run-1", steer) end)

      log = capture_log(fn -> assert :ok = run_specs_unreadable(fn -> Control.resend_pending_steers() end) end)
      assert log =~ "Symphony could not read the pending steers"
      log = capture_log(fn -> assert :ok = run_specs_unreadable(fn -> Control.drop_pending_steers("run-1") end) end)
      assert log =~ "Symphony could not read the pending steers of run run-1"

      # An ack whose steer cannot be read is still taken.
      assert :ok = Control.send_steer("run-1", pending_steer(repo_key, "Read the build error first."))
      assert {:ok, [%{id: id}]} = Control.connect(host_id, nil)
      acknowledge = fn -> assert {:ok, %{id: ^id}} = Control.acknowledge(host_id, id) end
      log = capture_log(fn -> run_specs_unreadable(acknowledge) end)
      assert log =~ "Symphony could not read steer steer-"
      assert steers() == []
    end

    defp restart_command_stream do
      :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, CommandStream)
      {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, CommandStream)
    end

    test "a runner that asks again a question the Director answered gets the answer, and no new question", %{token: token, repo_key: repo_key} do
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)
      assert {200, %{"move" => "decide"}} = decide("SY-1", question_id, "Replace it now")

      answer = %{
        "text" => "Replace it now",
        "option" => 2,
        "label" => "Replace it now",
        "question" => question_body()["question"],
        "question_id" => question_id,
        "delivery_id" => question_id,
        "was" => nil
      }

      assert %{"question_id" => ^question_id, "answer" => ^answer} = post_json("/questions", question_body(), token) |> json_response(200)
      assert Questions.open({:ticket, repo_key, @issue_id}) == []
      refute Enum.any?(Inbox.rows(), &(&1.issue_id == @issue_id))

      # The same question at another step is a new one.
      assert %{"question_id" => other_id, "answer" => nil} = post_json("/questions", question_body(%{"step_id" => "review"}), token) |> json_response(200)
      assert other_id != question_id
    end

    test "a machine step that stops the same way after it ran again on an answer asks anew; an agent's question never does", %{token: token, repo_key: repo_key} do
      spec = RunStore.get_run_spec("run-1")
      :ok = RunStore.put_run_spec("run-1", %{spec | steps: [%{id: "code", mode: "delegated"}, %{id: "e2e_tests", mode: "machine"}]})
      ask = fn step_id -> post_json("/questions", question_body(%{"step_id" => step_id}), token) |> json_response(200) end

      taken = fn seq, question_id ->
        report = %{"seq" => seq, "type" => "question.answer_delivered", "payload" => %{"question_id" => question_id, "delivery_id" => question_id, "kind" => "implementation"}}
        assert %{"applied_through" => ^seq} = post_reports(%{"protocol" => 1, "reports" => [report]}, token) |> json_response(200)
      end

      assert %{"question_id" => first, "answer" => nil} = ask.("e2e_tests")
      assert {:ok, _question} = Questions.answer({:ticket, repo_key, @issue_id}, first, "1")
      # Not taken yet: a runner that missed the answer gets it.
      assert %{"question_id" => ^first, "answer" => %{"option" => 1}} = ask.("e2e_tests")

      taken.(1, first)
      assert %{"question_id" => second, "answer" => nil} = ask.("e2e_tests")
      assert second != first
      assert [%{id: ^second}] = Questions.open({:ticket, repo_key, @issue_id})
      assert {:ok, _question} = Questions.answer({:ticket, repo_key, @issue_id}, second, "1")

      assert %{"question_id" => agents, "answer" => nil} = ask.("code")
      assert {:ok, _question} = Questions.answer({:ticket, repo_key, @issue_id}, agents, "1")
      taken.(2, agents)
      assert %{"question_id" => ^agents, "answer" => %{"option" => 1}} = ask.("code")
    end

    test "an answer the ticket's Conductor is reading is held from the run until that turn ended (MA-9)", ctx do
      %{token: token, repo_key: repo_key, host_id: host_id} = ctx
      ticket = {:ticket, repo_key, @issue_id}
      {:ok, []} = Control.connect(host_id, nil)
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)

      {:ok, answered} = Questions.answer(ticket, question_id, "Replace it now", then_pause: &Message.reading_reason/1)
      assert RunQuestions.send_answer(answered) == :held
      refute_receive {CommandStream, :command, _command}

      # The runner asking again, and its host's stream connecting again, get nothing yet.
      assert %{"question_id" => ^question_id, "answer" => nil} = post_json("/questions", question_body(), token) |> json_response(200)
      assert Questions.open(ticket) == []
      assert {:ok, []} = Control.connect(host_id, nil)
      assert RunQuestions.release(ticket) == :ok
      refute_receive {CommandStream, :command, _command}

      # The turn ended: the answer goes down, once.
      {:ok, _pause} = Pauses.clear_reasons(ticket, &Message.reading_reason?/1, by: %{kind: :symphony, name: "Symphony"})
      assert RunQuestions.release(ticket) == :ok
      assert_receive {CommandStream, :command, %{id: id, type: "answer", question_id: ^question_id, answer: %{option: 2}}}
      assert {:ok, %{id: ^id}} = Control.acknowledge(host_id, id)
      assert RunQuestions.release(ticket) == :ok
      refute_receive {CommandStream, :command, _command}
      assert RunQuestions.held?(%{}) == false
    end

    test "an Undo while the ticket's Conductor reads the answer is held from the run until that turn ended", ctx do
      %{token: token, repo_key: repo_key, host_id: host_id} = ctx
      ticket = {:ticket, repo_key, @issue_id}
      {:ok, []} = Control.connect(host_id, nil)
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)
      {:ok, _answered} = Questions.answer(ticket, question_id, "Replace it now", then_pause: &Message.reading_reason/1)

      {:ok, reopened} = Questions.reopen(ticket, question_id)
      assert RunQuestions.send_taken_back(reopened) == :held
      assert {:ok, []} = Control.connect(host_id, nil)
      refute_receive {CommandStream, :command, _command}

      {:ok, _pause} = Pauses.clear_reasons(ticket, &Message.reading_reason?/1, by: %{kind: :symphony, name: "Symphony"})
      assert RunQuestions.release(ticket) == :ok
      back = "#{question_id}:1:back"
      assert_receive {CommandStream, :command, %{id: id, type: "answer", delivery_id: ^back, answer: %{taken_back: true}}}
      assert {:ok, %{id: ^id}} = Control.acknowledge(host_id, id)
      assert RunQuestions.release(ticket) == :ok
      refute_receive {CommandStream, :command, _command}

      # A run whose spec names no host is gone with its runner: logged, nothing sent.
      :ok = RunStore.put_run_spec("run-1", Map.delete(RunStore.get_run_spec("run-1"), :host_id))
      log = capture_log(fn -> assert RunQuestions.send_taken_back(reopened) == {:error, :no_host} end)
      assert log =~ "remote_runs.taken_back_unsent issue_id=#{@issue_id} run_id=run-1 question_id=#{question_id} reason=:no_host"
    end

    test "a move during the Conductor's turn on an answer sends the held answer down to the run", ctx do
      %{token: token, repo_key: repo_key, host_id: host_id} = ctx
      ticket = {:ticket, repo_key, @issue_id}
      {:ok, []} = Control.connect(host_id, nil)
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)

      {:ok, answered} = Questions.answer(ticket, question_id, "Replace it now", then_pause: &Message.reading_reason/1)
      assert RunQuestions.send_answer(answered) == :held
      refute_receive {CommandStream, :command, _command}

      server = :"run_api_moves_#{System.unique_integer([:positive])}"
      start_supervised!({DirectorMoves, name: server})
      assert {:ok, %{moved: true}} = DirectorMoves.move(:move, "SY-1", %{to: "Rework"}, server: server)
      refute RunQuestions.held?(%{repo_key: repo_key, issue_id: @issue_id})
      assert_receive {CommandStream, :command, %{type: "answer", question_id: ^question_id, answer: %{option: 2}}}
    end

    test "a question withdrawn while the run waits tells its runner it ended, with why", %{token: token, repo_key: repo_key, host_id: host_id} do
      ticket = {:ticket, repo_key, @issue_id}
      {:ok, []} = Control.connect(host_id, nil)
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)

      {:ok, _withdrawn} = Questions.withdraw(ticket, question_id, "The ticket was cancelled.")
      assert_receive {CommandStream, :command, %{type: "question.ended", run_id: "run-1", question_id: ^question_id, reason: "The ticket was cancelled."}}

      # A run whose spec names no host is gone with its runner: logged, nothing sent.
      :ok = RunStore.put_run_spec("run-1", Map.delete(RunStore.get_run_spec("run-1"), :host_id))
      assert %{"question_id" => other_id} = post_json("/questions", question_body(%{"step_id" => "review"}), token) |> json_response(200)
      log = capture_log(fn -> {:ok, _withdrawn} = Questions.withdraw(ticket, other_id, "The ticket was cancelled.") end)
      assert log =~ "remote_runs.question_ended_unsent issue_id=#{@issue_id} run_id=run-1 question_id=#{other_id} reason=:no_host"
      refute_receive {CommandStream, :command, _command}

      # A run Symphony holds no spec of is not a run on a host.
      gone = %{id: "q-gone", step: "review", asked_by: %{kind: :run, run_id: "run-gone"}, withdrawn: %{reason: "Gone."}}
      assert RunQuestions.send_ended(gone) == :not_remote
    end

    test "an answer to a run whose spec is gone carries no grant", %{host_id: host_id} do
      {:ok, []} = Control.connect(host_id, nil)
      answered = %{id: "q-gone", question: "Which?", answer: %{text: "A", option: 1}, taken_back: []}
      assert {:ok, _command_id} = Control.send_answer(host_id, "run-gone", answered)
      assert_receive {CommandStream, :command, %{type: "answer", run_id: "run-gone", answer: %{path_unlocks: []}}}
      assert PathUnlock.for_run(%{repo_key: nil}, "run-gone") == []
    end

    test "an answer taken back (Undo) and given again goes to the run again, under a new delivery", %{token: token, repo_key: repo_key, host_id: host_id} do
      ticket = {:ticket, repo_key, @issue_id}
      {:ok, []} = Control.connect(host_id, nil)
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)

      {:ok, _answered} = Questions.answer(ticket, question_id, "Replace it now")
      assert_receive {CommandStream, :command, %{id: id, type: "answer", question_id: ^question_id} = first}
      assert first.delivery_id == question_id
      assert {:ok, %{id: ^id}} = Control.acknowledge(host_id, id)

      {:ok, _reopened} = Questions.reopen(ticket, question_id)
      back = "#{question_id}:1:back"
      assert_receive {CommandStream, :command, %{id: notice, type: "answer", delivery_id: ^back, answer: %{taken_back: true}}}
      assert {:ok, %{id: ^notice}} = Control.acknowledge(host_id, notice)
      {:ok, _answered} = Questions.answer(ticket, question_id, "Run both for a week")
      delivery_id = "#{question_id}:1"
      assert_receive {CommandStream, :command, %{id: again, type: "answer", question_id: ^question_id} = sent_again}
      assert %{delivery_id: ^delivery_id, answer: %{option: 1}} = sent_again
      assert {:ok, %{id: ^again}} = Control.acknowledge(host_id, again)

      # An ack says the runner keeps it, not that the run took it: the runner records that when its walk does.
      assert RunStore.list_ticket_events(@issue_id, types: ["question.answer_delivered"]) == []

      # Both deliveries acked: a connect sends neither again.
      restart_command_stream()
      assert {:ok, []} = Control.connect(host_id, nil)
      refute_receive {CommandStream, :command, _command}
      assert sent_again.answer.was == "Replace it now"
    end

    test "an answer changed after the run went on from it is owed to the next run until a run's agent takes it",
         %{token: token, repo_key: repo_key, host_id: host_id} do
      ticket = {:ticket, repo_key, @issue_id}
      record = %{repo_key: repo_key, issue_id: @issue_id}
      {:ok, []} = Control.connect(host_id, nil)
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)
      {:ok, _answered} = Questions.answer(ticket, question_id, "Replace it now")
      assert_receive {CommandStream, :command, %{id: id, type: "answer"}}
      assert {:ok, _command} = Control.acknowledge(host_id, id)

      took = fn run_id, delivery_id, kind ->
        TicketEvents.record(repo_key, @issue_id, "question.answer_delivered", %{question_id: question_id, run_id: run_id, delivery_id: delivery_id, kind: kind}, run_id: run_id)
      end

      # Taken back and given again after the runner kept it but before its walk took it: no
      # correction, the answer goes as it stands.
      {:ok, _reopened} = Questions.reopen(ticket, question_id)
      {:ok, _answered} = Questions.answer(ticket, question_id, "Replace it now")
      assert Control.corrections(record, "rework") == []

      # Its walk took it; taken back and given again since; the run ends before its next turn.
      {:ok, _event} = took.("run-1", "#{question_id}:1", "rework")
      {:ok, _reopened} = Questions.reopen(ticket, question_id)
      {:ok, _answered} = Questions.answer(ticket, question_id, "Run both for a week")
      :ok = RunStore.delete_run_spec("run-1")
      delivery_id = "#{question_id}:2"

      assert [%{question_id: ^question_id, delivery_id: ^delivery_id, was: "Replace it now", text: "Run both for a week"}] =
               Control.corrections(record, "rework")

      assert [%{delivery_id: ^delivery_id}] = Control.corrections(record, "implementation")

      # A coding question's correction never goes to Code Review, QA or landing.
      assert Control.corrections(record, "code_review") == []
      assert Control.corrections(record, "qa") == []
      assert Control.corrections(record, "landing") == []

      # A run that took the new answer as its answer (it resumed on it) owes no correction of it.
      {:ok, _event} = took.("run-2", delivery_id, "rework")
      assert Control.corrections(record, "rework") == []
      assert Control.corrections(%{repo_key: nil}, "rework") == []

      # Taken back again with none given yet: the next run is owed the notice, until a turn took it.
      {:ok, _reopened} = Questions.reopen(ticket, question_id)
      back = "#{question_id}:3:back"

      assert [%{question_id: ^question_id, delivery_id: ^back, was: "Run both for a week", taken_back: true}] =
               Control.corrections(record, "rework")

      {:ok, _event} = TicketEvents.record(repo_key, @issue_id, "question.answer_corrected", %{question_id: question_id, delivery_id: back, run_id: "run-3"}, run_id: "run-3")
      assert Control.corrections(record, "rework") == []
    end

    test "an answer to a question a lost run asked goes to the run that went on from its step and waits for it",
         %{token: token, repo_key: repo_key, host_id: host_id} do
      ticket = {:ticket, repo_key, @issue_id}
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)

      # run-1 is lost; run-2 resumes its step and waits for the question.
      spec = RunStore.get_run_spec("run-1")
      :ok = RunStore.delete_run_spec("run-1")
      :ok = RunStore.put_run_spec("run-2", %{spec | run_id: "run-2"} |> Map.put(:resume, %{entry_step: "code", answers: [], awaiting: [question_id]}))
      {:ok, []} = Control.connect(host_id, nil)

      {:ok, _answered} = Questions.answer(ticket, question_id, "Replace it now")
      assert_receive {CommandStream, :command, %{type: "answer", run_id: "run-2", question_id: ^question_id}}

      # Not acked: the host's next connect sends it to run-2 again.
      restart_command_stream()
      assert {:ok, []} = Control.connect(host_id, nil)
      assert_receive {CommandStream, :command, %{type: "answer", run_id: "run-2", question_id: ^question_id}}

      # A run that went on from it after it was answered takes a changed answer too.
      assert RunQuestions.goes_on_from?(%{resume: %{answers: [%{question_id: question_id}]}}, question_id)
      refute RunQuestions.goes_on_from?(%{resume: nil}, question_id)
      :ok = RunStore.delete_run_spec("run-2")
      assert RunQuestions.answering_run(Questions.find(ticket, question_id)) == nil
      assert RunQuestions.answering_run(%{id: "q", asked_by: %{kind: :symphony}}) == nil
    end

    test "a question a lost run asked that is withdrawn is ended for the run that waits on it, live and at each connect",
         %{token: token, repo_key: repo_key, host_id: host_id} do
      ticket = {:ticket, repo_key, @issue_id}
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)
      spec = RunStore.get_run_spec("run-1")
      :ok = RunStore.delete_run_spec("run-1")
      :ok = RunStore.put_run_spec("run-2", %{spec | run_id: "run-2"} |> Map.put(:resume, %{entry_step: "code", answers: [], awaiting: [question_id]}))
      {:ok, []} = Control.connect(host_id, nil)

      {:ok, _withdrawn} = Questions.withdraw(ticket, question_id, "Settled by the fix on main.", cause: "settled")
      assert_receive {CommandStream, :command, %{type: "question.ended", run_id: "run-2", question_id: ^question_id}}

      restart_command_stream()
      assert {:ok, []} = Control.connect(host_id, nil)
      assert_receive {CommandStream, :command, %{type: "question.ended", run_id: "run-2", question_id: ^question_id}}
    end

    test "an answer given before a run's spec was kept goes to it once it is, and an answer its resume carries is not sent again",
         %{token: token, repo_key: repo_key, host_id: host_id} do
      ticket = {:ticket, repo_key, @issue_id}
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)
      spec = RunStore.get_run_spec("run-1")
      :ok = RunStore.delete_run_spec("run-1")
      {:ok, []} = Control.connect(host_id, nil)

      # Answered while run-2's spec, built waiting on it, is not kept yet: no run takes it.
      {:ok, _answered} = Questions.answer(ticket, question_id, "Replace it now")
      refute_receive {CommandStream, :command, %{type: "answer"}}

      :ok = RunStore.put_run_spec("run-2", %{spec | run_id: "run-2"} |> Map.put(:resume, %{entry_step: "code", answers: [], awaiting: [question_id]}))
      assert Control.send_owed("run-2") == :ok
      assert_receive {CommandStream, :command, %{type: "answer", run_id: "run-2", question_id: ^question_id}}

      # A spec that already resumes on that answer is sent nothing.
      resumed = %{question_id: question_id, delivery_id: question_id}
      :ok = RunStore.put_run_spec("run-3", %{spec | run_id: "run-3"} |> Map.put(:resume, %{entry_step: "code", answers: [resumed], awaiting: []}))
      assert Control.send_owed("run-3") == :ok
      refute_receive {CommandStream, :command, %{type: "answer", run_id: "run-3"}}
      assert Control.send_owed("run-none") == :ok
    end

    test "a withdrawn question's end goes to the run again at each connect until its host acks it", %{token: token, repo_key: repo_key, host_id: host_id} do
      ticket = {:ticket, repo_key, @issue_id}
      {:ok, []} = Control.connect(host_id, nil)
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)
      {:ok, _withdrawn} = Questions.withdraw(ticket, question_id, "The ticket was cancelled.")
      assert_receive {CommandStream, :command, %{type: "question.ended", question_id: ^question_id}}

      # Symphony restarts before the host acks it: the host's connect sends it again, from the store.
      restart_command_stream()
      assert {:ok, []} = Control.connect(host_id, nil)
      assert_receive {CommandStream, :command, %{id: id, type: "question.ended", run_id: "run-1", question_id: ^question_id, reason: "The ticket was cancelled."}}

      # Acked: never sent again.
      assert {:ok, _command} = Control.acknowledge(host_id, id)
      restart_command_stream()
      assert {:ok, []} = Control.connect(host_id, nil)
      refute_receive {CommandStream, :command, _command}
    end

    test "a question that lapsed with a Cancel, a Backlog move or a Restart is not sent as ended: the run's stop ends it, as stopped",
         %{token: token, repo_key: repo_key, host_id: host_id} do
      ticket = {:ticket, repo_key, @issue_id}
      {:ok, []} = Control.connect(host_id, nil)

      for lapse <- [:backlog, :restart, {:terminal, "Canceled"}] do
        assert %{"question_id" => question_id} = post_json("/questions", %{question_body() | "title" => "Lapse #{inspect(lapse)}"}, token) |> json_response(200)
        lapsed = fn -> Questions.withdraw_lapsed(ticket, lapse, replies: __MODULE__.NoReplies) end
        {{:ok, [%{id: ^question_id} = withdrawn]}, _log} = with_log(lapsed)
        refute Questions.ends_run?(withdrawn)
        refute_receive {CommandStream, :command, %{type: "question.ended"}}
      end

      restart_command_stream()
      assert {:ok, []} = Control.connect(host_id, nil)
      refute_receive {CommandStream, :command, %{type: "question.ended"}}
    end

    defmodule NoReplies do
      @moduledoc false
      def create_reply(_issue_id, _comment_id, _body), do: :ok
    end

    # The contract the Go host agent's tests decode (`test/support/fixtures/host_agent/question_commands.json`).
    test "an answer and a question's end go down the stream as the host agent's contract fixture has them", %{host_id: host_id} do
      contract = Path.expand("../support/fixtures/host_agent/question_commands.json", __DIR__) |> File.read!() |> Jason.decode!()
      {:ok, []} = Control.connect(host_id, nil)
      wire = fn command -> command |> Jason.encode!() |> Jason.decode!() |> Map.delete("id") end

      question = %{
        id: "q-contract",
        question: "Replace the old job now, or run both for a week?",
        options: [%{label: "Run both for a week"}, %{label: "Replace it now"}],
        answer: %{text: "Run both for a week", option: 1},
        taken_back: ["Replace it now"]
      }

      {:ok, _id} = Control.send_answer(host_id, "run-contract", question)
      assert_receive {CommandStream, :command, answer}
      assert wire.(answer) == Map.delete(contract["answer_command"], "id")

      {:ok, _id} = Control.send_question_ended(host_id, "run-contract", "q-contract", "The ticket was cancelled.")
      assert_receive {CommandStream, :command, ended}
      assert wire.(ended) == Map.delete(contract["question_ended_command"], "id")
    end

    # The contract the Go host agent's tests decode (`test/support/fixtures/host_agent/steer_command.json`).
    test "a steer that answers a failed step goes down the stream as the host agent's contract fixture has it", %{host_id: host_id} do
      contract = Path.expand("../support/fixtures/host_agent/steer_command.json", __DIR__) |> File.read!() |> Jason.decode!()
      {:ok, []} = Control.connect(host_id, nil)
      :ok = RunStore.put_run_spec("run-contract", %{run_id: "run-contract", host_id: host_id, ticket: %{repo_key: "default", issue_id: "issue-contract"}})
      on_exit(fn -> RunStore.delete_run_spec("run-contract") end)

      steer = %{text: "Run the failing test first.", when: "next_turn", trigger: "step_failed_twice", repo_key: "default", issue_id: "issue-contract", failed_step: "tests"}
      :ok = Control.send_steer("run-contract", steer)
      assert_receive {CommandStream, :command, command}
      assert command |> Jason.encode!() |> Jason.decode!() |> Map.drop(["id", "steer_id"]) == Map.drop(contract["steer_command"], ["id", "steer_id"])
    end

    # The host end-to-end jobs' scripted agent asks this question; one Symphony refuses would leave
    # those jobs waiting on a question that never lands.
    test "the question the host end-to-end jobs' scripted agent asks is one Symphony takes", %{token: token} do
      for script <- ["linux-run.json", "macos-run.json"] do
        replies = Path.expand("../../scripts/ci/host-e2e/" <> script, __DIR__) |> File.read!() |> Jason.decode!()
        [arguments] = for reply <- replies, %{"name" => "mcp__symphony__linear_request_human_action", "input" => input} <- reply, do: input
        decision = arguments["decision"]
        body = Map.merge(Map.take(arguments, ~w(title why if_unanswered)), Map.take(decision, ~w(question recommendation_reason options)))

        assert %{"question_id" => _id, "answer" => nil} = post_json("/questions", Map.put(body, "step_id", "code"), token) |> json_response(200)
      end
    end

    defmodule UnreadableRunStore do
      @moduledoc false
      def list_run_specs, do: {:error, :disk_unreadable}
    end

    defmodule AckedUnreadableRunStore do
      @moduledoc false
      def list_run_specs, do: SymphonyElixir.RunStore.list_run_specs()
      def get_answers_delivered(_run_id), do: {:error, :disk_unreadable}
    end

    test "acked answers that cannot be read are taken as none: logged, the stream connects, and the answer goes again",
         %{token: token, host_id: host_id} do
      {:ok, []} = Control.connect(host_id, nil)
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)
      assert {200, %{"move" => "decide"}} = decide("SY-1", question_id, "Replace it now")
      assert_receive {CommandStream, :command, %{id: id, type: "answer"}}
      assert {:ok, %{id: ^id}} = Control.acknowledge(host_id, id)
      restart_command_stream()

      log = capture_log(fn -> assert {:ok, []} = Control.connect(host_id, nil, run_store: AckedUnreadableRunStore) end)
      assert log =~ "Symphony could not read the answers delivered to run run-1 reason=:disk_unreadable"
      assert_receive {CommandStream, :command, %{type: "answer", run_id: "run-1", question_id: ^question_id}}
    end

    test "a store that cannot be read sends nothing on a host's connect, logged, and the stream connects all the same", %{host_id: host_id} do
      log = capture_log(fn -> assert {:ok, []} = Control.connect(host_id, nil, run_store: UnreadableRunStore) end)
      assert log =~ "Answers to the runs on host #{host_id} were not sent on its connect"
      assert log =~ ":disk_unreadable"
      refute_receive {CommandStream, :command, _command}
    end

    test "an answer to a remote run's question that cannot be sent is logged, and the runner gets it by asking again", %{token: token} do
      :ok = RunStore.put_run_spec("run-1", Map.delete(RunStore.get_run_spec("run-1"), :host_id))
      assert %{"question_id" => question_id} = post_json("/questions", question_body(), token) |> json_response(200)

      log = capture_log(fn -> assert {200, %{"move" => "decide"}} = decide("SY-1", question_id, "Run both for a week") end)
      assert log =~ "remote_runs.answer_unsent issue_id=#{@issue_id} issue_identifier=SY-1 run_id=run-1 question_id=#{question_id} reason=:no_host"

      assert %{"answer" => %{"option" => 1}} = post_json("/questions", question_body(), token) |> json_response(200)
    end

    test "an answer to a question no remote run asked sends nothing", %{repo_key: repo_key, host_id: host_id} do
      {:ok, []} = Control.connect(host_id, nil)
      fields = Map.drop(question_body(), ["step_id", "options"])
      request = Map.new(fields, fn {key, value} -> {String.to_existing_atom(key), value} end)
      options = [%{label: "Run both for a week", effect: "Both run.", recommended: true}, %{label: "Replace it now", effect: "It goes."}]

      asked_by = %{kind: :symphony, name: "Step runner", run_id: "run-local"}
      {:ok, local} = Questions.ask({:ticket, repo_key, @issue_id}, Map.put(request, :options, options), step: "code", asked_by: asked_by)
      {:ok, _answered} = Questions.answer({:ticket, repo_key, @issue_id}, local.id, "1")
      refute_receive {CommandStream, :command, _command}
    end

    test "an option's waives names the open checks of the plan the Director's pick waives, checked when it is asked",
         %{token: token, repo_key: repo_key} do
      checks = [%{id: "c1", kind: "outcome", statement: "The gate builds the images.", proof: "test"}]
      shape = %{reason: "Grooming", by: "grooming", shape: "single", layers: ["tooling"]}
      plan = Map.merge(shape, %{summary: "s", text: "t", checks: checks, size: %{tokens: 1, runs: 1}})
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(repo_key, @issue_id, plan)
      [run_both, replace] = question_body()["options"]

      unknown = [Map.put(run_both, "waives", ["c9"]), replace]
      assert %{"error" => %{"message" => message}} = post_json("/questions", question_body(%{"options" => unknown}), token) |> json_response(422)
      assert message =~ "`waives` names c9, not open checks of the ticket's plan. The open checks: c1."

      bad_shape = [Map.put(run_both, "waives", "c1"), replace]
      assert post_json("/questions", question_body(%{"options" => bad_shape}), token).status == 422

      options = [Map.put(run_both, "waives", ["c1"]), replace]
      assert %{"question_id" => question_id} = post_json("/questions", question_body(%{"options" => options}), token) |> json_response(200)
      assert {200, %{"move" => "decide"}} = decide("SY-1", question_id, "Run both for a week")
      assert [%{id: "c1", state: :waived, waived: %{reason: "The person waived it: they picked “Run both for a week”."}}] = SymphonyElixir.TicketChecks.list(@issue_id)
    end

    # SY-33: a field was looked up with `String.to_existing_atom/1`, which raises until some module
    # that names the atom is loaded, so whether an option's `waives` was read depended on load order.
    # The test VM has long loaded such a module: what the compiled module calls is what can be asserted.
    test "no text of a question's request is turned into an atom" do
      beam = Application.app_dir(:symphony_elixir, "ebin/Elixir.SymphonyElixir.RemoteRuns.RunQuestions.beam")
      {:ok, {_module, [imports: calls]}} = :beam_lib.chunks(String.to_charlist(beam), [:imports])

      to_atom? = fn {_module, function, _arity} -> function |> Atom.to_string() |> String.ends_with?("_atom") end
      assert Enum.filter(calls, to_atom?) == []
    end

    test "an option's unlocks names the protected paths the Director's pick grants the ticket, in plain words in the Why",
         %{token: token, repo_key: repo_key, host_id: host_id} do
      {:ok, []} = Control.connect(host_id, nil)
      [run_both, replace] = question_body()["options"]
      options = [Map.put(run_both, "unlocks", [".github/workflows/ci.yml"]), replace]

      assert %{"question_id" => question_id} = post_json("/questions", question_body(%{"options" => options}), token) |> json_response(200)

      assert [%{options: [%{unlocks: [".github/workflows/ci.yml"]}, %{unlocks: []}], why: why}] = Questions.open({:ticket, repo_key, @issue_id})
      assert why =~ "“Run both for a week” lets this ticket change a CI workflow or GitHub setting"

      assert {200, %{"move" => "decide"}} = decide("SY-1", question_id, "Run both for a week")
      assert [%{path: ".github/workflows/ci.yml"}] = PathUnlock.grants(%{id: @issue_id, identifier: "SY-1"})

      # SY-31: the answer brings the run the grant, so its next turns may edit the path.
      assert_receive {CommandStream, :command, %{type: "answer", question_id: ^question_id, answer: sent}}
      assert [%{path: ".github/workflows/ci.yml"}] = sent.path_unlocks

      # Read as each turn starts: the ticket's grants now, whatever decision made them; a run with no spec is 404.
      read = fn run_id, run_token -> build_conn() |> put_req_header("authorization", "Bearer " <> run_token) |> get("/run-api/#{run_id}/path_unlocks") end
      assert %{"path_unlocks" => [%{"path" => ".github/workflows/ci.yml"}]} = read.("run-1", token) |> json_response(200)
      {unrecorded, _digest} = RunToken.mint("run-9")
      assert %{"error" => %{"code" => "not_found"}} = read.("run-9", unrecorded) |> json_response(404)

      unprotected = [Map.put(run_both, "unlocks", ["lib/parser.ex"]), replace]
      refused = post_json("/questions", question_body(%{"options" => unprotected, "step_id" => "review"}), token)
      assert %{"error" => %{"code" => "invalid_question", "message" => message}} = json_response(refused, 422)
      assert message =~ "not protected: lib/parser.ex"
    end

    test "a pick that pauses the ticket, or sends its pull request back to review unchanged, is Symphony's to carry out: the run is told nothing",
         %{token: token, repo_key: repo_key, host_id: host_id} do
      ticket = {:ticket, repo_key, @issue_id}
      {:ok, []} = Control.connect(host_id, nil)
      [run_both, replace] = question_body()["options"]

      pausing = [Map.put(run_both, "pause", true), Map.put(replace, "pause", false)]
      assert %{"question_id" => question_id} = post_json("/questions", question_body(%{"options" => pausing}), token) |> json_response(200)
      assert [%{options: [%{pause: true}, kept]}] = Questions.open(ticket)
      refute Map.has_key?(kept, :pause)
      {:ok, _answered} = Questions.answer(ticket, question_id, "1")
      refute_receive {CommandStream, :command, %{type: "answer", question_id: ^question_id}}

      returning = question_body(%{"title" => "Hand it back", "options" => [Map.put(run_both, "back_to_review", true), replace]})
      :ok = TicketSignals.record_phase(repo_key, @issue_id, "In Progress")
      assert %{"error" => %{"message" => message}} = post_json("/questions", returning, token) |> json_response(422)
      assert message =~ "sends the pull request back to review unchanged, but the ticket is in In Progress, not Rework"

      :ok = TicketSignals.record_phase(repo_key, @issue_id, "Rework")
      assert %{"question_id" => question_id} = post_json("/questions", returning, token) |> json_response(200)
      assert [%{options: [%{move: %{to: "Code Review", handoff: %{head: nil}}}, _replace]}] = Questions.open(ticket)
      {:ok, _answered} = Questions.answer(ticket, question_id, "1")
      refute_receive {CommandStream, :command, %{type: "answer", question_id: ^question_id}}

      misshapen = question_body(%{"title" => "Odd", "options" => [Map.put(run_both, "pause", "yes"), replace]})
      assert post_json("/questions", misshapen, token).status == 422
    end

    test "an answer taken back with none given yet is told to the run, live and at each connect, and its grant is withdrawn until a new answer gives it",
         %{token: token, repo_key: repo_key, host_id: host_id} do
      ticket = {:ticket, repo_key, @issue_id}
      issue = %{id: @issue_id, identifier: "SY-1"}
      {:ok, []} = Control.connect(host_id, nil)
      [run_both, replace] = question_body()["options"]
      options = [Map.put(run_both, "unlocks", [".github/workflows/ci.yml"]), replace]
      assert %{"question_id" => question_id} = post_json("/questions", question_body(%{"options" => options}), token) |> json_response(200)
      assert {200, %{"move" => "decide"}} = decide("SY-1", question_id, "Run both for a week")
      assert_receive {CommandStream, :command, %{type: "answer", delivery_id: ^question_id}}
      assert [%{path: ".github/workflows/ci.yml"}] = PathUnlock.grants(issue)

      # The Director's Undo, and no new answer: the run is told, with the grant gone.
      {:ok, _reopened} = Questions.reopen(ticket, question_id)
      back = "#{question_id}:1:back"
      assert_receive {CommandStream, :command, %{type: "answer", delivery_id: ^back, answer: notice}}
      assert %{taken_back: true, was: "Run both for a week", question_id: ^question_id, path_unlocks: []} = notice
      assert PathUnlock.grants(issue) == []

      # Not acked: the host's next connect sends it again; acked, never again.
      restart_command_stream()
      assert {:ok, []} = Control.connect(host_id, nil)
      assert_receive {CommandStream, :command, %{id: id, type: "answer", delivery_id: ^back}}
      assert {:ok, _command} = Control.acknowledge(host_id, id)
      restart_command_stream()
      assert {:ok, []} = Control.connect(host_id, nil)
      refute_receive {CommandStream, :command, %{delivery_id: ^back}}

      # A new answer gives the grant again.
      {:ok, _answered} = Questions.answer(ticket, question_id, "1")
      assert_receive {CommandStream, :command, %{type: "answer", delivery_id: delivery, answer: answer}}
      assert [%{path: ".github/workflows/ci.yml"}] = answer.path_unlocks
      assert delivery == "#{question_id}:1"
      assert [%{path: ".github/workflows/ci.yml"}] = PathUnlock.grants(issue)

      # A question no remote run waits on sends nothing.
      assert RunQuestions.send_taken_back(%{id: "q", asked_by: %{kind: :symphony}}) == :not_remote
    end

    test "a question that misses the writing standard or is malformed is 422; a run with no spec is 404", %{token: token} do
      refused = post_json("/questions", question_body(%{"why" => ""}), token)
      assert %{"error" => %{"code" => "invalid_question", "message" => message}} = json_response(refused, 422)
      assert message =~ "why"

      # With no why at all, an unlocking option's sentence does not stand in for one.
      [run_both, replace] = question_body()["options"]
      unlocking = [Map.put(run_both, "unlocks", ["WORKFLOW.md"]), replace]
      no_why = question_body(%{"options" => unlocking}) |> Map.delete("why")
      assert %{"error" => %{"code" => "invalid_question", "message" => message}} = post_json("/questions", no_why, token) |> json_response(422)
      assert message =~ "why"

      bad_tradeoff = [%{"label" => "A", "effect" => "B", "tradeoffs" => ["risky"]}, %{"label" => "C", "effect" => "D", "recommended" => "yes"}]

      bad_unlocks = [%{"label" => "A", "effect" => "B", "unlocks" => "WORKFLOW.md"}, %{"label" => "C", "effect" => "D", "unlocks" => [7]}]

      broken_bodies = [%{"step_id" => ""}, %{"step_id" => 7}, %{"options" => "two"}, %{"options" => ["a", "b"]}, %{"options" => bad_tradeoff}]

      for broken <- broken_bodies ++ [%{"options" => bad_unlocks}, %{"title" => 3}] do
        assert %{"error" => %{"code" => "invalid_question"}} = post_json("/questions", question_body(broken), token) |> json_response(422)
      end

      {unrecorded, _digest} = RunToken.mint("run-9")

      conn =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer " <> unrecorded)
        |> post("/run-api/run-9/questions", Jason.encode!(question_body()))

      assert json_response(conn, 404)

      # A spec whose ticket the store cannot name holds no question.
      :ok =
        RunStore.put_run_spec("run-9", %{
          run_id: "run-9",
          ticket: %{repo_key: " ", issue_id: "issue-9", identifier: "SY-9"},
          repo: %{git_url: "unused", base_commit: "unused", branch: "auto/SY-9"}
        })

      conn =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer " <> unrecorded)
        |> post("/run-api/run-9/questions", Jason.encode!(question_body()))

      assert %{"error" => %{"code" => "unavailable"}} = json_response(conn, 503)
    end

    test "a forwarded tool answers with its MCP result; a local or unknown one is 404, a body that is no object 422", %{token: token, repo_key: repo_key} do
      assert %{"content" => [%{"type" => "text", "text" => text}], "isError" => false} = post_json("/tools/ticket_repo", %{"issue_id" => "issue-other"}, token) |> json_response(200)
      assert %{"key" => ^repo_key} = Jason.decode!(text)

      assert %{"error" => %{"code" => "not_forwarded"}} = post_json("/tools/run_tests", %{"files" => []}, token) |> json_response(404)
      assert %{"error" => %{"code" => "not_forwarded"}} = post_json("/tools/nope", %{}, token) |> json_response(404)
      assert %{"error" => %{"code" => "invalid_arguments"}} = post_json("/tools/ticket_repo", ["a"], token) |> json_response(422)

      {unrecorded, _digest} = RunToken.mint("run-9")

      conn =
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("authorization", "Bearer " <> unrecorded)
        |> post("/run-api/run-9/tools/ticket_repo", "{}")

      assert %{"error" => %{"code" => "not_found"}} = json_response(conn, 404)
    end

    test "a wait for the Conductor's answers whose ticket's history cannot be read is refused, to be asked again", %{token: token} do
      wait = fn -> post_json("/waiver_answers", %{"check_ids" => ["c1"]}, token) |> json_response(503) end
      assert %{"error" => %{"code" => "unavailable"}} = run_store_table_unreadable(:symphony_run_store_ticket_events, wait)
    end

    test "a runner that continues calls is never kept past the wait: a call going on answers 202 and is waited on again", %{token: token} do
      continue = fn conn -> conn |> put_req_header("authorization", "Bearer " <> token) |> put_req_header("symphony-tool-calls", "continue") end
      post_continue = fn path, body -> build_conn() |> put_req_header("content-type", "application/json") |> continue.() |> post("/run-api/run-1" <> path, Jason.encode!(body)) end
      get_call = fn id -> build_conn() |> continue.() |> get("/run-api/run-1/tool_calls/" <> id) end

      # A quick call is answered at once, a refusal too.
      assert %{"isError" => false} = post_continue.("/tools/ticket_repo", %{}) |> json_response(200)
      assert %{"error" => %{"code" => "not_forwarded"}} = post_continue.("/tools/nope", %{}) |> json_response(404)

      # A call sent again with its key is the same call, also once Symphony forgot it in a restart;
      # a key of another shape is none.
      record = fn key ->
        build_conn()
        |> put_req_header("content-type", "application/json")
        |> put_req_header("symphony-tool-call-key", key)
        |> continue.()
        |> post("/run-api/run-1/tools/ticket_record", Jason.encode!(%{"type" => "note", "payload" => %{"text" => "Once"}}))
        |> json_response(200)
      end

      assert %{"isError" => false} = once = record.("key-of-the-runner-1")
      assert record.("key-of-the-runner-1") == once
      :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, ToolCalls)
      {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, ToolCalls)
      assert record.("key-of-the-runner-1") == once
      assert length(TicketEvents.query(@issue_id, types: ["note"])) == 1
      assert %{"isError" => false} = record.("short")
      assert length(TicketEvents.query(@issue_id, types: ["note"])) == 2

      # A call still going when the wait ends: 202 with its id, then its result.
      previous = Application.get_env(:symphony_elixir, :run_api_response_wait_ms)
      Application.put_env(:symphony_elixir, :run_api_response_wait_ms, 20)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:symphony_elixir, :run_api_response_wait_ms, previous),
          else: Application.delete_env(:symphony_elixir, :run_api_response_wait_ms)
      end)

      test = self()
      held = fn -> send(test, {:call, self()}) && receive(do: (:go -> {:ok, %{"content" => [], "isError" => false}})) end
      assert {:pending, id} = ToolCalls.run("run-1", held, 0)
      assert_receive {:call, call}
      assert %{"call_id" => ^id} = get_call.(id) |> json_response(202)
      send(call, :go)
      assert eventually(fn -> get_call.(id).status == 200 end)
      assert %{"content" => [], "isError" => false} = get_call.(id) |> json_response(200)

      # Another run's call, or none, is not found; a call that crashed is a failure.
      {:pending, other} = ToolCalls.run("run-9", held, 0)
      assert %{"error" => %{"code" => "unknown_call"}} = get_call.(other) |> json_response(404)
      assert %{"error" => %{"code" => "unknown_call"}} = get_call.("nope") |> json_response(404)

      capture_log(fn ->
        {:ok, {:error, {:crashed, _reason}}} = ToolCalls.run("run-1", fn -> exit(:boom) end, 1_000)
      end)

      {:pending, crashing} = ToolCalls.run("run-1", fn -> receive(do: (:never -> :ok), after: (50 -> exit(:boom))) end, 0)
      capture_log(fn -> assert eventually(fn -> get_call.(crashing).status == 500 end) end)

      log =
        capture_log(fn ->
          assert %{"error" => %{"code" => "tool_failed", "message" => message}} = get_call.(crashing) |> json_response(500)
          assert message =~ "Symphony itself failed while it ran"
          refute message =~ "boom"
        end)

      assert [_line, reference] = Regex.run(~r/run_api.tool_call_crashed run_id=run-1 tool= reference=([0-9A-F]{8}) reason=:boom/, log)
      # The ticket holds the error under the reference the answer gave.
      events = RunStore.list_ticket_events(@issue_id, [])
      assert %{payload: %{tool: "unknown", error: ":boom"}, run_id: "run-1"} = Enum.find(events, &(&1.type == "tool.crashed" and &1.payload.reference == reference))
    end

    test "the plan's open checks are read now, with what a refusal of them answers; a run with no spec is 404", %{token: token, repo_key: repo_key} do
      plan = %{shape: "single", layers: ["engine"], summary: "s", text: "t", size: %{tokens: 1, runs: 1}, reason: "Grooming", by: "grooming"}
      checks = [%{id: "c1", kind: "outcome", statement: "It works.", proof: "test"}]
      {:ok, _plan} = TicketPlan.write(repo_key, @issue_id, Map.put(plan, :checks, checks))

      read = fn run_id, run_token -> build_conn() |> put_req_header("authorization", "Bearer " <> run_token) |> get("/run-api/#{run_id}/unproved_checks") end

      assert %{"unproved_checks" => [%{"id" => "c1", "statement" => "It works.", "state" => "open"}], "refused_checks_answer" => "retry", "proof_claims" => [], "plan_version" => 1} =
               read.("run-1", token) |> json_response(200)

      # A proof by a test is a claim the runner's checks step judges: what it rests on rides along.
      proof = %{check_id: "c1", by: "test", test: "test/it_test.exs: it works"}
      {:ok, _proved} = SymphonyElixir.TicketChecks.prove(repo_key, @issue_id, proof, actor: {:agent, "run-1", "implementation"})

      assert %{"unproved_checks" => [], "proof_claims" => [%{"id" => "c1", "state" => "proved", "rests_on" => %{"test" => "test/it_test.exs"}}]} =
               read.("run-1", token) |> json_response(200)

      {unrecorded, _digest} = RunToken.mint("run-9")
      assert %{"error" => %{"code" => "not_found"}} = read.("run-9", unrecorded) |> json_response(404)
    end
  end

  describe "saved work" do
    setup do
      root = Path.join(System.tmp_dir!(), "run-api-saved-#{System.unique_integer([:positive])}")
      Application.put_env(:symphony_elixir, :saved_work_root, root)

      on_exit(fn ->
        Application.delete_env(:symphony_elixir, :saved_work_root)
        File.rm_rf(root)
      end)

      # The host the run is on, of a system its save goes back to.
      {:ok, %{token: enrolment}} = SymphonyElixir.Infrastructure.mint_enrolment_token("pac_owned")
      {:ok, %{host: host}} = SymphonyElixir.Infrastructure.enrol_host(enrolment, %{name: "linux-1", agent_version: "0.1.4"})
      report = %{status: "live", services: %{}, machine: %{}, capacity: %{host_kind: "linux", slots_total: 2, slots_used: 0}}
      {:ok, _host} = SymphonyElixir.Infrastructure.report_host(host.id, report)

      ticket = %{repo_key: "symphony", issue_id: @issue_id, identifier: "SY-1"}
      spec = %{run_id: "run-1", host_id: host.id, ticket: ticket, kind: "implementation", steps: []}
      :ok = RunStore.put_run_spec("run-1", spec)
      %{spec: spec}
    end

    defp put_piece(token, run_id, name, body, sha256) do
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/octet-stream")
      |> put_req_header("x-sha256", sha256)
      |> put("/run-api/#{run_id}/saved_work/#{name}", body)
    end

    defp get_piece(token, run_id, name), do: build_conn() |> put_req_header("authorization", "Bearer " <> token) |> get("/run-api/#{run_id}/saved_work/#{name}")

    defp digest(body), do: :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)

    test "a run sends its pieces, reports work.saved, and the next run on another VM reads them back", %{token: token, spec: spec} do
      body = :crypto.strong_rand_bytes(9_000_000)
      assert put_piece(token, "run-1", "commits.bundle", body, digest(body)) |> json_response(200) == %{"kept" => true}

      saved = %{"run_id" => "run-1", "head" => "abc", "pieces" => [%{"name" => "commits.bundle", "sha256" => digest(body), "bytes" => byte_size(body)}]}
      batch = %{"protocol" => 1, "reports" => [%{"seq" => 1, "type" => "work.saved", "payload" => saved}]}
      assert post_reports(batch, token) |> json_response(200) == %{"applied_through" => 1}
      assert [%{type: "work.saved"}] = TicketEvents.query(@issue_id, types: ["work.saved"])
      assert %{"run_id" => "run-1", "head" => "abc"} = SavedWork.latest("symphony", @issue_id)

      :ok = RunStore.put_run(%{repo_key: "symphony", run_id: "run-2", issue_id: @issue_id, started_at: DateTime.utc_now()})
      :ok = RunStore.put_run_spec("run-2", Map.merge(spec, %{run_id: "run-2", saved_work: SavedWork.latest("symphony", @issue_id)}))
      {token_2, _digest} = RunToken.mint("run-2")
      assert get_piece(token_2, "run-2", "commits.bundle") |> response(200) == body
      assert %{"error" => %{"code" => "not_found"}} = get_piece(token_2, "run-2", "changes.patch") |> json_response(404)
      assert %{"error" => %{"code" => "unknown_piece"}} = get_piece(token_2, "run-2", "other") |> json_response(422)
    end

    test "a body cut off, or one that cannot be written, is answered with why and leaves no file behind", %{token: token} do
      receiving = Path.join(SavedWork.root(), ".receiving")

      cut_off =
        :put
        |> Phoenix.ConnTest.build_conn("/run-api/run-1/saved_work/changes.patch", "")
        |> then(fn %{adapter: {_test_adapter, state}} = conn -> %{conn | adapter: {__MODULE__.CutOffBody, state}} end)
        |> Plug.Conn.assign(:run_id, "run-1")
        |> SymphonyElixirWeb.RunApiController.put_saved_work(%{"piece" => "changes.patch"})

      assert %{"error" => %{"code" => "body_unread", "message" => "The piece could not be read whole: :timeout"}} = json_response(cut_off, 400)
      assert File.ls!(receiving) == []

      File.chmod!(receiving, 0o500)
      on_exit(fn -> File.chmod(receiving, 0o700) end)
      unwritten = put_piece(token, "run-1", "changes.patch", "x", digest("x"))
      assert %{"error" => %{"code" => "unwritten", "message" => "The piece could not be written: permission denied"}} = json_response(unwritten, 500)
      File.chmod!(receiving, 0o700)
      assert File.ls!(receiving) == []
    end

    test "a piece that is not the one sent, no piece, of no run or too large is refused; a save not borne out is on the ticket", %{token: token} do
      assert %{"error" => %{"code" => "sha256_differs"}} = put_piece(token, "run-1", "changes.patch", "x", digest("y")) |> json_response(422)
      assert %{"error" => %{"code" => "unknown_piece"}} = put_piece(token, "run-1", "other", "x", digest("x")) |> json_response(422)

      :ok = RunStore.put_run(%{repo_key: "symphony", run_id: "run-9", issue_id: @issue_id, started_at: DateTime.utc_now()})
      {unrecorded, _digest} = RunToken.mint("run-9")
      assert %{"error" => %{"code" => "not_found"}} = put_piece(unrecorded, "run-9", "changes.patch", "x", digest("x")) |> json_response(404)

      Application.put_env(:symphony_elixir, :saved_piece_max_bytes, 4)
      on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_piece_max_bytes) end)
      assert %{"error" => %{"code" => "too_large"}} = put_piece(token, "run-1", "changes.patch", "12345", digest("12345")) |> json_response(413)

      saved = %{"run_id" => "run-1", "head" => "abc", "pieces" => [%{"name" => "changes.patch", "sha256" => digest("x"), "bytes" => 1}]}
      batch = %{"protocol" => 1, "reports" => [%{"seq" => 1, "type" => "work.saved", "payload" => saved}]}
      assert post_reports(batch, token) |> json_response(200) == %{"applied_through" => 1}
      assert [%{payload: %{error: "changes.patch was never received."}}] = TicketEvents.query(@issue_id, types: ["work.save_failed"])
      assert SavedWork.latest("symphony", @issue_id) == nil

      # A run's pieces together have a most too.
      Application.put_env(:symphony_elixir, :saved_work_max_bytes, 5)
      on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_work_max_bytes) end)
      assert put_piece(token, "run-1", "changes.patch", "123", digest("123")) |> json_response(200) == %{"kept" => true}

      assert %{"error" => %{"code" => "too_large", "message" => "A run's saved work is at most 5 bytes"}} =
               put_piece(token, "run-1", "session.jsonl", "123", digest("123")) |> json_response(413)
    end
  end

  defmodule CutOffBody do
    @moduledoc false
    # The test adapter, but its body is cut off: Bandit answers a read that timed out or a closed connection so.
    def read_req_body(_state, _opts), do: {:error, :timeout}
    defdelegate send_resp(state, status, headers, body), to: Plug.Adapters.Test.Conn
  end
end
