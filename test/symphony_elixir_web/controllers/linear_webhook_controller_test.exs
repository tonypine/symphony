defmodule SymphonyElixirWeb.LinearWebhookControllerTest do
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, json_response: 2]

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Linear.Webhook, as: LinearWebhook
  alias SymphonyElixir.Linear.Webhook.Deliveries
  alias SymphonyElixir.{TicketObservation, TicketState}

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

    test "writes the new priority into the record the poll keeps; the next poll finds nothing and counts webhook first" do
      repo_key = Config.repo_key!()
      {:ok, :updated} = TicketObservation.observe(repo_key, polled_issue(priority: 2))

      conn = post_signed(issue_delivery("update", %{"priority" => 1, "updatedAt" => "2026-10-29T09:01:00.000Z"}))

      assert json_response(conn, 200) == %{"status" => "accepted"}
      assert %{priority: 1, phase: "In Progress", observed_from: :webhook, labels: ["backend"]} = RunStore.get_ticket_state("issue-hook")

      assert %{
               recent: [%{type: "Issue", action: "update", identifier: "ACME-9", observation: :updated}],
               observations: %{updated: 1, unrouted: 0, stale: 0, error: 0}
             } = Deliveries.summary()

      # The poll then reads the same ticket from Linear.
      repolled = polled_issue(priority: 1, updated_at: ~U[2026-10-29 09:01:00.000Z])
      assert {:ok, :unchanged} = TicketObservation.observe(repo_key, repolled, compare: true)
      assert %{webhook_first: 1, poll_first: 0, poll_first_recent: []} = TicketObservation.summary().compare
    end

    test "a delivery carrying an open blocker link writes no blocker, no dependency and no pause into the record" do
      repo_key = Config.repo_key!()
      {:ok, :updated} = TicketObservation.observe(repo_key, polled_issue(priority: 2))
      blocker = %{"type" => "blocks", "issue" => %{"id" => "issue-blocker", "identifier" => "ACME-8", "state" => %{"name" => "Todo"}}}

      conn = post_signed(issue_delivery("update", %{"priority" => 1, "inverseRelations" => [blocker], "updatedAt" => "2026-10-29T09:01:00.000Z"}))

      assert json_response(conn, 200) == %{"status" => "accepted"}
      record = "issue-hook" |> RunStore.get_ticket_state() |> TicketState.normalize()
      assert %{priority: 1, depends_on: []} = record
      refute Map.has_key?(record, :blockers)
      assert TicketState.pause_reasons(record) == []
    end

    test "names each ticket and field a read had to correct before the webhook brought it" do
      repo_key = Config.repo_key!()
      {:ok, :updated} = TicketObservation.observe(repo_key, polled_issue(priority: 2))

      # A by-id read finds a new priority no delivery brought.
      corrected = polled_issue(priority: 3, updated_at: ~U[2026-10-29 09:02:00.000Z])
      assert {:ok, :updated} = TicketObservation.observe(repo_key, corrected, source: :by_id, now: ~U[2026-10-29 09:03:00Z])

      assert %{
               webhook_first: 0,
               poll_first: 1,
               poll_first_recent: [%{identifier: "ACME-9", fields: [:priority], source: :by_id, at: ~U[2026-10-29 09:03:00Z]}]
             } = TicketObservation.summary().compare
    end

    test "drops an older delivery and counts it stale" do
      repo_key = Config.repo_key!()
      {:ok, :updated} = TicketObservation.observe(repo_key, polled_issue(priority: 1))

      older = issue_delivery("update", %{"priority" => 4, "updatedAt" => "2026-10-29T08:59:00.000Z"})
      assert json_response(post_signed(older), 200) == %{"status" => "accepted"}

      assert RunStore.get_ticket_state("issue-hook").priority == 1
      assert %{recent: [%{observation: :stale}], observations: %{stale: 1}} = Deliveries.summary()
    end

    test "writes nothing for a ticket the poll has no record of, and counts it unrouted" do
      created = issue_delivery("create", %{})
      other_team = issue_delivery("create", %{"team" => %{"id" => "team-x", "key" => "NOPE", "name" => "Nope"}})

      assert json_response(post_signed(created), 200) == %{"status" => "accepted"}
      assert json_response(post_signed(other_team), 200) == %{"status" => "accepted"}
      assert RunStore.get_ticket_state("issue-hook") == nil

      summary = Deliveries.summary()
      assert [%{action: "create", observation: :unrouted} | _] = summary.recent
      assert %{unrouted: 2, updated: 0} = summary.observations
    end

    test "marks the record removed for an Issue remove delivery; a comment is only counted" do
      {:ok, :updated} = TicketObservation.observe(Config.repo_key!(), polled_issue([]))

      remove = delivery_body(%{"type" => "Issue", "action" => "remove", "data" => %{"id" => "issue-hook", "identifier" => "ACME-9"}})
      assert json_response(post_signed(remove), 200)
      assert %DateTime{} = RunStore.get_ticket_state("issue-hook").removed_at

      comment = delivery_body(%{"type" => "Comment", "action" => "create", "data" => %{"id" => "c1", "body" => "hi", "issueId" => "issue-hook"}})
      assert json_response(post_signed(comment), 200)

      assert %{recent: [%{type: "Comment", observation: nil}, %{action: "remove", observation: :removed} | _]} = Deliveries.summary()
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

      {:ok, :updated} = TicketObservation.observe(repo_key, polled_issue(state: "Plan Review"))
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

    test "an updated delivery polls the ticket's repo at once; unchanged, stale and unrouted ones ask for nothing" do
      repo_key = Config.repo_key!()
      Application.put_env(:symphony_elixir, :linear_webhook_observation_opts, orchestrator: self())
      {:ok, :updated} = TicketObservation.observe(repo_key, polled_issue(priority: 2))

      done = issue_delivery("update", %{"state" => %{"id" => "state-9", "name" => "Done", "type" => "completed"}, "updatedAt" => "2026-10-29T09:01:00.000Z"})
      assert json_response(post_signed(done), 200) == %{"status" => "accepted"}
      assert_receive {:"$gen_cast", {:request_refresh, ^repo_key, :now}}

      assert json_response(post_signed(done), 200)
      assert json_response(post_signed(issue_delivery("update", %{"priority" => 4, "updatedAt" => "2026-10-29T08:59:00.000Z"})), 200)
      assert json_response(post_signed(issue_delivery("create", %{"id" => "issue-new", "identifier" => "ACME-10"})), 200)

      assert Enum.map(Deliveries.summary().recent, & &1.observation) == [:unrouted, :stale, :unchanged, :updated]

      refute_received {:"$gen_cast", _request}
    end

    # TP-1364: Linear tells the child it moved, never the parent it left.
    test "a child re-parented away reads its old parent again, so the parent's record lists no child" do
      repo_key = Config.repo_key!()
      Application.put_env(:symphony_elixir, :linear_webhook_observation_opts, orchestrator: self())
      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_issues) end)
      {:ok, :updated} = TicketObservation.observe(repo_key, polled_issue([]))

      child = %{id: "issue-hook", identifier: "ACME-9", state: "In Progress"}
      parent = polled_issue(id: "parent-hook", identifier: "ACME-8", state: "Waiting on sub-tickets", sub_issues: [child])
      {:ok, :updated} = TicketObservation.observe(repo_key, parent)
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [%{parent | sub_issues: [], updated_at: ~U[2026-10-29 09:01:00.000Z]}])
      :ok = SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records()

      moved =
        delivery_body(%{
          "type" => "Issue",
          "action" => "update",
          "data" => issue_delivery_data(%{"parentId" => "other-epic", "updatedAt" => "2026-10-29T09:01:00.000Z"}),
          "updatedFrom" => %{"parentId" => "parent-hook"}
        })

      assert json_response(post_signed(moved), 200) == %{"status" => "accepted"}
      assert_receive {:ticket_record, ^repo_key, "parent-hook", :changed, [:sub_issues]}, 2_000
      assert %{sub_issues: [], observed_from: :webhook} = RunStore.get_ticket_state("parent-hook")
    end

    test "a removal polls the ticket's repo at once; a removal with no record and a comment ask for nothing" do
      repo_key = Config.repo_key!()
      Application.put_env(:symphony_elixir, :linear_webhook_observation_opts, orchestrator: self())
      {:ok, :updated} = TicketObservation.observe(repo_key, polled_issue([]))

      remove = delivery_body(%{"type" => "Issue", "action" => "remove", "data" => %{"id" => "issue-hook", "identifier" => "ACME-9"}})
      assert json_response(post_signed(remove), 200)
      assert_receive {:"$gen_cast", {:request_refresh, ^repo_key, :now}}

      unknown = delivery_body(%{"type" => "Issue", "action" => "remove", "data" => %{"id" => "issue-never-seen", "identifier" => "ACME-11"}})
      comment = delivery_body(%{"type" => "Comment", "action" => "create", "data" => %{"id" => "c1", "body" => "hi", "issueId" => "issue-hook"}})
      assert json_response(post_signed(unknown), 200)
      assert json_response(post_signed(comment), 200)

      assert Enum.map(Deliveries.summary().recent, & &1.observation) == [nil, :no_record, :removed]
      refute_received {:"$gen_cast", _request}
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

  test "only takes POST" do
    conn = get(build_conn(), "/api/v1/linear/webhook")

    assert %{"error" => %{"code" => "method_not_allowed"}} = json_response(conn, 405)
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
