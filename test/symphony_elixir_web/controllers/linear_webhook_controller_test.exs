defmodule SymphonyElixirWeb.LinearWebhookControllerTest do
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, json_response: 2]

  alias SymphonyElixir.AuditLog
  alias SymphonyElixir.AuditLog.Writer, as: AuditLogWriter
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Linear.Webhook, as: LinearWebhook
  alias SymphonyElixir.Linear.Webhook.Deliveries
  alias SymphonyElixir.{TicketObservation, TicketSignals}

  @endpoint SymphonyElixirWeb.Endpoint
  @secret "lin_wh_test_secret"

  setup do
    endpoint_config =
      :symphony_elixir
      |> Application.get_env(SymphonyElixirWeb.Endpoint, [])
      |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, endpoint_config)
    start_supervised!({SymphonyElixirWeb.Endpoint, []})

    Deliveries.reset()
    TicketObservation.reset()

    on_exit(fn ->
      Deliveries.reset()
      TicketObservation.reset()
      Application.delete_env(:symphony_elixir, :linear_webhook_observation_opts)
    end)

    configure_webhooks!(true)
    :ok
  end

  test "answers 404 while Linear webhooks are off, and counts nothing" do
    configure_webhooks!(false)
    body = delivery_body(%{"type" => "Issue", "action" => "update", "data" => %{"identifier" => "TP-7"}})

    conn = post_webhook(body, [{"content-type", "application/json"}, {"linear-signature", sign(body)}])
    assert %{"error" => %{"code" => "not_found"}} = json_response(conn, 404)

    conn = post_webhook(body, [{"content-type", "application/json"}, {"linear-signature", "00"}])
    assert json_response(conn, 404)

    assert %{enabled: false, secret_configured: true} = webhook_settings()
    assert %{total: 0, rejected: 0, recent: []} = Deliveries.summary()
  end

  test "accepts a signed delivery with 200, as Linear requires, and counts it: type, action and the ticket's identifier" do
    assert %{enabled: true, secret_configured: true} = webhook_settings()
    assert %{total: 0, last_at: nil} = Deliveries.summary()

    body = delivery_body(%{"type" => "Issue", "action" => "update", "data" => %{"identifier" => "TP-7", "title" => "Edited"}})
    conn = post_webhook(body, [{"content-type", "application/json"}, {"linear-signature", sign(body)}])

    assert json_response(conn, 200) == %{"status" => "accepted"}

    assert %{
             total: 1,
             rejected: 0,
             last_type: "Issue",
             last_action: "update",
             last_at: %DateTime{} = last_at,
             counts: [%{type: "Issue", action: "update", count: 1}],
             recent: [%{type: "Issue", action: "update", identifier: "TP-7", received_at: last_at}]
           } = Deliveries.summary()
  end

  describe "an Issue delivery and the ticket's record" do
    @updated_at "2026-10-29T09:00:00.000Z"

    # TP-1712 c4: once filed, a ticket changes through Symphony only. A delivery about it is
    # verified, answered 200 and counted, and changes nothing, whatever it carries: no record write,
    # no ticket event, no announcement, no poll or cycle asked for.
    test "a delivery about a ticket Symphony holds is answered, counted and changes nothing, whatever it carries" do
      repo_key = Config.repo_key!()
      Application.put_env(:symphony_elixir, :linear_webhook_observation_opts, orchestrator: self())
      {:ok, :updated} = observe_existing(repo_key, polled_issue(priority: 2))
      :ok = TicketSignals.record_phase(repo_key, "issue-hook", "Code Review")
      stored = RunStore.get_ticket_state("issue-hook")
      events = RunStore.list_ticket_events("issue-hook", [])
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()
      later = "2026-10-29T09:01:00.000Z"

      changes = [
        %{"state" => %{"id" => "state-9", "name" => "Done", "type" => "completed"}},
        %{"labels" => [%{"id" => "label-2", "name" => "Frontend"}]},
        %{"priority" => 4},
        %{"assignee" => %{"id" => "user-9", "name" => "Grace"}},
        %{"parentId" => "other-epic"}
      ]

      for fields <- changes do
        body = issue_delivery("update", Map.put(fields, "updatedAt", later))
        assert json_response(post_signed(body), 200) == %{"status" => "accepted"}
      end

      remove = delivery_body(%{"type" => "Issue", "action" => "remove", "data" => %{"id" => "issue-hook", "identifier" => "ACME-9"}})
      assert json_response(post_signed(remove), 200) == %{"status" => "accepted"}

      assert RunStore.get_ticket_state("issue-hook") == stored
      assert RunStore.list_ticket_events("issue-hook", []) == events

      assert %{total: 6, observations: %{unchanged: 5, updated: 0}, recent: [%{action: "remove", observation: nil} | _]} =
               Deliveries.summary()

      refute_received {:"$gen_cast", _request}
      refute_received {:ticket_record, _repo_key, _issue_id, :changed, _fields}
    end

    test "writes nothing for a ticket no repo's poll scope takes, and counts it unrouted" do
      created = issue_delivery("create", %{})
      other_team = issue_delivery("create", %{"team" => %{"id" => "team-x", "key" => "NOPE", "name" => "Nope"}})

      assert json_response(post_signed(created), 200) == %{"status" => "accepted"}
      assert json_response(post_signed(other_team), 200) == %{"status" => "accepted"}
      assert RunStore.get_ticket_state("issue-hook") == nil

      summary = Deliveries.summary()
      assert [%{action: "create", observation: :unrouted} | _] = summary.recent
      assert %{unrouted: 2, updated: 0} = summary.observations
    end

    # TP-1700 c3: a Comment delivery is acknowledged and changes nothing: no record change, no
    # event, no poll, no announcement, no read of Linear, even for a review brief on a plan in
    # Plan Review.
    test "a Comment delivery on a ticket Symphony holds a record of is acknowledged and changes nothing" do
      test_pid = self()
      repo_key = Config.repo_key!()
      {:ok, settings} = Schema.parse(%{"tracker" => %{"kind" => "linear"}})
      linear = fn _query, %{id: id}, _opts -> send(test_pid, {:plan_read, id}) && {:error, :offline} end
      Application.put_env(:symphony_elixir, :linear_webhook_observation_opts, orchestrator: self())
      Application.put_env(:symphony_elixir, :plan_brief_capture, true)
      Application.put_env(:symphony_elixir, :plan_brief_opts, linear_client: linear, settings: settings)

      on_exit(fn ->
        Application.put_env(:symphony_elixir, :plan_brief_capture, false)
        Application.delete_env(:symphony_elixir, :plan_brief_opts)
      end)

      {:ok, :updated} = observe_existing(repo_key, polled_issue(state: "Plan Review"))
      stored = RunStore.get_ticket_state("issue-hook")
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()

      brief = "## Review brief\n\n**What to review:** The plan."

      for {action, body} <- [{"create", "Please also cover the old tickets."}, {"update", brief}, {"remove", "gone"}] do
        data = %{"id" => "c1", "body" => body, "issueId" => "issue-hook", "createdAt" => "2026-10-29T09:30:00.000Z"}
        assert json_response(post_signed(delivery_body(%{"type" => "Comment", "action" => action, "data" => data})), 200) == %{"status" => "accepted"}
      end

      assert RunStore.get_ticket_state("issue-hook") == stored
      assert RunStore.list_ticket_events("issue-hook", []) == []
      assert Enum.map(Enum.take(Deliveries.summary().recent, 3), &{&1.type, &1.observation}) == List.duplicate({"Comment", nil}, 3)
      refute_received {:"$gen_cast", _request}
      refute_received {:ticket_record, _repo_key, _issue_id, :changed, _fields}
      refute_received {:plan_read, _id}
    end

    test "still answers 200 when the record write fails, logged and counted as an error" do
      failing = fn _parsed, _opts -> raise "store down" end
      Application.put_env(:symphony_elixir, :linear_webhook_observation_opts, observe_fun: failing)

      log = capture_log(fn -> assert json_response(post_signed(issue_delivery("update", %{})), 200) == %{"status" => "accepted"} end)

      assert log =~ "Linear webhook observation failed for issue_id=issue-hook"
      assert RunStore.get_ticket_state("issue-hook") == nil
      assert %{recent: [%{observation: :error}], observations: %{error: 1}} = Deliveries.summary()
    end

    test "still answers 200 within the bound when the record write hangs, logged and counted as an error" do
      hang = fn _parsed, _opts -> Process.sleep(:infinity) end
      Application.put_env(:symphony_elixir, :linear_webhook_observation_opts, observe_fun: hang, timeout_ms: 50)

      log = capture_log(fn -> assert json_response(post_signed(issue_delivery("update", %{})), 200) == %{"status" => "accepted"} end)

      assert log =~ "Linear webhook observation failed for issue_id=issue-hook: :timeout"
      assert %{recent: [%{observation: :error}], observations: %{error: 1}} = Deliveries.summary()
    end
  end

  test "accepts a signed delivery without a type or an action, counted as unknown" do
    body = delivery_body(%{"data" => "not a map"})
    conn = post_webhook(body, [{"content-type", "application/json"}, {"linear-signature", sign(body)}])

    assert json_response(conn, 200) == %{"status" => "accepted"}
    assert %{total: 1, recent: [%{type: "unknown", action: "unknown", identifier: nil}]} = Deliveries.summary()
  end

  test "rejects a wrong signature with 401, counts it with the reason, and logs neither payload nor secret" do
    body = delivery_body(%{"type" => "Issue", "action" => "update", "data" => %{"title" => "payload-value"}})

    log =
      capture_log(fn ->
        conn = post_webhook(body, [{"content-type", "application/json"}, {"linear-signature", sign(body, "wrong")}])
        assert %{"error" => %{"code" => "invalid_signature"}} = json_response(conn, 401)
      end)

    assert log =~ "Rejected Linear webhook delivery reason=bad_signature"
    refute log =~ "payload-value"
    refute log =~ @secret

    assert %{
             total: 0,
             rejected: 1,
             last_rejected_reason: :bad_signature,
             last_rejected_at: %DateTime{},
             rejected_reasons: [%{reason: :bad_signature, count: 1}],
             recent: []
           } = Deliveries.summary()
  end

  test "rejects an unsigned delivery, a stale one, and one in a content type it doesn't read" do
    capture_log(fn ->
      body = delivery_body(%{"type" => "Issue"})
      assert json_response(post_webhook(body, [{"content-type", "application/json"}]), 401)

      stale = Jason.encode!(%{"type" => "Issue", "webhookTimestamp" => System.system_time(:millisecond) - 120_000})
      assert json_response(post_webhook(stale, [{"content-type", "application/json"}, {"linear-signature", sign(stale)}]), 401)

      assert json_response(post_webhook(body, [{"content-type", "text/plain"}, {"linear-signature", sign(body)}]), 401)
    end)

    assert %{total: 0, rejected: 3, rejected_reasons: reasons} = Deliveries.summary()

    assert Enum.sort_by(reasons, & &1.reason) == [
             %{reason: :bad_signature, count: 1},
             %{reason: :missing_signature, count: 1},
             %{reason: :stale_timestamp, count: 1}
           ]
  end

  test "shows the secret as not configured while its variable is unset, and refuses every delivery" do
    write_workflow_file!(Workflow.workflow_file_path())
    append_symphony_yml!("linear:\n  webhooks:\n    enabled: true\n    secret: $SYMPHONY_TEST_UNSET_LINEAR_WEBHOOK_SECRET\n")

    body = delivery_body(%{"type" => "Issue"})
    capture_log(fn -> assert json_response(post_webhook(body, [{"content-type", "application/json"}, {"linear-signature", sign(body)}]), 401) end)

    assert %{enabled: true, secret_configured: false} = webhook_settings()
    assert %{rejected: 1, last_rejected_reason: :missing_secret} = Deliveries.summary()
  end

  # TP-1722 c4: every delivery received writes one audit entry with what Symphony did with it.
  test "writes one audit entry per delivery: its type, action and ticket, and what Symphony did with it" do
    # An entry gets its time when it is written: those of the tests before this one are written first.
    :ok = AuditLogWriter.flush()
    since = DateTime.utc_now()
    repo_key = Config.repo_key!()
    {:ok, :updated} = observe_existing(repo_key, polled_issue(priority: 2))

    # The test tracker returns no ticket to a by-id read, so a new ticket's filing is stood in for:
    # the delivery about issue-fresh files its record as the observation would; every other one is
    # observed as usual.
    test_pid = self()

    observe = fn
      {:issue, _action, %Issue{id: "issue-fresh"}, _updated_at}, _opts ->
        {:ok, :updated} = observe_existing(repo_key, polled_issue(id: "issue-fresh", identifier: "ACME-10"))
        :updated

      parsed, _opts ->
        TicketObservation.observe_delivery(parsed, orchestrator: test_pid, identity: :linear)
    end

    Application.put_env(:symphony_elixir, :linear_webhook_observation_opts, observe_fun: observe)

    assert json_response(post_signed(issue_delivery("update", %{"title" => "Secret title"})), 200)
    assert json_response(post_signed(issue_delivery("create", %{"id" => "issue-nope", "team" => %{"id" => "team-x", "key" => "NOPE", "name" => "Nope"}})), 200)
    assert json_response(post_signed(delivery_body(%{"type" => "Comment", "action" => "create", "data" => %{"id" => "comment-1", "issueId" => "issue-hook", "body" => "Secret body"}})), 200)
    assert json_response(post_signed(issue_delivery("create", %{"id" => "issue-fresh", "identifier" => "ACME-10"})), 200)
    assert json_response(post_signed(delivery_body(%{"type" => "Comment", "action" => "create", "data" => %{"id" => "comment-2", "issueId" => "issue-other", "body" => "Secret body"}})), 200)

    bad = delivery_body(%{"type" => "Issue", "action" => "update", "data" => %{"id" => "issue-hook"}})
    capture_log(fn -> assert json_response(post_webhook(bad, [{"content-type", "application/json"}, {"linear-signature", "00"}]), 401) end)

    configure_webhooks!(false)
    assert json_response(post_signed(bad), 404)

    assert [held, unrouted, comment, fresh, other_comment, rejected, off] = webhook_entries(since)

    assert %{"webhook_type" => "Issue", "action" => "update", "issue_id" => "issue-hook", "issue_identifier" => "ACME-9", "outcome" => "dropped", "detail" => "unchanged", "filed" => true} = held
    assert %{"issue_id" => "issue-nope", "outcome" => "dropped", "detail" => "unrouted", "filed" => false} = unrouted
    # A Comment delivery's ticket is the issue the comment belongs to, never the comment's own id.
    # Filed is read from Symphony's record of the ticket, whatever the delivery's type: a Comment
    # about a held ticket is filed, one about a ticket it holds no record of is not.
    assert %{"webhook_type" => "Comment", "action" => "create", "outcome" => "dropped", "issue_id" => "issue-hook", "filed" => true} = comment
    refute Map.has_key?(comment, "detail")
    assert %{"webhook_type" => "Comment", "issue_id" => "issue-other", "outcome" => "dropped", "filed" => false} = other_comment
    # A delivery that files a new ticket is ingest: Symphony held no record of it when it arrived.
    assert %{"issue_id" => "issue-fresh", "outcome" => "acted_on", "detail" => "updated", "filed" => false} = fresh
    assert RunStore.get_ticket_state("issue-fresh")
    assert %{"webhook_type" => "unknown", "outcome" => "rejected", "detail" => "bad_signature"} = rejected
    refute Map.has_key?(rejected, "issue_id")
    assert %{"outcome" => "rejected", "detail" => "webhooks_off", "filed" => false} = off
    assert rejected["filed"] == false

    for entry <- [held, unrouted, comment, fresh, other_comment, rejected, off], do: refute(Jason.encode!(entry) =~ "Secret")
  end

  test "only takes POST" do
    conn = get(build_conn(), "/api/v1/linear/webhook")

    assert %{"error" => %{"code" => "method_not_allowed"}} = json_response(conn, 405)
  end

  defp webhook_entries(since) do
    :ok = AuditLogWriter.flush()
    today = Date.utc_today()
    {:ok, stream} = AuditLog.query(from: Date.add(today, -1), to: today, type: "linear_webhook_delivery", since: since)
    Enum.to_list(stream)
  end

  defp configure_webhooks!(enabled) do
    write_workflow_file!(Workflow.workflow_file_path())
    append_symphony_yml!("linear:\n  webhooks:\n    enabled: #{enabled}\n    secret: #{@secret}\n")
  end

  defp append_symphony_yml!(yaml) do
    path = Workflow.symphony_file_path()
    File.write!(path, File.read!(path) <> yaml)
    Cache.clear()
  end

  defp webhook_settings do
    settings = LinearWebhook.settings()
    %{enabled: settings.enabled, secret_configured: LinearWebhook.secret(settings) != nil}
  end

  defp delivery_body(fields), do: fields |> Map.put("webhookTimestamp", System.system_time(:millisecond)) |> Jason.encode!()

  defp post_webhook(body, headers) do
    headers
    |> Enum.reduce(build_conn(), fn {name, value}, conn -> Plug.Conn.put_req_header(conn, name, value) end)
    |> post("/api/v1/linear/webhook", body)
  end

  defp post_signed(body), do: post_webhook(body, [{"content-type", "application/json"}, {"linear-signature", sign(body)}])

  # An Issue delivery for ACME-9 on the test repo's team, with `data` changed by `fields`.
  defp issue_delivery(action, fields), do: delivery_body(%{"type" => "Issue", "action" => action, "data" => issue_delivery_data(fields)})

  defp issue_delivery_data(fields) do
    Map.merge(
      %{
        "id" => "issue-hook",
        "identifier" => "ACME-9",
        "title" => "Hooked",
        "priority" => 2,
        "state" => %{"id" => "state-1", "name" => "In Progress", "type" => "started"},
        "team" => %{"id" => "team-1", "key" => "Test", "name" => "Test"},
        "labels" => [%{"id" => "label-1", "name" => "Backend"}],
        "assignee" => %{"id" => "user-1", "name" => "Ada"},
        "url" => "https://linear.app/acme/issue/ACME-9",
        "updatedAt" => @updated_at
      },
      fields
    )
  end

  # The same ticket as the regular poll reads it from Linear.
  defp polled_issue(fields) do
    struct!(
      %Issue{
        id: "issue-hook",
        identifier: "ACME-9",
        title: "Hooked",
        # The team the delivery carries, as the poll reads it.
        team: %{key: "Test", name: "Test"},
        state: "In Progress",
        labels: ["backend"],
        priority: 2,
        assignee_id: "user-1",
        url: "https://linear.app/acme/issue/ACME-9",
        updated_at: ~U[2026-10-29 09:00:00.000Z]
      },
      fields
    )
  end

  defp sign(body, secret \\ @secret), do: :hmac |> :crypto.mac(:sha256, secret, body) |> Base.encode16(case: :lower)
end
