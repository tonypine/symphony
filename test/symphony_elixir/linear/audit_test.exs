defmodule SymphonyElixir.Linear.AuditTest do
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, json_response: 2]

  alias SymphonyElixir.AuditLog
  alias SymphonyElixir.AuditLog.Writer
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.HumanActions.Collector
  alias SymphonyElixir.Linear.{Audit, RateLimit, Usage}
  alias SymphonyElixir.{PlanBrief, TicketState}
  alias SymphonyElixirWeb.AuditController

  @endpoint SymphonyElixirWeb.Endpoint
  @token "lin_api_audit_token_value_123"
  @description "The private description text of the ticket"
  @comment "A private comment body nobody may log"
  @update_comment """
  mutation SymphonyAgentUpdateComment($issueId: String!, $body: String!) {
    commentCreate(input: {issueId: $issueId, body: $body}) { success }
  }
  """
  @read_issue "query SymphonyIssueById($issueId: String!) { issue(id: $issueId) { id description } }"

  setup do
    ensure_symphony_started!()
    RateLimit.reset()
    on_exit(&RateLimit.reset/0)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_api_token: @token,
      tracker_endpoint: "http://127.0.0.1:9/graphql"
    )

    run_id = "run-audit-#{System.unique_integer([:positive])}"
    %{run_id: run_id, issue_id: "issue-#{run_id}", since: DateTime.to_iso8601(DateTime.utc_now())}
  end

  describe "a request through the Linear client" do
    test "writes exactly one entry with the time, operation, access, caller, ticket, repo, run, outcome and duration", ctx do
      repo_key = Config.repo_key!()

      variables = %{issueId: ctx.issue_id, body: @comment}
      assert {:ok, _body} = in_run(ctx, fn -> Client.graphql(@update_comment, variables, request_fun: answer(200)) end)

      assert [entry] = entries(run_id: ctx.run_id)

      assert %{
               "event_type" => "linear_request",
               "operation" => "SymphonyAgentUpdateComment",
               "access" => "write",
               "transport" => "graphql",
               "caller" => "agent:ACME-1",
               "tool" => "linear_graphql",
               "issue_id" => issue_id,
               "issue_identifier" => "ACME-1",
               "repo_key" => ^repo_key,
               "run_id" => run_id,
               "run_kind" => "implementation",
               "outcome" => "ok",
               "status" => 200,
               "sent" => true,
               "filed" => false,
               "duration_ms" => duration_ms,
               "timestamp" => timestamp
             } = entry

      assert issue_id == ctx.issue_id
      assert run_id == ctx.run_id
      assert is_integer(duration_ms) and duration_ms >= 0
      assert {:ok, _at, 0} = DateTime.from_iso8601(timestamp)
    end

    test "names the ticket from the request's issueId when no run context does, and reads as a read" do
      issue_id = "issue-bare-#{System.unique_integer([:positive])}"

      read = fn -> Client.graphql(@read_issue, %{"issueId" => issue_id}, request_fun: answer(200)) end
      assert {:ok, _body} = Usage.with_caller(:orchestrator, read)

      assert [%{"caller" => "orchestrator", "access" => "read", "operation" => "SymphonyIssueById", "issue_id" => ^issue_id} = entry] =
               entries(issue: issue_id)

      refute Map.has_key?(entry, "run_id")

      Usage.with_context(%{issue_id: issue_id}, fn -> Client.graphql("not a document", %{}, request_fun: answer(200)) end)
      assert [_read, %{"operation" => "unnamed"}] = entries(issue: issue_id)
    end

    test "a read that names its ticket as $id or $ids, with no run context, writes one entry naming its ticket, filed when held", ctx do
      n = System.unique_integer([:positive])
      {filed_id, new_id, identifier} = {"issue-held-#{n}", "issue-new-#{n}", "AUD-#{n}"}
      :ok = RunStore.put_ticket_state(TicketState.new(Config.repo_key!(), filed_id, %{issue_identifier: identifier, labels: ["plan"], observed_at: DateTime.utc_now()}))

      Usage.with_caller(:orchestrator, fn ->
        # The read by ids is one request about both tickets: one entry naming them all.
        Client.fetch_issue_states_by_ids_for_test([filed_id, new_id], read_with(%{"issues" => %{"nodes" => []}}))
        Client.fetch_issue_by_identifier_for_test(identifier, read_with(%{"issue" => nil}))
        Client.fetch_issue_by_identifier_for_test("NEW-#{n}", read_with(%{"issue" => nil}))
        Collector.read_more_pages([issue_node(filed_id, true)], linear_client(issue_node(filed_id, false)))
      end)

      assert [by_ids] = entries(operation: "SymphonyLinearIssuesById", issue: new_id)
      assert %{"caller" => "orchestrator", "access" => "read", "issue_ids" => [^filed_id, ^new_id], "filed_issue_ids" => [^filed_id], "filed" => true} = by_ids
      refute Map.has_key?(by_ids, "issue_id")

      assert [%{"operation" => "SymphonyLinearIssueByIdentifier", "issue_id" => ^filed_id, "issue_identifier" => ^identifier, "filed" => true} = by_identifier] =
               entries(issue: identifier, operation: "SymphonyLinearIssueByIdentifier")

      assert by_identifier["repo_key"] == Config.repo_key!()
      new_identifier = "NEW-#{n}"
      assert [%{"issue_identifier" => ^new_identifier, "filed" => false} = unheld] = entries(issue: new_identifier)
      refute Map.has_key?(unheld, "issue_id")

      assert [%{"operation" => "SymphonyHumanActionsComments", "issue_id" => ^filed_id, "filed" => true}] =
               entries(issue: filed_id, operation: "SymphonyHumanActionsComments")

      # A plan's review brief, read by $id outside any run, is the filed ticket's.
      brief_client = linear_client(issue_node(filed_id, false))
      brief_opts = [linear_client: brief_client, settings: %{tracker: %{kind: "linear"}}]
      assert {:ok, _brief} = PlanBrief.capture({Config.repo_key!(), filed_id}, brief_opts)

      assert [%{"operation" => "SymphonyPlanBrief", "issue_id" => ^filed_id, "filed" => true}] =
               entries(issue: filed_id, operation: "SymphonyPlanBrief")

      # Inside a run, a read of another ticket names that ticket, not the run's.
      in_run(ctx, fn -> Client.fetch_issue_states_by_ids_for_test([new_id], read_with(%{"issues" => %{"nodes" => []}})) end)
      assert [%{"issue_id" => ^new_id, "run_id" => run_id, "filed" => false} = other] = entries(issue: new_id, run_id: ctx.run_id)
      assert run_id == ctx.run_id
      refute Map.has_key?(other, "issue_identifier")
    end

    test "an error, a rate-limited answer and a call the local gate refuses are each one entry with their outcome", ctx do
      in_run(ctx, fn ->
        capture_log(fn ->
          vars = %{issueId: ctx.issue_id}
          refused = fn _payload, _headers -> {:error, :econnrefused} end
          assert {:error, _reason} = Client.graphql(@read_issue, vars, request_fun: refused)
          assert {:error, {:linear_api_status, 500, _body}} = Client.graphql("{ viewer { id } }", %{}, request_fun: answer(500))
          limited = rate_limited()
          assert {:error, {:linear_rate_limited, _retry}} = Client.graphql(@read_issue, vars, request_fun: limited)
          assert {:error, {:linear_rate_limited, _retry}} = Client.graphql(@read_issue, vars, request_fun: answer(200))
        end)
      end)

      assert [
               %{"outcome" => "error", "sent" => true} = refused,
               %{"outcome" => "error", "status" => 500, "operation" => "anonymous:viewer"},
               %{"outcome" => "rate_limited", "status" => 400, "sent" => true},
               %{"outcome" => "rate_limited", "sent" => false} = gated
             ] = entries(run_id: ctx.run_id)

      refute Map.has_key?(refused, "status")
      refute Map.has_key?(gated, "status")
    end

    test "a request the client can't send for want of a key is logged as an error that was not sent", ctx do
      write_workflow_file!(Workflow.workflow_file_path(), tracker_api_token: nil)

      in_run(ctx, fn ->
        vars = %{issueId: ctx.issue_id}
        capture_log(fn -> assert {:error, _reason} = Client.graphql(@read_issue, vars, request_fun: answer(200)) end)
      end)

      assert [%{"outcome" => "error", "sent" => false}] = entries(run_id: ctx.run_id)
    end
  end

  describe "file uploads and downloads against Linear's storage" do
    test "an upload and a download each write exactly one entry, with no URL", ctx do
      url = "https://uploads.linear.app/signed/file.png?signature=secret-signature"

      in_run(ctx, fn ->
        assert {:ok, %{status: 200}} = Client.storage(:upload, fn -> {:ok, %{status: 200, url: url}} end)
        assert {:ok, %{status: 200}} = Client.storage(:download, fn -> {:ok, %{status: 200, body: "png"}} end)
        assert {:ok, %{status: 429}} = Client.storage(:download, fn -> {:ok, %{status: 429}} end)
        assert {:error, :timeout} = Client.storage(:upload, fn -> {:error, :timeout} end)
      end)

      assert [upload, download, limited, failed] = entries(run_id: ctx.run_id)

      assert %{"operation" => "fileUpload", "access" => "write", "transport" => "upload", "outcome" => "ok", "tool" => "linear_graphql"} = upload
      assert %{"operation" => "fileDownload", "access" => "read", "transport" => "download", "outcome" => "ok", "status" => 200} = download
      assert %{"outcome" => "rate_limited"} = limited
      assert %{"operation" => "fileUpload", "outcome" => "error"} = failed

      for entry <- [upload, download, limited, failed] do
        assert entry["issue_id"] == ctx.issue_id
        assert entry["run_id"] == ctx.run_id
        refute Jason.encode!(entry) =~ "signature"
      end
    end
  end

  describe "an agent tool's Linear call" do
    test "writes one entry per request, naming the tool, the run and the ticket, and none of its text", ctx do
      issue = %Issue{id: ctx.issue_id, identifier: "ACME-2"}
      parent = self()

      client = fn query, variables, opts ->
        send(parent, :linear_request)
        Client.graphql(query, variables, Keyword.put(opts, :request_fun, answer(200, %{"attachmentLinkURL" => %{"success" => true}})))
      end

      response =
        DynamicTool.execute("linear_attach_url", %{"url" => "https://github.com/acme/hub/pull/9", "title" => @comment},
          issue: issue,
          run_id: ctx.run_id,
          run_kind: "implementation",
          linear_client: client
        )

      assert response["success"] == true
      assert_received :linear_request
      refute_received :linear_request

      assert [entry] = entries(run_id: ctx.run_id)

      assert %{
               "caller" => "agent:ACME-2",
               "tool" => "linear_attach_url",
               "issue_identifier" => "ACME-2",
               "run_kind" => "implementation",
               "access" => "write",
               "outcome" => "ok"
             } = entry

      assert entry["issue_id"] == ctx.issue_id
      refute Jason.encode!(entry) =~ @comment
    end
  end

  test "no entry holds the text of a description or a comment, or a token", ctx do
    in_run(ctx, fn ->
      described = answer(200, %{"issue" => %{"description" => @description}})
      Client.graphql(@update_comment, %{issueId: ctx.issue_id, body: @comment}, request_fun: described)
      Client.graphql(@read_issue, %{issueId: ctx.issue_id}, request_fun: described)
    end)

    entries = entries(run_id: ctx.run_id)
    assert length(entries) == 2

    for entry <- entries, text = Jason.encode!(entry), secret <- [@description, @comment, @token, "variables", "query"] do
      refute text =~ secret
    end
  end

  test "a touch of a ticket Symphony holds a record of is filed; any other is ingest", ctx do
    filed_id = "issue-filed-#{System.unique_integer([:positive])}"
    record = TicketState.new(Config.repo_key!(), filed_id, %{issue_identifier: "ACME-77", observed_at: DateTime.utc_now()})
    :ok = RunStore.put_ticket_state(record)

    Usage.with_context(%{run_id: ctx.run_id}, fn ->
      Client.graphql(@read_issue, %{issueId: filed_id}, request_fun: answer(200))
      Client.graphql(@read_issue, %{issueId: ctx.issue_id}, request_fun: answer(200))
      Client.graphql("query SymphonyLinearPoll { issues { nodes { id } } }", %{}, request_fun: answer(200))
    end)

    assert [filed, new, poll] = entries(run_id: ctx.run_id)
    assert %{"filed" => true, "issue_identifier" => "ACME-77"} = filed
    assert filed["repo_key"] == Config.repo_key!()
    assert %{"filed" => false} = new
    assert %{"filed" => false} = poll
    refute Map.has_key?(poll, "issue_id")
  end

  test "entries written before a restart of the audit writer are read back after it", ctx do
    name = :"linear_audit_writer_#{System.unique_integer([:positive])}"
    start_supervised!({Writer, name: name}, id: name)

    Usage.with_context(%{run_id: ctx.run_id, issue_id: ctx.issue_id}, fn ->
      for operation <- ["BeforeRestartOne", "BeforeRestartTwo"] do
        :ok = Audit.record_request(operation, :read, :ok, 3, writer: name)
      end
    end)

    # Stopping the writer writes what is still queued for it; nothing of the entries lives in memory.
    :ok = stop_supervised(name)
    start_supervised!({Writer, name: name}, id: name)

    assert ["BeforeRestartOne", "BeforeRestartTwo"] = entries(run_id: ctx.run_id) |> Enum.map(& &1["operation"])
    assert Writer.flush(:"no_writer_#{System.unique_integer([:positive])}") == :ok
  end

  test "records a request with no options and summarizes with no options", ctx do
    assert Audit.request_type() == "linear_request"
    assert Audit.webhook_type() == "linear_webhook_delivery"
    operation = "NoOptions#{System.unique_integer([:positive])}"

    :ok = Usage.with_context(%{run_id: ctx.run_id}, fn -> Audit.record_request(operation, :read, :ok, 2) end)

    assert [%{"operation" => ^operation, "access" => "read", "outcome" => "ok"}] = entries(operation: operation)
    assert {:ok, %{requests: %{total: total}}} = Audit.summary()
    assert total >= 1
  end

  describe "a report of a request the macOS app sent itself" do
    test "writes one entry under the caller mac_app with what the report names, and refuses a malformed one", ctx do
      operation = "SymphonyBarProjects#{System.unique_integer([:positive])}"

      report = %{"operation" => operation, "access" => "read", "outcome" => "ok", "duration_ms" => 12, "status" => 200, "body" => @comment}
      assert :ok = Usage.with_context(%{run_id: ctx.run_id}, fn -> Audit.record_reported_request(report) end)

      base = %{"operation" => operation, "access" => "read", "outcome" => "ok", "duration_ms" => 1}
      assert {:error, :invalid_report} = Audit.record_reported_request(%{base | "access" => "delete"})
      assert {:error, :invalid_report} = Audit.record_reported_request(%{base | "duration_ms" => -1})
      assert {:error, :invalid_report} = Audit.record_reported_request(Map.put(base, "status", 9))
      assert {:error, :invalid_report} = Audit.record_reported_request(%{"access" => "read", "outcome" => "ok", "duration_ms" => 1})
      assert {:error, :invalid_report} = Audit.record_reported_request(%{"operation" => "  ", "access" => "read", "outcome" => "ok", "duration_ms" => 1})

      assert [%{"caller" => "mac_app", "operation" => ^operation, "duration_ms" => 12, "status" => 200, "access" => "read"} = entry] =
               entries(operation: operation)

      refute Jason.encode!(entry) =~ @comment
    end
  end

  test "a webhook delivery's outcome: filed or updated is acted on, a failure unchanged, the rest dropped" do
    assert Audit.webhook_outcome(:updated) == :acted_on
    assert Audit.webhook_outcome(:error) == :unchanged
    assert Audit.webhook_outcome(:unchanged) == :dropped
    assert Audit.webhook_outcome(:unrouted) == :dropped
    assert Audit.webhook_outcome(nil) == :dropped

    issue_id = "issue-delivery-#{System.unique_integer([:positive])}"
    payload = %{"type" => "Issue", "action" => "create", "data" => %{"id" => issue_id, "identifier" => "ACME-5", "description" => @description}}
    :ok = Audit.record_webhook_delivery(payload, :acted_on, :updated)

    assert [
             %{
               "event_type" => "linear_webhook_delivery",
               "webhook_type" => "Issue",
               "action" => "create",
               "issue_identifier" => "ACME-5",
               "outcome" => "acted_on",
               "detail" => "updated",
               "filed" => false
             } = entry
           ] =
             entries(issue: issue_id)

    refute Jason.encode!(entry) =~ @description

    # Another type's ticket is the issue it belongs to, never its own id; filed is read from
    # Symphony's record of that ticket, whatever the delivery's type or outcome.
    attachment = %{"type" => "Attachment", "action" => "create", "data" => %{"id" => "attachment-1", "issue" => %{"id" => issue_id, "identifier" => "ACME-5"}}}
    refute Audit.delivery_filed?(attachment)
    :ok = RunStore.put_ticket_state(TicketState.new(Config.repo_key!(), issue_id, %{issue_identifier: "ACME-5", observed_at: DateTime.utc_now()}))
    assert Audit.delivery_filed?(attachment)
    refute Audit.delivery_filed?(%{"type" => "Comment", "data" => %{"id" => "comment-1"}})
    assert Audit.delivery_filed?(%{"type" => "Comment", "data" => %{"issue" => %{"identifier" => "ACME-5"}}})
    :ok = Audit.record_webhook_delivery(attachment, :dropped, nil)
    assert [_issue, %{"webhook_type" => "Attachment", "issue_id" => ^issue_id, "issue_identifier" => "ACME-5", "filed" => true}] = entries(issue: issue_id)
  end

  describe "the audit API" do
    setup do
      endpoint_config =
        :symphony_elixir
        |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
        |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

      Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
      start_supervised!({SymphonyElixirWeb.Endpoint, []})
      :ok
    end

    test "filters the Linear entries by ticket, caller, operation, read or write and time range", ctx do
      other_issue = ctx.issue_id <> "-other"
      write_mix(ctx, other_issue)
      base = "/api/v1/audit?type=linear_request&run_id=#{ctx.run_id}&since=#{URI.encode_www_form(ctx.since)}"

      assert length(api(base)) == 5
      assert api(base <> "&issue=#{other_issue}") |> Enum.map(& &1["issue_id"]) == [other_issue]
      assert api(base <> "&caller=orchestrator") |> Enum.map(& &1["operation"]) == ["SymphonyLinearPoll", "SymphonyIssueById"]
      assert api(base <> "&operation=SymphonyAgentUpdateComment") |> length() == 2
      assert api(base <> "&access=write") |> Enum.map(& &1["access"]) == ["write", "write"]
      assert api(base <> "&access=read") |> length() == 3

      future = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601() |> URI.encode_www_form()
      past = ctx.since |> URI.encode_www_form()
      assert api(base <> "&until=#{future}") |> length() == 5
      assert api("/api/v1/audit?type=linear_request&run_id=#{ctx.run_id}&until=#{past}") == []

      conn = get(build_conn(), "/api/v1/audit?until=not-a-time")
      assert %{"error" => %{"code" => "invalid_audit_filter"}} = json_response(conn, 400)
    end

    test "the summary counts by ticket, by caller and by operation, reads apart from writes and filed apart from ingest", ctx do
      filed_id = ctx.issue_id <> "-filed"
      :ok = RunStore.put_ticket_state(TicketState.new(Config.repo_key!(), filed_id, %{issue_identifier: "ACME-88", observed_at: DateTime.utc_now()}))
      write_mix(ctx, filed_id)
      :ok = Audit.record_webhook_delivery(%{"type" => "Issue", "action" => "update", "data" => %{"id" => filed_id}}, :dropped, :unchanged)
      Writer.flush()

      summary = json_response(get(build_conn(), "/api/v1/audit/linear/summary?run_id=#{ctx.run_id}&since=#{URI.encode_www_form(ctx.since)}"), 200)

      assert %{
               "requests" => %{
                 "total" => 5,
                 "sent" => 5,
                 "reads" => 3,
                 "writes" => 2,
                 "filed" => %{"total" => 1, "reads" => 0, "writes" => 1},
                 "ingest" => %{"total" => 4, "reads" => 3, "writes" => 1}
               },
               "from" => from,
               "to" => from
             } = summary

      assert summary["by_ticket"] |> Enum.map(&{&1["key"], &1["issue_identifier"], &1["total"]}) |> Enum.sort() ==
               Enum.sort([{filed_id, "ACME-88", 1}, {"none", nil, 1}, {ctx.issue_id, "ACME-1", 3}])

      assert %{"key" => "agent:ACME-1", "writes" => 2, "reads" => 1, "filed" => %{"writes" => 1}} =
               Enum.find(summary["by_caller"], &(&1["key"] == "agent:ACME-1"))

      assert %{"total" => 2, "writes" => 2} = Enum.find(summary["by_operation"], &(&1["key"] == "SymphonyAgentUpdateComment"))
      assert %{"key" => "SymphonyLinearPoll", "ingest" => %{"reads" => 1}} = Enum.find(summary["by_operation"], &(&1["key"] == "SymphonyLinearPoll"))

      # A webhook delivery carries no run, so the run filter leaves it out; the time range keeps it.
      assert summary["webhook_deliveries"] == %{"total" => 0, "by_outcome" => %{}}

      all = json_response(get(build_conn(), "/api/v1/audit/linear/summary?issue=#{filed_id}&since=#{URI.encode_www_form(ctx.since)}"), 200)
      assert all["webhook_deliveries"] == %{"total" => 1, "by_outcome" => %{"dropped" => 1}}

      conn = get(build_conn(), "/api/v1/audit/linear/summary?from=nope")
      assert %{"error" => %{"code" => "invalid_audit_filter"}} = json_response(conn, 400)
    end

    test "the summary counts a read about several tickets once, under each ticket as filed or ingest, and a plan's brief as filed", ctx do
      filed_id = ctx.issue_id <> "-held"
      new_id = ctx.issue_id <> "-new"
      :ok = RunStore.put_ticket_state(TicketState.new(Config.repo_key!(), filed_id, %{issue_identifier: "ACME-89", labels: ["plan"], observed_at: DateTime.utc_now()}))

      Usage.with_context(%{run_id: ctx.run_id}, fn ->
        Client.fetch_issue_states_by_ids_for_test([filed_id, new_id], read_with(%{"issues" => %{"nodes" => []}}))
        brief_opts = [linear_client: linear_client(issue_node(filed_id, false)), settings: %{tracker: %{kind: "linear"}}]
        assert {:ok, _brief} = PlanBrief.capture({Config.repo_key!(), filed_id}, brief_opts)
      end)

      summary = json_response(get(build_conn(), "/api/v1/audit/linear/summary?run_id=#{ctx.run_id}&since=#{URI.encode_www_form(ctx.since)}"), 200)

      assert %{"total" => 2, "reads" => 2, "filed" => %{"total" => 2}, "ingest" => %{"total" => 0}} = summary["requests"]

      assert summary["by_ticket"] |> Enum.map(&{&1["key"], &1["issue_identifier"], &1["filed"]["total"], &1["ingest"]["total"]}) |> Enum.sort() ==
               Enum.sort([{filed_id, "ACME-89", 2, 0}, {new_id, nil, 0, 1}])

      assert [%{"issue_ids" => [^filed_id, ^new_id]}] = api("/api/v1/audit?type=linear_request&issue_id=#{new_id}&run_id=#{ctx.run_id}")
    end

    test "takes the macOS app's report of a Linear request, and refuses an unauthenticated one" do
      operation = "SymphonyBarLabels#{System.unique_integer([:positive])}"
      report = %{"operation" => operation, "access" => "read", "outcome" => "error", "duration_ms" => 40}

      conn = AuditController.report_linear(build_conn(), report)
      assert json_response(conn, 202) == %{"status" => "recorded"}
      assert [%{"caller" => "mac_app", "outcome" => "error"}] = entries(operation: operation)

      conn = AuditController.report_linear(build_conn(), %{"operation" => operation})
      assert %{"error" => %{"code" => "invalid_report"}} = json_response(conn, 400)

      conn =
        build_conn()
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> post("/api/v1/control/audit/linear", Jason.encode!(report))

      assert conn.status == 401
      assert [_only_the_first] = entries(operation: operation)
    end
  end

  # Two writes by the agent (one on `second_issue`), its read, and the orchestrator's poll and read.
  defp write_mix(ctx, second_issue) do
    in_run(ctx, fn ->
      Client.graphql(@update_comment, %{issueId: ctx.issue_id, body: "x"}, request_fun: answer(200))
      Client.graphql(@update_comment, %{issueId: second_issue, body: "x"}, request_fun: answer(200))
      Client.graphql(@read_issue, %{issueId: ctx.issue_id}, request_fun: answer(200))
    end)

    Usage.with_context(%{run_id: ctx.run_id}, fn ->
      Usage.with_caller(:orchestrator, fn ->
        Client.graphql("query SymphonyLinearPoll { issues { nodes { id } } }", %{}, request_fun: answer(200))
        Client.graphql(@read_issue, %{issueId: ctx.issue_id}, request_fun: answer(200))
      end)
    end)
  end

  defp in_run(ctx, fun) do
    ticket = %{issue_id: ctx.issue_id, issue_identifier: "ACME-1", repo_key: Config.repo_key!()}
    context = Map.merge(ticket, %{run_id: ctx.run_id, run_kind: "implementation", tool: "linear_graphql"})
    Usage.with_caller({:agent, "ACME-1"}, fn -> Usage.with_context(context, fun) end)
  end

  defp entries(filters) do
    :ok = Writer.flush()
    {:ok, stream} = AuditLog.query(Keyword.merge([from: Date.add(Date.utc_today(), -1), to: Date.utc_today()], filters))
    Enum.to_list(stream)
  end

  defp api(path) do
    :ok = Writer.flush()

    build_conn()
    |> get(path)
    |> Map.fetch!(:resp_body)
    |> String.split("\n", trim: true)
    |> Enum.map(&Jason.decode!/1)
  end

  # A client read, as the Tracker sends it (`graphql_fun`), answered with `data`.
  defp read_with(data), do: fn query, variables -> Client.graphql(query, variables, request_fun: answer(200, data)) end

  # A client as PlanBrief and the comment pages take it, answering every read with `node`.
  defp linear_client(node), do: fn query, variables, _opts -> Client.graphql(query, variables, request_fun: answer(200, %{"issue" => node})) end

  defp issue_node(issue_id, more?) do
    %{"id" => issue_id, "comments" => %{"nodes" => [], "pageInfo" => %{"hasPreviousPage" => more?, "startCursor" => "cursor-1"}}}
  end

  defp answer(status, data \\ %{}) do
    fn _payload, _headers -> {:ok, %{status: status, headers: %{}, body: %{"data" => data}}} end
  end

  defp rate_limited do
    reset_ms = RateLimit.now_ms() + 3_600_000

    fn _payload, _headers ->
      {:ok,
       %{
         status: 400,
         headers: %{"x-ratelimit-requests-remaining" => ["0"], "x-ratelimit-requests-reset" => [Integer.to_string(reset_ms)]},
         body: %{"errors" => [%{"message" => "Rate limit exceeded", "extensions" => %{"code" => "RATELIMITED"}}]}
       }}
    end
  end
end
