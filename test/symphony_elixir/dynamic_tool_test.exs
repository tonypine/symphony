defmodule SymphonyElixir.Codex.DynamicToolTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.Linear.CommentRegistry
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.HumanActions.Request
  alias SymphonyElixir.PromptSafety
  alias SymphonyElixir.QaAndroid.Driver, as: QaAndroidDriver
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketState

  # A spy for the writer `TransitionGuard.perform/4` moves through: it records every move it is
  # asked to make and answers with the result a test sets (`:ok` by default).
  defmodule FakeTracker do
    def update_issue_state(issue_id, state) do
      send(self(), {:tracker_moved, issue_id, state})
      Process.get(:linear_tool_tracker_result, :ok)
    end

    def set_machine_label(issue_id, name) do
      send(self(), {:machine_label_set, issue_id, name})
      :ok
    end

    def clear_machine_label(issue_id, name) do
      send(self(), {:machine_label_cleared, issue_id, name})
      :ok
    end
  end

  describe "review_verdict" do
    test "only the reviewer's read-only scope lists and runs it" do
      assert "review_verdict" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])
      refute "review_verdict" in Enum.map(DynamicTool.tool_specs(), & &1["name"])
      refute "review_verdict" in Enum.map(DynamicTool.tool_specs(:qa), & &1["name"])

      response = DynamicTool.execute("review_verdict", %{"verdict" => "approve"}, issue: %Issue{id: "issue-current"}, review_verdict_sink: self())

      assert %{"error" => %{"code" => "tool_scope_rejected", "tool" => "review_verdict", "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "only a reviewer session"

      response =
        DynamicTool.execute("review_verdict", %{"verdict" => "approve"}, issue: %Issue{id: "issue-current"}, tool_scope: :qa, review_verdict_sink: self())

      assert %{"error" => %{"code" => "tool_scope_rejected"}} = Jason.decode!(response["output"])
      refute_received {:review_verdict, _result}
    end

    test "records a readable verdict with the reviewer process and refuses one it cannot read" do
      opts = [issue: %Issue{id: "issue-current"}, tool_scope: :read_only, review_verdict_sink: self()]

      response = DynamicTool.execute("review_verdict", %{"verdict" => "Approved", "comments" => ["Nit."]}, opts)

      assert response["success"]
      assert %{"recorded" => true, "verdict" => "approve"} = Jason.decode!(response["output"])
      assert_received {:review_verdict, %{verdict: :approve, comments: ["Nit."]}}

      response = DynamicTool.execute("review_verdict", %{"verdict" => "looks good"}, opts)

      refute response["success"]
      assert %{"error" => %{"code" => "invalid_review_verdict", "message" => message, "valid_shape" => shape}} = Jason.decode!(response["output"])

      assert message ==
               "Symphony could not read the verdict, and recorded none of it: `verdict` must be one of approve, request_changes or block. Fix it and call review_verdict again."

      assert shape == Jason.decode!(Jason.encode!(SymphonyElixir.ReviewAgent.Verdict.tool_spec()["inputSchema"]))
      refute_received {:review_verdict, _result}

      # A finding with no file, or a field the tool does not name, is refused whole: nothing is recorded.
      finding = %{"summary" => "Off by one", "line_range" => [3, 4], "quoted_snippet" => "x", "suggested_fix" => "y"}

      for findings <- [[finding], [Map.merge(finding, %{"file" => "lib/a.ex", "severity" => "high"})]] do
        response = DynamicTool.execute("review_verdict", %{"verdict" => "request_changes", "findings" => findings}, opts)
        assert %{"error" => %{"code" => "invalid_review_verdict", "valid_shape" => %{"properties" => %{"findings" => _findings}}}} = Jason.decode!(response["output"])
        refute_received {:review_verdict, _result}
      end

      response = DynamicTool.execute("review_verdict", %{"verdict" => "approve", "score" => 3}, opts)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])
      refute_received {:review_verdict, _result}
    end

    test "is unavailable in a reviewer session with no process to record to" do
      response = DynamicTool.execute("review_verdict", %{"verdict" => "approve"}, issue: %Issue{id: "issue-current"}, tool_scope: :read_only)

      assert %{"error" => %{"code" => "review_verdict_unavailable"}} = Jason.decode!(response["output"])
    end
  end

  describe "qa_verdict" do
    test "only the QA scope lists and runs it" do
      assert "qa_verdict" in Enum.map(DynamicTool.tool_specs(:qa), & &1["name"])
      refute "qa_verdict" in Enum.map(DynamicTool.tool_specs(), & &1["name"])
      refute "qa_verdict" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])

      for scope <- [nil, :read_only] do
        opts = [issue: %Issue{id: "issue-current"}, tool_scope: scope, qa_verdict_sink: self()]
        response = DynamicTool.execute("qa_verdict", %{"verdict" => "pass"}, opts)

        assert %{"error" => %{"code" => "tool_scope_rejected", "tool" => "qa_verdict", "message" => message}} = Jason.decode!(response["output"])
        assert message == "qa_verdict records the QA agent's verdict; only a QA session may call it."
      end

      refute_received {:qa_verdict, _result}
    end

    test "records a readable verdict with the QA process and refuses one it cannot read" do
      opts = [issue: %Issue{id: "issue-current"}, tool_scope: :qa, qa_verdict_sink: self()]

      response = DynamicTool.execute("qa_verdict", %{"verdict" => "Pass", "summary" => "Fine."}, opts)

      assert response["success"]
      assert %{"recorded" => true, "verdict" => "pass", "next" => next} = Jason.decode!(response["output"])
      assert next =~ "end your turn"
      assert_received {:qa_verdict, %{verdict: :pass, summary: "Fine."}}

      response = DynamicTool.execute("qa_verdict", %{"verdict" => "fail"}, opts)

      refute response["success"]
      assert %{"error" => %{"code" => "invalid_qa_verdict", "message" => message, "valid_shape" => shape}} = Jason.decode!(response["output"])
      assert message == "Symphony could not read the verdict, and recorded none of it: a fail needs at least one finding or failing step. Fix it and call qa_verdict again."
      assert shape == Jason.decode!(Jason.encode!(SymphonyElixir.QaAgent.Verdict.tool_spec()["inputSchema"]))
      refute_received {:qa_verdict, _result}

      # A step proved in an environment QA does not have, or a finding with a field the tool does not
      # name, is refused whole: nothing is recorded.
      for args <- [
            %{"verdict" => "pass", "steps" => [%{"name" => "a", "status" => "pass", "environment" => "staging"}]},
            %{"verdict" => "fail", "findings" => [%{"summary" => "Clipped", "severity" => "high"}]}
          ] do
        response = DynamicTool.execute("qa_verdict", args, opts)
        assert %{"error" => %{"code" => "invalid_qa_verdict", "valid_shape" => %{"properties" => %{"steps" => _steps}}}} = Jason.decode!(response["output"])
        refute_received {:qa_verdict, _result}
      end

      response = DynamicTool.execute("qa_verdict", %{"verdict" => "pass", "score" => 3}, opts)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])
      refute_received {:qa_verdict, _result}
    end

    test "is unavailable in a QA session with no process to record to" do
      response = DynamicTool.execute("qa_verdict", %{"verdict" => "pass"}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)

      assert %{"error" => %{"code" => "qa_verdict_unavailable"}} = Jason.decode!(response["output"])
    end
  end

  test "tool_specs advertises scoped Linear tools and not raw GraphQL" do
    tool_names = Enum.map(DynamicTool.tool_specs(), & &1["name"])

    assert "linear_get_current_issue" in tool_names
    assert "linear_update_state" in tool_names
    assert "linear_attach_file" in tool_names
    assert "github_get_pull_request" in tool_names
    assert "github_fetch_origin" in tool_names
    assert "github_sync_base" in tool_names
    assert "github_create_pull_request" in tool_names
    assert "github_reply_to_review_comment" in tool_names
    assert "github_push_branch" in tool_names
    assert "github_merge_pull_request" in tool_names
    assert "github_get_pr_checks" in tool_names
    assert "github_list_pr_comments" in tool_names
    assert "github_list_pr_review_comments" in tool_names
    assert "github_list_pr_reviews" in tool_names
    assert "github_get_failed_run_log" in tool_names
    assert "github_ci_log" in tool_names
    refute "linear_graphql" in tool_names
    refute "linear_set_assignee" in tool_names
    refute "linear.get_current_issue" in tool_names
    refute "linear.set_assignee" in tool_names
    refute "github.get_pull_request" in tool_names

    assert Enum.all?(tool_names, &Regex.match?(~r/^[a-zA-Z0-9_-]+$/, &1))

    assert Enum.all?(DynamicTool.tool_specs(), fn spec ->
             get_in(spec, ["inputSchema", "additionalProperties"]) == false
           end)

    assert %{
             "inputSchema" => %{
               "properties" => %{
                 "make_public" => %{"type" => "boolean", "default" => false, "description" => make_public_description}
               }
             }
           } = Enum.find(DynamicTool.tool_specs(), &(&1["name"] == "linear_attach_file"))

    assert make_public_description =~ "world-readable"
  end

  test "unsupported raw linear_graphql returns tool_not_found" do
    response = DynamicTool.execute("linear_graphql", %{"query" => "query Viewer { viewer { id } }"})

    assert response["success"] == false

    assert %{
             "error" => %{
               "code" => "tool_not_found",
               "supportedTools" => supported_tools
             }
           } = Jason.decode!(response["output"])

    refute "linear_graphql" in supported_tools
  end

  test "removed linear_set_assignee tool and legacy alias return tool_not_found" do
    for tool <- ["linear_set_assignee", "linear.set_assignee"] do
      response = DynamicTool.execute(tool, %{"assignee" => "self"})

      assert response["success"] == false

      assert %{
               "error" => %{
                 "code" => "tool_not_found",
                 "supportedTools" => supported_tools
               }
             } = Jason.decode!(response["output"])

      refute "linear_set_assignee" in supported_tools
      refute "linear.set_assignee" in supported_tools
    end
  end

  test "update_state resolves against the current issue team and updates current issue only" do
    :ok = put_ticket_record("issue-current")
    test_pid = self()
    issue = %Issue{id: "issue-current", identifier: "ACME-1"}

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "In Progress"},
        issue: issue,
        linear_client: fn query, variables, opts ->
          send(test_pid, {:linear_client_called, query, variables, opts})

          cond do
            query =~ "SymphonyAgentIssueTeamStates" ->
              {:ok,
               %{
                 "data" => %{
                   "issue" => %{
                     "team" => %{
                       "states" => %{
                         "nodes" => [
                           %{"id" => "state-started", "name" => "In Progress", "type" => "started"}
                         ]
                       }
                     }
                   }
                 }
               }}

            query =~ "SymphonyAgentUpdateIssueState" ->
              {:ok,
               %{
                 "data" => %{
                   "issueUpdate" => %{
                     "success" => true,
                     "issue" => %{"id" => variables.id, "state" => %{"id" => variables.stateId}}
                   }
                 }
               }}
          end
        end
      )

    assert response["success"] == true
    assert_received {:linear_client_called, query, %{id: "issue-current"}, []}
    assert query =~ "SymphonyAgentIssueTeamStates"
    assert_received {:linear_client_called, query, %{id: "issue-current", stateId: "state-started"}, []}
    assert query =~ "SymphonyAgentUpdateIssueState"
  end

  test "update_state returns state_not_found with available states when name is unknown" do
    :ok = put_ticket_record("issue-current")

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "Shipped"},
        issue: %Issue{id: "issue-current"},
        linear_client: fn query, _variables, _opts ->
          true = query =~ "SymphonyAgentIssueTeamStates"

          {:ok,
           %{
             "data" => %{
               "issue" => %{
                 "team" => %{
                   "states" => %{
                     "nodes" => [
                       %{"id" => "state-1", "name" => "Todo", "type" => "unstarted"},
                       %{"id" => "state-2", "name" => "In Progress", "type" => "started"},
                       %{"id" => "state-3", "name" => "Done", "type" => "completed"}
                     ]
                   }
                 }
               }
             }
           }}
        end
      )

    assert response["success"] == false

    assert %{
             "error" => %{
               "code" => "state_not_found",
               "available_states" => ["Todo", "In Progress", "Done"]
             }
           } = Jason.decode!(response["output"])
  end

  test "update_state resolves a UUID state id against the current issue team" do
    :ok = put_ticket_record("issue-current")
    test_pid = self()
    state_uuid = "11111111-2222-3333-4444-555555555555"

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => String.upcase(state_uuid)},
        issue: %Issue{id: "issue-current"},
        linear_client: update_state_client(test_pid, [%{"id" => state_uuid, "name" => "Rework", "type" => "started"}])
      )

    assert response["success"] == true
    assert_received {:linear_client_called, query, %{id: "issue-current"}}
    assert query =~ "SymphonyAgentIssueTeamStates"
    assert_received {:linear_client_called, query, %{id: "issue-current", stateId: ^state_uuid}}
    assert query =~ "SymphonyAgentUpdateIssueState"
  end

  test "update_state returns state_not_found for a UUID outside the current issue team" do
    :ok = put_ticket_record("issue-current")

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "11111111-2222-3333-4444-555555555555"},
        issue: %Issue{id: "issue-current"},
        linear_client: update_state_client(self(), [%{"id" => "state-1", "name" => "Todo", "type" => "unstarted"}])
      )

    assert response["success"] == false
    assert %{"error" => %{"code" => "state_not_found", "available_states" => ["Todo"]}} = Jason.decode!(response["output"])
    refute_received {:linear_client_called, _query, %{stateId: _state_id}}
  end

  test "update_state refuses to move the issue to Merging by name or by UUID" do
    :ok = put_ticket_record("issue-current")
    merging_uuid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
    states = [%{"id" => merging_uuid, "name" => "Merging", "type" => "started"}]

    for state_name_or_id <- ["Merging", " merging ", merging_uuid] do
      response =
        DynamicTool.execute(
          "linear_update_state",
          %{"state_name_or_id" => state_name_or_id},
          issue: %Issue{id: "issue-current"},
          linear_client: update_state_client(self(), states)
        )

      assert response["success"] == false

      assert %{"error" => %{"code" => "merging_requires_human_approval", "message" => message}} =
               Jason.decode!(response["output"])

      assert message =~ "only a person does, in the Director: Decide on the merge Question (manual review), or Move to… Merging."
      refute message =~ "in Linear"
      refute_received {:linear_client_called, _query, %{stateId: _state_id}}
    end
  end

  test "update_state refuses In Progress from a phase past implementation" do
    :ok = put_ticket_record("issue-current")
    assert {:ok, settings} = Schema.parse(%{"tracker" => %{"kind" => "memory"}})
    states = [%{"id" => "state-progress", "name" => "In Progress", "type" => "started"}]

    # The issue's current phase is Rework, so its work is on a pull request: In Progress can only
    # mean the Director app's Restart, which is a person's move.
    linear_client = fn query, variables, _opts ->
      send(self(), {:linear_client_called, query, variables})

      {:ok,
       %{
         "data" => %{
           "issue" => %{"state" => %{"name" => "Rework"}, "team" => %{"states" => %{"nodes" => states}}}
         }
       }}
    end

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "In Progress"},
        issue: %Issue{id: "issue-current"},
        linear_client: linear_client,
        settings: settings
      )

    assert response["success"] == false

    assert %{"error" => %{"code" => "restart_requires_human_approval", "message" => message}} =
             Jason.decode!(response["output"])

    assert message =~ "the Director app's Restart"
    assert message =~ "A human has to do it."
    refute_received {:linear_client_called, _query, %{stateId: _state_id}}
  end

  test "update_state refuses the retired Auto Review state and allows other states" do
    :ok = put_ticket_record("issue-current")

    states = [
      %{"id" => "state-auto-review", "name" => "Auto Review", "type" => "started"},
      %{"id" => "state-progress", "name" => "In Progress", "type" => "started"}
    ]

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "auto review"},
        issue: %Issue{id: "issue-current"},
        linear_client: update_state_client(self(), states)
      )

    assert response["success"] == false
    assert %{"error" => %{"code" => "retired_state", "message" => message}} = Jason.decode!(response["output"])
    assert message =~ "that state is retired. A PR hands off to Code Review when it is pushed"
    refute_received {:linear_client_called, _query, %{stateId: _state_id}}

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "In Progress"},
        issue: %Issue{id: "issue-current"},
        linear_client: update_state_client(self(), states)
      )

    assert response["success"] == true
    assert_received {:linear_client_called, _query, %{stateId: "state-progress"}}
  end

  test "update_state lets a breakdown parent hand its plan to Plan Review" do
    :ok = put_ticket_record("issue-current")

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "Plan Review"},
        issue: %Issue{id: "issue-current"},
        linear_client:
          update_state_client(self(), [%{"id" => "state-plan-review", "name" => "Plan Review", "type" => "started"}], [
            %{"name" => "Breakdown"}
          ])
      )

    assert response["success"] == true
    assert_received {:linear_client_called, _query, %{stateId: "state-plan-review"}}
  end

  test "update_state refuses Waiting on sub-tickets: moving a parent there approves its plan" do
    :ok = put_ticket_record("issue-current")
    on_exit(fn -> SymphonyElixir.SubIssueWait.reset_for_test("Waiting on sub-tickets") end)

    states = [
      %{"id" => "state-waiting", "name" => "Waiting on sub-tickets", "type" => "started"},
      %{"id" => "state-progress", "name" => "In Progress", "type" => "started"}
    ]

    refuse = fn labels ->
      response =
        DynamicTool.execute(
          "linear_update_state",
          %{"state_name_or_id" => "waiting on sub-tickets"},
          issue: %Issue{id: "issue-current"},
          linear_client: update_state_client(self(), states, labels)
        )

      assert response["success"] == false

      assert %{"error" => %{"code" => "waiting_on_sub_issues_state_requires_human_approval", "message" => message}} =
               Jason.decode!(response["output"])

      assert message =~ "approves its plan and promotes its sub-tickets"
      assert message =~ "hand the plan over to `Plan Review` instead"
      refute_received {:linear_client_called, _query, %{stateId: _state_id}}
    end

    for labels <- [nil, [%{"name" => "feature"}, %{}], [%{"name" => "Breakdown"}]], do: refuse.(labels)

    # Also when the startup check turned the state off.
    Application.put_env(:symphony_elixir, :memory_tracker_workflow_states, ["In Progress"])
    on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_workflow_states) end)

    ExUnit.CaptureLog.capture_log(fn ->
      tracker = SymphonyElixir.Tracker.Memory
      assert :disabled = SymphonyElixir.SubIssueWait.check_tracker_state(Config.settings!(), [], tracker: tracker)
    end)

    refuse.([%{"name" => "breakdown"}])

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "In Progress"},
        issue: %Issue{id: "issue-current"},
        linear_client: update_state_client(self(), states, [%{"name" => "breakdown"}])
      )

    assert response["success"] == true
    assert_received {:linear_client_called, _query, %{stateId: "state-progress"}}
  end

  test "update_state refuses Code Review: entering it is the handoff signal's job" do
    :ok = put_ticket_record("issue-current")
    settings = Config.settings!()
    designed = settings

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "Code Review"},
        issue: %Issue{id: "issue-current"},
        settings: designed,
        linear_client: update_state_client(self(), [%{"id" => "state-code-review", "name" => "Code Review", "type" => "started"}])
      )

    assert response["success"] == false

    assert %{"error" => %{"code" => "code_review_requires_handoff_signal", "message" => message}} =
             Jason.decode!(response["output"])

    assert message =~ "cannot move the issue to \"Code Review\""
    assert message =~ "push the branch or open the pull request"
    assert message =~ "do not name the state"
    refute_received {:linear_client_called, _query, %{stateId: _state_id}}
  end

  test "update_state refuses the retired In Review: the push hands the work to Code Review" do
    :ok = put_ticket_record("issue-current")
    settings = Config.settings!()
    designed = settings

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "In Review"},
        issue: %Issue{id: "issue-current", state: "In Progress"},
        settings: designed,
        linear_client: update_state_client(self(), [%{"id" => "state-in-review", "name" => "In Review", "type" => "started"}])
      )

    assert response["success"] == false

    assert %{"error" => %{"code" => "retired_state", "message" => message}} =
             Jason.decode!(response["output"])

    assert message =~ "cannot move the issue to \"In Review\": that state is retired"
    assert message =~ "A PR hands off to Code Review when it is pushed"
    refute_received {:linear_client_called, _query, %{stateId: _state_id}}
  end

  test "update_state refuses Plan Review from a ticket that is not a plan parent" do
    :ok = put_ticket_record("issue-current")
    settings = Config.settings!()
    designed = settings

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "Plan Review"},
        issue: %Issue{id: "issue-current"},
        settings: designed,
        linear_client: update_state_client(self(), [%{"id" => "state-plan-review", "name" => "Plan Review", "type" => "started"}])
      )

    assert response["success"] == false

    assert %{"error" => %{"code" => "plan_review_requires_handoff_signal", "message" => message}} =
             Jason.decode!(response["output"])

    assert message =~ "cannot move the issue to \"Plan Review\""
    assert message =~ "Only a plan parent's handoff enters \"Plan Review\""
    assert message =~ "hands its work over with its pushed PR instead"
    refute_received {:linear_client_called, _query, %{stateId: _state_id}}
  end

  test "update_state allows Waiting on sub-tickets when the waiting state is turned off in config" do
    :ok = put_ticket_record("issue-current")
    settings = Config.settings!()
    settings = %{settings | tracker: %{settings.tracker | waiting_on_sub_issues_state: nil}}

    response =
      DynamicTool.execute(
        "linear_update_state",
        %{"state_name_or_id" => "Waiting on sub-tickets"},
        issue: %Issue{id: "issue-current"},
        settings: settings,
        linear_client: update_state_client(self(), [%{"id" => "state-waiting", "name" => "Waiting on sub-tickets", "type" => "started"}])
      )

    assert response["success"] == true
    assert_received {:linear_client_called, _query, %{stateId: "state-waiting"}}
  end

  test "add_comment surfaces commentCreate success=false from Linear as a failure" do
    {:ok, registry} = CommentRegistry.start_link()

    response =
      DynamicTool.execute(
        "linear_add_comment",
        %{"body" => "blocked"},
        issue: %Issue{id: "issue-current"},
        comment_registry: registry,
        linear_client: fn _query, _variables, _opts ->
          {:ok, %{"data" => %{"commentCreate" => %{"success" => false, "comment" => nil}}}}
        end
      )

    assert response["success"] == false

    assert %{
             "error" => %{
               "code" => "linear_mutation_failed",
               "field" => "commentCreate"
             }
           } = Jason.decode!(response["output"])

    refute CommentRegistry.owned?(registry, "any-id")
  end

  describe "replies and linear_update_subissue" do
    test "linear_add_comment replies under a comment, and linear_get_comments shows the thread" do
      {:ok, registry} = CommentRegistry.start_link()
      test_pid = self()

      client = fn query, variables, _opts ->
        send(test_pid, {:linear_client_called, query, variables})

        cond do
          query =~ "SymphonyAgentIssueComments" ->
            reply = %{"id" => "reply", "body" => "Done", "parent" => %{"id" => "c1"}}
            {:ok, %{"data" => %{"issue" => %{"comments" => %{"nodes" => [reply]}}}}}

          query =~ "SymphonyAgentCommentBody" ->
            {:ok, %{"data" => %{"comment" => %{"body" => "Can this be split?"}}}}

          true ->
            {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "reply", "body" => variables.body}}}}}
        end
      end

      opts = [issue: %Issue{id: "issue-current"}, comment_registry: registry, linear_client: client]

      assert DynamicTool.execute("linear_add_comment", %{"body" => "Done", "parent_id" => " c1 "}, opts)["success"] == true
      assert_received {:linear_client_called, parent_query, %{id: "c1"}}
      assert parent_query =~ "SymphonyAgentCommentBody"
      assert_received {:linear_client_called, query, %{issueId: "issue-current", parentId: "c1", body: "Done"}}
      assert query =~ "SymphonyAgentAddReply"
      assert CommentRegistry.owned?(registry, "reply")

      for parent_id <- [" ", 7] do
        response = DynamicTool.execute("linear_add_comment", %{"body" => "Done", "parent_id" => parent_id}, opts)
        assert %{"error" => %{"code" => "invalid_comment_parent"}} = Jason.decode!(response["output"])
      end

      response = DynamicTool.execute("linear_get_comments", %{}, opts)
      assert [%{"id" => "reply", "parent" => %{"id" => "c1"}}] = Jason.decode!(response["output"])
      assert_received {:linear_client_called, query, _variables}
      assert query =~ "parent { id }"
    end

    test "is advertised outside the read-only scope" do
      assert %{"inputSchema" => %{"properties" => properties, "required" => ["identifier"]}} =
               Enum.find(DynamicTool.tool_specs(), &(&1["name"] == "linear_update_subissue"))

      assert Enum.sort(Map.keys(properties)) == ["blocked_by", "cancel_reason", "identifier"]
      refute "linear_update_subissue" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])
    end

    test "sets a Backlog sub-issue's sibling blockers as stored dependencies, and writes nothing to Linear" do
      opts = update_subissue_opts()
      track_subissues!()
      # TP-3 depends on TP-2 and TP-4, siblings, and on OPS-1, which is not one.
      for on <- ["issue-2", "issue-4", "issue-ops"], do: :ok = RunStore.add_dependency("issue-3", on, :done)

      response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "tp-3", "blocked_by" => ["TP-2", "TP-5"]}, opts)

      assert response["success"] == true
      assert Jason.decode!(response["output"]) == %{"identifier" => "TP-3", "blockedBy" => ["TP-2", "TP-5"]}
      # TP-2 already blocks it; TP-5 is added; TP-4 is no longer listed and is removed;
      # OPS-1 is not a sibling and stays. No Linear relation is written (the client knows none).
      assert depends_on("issue-3") == ["issue-2", "issue-ops", "issue-5"]

      response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "TP-3", "blocked_by" => []}, opts)
      assert Jason.decode!(response["output"]) == %{"identifier" => "TP-3", "blockedBy" => []}
      refute_received {:linear_client_called, _query, %{input: _input}}
      assert depends_on("issue-3") == ["issue-ops"]
    end

    test "refuses a filed sub-issue's title or description as an unexpected argument, before calling Linear" do
      no_linear = [issue: %Issue{id: "issue-current"}, linear_client: fn _query, _variables, _opts -> flunk("Linear should not be called") end]

      for args <- [
            %{"identifier" => "TP-3", "title" => "New title"},
            %{"identifier" => "TP-3", "description" => "New scope"},
            %{"identifier" => "TP-3", "title" => "New title", "description" => "New scope", "blocked_by" => ["TP-2"]}
          ] do
        response = DynamicTool.execute("linear_update_subissue", args, no_linear)
        assert response["success"] == false
        assert %{"error" => %{"code" => "unexpected_arguments", "arguments" => arguments}} = Jason.decode!(response["output"])
        assert Enum.sort(arguments) == Enum.sort(Map.keys(args) -- ["identifier", "blocked_by"])
      end
    end

    test "cancels a Backlog sub-issue after posting the reason on it" do
      :ok = put_ticket_record("issue-current")
      response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "TP-3", "cancel_reason" => "Merged into TP-2"}, update_subissue_opts())

      assert %{"identifier" => "TP-3", "canceled" => true} = Jason.decode!(response["output"])
      assert_received {:linear_client_called, _query, %{issueId: "issue-3", body: "Merged into TP-2"}}
      # The cancel goes through TransitionGuard, which writes through the tracker.
      assert_received {:tracker_moved, "issue-3", "Canceled"}
      refute_received {:linear_client_called, _query, %{input: %{"stateId" => _state_id}}}

      no_canceled = update_subissue_opts(states: [%{"id" => "state-backlog", "name" => "Backlog"}])
      response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "TP-3", "cancel_reason" => "Dropped"}, no_canceled)
      assert %{"error" => %{"code" => "canceled_state_not_found", "states" => ["Backlog"]}} = Jason.decode!(response["output"])
      refute_received {:linear_client_called, _query, %{body: "Dropped"}}

      by_type = update_subissue_opts(states: [%{"id" => "state-wontfix", "name" => "Won't do", "type" => "canceled"}])
      DynamicTool.execute("linear_update_subissue", %{"identifier" => "TP-3", "cancel_reason" => "Dropped"}, by_type)
      assert_received {:tracker_moved, "issue-3", "Won't do"}

      # The tracker's failure surfaces as-is when the guard's move fails.
      Process.put(:linear_tool_tracker_result, {:error, :tracker_down})
      failing = update_subissue_opts()
      response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "TP-3", "cancel_reason" => "Dropped"}, failing)
      Process.delete(:linear_tool_tracker_result)

      assert %{"error" => %{"reason" => ":tracker_down"}} = Jason.decode!(response["output"])
      assert_received {:linear_client_called, _query, %{body: "Dropped"}}
    end

    test "never changes a sub-issue a person promoted, or an issue that is not a sub-issue" do
      :ok = put_ticket_record("issue-current")
      opts = update_subissue_opts()

      for args <- [%{"identifier" => "TP-4", "blocked_by" => []}, %{"identifier" => "TP-4", "cancel_reason" => "Dropped"}] do
        response = DynamicTool.execute("linear_update_subissue", args, opts)

        assert %{"error" => %{"code" => "subissue_not_in_backlog", "state" => "In Progress", "message" => message}} = Jason.decode!(response["output"])
        assert message =~ "TP-4 is in In Progress, not Backlog: the plan's approval or a person's Move to… promoted it"
      end

      response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "TP-6", "blocked_by" => []}, opts)
      assert %{"error" => %{"code" => "subissue_not_in_backlog", "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "an unknown state"

      response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "OPS-1", "blocked_by" => []}, opts)
      assert %{"error" => %{"code" => "not_a_subissue", "sub_issues" => ["TP-2", "TP-3", "TP-4", "TP-5", "TP-6"]}} = Jason.decode!(response["output"])

      # Only mutations past the scope read would change anything; none ran.
      refute_received {:linear_client_called, _query, %{input: _input}}
      refute_received {:linear_client_called, _query, %{body: _body}}
    end

    test "returns explicit error payloads for invalid input and failed writes" do
      :ok = put_ticket_record("issue-current")
      no_linear = [issue: %Issue{id: "issue-current"}, linear_client: fn _query, _variables, _opts -> flunk("Linear should not be called") end]

      for {args, code} <- [
            {%{"blocked_by" => []}, "invalid_subissue_identifier"},
            {%{"identifier" => " ", "blocked_by" => []}, "invalid_subissue_identifier"},
            {%{"identifier" => "TP-3"}, "invalid_subissue_update"},
            {%{"identifier" => "TP-3", "blocked_by" => "TP-2"}, "invalid_subissue_blocked_by"},
            {%{"identifier" => "TP-3", "cancel_reason" => ""}, "invalid_subissue_cancel_reason"},
            {%{"identifier" => "TP-3", "cancel_reason" => "Dropped", "blocked_by" => []}, "invalid_subissue_update"}
          ] do
        response = DynamicTool.execute("linear_update_subissue", args, no_linear)
        assert %{"error" => %{"code" => ^code}} = Jason.decode!(response["output"])
      end

      response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "TP-3", "state" => "Todo"}, no_linear)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])

      opts = update_subissue_opts()
      response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "TP-3", "blocked_by" => ["TP-3", "OPS-1"]}, opts)

      assert %{"error" => %{"code" => "blocked_by_not_sibling", "unknown" => ["TP-3", "OPS-1"], "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "Nothing was changed."

      # TP-5 already depends on TP-3, so TP-3 can't depend on it: the store refuses the cycle.
      track_subissues!()
      :ok = RunStore.add_dependency("issue-5", "issue-3", :done)
      response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "TP-3", "blocked_by" => ["TP-2", "TP-5"]}, opts)

      assert %{"error" => %{"code" => "blocked_by_relation_failed", "identifier" => "TP-3", "blocker" => "TP-5", "message" => message}} =
               Jason.decode!(response["output"])

      assert message =~ "Could not store that TP-3 depends on TP-5"

      empty = update_subissue_opts(scope: %{"data" => %{"issue" => nil}})
      response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "TP-3", "blocked_by" => []}, empty)
      assert response["success"] == false
    end
  end

  defp update_subissue_opts(overrides \\ []) do
    test_pid = self()

    states =
      Keyword.get(overrides, :states, [
        %{"id" => "state-backlog", "name" => "Backlog", "type" => "backlog"},
        %{"id" => "state-canceled", "name" => "Canceled", "type" => "canceled"}
      ])

    child = fn id, identifier, state -> %{"id" => id, "identifier" => identifier, "state" => state} end

    scope =
      Keyword.get(overrides, :scope, %{
        "data" => %{
          "issue" => %{
            "id" => "issue-current",
            "team" => %{"states" => %{"nodes" => states}},
            "children" => %{
              "nodes" => [
                child.("issue-2", "TP-2", %{"name" => "Backlog"}),
                child.("issue-3", "TP-3", %{"name" => "Backlog"}),
                child.("issue-4", "TP-4", %{"name" => "In Progress"}),
                child.("issue-5", "TP-5", %{"name" => "Backlog"}),
                %{"id" => "issue-6", "identifier" => "TP-6", "state" => nil}
              ]
            }
          }
        }
      })

    fail = Keyword.get(overrides, :fail)

    client = fn query, variables, _opts ->
      send(test_pid, {:linear_client_called, query, variables})

      {field, name} =
        cond do
          query =~ "SymphonyAgentSubissueUpdateScope" -> {nil, nil}
          query =~ "SymphonyAgentAddComment" -> {"commentCreate", "SymphonyAgentAddComment"}
        end

      if field, do: {:ok, %{"data" => %{field => %{"success" => fail != name}}}}, else: {:ok, scope}
    end

    [issue: %Issue{id: "issue-current"}, linear_client: client, tracker: FakeTracker]
  end

  # The sub-issues of `update_subissue_opts/1`'s scope, and a ticket outside it, on Symphony's records.
  defp track_subissues! do
    for {id, identifier} <- [{"issue-current", "TP-1"}, {"issue-2", "TP-2"}, {"issue-3", "TP-3"}, {"issue-4", "TP-4"}, {"issue-5", "TP-5"}, {"issue-ops", "OPS-1"}] do
      :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: id, issue_identifier: identifier, phase: "Backlog"})
    end

    :ok
  end

  # The ids of the tickets the record of `issue_id` depends on, in their order.
  defp depends_on(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      %{} = record -> for %{issue_id: id, kind: :done} <- TicketState.normalize(record).depends_on, do: id
      _none -> []
    end
  end

  describe "linear_create_subissue" do
    # The ticket's record names the repository its tools act under, as in production.
    setup do
      :ok = put_ticket_record("issue-current")
    end

    test "is advertised with only title, description, priority and blocked_by, and hidden from the read-only scope" do
      assert %{"inputSchema" => %{"properties" => properties, "required" => ["title", "description"]}} =
               Enum.find(DynamicTool.tool_specs(), &(&1["name"] == "linear_create_subissue"))

      assert properties |> Map.keys() |> Enum.sort() == ["blocked_by", "description", "priority", "title"]
      refute "linear_create_subissue" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])

      response =
        DynamicTool.execute("linear_create_subissue", %{"title" => "Slice", "description" => "body"},
          issue: %Issue{id: "issue-current"},
          tool_scope: :read_only,
          linear_client: fn _query, _variables, _opts -> flunk("read-only scope must not create issues") end
        )

      assert %{"error" => %{"code" => "tool_scope_rejected"}} = Jason.decode!(response["output"])
    end

    test "the QA scope reads and attaches evidence but cannot write anything else" do
      qa_tools = Enum.map(DynamicTool.tool_specs(:qa), & &1["name"])

      assert "linear_attach_file" in qa_tools
      assert "linear_get_parent_issue" in qa_tools
      assert "github_get_pr_checks" in qa_tools
      refute Enum.any?(~w(linear_update_state linear_add_comment linear_update_comment linear_create_subissue github_push_branch github_create_pull_request), &(&1 in qa_tools))

      response =
        DynamicTool.execute("linear_update_state", %{"state_name_or_id" => "In Review"},
          issue: %Issue{id: "issue-current"},
          tool_scope: :qa,
          linear_client: fn _query, _variables, _opts -> flunk("QA scope must not move the issue") end
        )

      assert %{"error" => %{"code" => "tool_scope_rejected", "scope" => "qa", "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "Report findings in your qa_verdict call instead."
    end

    test "only the QA scope lists and runs the host-side qa tools" do
      qa_tools = Enum.map(DynamicTool.tool_specs(:qa), & &1["name"])

      for tool <- SymphonyElixir.QaDriver.tools() do
        assert tool in qa_tools
        refute tool in Enum.map(DynamicTool.tool_specs(), & &1["name"])
        refute tool in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])
      end

      response = DynamicTool.execute("qa_build", %{}, issue: %Issue{id: "issue-current"})
      assert %{"error" => %{"code" => "tool_scope_rejected", "tool" => "qa_build", "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "only available to the QA agent"

      response = DynamicTool.execute("qa_build", %{}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      refute response["success"]
      assert %{"error" => %{"code" => "qa_driver_unavailable"}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("qa_ax_tree", %{"pid" => 1, "depth" => 3}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("qa_put_file", %{"local_path" => "qa-evidence/a.yml", "mode" => "0777"}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("qa_resize_window", %{"pid" => 1, "x" => 0}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("qa_key", %{"pid" => 1, "key" => "return", "text" => "x"}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])

      for {tool, args} <- [
            {"qa_ax_select", %{"pid" => 1, "path" => "0.1"}},
            {"qa_click", %{"pid" => 1, "path" => "0.1", "clicks" => 2}},
            {"qa_click", %{"pid" => 1, "x" => 20, "y" => 340}},
            {"qa_hover", %{"pid" => 1, "x" => -20, "y" => 340}},
            {"qa_context_menu", %{"pid" => 1, "path" => "0.1"}},
            {"qa_scroll", %{"pid" => 1, "path" => "0.1", "edge" => "bottom"}},
            {"qa_scroll", %{"pid" => 1, "x" => 20, "y" => 340, "dy" => 120, "unit" => "pixel"}},
            {"qa_key", %{"pid" => 1, "key" => "[", "modifiers" => ["command"]}}
          ] do
        response = DynamicTool.execute(tool, args, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
        assert %{"error" => %{"code" => "qa_driver_unavailable"}} = Jason.decode!(response["output"])
      end

      response = DynamicTool.execute("qa_hover", %{"pid" => 1, "path" => "0.1", "clicks" => 2}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("qa_scroll", %{"pid" => 1, "path" => "0.1", "clicks" => 2}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])

      scroll = Enum.find(DynamicTool.tool_specs(:qa), &(&1["name"] == "qa_scroll"))
      assert %{"edge" => %{"enum" => ["top", "bottom", "left", "right"]}, "unit" => %{"enum" => ["pixel", "line"]}} = scroll["inputSchema"]["properties"]
      assert scroll["description"] =~ "pagination"

      for name <- ["qa_hover", "qa_context_menu", "qa_scroll"] do
        spec = Enum.find(DynamicTool.tool_specs(:qa), &(&1["name"] == name))
        assert %{"x" => %{"type" => "integer"}, "y" => %{"type" => "integer"}, "path" => %{"type" => "string"}} = spec["inputSchema"]["properties"]
      end

      key = Enum.find(DynamicTool.tool_specs(:qa), &(&1["name"] == "qa_key"))
      assert %{"items" => %{"enum" => ["command", "shift", "option", "control"]}} = key["inputSchema"]["properties"]["modifiers"]
      # A ⌘ shortcut reaches the app's menu as a keyboard's does (TP-1469).
      assert key["description"] =~ "a ⌘ shortcut goes as a keyboard sends it, so the app's menu runs it"

      # A click goes as a mouse sends it, at an element or a point (TP-1474).
      click = Enum.find(DynamicTool.tool_specs(:qa), &(&1["name"] == "qa_click"))
      assert click["inputSchema"]["required"] == ["pid"]
      assert Enum.sort(Map.keys(click["inputSchema"]["properties"])) == ["clicks", "path", "pid", "x", "y"]
      assert click["description"] =~ "`not_frontmost`"
      assert click["description"] =~ "a finding against the QA harness"

      response = DynamicTool.execute("qa_check_app", %{"pid" => 1, "page" => "Decide"}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "qa_driver_unavailable"}} = Jason.decode!(response["output"])

      launch = Enum.find(DynamicTool.tool_specs(:qa), &(&1["name"] == "qa_launch_app"))
      assert %{"api_fixtures" => %{"type" => "string"}} = launch["inputSchema"]["properties"]

      response = DynamicTool.execute("qa_launch_app", %{"api_fixtures" => "macos/Tests/Fixtures/director-app/running"}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "qa_driver_unavailable"}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("qa_launch_app", %{"env" => %{"FOO" => "1"}}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])

      stand_ins = %{
        "gh_stub_port" => 4100,
        "linear_stub_port" => 4101,
        "open_panel_dir" => "/tmp/co",
        "update_feed_port" => 4102,
        "update_check_interval_seconds" => 30,
        "appearance" => "dark"
      }

      assert %{
               "update_feed_port" => %{"type" => "integer"},
               "update_check_interval_seconds" => %{"type" => "integer", "minimum" => 1},
               "appearance" => %{"type" => "string", "enum" => ["light", "dark"]}
             } = launch["inputSchema"]["properties"]

      response = DynamicTool.execute("qa_launch_app", stand_ins, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "qa_driver_unavailable"}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("qa_open_status_menu", %{"pid" => 1}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "qa_driver_unavailable"}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("qa_open_status_menu", %{"pid" => 1, "path" => "0"}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])

      response =
        DynamicTool.execute("qa_sample", %{"pid" => 1, "page" => "Ticket", "seconds" => 5, "name" => "hang"},
          issue: %Issue{id: "issue-current"},
          tool_scope: :qa
        )

      assert %{"error" => %{"code" => "qa_driver_unavailable"}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("qa_sample", %{"pid" => 1, "path" => "0"}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])

      assert %{"release_pair" => %{"type" => "boolean"}} = launch["inputSchema"]["properties"]
      assert %{"fresh_root" => %{"type" => "boolean"}, "root" => %{"type" => "integer", "minimum" => 1}} = launch["inputSchema"]["properties"]

      requests = Enum.find(DynamicTool.tool_specs(:qa), &(&1["name"] == "qa_api_requests"))

      assert %{"root" => %{"type" => "integer", "minimum" => 1}, "method" => %{"type" => "string"}, "path" => %{"type" => "string"}} =
               requests["inputSchema"]["properties"]

      for {tool, args} <- [
            {"qa_launch_app", %{"release_pair" => true}},
            {"qa_launch_app", %{"fresh_root" => true}},
            {"qa_launch_app", %{"root" => 2}},
            {"qa_api_requests", %{"root" => 2}},
            {"qa_api_requests", %{"method" => "GET", "path" => "/api/v1/state"}},
            {"qa_build_release_pair", %{}},
            {"qa_relaunched_app", %{"wait_seconds" => 30}},
            {"qa_update_feed", %{"mode" => "none"}},
            {"qa_gallery", %{"entry" => "home", "variation" => "home-busy", "width" => "laptop", "appearance" => "light"}},
            {"qa_gallery_open", %{"entry" => "home", "variation" => "home-busy", "width" => "laptop", "appearance" => "dark"}}
          ] do
        response = DynamicTool.execute(tool, args, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
        # A picture tool with no ticket context takes no picture (TP-1681).
        code = if tool == "qa_gallery", do: "qa_picture_not_recorded", else: "qa_driver_unavailable"
        assert %{"error" => %{"code" => ^code}} = Jason.decode!(response["output"])
      end

      for {tool, args} <- [
            {"qa_build_release_pair", %{"out" => "/tmp"}},
            {"qa_update_feed", %{"port" => 1}},
            {"qa_gallery", %{"out" => "/tmp"}},
            {"qa_resize_window", %{"pid" => 1, "pass" => "wide"}},
            {"qa_gallery_open", %{"entry" => "home", "out" => "/tmp"}}
          ] do
        response = DynamicTool.execute(tool, args, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
        assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])
      end

      gallery_open = Enum.find(DynamicTool.tool_specs(:qa), &(&1["name"] == "qa_gallery_open"))
      assert %{"required" => ["entry"], "properties" => %{"appearance" => %{"enum" => ["light", "dark"]}}} = gallery_open["inputSchema"]

      feed = Enum.find(DynamicTool.tool_specs(:qa), &(&1["name"] == "qa_update_feed"))
      assert %{"mode" => %{"enum" => ["publish", "none", "forbidden"]}} = feed["inputSchema"]["properties"]

      checkout = %{"local_path" => "qa-evidence/w.bundle", "remote_url" => "https://github.com/acme/widgets", "remote_name" => "w"}
      response = DynamicTool.execute("qa_put_checkout", checkout, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
      assert %{"error" => %{"code" => "qa_driver_unavailable"}} = Jason.decode!(response["output"])
    end

    test "describes qa_gallery's boards and earlier pictures, and lists the drag, crop, measure and wait-and-check tools (TP-1676)" do
      specs = Map.new(DynamicTool.tool_specs(:qa), &{&1["name"], &1})
      gallery = String.replace(specs["qa_gallery"]["description"], ~r/\s+/, " ")
      assert gallery =~ "A component call (entry alone) draws every variation of the component on one board, in one picture"
      assert gallery =~ "A picture this pass already drew comes back with its path and `existing: true`"

      assert %{"required" => ["pid", "from", "to"], "properties" => %{"from" => %{"properties" => %{"path" => _, "x" => _, "y" => _}}}} = specs["qa_drag"]["inputSchema"]
      assert %{"required" => ["path", "name", "x", "y", "width", "height"], "properties" => %{"zoom" => %{"default" => 2}}} = specs["qa_crop"]["inputSchema"]
      assert %{"properties" => %{"edges" => %{"items" => %{"properties" => %{"side" => %{"enum" => ~w(left right top bottom)}}}}}} = specs["qa_measure"]["inputSchema"]
      assert %{"required" => ["pid", "seconds"], "properties" => %{"seconds" => %{"maximum" => 120}}} = specs["qa_wait_check"]["inputSchema"]
      assert specs["qa_measure"]["description"] =~ "prefer that: qa_measure_elements gives sizes, gaps and alignments of named elements exactly"
      assert specs["qa_check_app"]["description"] =~ "call qa_wait_check instead of sleeping"

      for {tool, args} <- [
            {"qa_drag", %{"pid" => 1, "from" => %{"path" => "0.1"}, "to" => %{"x" => 1, "y" => 2}, "hold_ms" => 0, "steps" => 10}},
            {"qa_crop", %{"path" => "a.png", "name" => "b", "x" => 0, "y" => 0, "width" => 1, "height" => 1, "zoom" => 2, "scale" => 2}},
            {"qa_measure", %{"path" => "a.png", "points" => [], "edges" => [], "within" => 1, "tolerance" => 4, "scale" => 1}},
            {"qa_wait_check", %{"pid" => 1, "seconds" => 30, "page" => "Home"}}
          ] do
        response = DynamicTool.execute(tool, args, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
        code = if tool == "qa_crop", do: "qa_picture_not_recorded", else: "qa_driver_unavailable"
        assert %{"error" => %{"code" => ^code}} = Jason.decode!(response["output"])

        response = DynamicTool.execute(tool, Map.put(args, "sleep", 1), issue: %Issue{id: "issue-current"}, tool_scope: :qa)
        assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])
      end
    end

    # TP-1677: names, scrolls and measures from the app's own element report.
    test "lists the element tools, the app state of the health checks, and leaves qa_hover and launching as they were" do
      specs = Map.new(DynamicTool.tool_specs(:qa), &{&1["name"], &1})

      assert %{"required" => ["pid"], "properties" => %{"prefix" => _, "visible_only" => %{"type" => "boolean"}}} = specs["qa_elements"]["inputSchema"]
      assert %{"required" => ["pid", "name"], "properties" => %{"direction" => %{"enum" => ["down", "up"]}, "at" => _}} = specs["qa_scroll_to"]["inputSchema"]
      assert %{"required" => ["pid", "a", "b"], "properties" => %{"within" => %{"default" => 0.5}}} = specs["qa_measure_elements"]["inputSchema"]
      assert specs["qa_elements"]["description"] =~ "Take element names from here, never from a search of the code."
      assert specs["qa_measure_elements"]["description"] =~ "from the frames the app reports, not from a picture"
      assert specs["qa_measure_elements"]["description"] =~ "qa_crop and qa_measure stay for how a thing looks in a picture"
      assert specs["qa_check_app"]["description"] =~ "`app_state` is what the app itself reports it shows"
      assert specs["qa_wait_check"]["description"] =~ "`app_state`"

      # qa_hover keeps its arguments, and launching on a page stays qa_launch_app's alone.
      assert Map.keys(specs["qa_hover"]["inputSchema"]["properties"]) |> Enum.sort() == ["path", "pid", "x", "y"]

      # TP-1678: qa_hover returns the cursor the app reports, with its element, never an image match.
      hover = specs["qa_hover"]["description"]
      assert hover =~ "The result's `cursor` is the cursor the app reports it set there, from its own record in its QA root"
      assert hover =~ "`cursor_element` the named element that set it"
      assert hover =~ "`none` (no element set one: the arrow, the system's default)"
      assert hover =~ "`unrecorded` (the app holds a cursor none of its recording places set there: a finding, not a block)"
      refute hover =~ "cursor_unreadable"
      refute hover =~ "own image"

      for {"qa_" <> _rest = name, spec} <- specs, name != "qa_launch_app" do
        refute Map.has_key?(spec["inputSchema"]["properties"] || %{}, "ticket"), "#{name} takes a ticket to open"
      end

      for tool <- ~w(qa_elements qa_scroll_to qa_measure_elements), do: refute(specs[tool]["inputSchema"]["properties"]["page"])

      for {tool, args} <- [
            {"qa_elements", %{"pid" => 1, "prefix" => "queue-row-", "visible_only" => true}},
            {"qa_scroll_to", %{"pid" => 1, "name" => "done-row-TP-1", "at" => "done-row-TP-2", "direction" => "down", "max_scrolls" => 5}},
            {"qa_measure_elements", %{"pid" => 1, "a" => "queue-row-TP-1", "b" => "queue-row-TP-2:title", "within" => 1}}
          ] do
        response = DynamicTool.execute(tool, args, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
        assert %{"error" => %{"code" => "qa_driver_unavailable"}} = Jason.decode!(response["output"])

        response = DynamicTool.execute(tool, Map.put(args, "page", "Home"), issue: %Issue{id: "issue-current"}, tool_scope: :qa)
        assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])
      end
    end

    test "only the QA scope lists and runs the qa_android tools, routed to the Android driver" do
      qa_tools = Enum.map(DynamicTool.tool_specs(:qa), & &1["name"])

      for tool <- QaAndroidDriver.tools() do
        assert tool in qa_tools
        refute tool in Enum.map(DynamicTool.tool_specs(), & &1["name"])
        refute tool in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])

        # Executor and reviewer sessions.
        response = DynamicTool.execute(tool, %{}, issue: %Issue{id: "issue-current"})
        assert %{"error" => %{"code" => "tool_scope_rejected", "tool" => ^tool, "message" => message}} = Jason.decode!(response["output"])
        assert message =~ "Android app"

        response = DynamicTool.execute(tool, %{}, issue: %Issue{id: "issue-current"}, tool_scope: :read_only)
        assert %{"error" => %{"code" => "tool_scope_rejected", "tool" => ^tool}} = Jason.decode!(response["output"])
      end

      # The macOS driver is not asked, even when it is there; `apk` reaches the Android driver.
      for args <- [%{}, %{"apk" => "app-catalog/build/outputs/apk/debug/app-catalog-debug.apk"}] do
        response = DynamicTool.execute("qa_android_install", args, issue: %Issue{id: "issue-current"}, tool_scope: :qa, qa_driver: self())
        assert %{"error" => %{"code" => "qa_android_driver_unavailable"}} = Jason.decode!(response["output"])
      end

      response =
        DynamicTool.execute("qa_android_launch", %{"application_id" => "com.example.app", "pid" => 1}, issue: %Issue{id: "issue-current"}, tool_scope: :qa)

      assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])

      for {tool, args} <- [
            {"qa_android_tap", %{"x" => 1, "y" => 1, "pid" => 1}},
            {"qa_android_type", %{"text" => "a", "shell" => "id"}},
            {"qa_android_install", %{"apk" => "app.apk", "apk_path" => "../outside.apk"}},
            {"qa_android_put_file", %{"local_path" => "qa-evidence/rows.csv", "device_path" => "/data/local/tmp/rows.csv"}}
          ] do
        response = DynamicTool.execute(tool, args, issue: %Issue{id: "issue-current"}, tool_scope: :qa)
        assert %{"error" => %{"code" => "unexpected_arguments"}} = Jason.decode!(response["output"])
      end
    end

    test "rejects smuggled team, project, parent, assignee, state and issue id arguments" do
      {:ok, registry} = CommentRegistry.start_link()

      for {key, code_message} <- [
            {"teamId", "team, project, parent"},
            {"project_id", "team, project, parent"},
            {"parentId", "team, project, parent"},
            {"parent", "team, project, parent"},
            {"assigneeId", "team, project, parent"},
            {"stateId", "team, project, parent"},
            {"issue_id", "issue id arguments are not accepted"}
          ] do
        response =
          DynamicTool.execute(
            "linear_create_subissue",
            %{"title" => "Slice", "description" => "body", key => "smuggled"},
            issue: %Issue{id: "issue-current"},
            comment_registry: registry,
            linear_client: fn _query, _variables, _opts -> flunk("smuggled scope must not reach Linear") end
          )

        assert response["success"] == false
        assert %{"error" => %{"code" => "scope_argument_rejected", "message" => message}} = Jason.decode!(response["output"])
        assert message =~ code_message
      end
    end

    test "creates the sub-issue through the legacy alias and refuses a duplicate title" do
      {:ok, registry} = CommentRegistry.start_link()

      client = fn query, _variables, _opts ->
        if query =~ "SymphonyAgentSubissueScope" do
          {:ok,
           %{
             "data" => %{
               "issue" => %{
                 "id" => "issue-current",
                 "labels" => %{"nodes" => [%{"name" => "plan"}]},
                 "team" => %{"id" => "team-1", "states" => %{"nodes" => [%{"id" => "state-backlog", "name" => "Backlog"}]}}
               }
             }
           }}
        else
          {:ok, %{"data" => %{"issueCreate" => %{"success" => true, "issue" => %{"id" => "issue-new", "identifier" => "TP-1"}}}}}
        end
      end

      opts = [issue: %Issue{id: "issue-current"}, comment_registry: registry, linear_client: client]

      response = DynamicTool.execute("linear.create_subissue", %{title: "Slice", description: "body", priority: 3}, opts)
      assert response["success"] == true

      response = DynamicTool.execute("linear_create_subissue", %{"title" => "Slice", "description" => "body"}, opts)
      assert %{"error" => %{"code" => "duplicate_subissue", "identifier" => "TP-1", "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "already filed TP-1"
    end

    test "returns explicit error payloads for invalid input, no registry and no Backlog state" do
      {:ok, registry} = CommentRegistry.start_link()
      no_linear = fn _query, _variables, _opts -> flunk("Linear should not be called") end
      opts = [issue: %Issue{id: "issue-current"}, comment_registry: registry, linear_client: no_linear]

      for {args, code} <- [
            {%{"title" => " ", "description" => "body"}, "invalid_subissue_title"},
            {%{"title" => "Slice", "description" => nil}, "invalid_subissue_description"},
            {%{"title" => "Slice", "description" => "body", "priority" => 9}, "invalid_subissue_priority"},
            {%{"title" => "Slice", "description" => "body", "blocked_by" => "TP-1"}, "invalid_subissue_blocked_by"}
          ] do
        response = DynamicTool.execute("linear_create_subissue", args, opts)
        assert %{"error" => %{"code" => ^code}} = Jason.decode!(response["output"])
      end

      response =
        DynamicTool.execute("linear_create_subissue", %{"title" => "Slice", "description" => "body"}, Keyword.delete(opts, :comment_registry))

      assert %{"error" => %{"code" => "subissue_registry_unavailable"}} = Jason.decode!(response["output"])

      response =
        DynamicTool.execute(
          "linear_create_subissue",
          %{"title" => "Slice", "description" => "body"},
          Keyword.put(opts, :linear_client, fn _query, _variables, _opts ->
            plan = %{"nodes" => [%{"name" => "plan"}]}
            {:ok, %{"data" => %{"issue" => %{"id" => "issue-current", "labels" => plan, "team" => %{"states" => %{"nodes" => [%{"id" => "s", "name" => "Todo"}]}}}}}}
          end)
        )

      assert %{"error" => %{"code" => "backlog_state_not_found", "available_states" => ["Todo"]}} = Jason.decode!(response["output"])
    end

    test "returns explicit error payloads for blocked_by refusals and failed links" do
      :ok = put_ticket_record("issue-current")
      {:ok, registry} = CommentRegistry.start_link()

      client = fn create_result, relation_result ->
        fn query, _variables, _opts ->
          cond do
            query =~ "SymphonyAgentSubissueScope" ->
              {:ok,
               %{
                 "data" => %{
                   "issue" => %{
                     "id" => "issue-current",
                     "labels" => %{"nodes" => [%{"name" => "plan"}]},
                     "team" => %{"id" => "team-1", "states" => %{"nodes" => [%{"id" => "state-backlog", "name" => "Backlog"}]}},
                     "children" => %{"nodes" => [%{"id" => "issue-a", "identifier" => "TP-2"}]}
                   }
                 }
               }}

            query =~ "SymphonyAgentCreateSubissue" ->
              {:ok, %{"data" => %{"issueCreate" => create_result}}}

            true ->
              {:ok, %{"data" => %{"issueRelationCreate" => relation_result}}}
          end
        end
      end

      created = %{"success" => true, "issue" => %{"id" => "issue-new", "identifier" => "TP-3"}}
      opts = [issue: %Issue{id: "issue-current"}, comment_registry: registry, linear_client: client.(created, %{"success" => true})]
      args = %{"title" => "Slice", "description" => "body", "blocked_by" => ["tp-2"]}

      for {id, identifier} <- [{"issue-a", "TP-2"}, {"issue-new", "TP-3"}] do
        :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: id, issue_identifier: identifier, phase: "Backlog"})
      end

      response = DynamicTool.execute("linear_create_subissue", args, opts)
      assert response["success"] == true
      assert %{"data" => %{"issueCreate" => %{"issue" => %{"blockedBy" => ["TP-2"]}}}} = Jason.decode!(response["output"])
      assert depends_on("issue-new") == ["issue-a"]

      response = DynamicTool.execute("linear_create_subissue", %{args | "title" => "Slice 2", "blocked_by" => ["TP-2", "OPS-9"]}, opts)

      assert %{"error" => %{"code" => "blocked_by_not_sibling", "unknown" => ["OPS-9"], "sub_issues" => ["TP-2", "TP-3"], "message" => message}} =
               Jason.decode!(response["output"])

      assert message =~ "Not a sub-issue: OPS-9. Nothing was created."

      # The new issue has no record, so its dependency can't be stored.
      :ok = RunStore.delete_ticket_state("issue-new")
      response = DynamicTool.execute("linear_create_subissue", %{args | "title" => "Slice 2"}, opts)

      assert %{"error" => %{"code" => "blocked_by_relation_failed", "identifier" => "TP-3", "blocker" => "TP-2", "message" => message}} =
               Jason.decode!(response["output"])

      assert message =~ "Created TP-3, but could not store that it depends on TP-2"
      assert message =~ "a person adds a blocker from the ticket page in the Director"
      refute message =~ "for a human"

      response = DynamicTool.execute("linear_create_subissue", %{args | "title" => "Slice 3"}, Keyword.put(opts, :linear_client, client.(%{"success" => true}, nil)))
      assert %{"error" => %{"code" => "subissue_not_returned"}} = Jason.decode!(response["output"])
    end

    test "a ticket that is not a plan files in Todo, in front of itself, and names a failed link or a missing Todo state" do
      {:ok, registry} = CommentRegistry.start_link()
      test_pid = self()

      client = fn states, relation_result, created_id ->
        fn query, variables, _opts ->
          send(test_pid, {:linear_called, query, variables})

          cond do
            query =~ "SymphonyAgentSubissueScope" ->
              {:ok, %{"data" => %{"issue" => %{"id" => "issue-current", "identifier" => "TP-40", "team" => %{"id" => "team-1", "states" => %{"nodes" => states}}}}}}

            query =~ "SymphonyAgentCreateSubissue" ->
              {:ok, %{"data" => %{"issueCreate" => %{"success" => true, "issue" => %{"id" => created_id, "identifier" => "TP-41"}}}}}

            true ->
              {:ok, %{"data" => %{"issueRelationCreate" => relation_result}}}
          end
        end
      end

      states = [%{"id" => "state-backlog", "name" => "Backlog"}, %{"id" => "state-todo", "name" => "Todo"}]
      :ok = RunStore.clear()
      :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: "issue-current", issue_identifier: "TP-40", phase: "In Progress"})

      opts = [
        issue: %Issue{id: "issue-current"},
        comment_registry: registry,
        linear_client: client.(states, %{"success" => true}, "issue-new"),
        run_id: "run-1"
      ]

      response = DynamicTool.execute("linear_create_subissue", %{"title" => "Server first", "description" => "body"}, opts)
      assert response["success"] == true

      assert [filed] = TicketEvents.query("issue-current", types: ["ticket.filed"])
      assert filed.payload == %{identifier: "TP-41", kind: "split_off", title: "Server first"}
      assert filed.repo_key == "default"
      assert filed.run_id == "run-1"
      assert %{"data" => %{"issueCreate" => %{"issue" => %{"identifier" => "TP-41", "blocks" => ["TP-40"]}}}} = Jason.decode!(response["output"])
      assert_received {:linear_called, _mutation, %{input: %{"stateId" => "state-todo"}}}
      # The issue that split it off depends on it, in Symphony's records: no Linear relation.
      assert depends_on("issue-current") == ["issue-new"]

      # A dependency the store refuses (here the created issue would be the current one) can't be stored.
      on_itself = Keyword.put(opts, :linear_client, client.(states, %{"success" => true}, "issue-current"))
      response = DynamicTool.execute("linear_create_subissue", %{"title" => "Server second", "description" => "body"}, on_itself)

      assert %{"error" => %{"code" => "split_link_failed", "identifier" => "TP-41", "blocked" => "TP-40", "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "Created TP-41 in Todo, but could not store that TP-40 depends on it"
      assert message =~ "linear_add_blocked_by"

      no_todo = client.([%{"id" => "state-backlog", "name" => "Backlog"}], %{"success" => true}, "issue-new")
      response = DynamicTool.execute("linear_create_subissue", %{"title" => "Server third", "description" => "body"}, Keyword.put(opts, :linear_client, no_todo))
      assert %{"error" => %{"code" => "child_state_not_found", "available_states" => ["Backlog"], "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "no Todo state"

      assert [_only_the_first] = TicketEvents.query("issue-current", types: ["ticket.filed"])
    end
  end

  describe "linear_add_blocked_by" do
    test "is advertised with only blocked_by, hidden from the read-only scope, and stores through the legacy alias" do
      assert %{"inputSchema" => %{"properties" => properties, "required" => ["blocked_by"]}} =
               Enum.find(DynamicTool.tool_specs(), &(&1["name"] == "linear_add_blocked_by"))

      assert Map.keys(properties) == ["blocked_by"]
      refute "linear_add_blocked_by" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])

      track_subissues!()
      no_linear = fn _query, _variables, _opts -> flunk("Linear should not be called") end
      response = DynamicTool.execute("linear.add_blocked_by", %{blocked_by: ["TP-2"]}, issue: %Issue{id: "issue-current"}, linear_client: no_linear)
      assert response["success"] == true
      assert %{"blockedBy" => ["TP-2"]} = Jason.decode!(response["output"])
      assert depends_on("issue-current") == ["issue-2"]
    end

    test "returns explicit error payloads" do
      issue = %Issue{id: "issue-current"}
      no_linear = fn _query, _variables, _opts -> flunk("Linear should not be called") end
      track_subissues!()
      # TP-3 already depends on the current issue, so the current issue can't depend on it.
      :ok = RunStore.add_dependency("issue-3", "issue-current", :done)

      for {args, code, words} <- [
            {%{"blocked_by" => []}, "invalid_add_blocked_by", "linear_add_blocked_by requires"},
            {%{"blocked_by" => ["TP-404"]}, "blocked_by_not_found", "could not find TP-404 among the tickets Symphony tracks"},
            {%{"blocked_by" => ["TP-1"]}, "blocked_by_self", "cannot mark TP-1, the current issue, as its own blocker"},
            {%{"blocked_by" => ["TP-3"]}, "add_blocked_by_failed", "Could not store that the current issue depends on TP-3"}
          ] do
        response = DynamicTool.execute("linear_add_blocked_by", args, issue: issue, linear_client: no_linear)
        assert %{"error" => %{"code" => ^code, "message" => message}} = Jason.decode!(response["output"])
        assert message =~ words
        if code == "add_blocked_by_failed", do: assert(message =~ "a person adds a blocker from the ticket page in the Director")
      end

      assert depends_on("issue-current") == []
    end
  end

  describe "a filed ticket's title and description (TP-1701)" do
    # Linear answers every read with a title and description on each issue, at every depth: the
    # current issue, its parent, its siblings, its sub-issues and its comments' issue.
    defp ticket_text_client do
      issue = fn id, identifier -> %{"id" => id, "identifier" => identifier, "title" => "Title of #{identifier}", "description" => "Ask of #{identifier}"} end

      answer =
        "issue-fv"
        |> issue.("TP-10")
        |> Map.merge(%{
          "state" => %{"name" => "In Progress"},
          "labels" => %{"nodes" => [%{"name" => "plan"}]},
          "parent" => Map.put(issue.("issue-1", "TP-1"), "children", %{"nodes" => [issue.("issue-2", "TP-2"), issue.("issue-fv", "TP-10")]}),
          "children" => %{"nodes" => [issue.("issue-4", "TP-4")]},
          "comments" => %{"nodes" => [%{"id" => "c-1", "body" => "QA report", "parent" => nil}]}
        })

      fn _query, _variables, _opts -> {:ok, %{"data" => %{"issue" => answer}}} end
    end

    defp ticket_text_keys(%{} = map) do
      here = for key <- ["title", "description"], Map.has_key?(map, key), do: key
      here ++ Enum.flat_map(Map.values(map), &ticket_text_keys/1)
    end

    defp ticket_text_keys(list) when is_list(list), do: Enum.flat_map(list, &ticket_text_keys/1)
    defp ticket_text_keys(_value), do: []

    test "no Linear read returns the title or description of the current issue, its parent, siblings, sub-issues or blockers" do
      # TP-10 depends on TP-3, as Symphony stores it, and Symphony's record of TP-3 holds a title.
      for {id, identifier} <- [{"issue-fv", "TP-10"}, {"issue-3", "TP-3"}] do
        :ok =
          RunStore.put_ticket_state(%{
            repo_key: "default",
            issue_id: id,
            issue_identifier: identifier,
            title: "Record title",
            phase: "Todo"
          })
      end

      :ok = RunStore.add_dependency("issue-fv", "issue-3", :done)

      # Documents are not tickets: `linear_get_document` reads the run's own documents and their titles.
      reads = for %{"name" => "linear_get_" <> _rest = name} <- DynamicTool.tool_specs(), name != "linear_get_document", do: name
      assert Enum.sort(reads) == ["linear_get_comments", "linear_get_current_issue", "linear_get_parent_issue", "linear_get_related_issues", "linear_get_subissues"]

      opts = [issue: %Issue{id: "issue-fv"}, linear_client: ticket_text_client()]
      calls = Enum.map(reads, &{&1, %{}}) ++ [{"linear_get_related_issues", %{"identifier" => "TP-1"}}, {"linear_get_related_issues", %{"identifier" => "TP-3"}}]

      for {tool, args} <- calls do
        response = DynamicTool.execute(tool, args, opts)
        assert response["success"] == true, "#{tool} #{inspect(args)} failed: #{response["output"]}"
        output = Jason.decode!(response["output"])
        assert output not in [nil, [], %{}], "#{tool} #{inspect(args)} returned nothing to check"
        assert ticket_text_keys(output) == [], "#{tool} #{inspect(args)} returned a ticket's title or description: #{response["output"]}"
      end

      response = DynamicTool.execute("linear_get_related_issues", %{}, opts)
      assert Enum.map(Jason.decode!(response["output"]), &{&1["relation"], &1["identifier"]}) == [{"inverse_relation", "TP-3"}, {"parent", "TP-1"}, {"sibling", "TP-2"}, {"sub_issue", "TP-4"}]
    end

    test "linear_create_subissue is the only Linear tool taking a ticket's title and description" do
      takes =
        for %{"name" => "linear_" <> _rest = name, "inputSchema" => schema} <- DynamicTool.tool_specs(),
            key <- ["title", "description"],
            Map.has_key?(schema["properties"] || %{}, key),
            do: {name, key}

      # A new ticket's title and description; every other `title` names an attachment, a document or
      # a request for a person, never a ticket.
      assert Enum.sort(takes) == [
               {"linear_attach_file", "title"},
               {"linear_attach_url", "title"},
               {"linear_create_document", "title"},
               {"linear_create_subissue", "description"},
               {"linear_create_subissue", "title"},
               {"linear_request_human_action", "title"},
               {"linear_update_document", "title"},
               {"linear_withdraw_human_action", "title"}
             ]

      no_linear = [issue: %Issue{id: "issue-current"}, linear_client: fn _query, _variables, _opts -> flunk("Linear should not be called") end]

      for field <- ["title", "description"] do
        response = DynamicTool.execute("linear_update_subissue", %{"identifier" => "TP-3", field => "New"}, no_linear)
        assert %{"error" => %{"code" => "unexpected_arguments", "arguments" => [^field]}} = Jason.decode!(response["output"])
      end
    end
  end

  describe "linear_get_related_issues" do
    setup do
      # TP-10 depends on its sibling TP-2, as Symphony stores it; the parent and siblings are read from Linear.
      for {id, identifier} <- [{"issue-fv", "TP-10"}, {"issue-2", "TP-2"}] do
        :ok =
          RunStore.put_ticket_state(%{repo_key: "default", issue_id: id, issue_identifier: identifier, title: "Slice", phase: "Todo"})
      end

      :ok = RunStore.add_dependency("issue-fv", "issue-2", :done)

      family = %{
        "id" => "issue-fv",
        "parent" => %{"id" => "issue-1", "identifier" => "TP-1", "title" => "Parent", "children" => %{"nodes" => [%{"id" => "issue-2", "identifier" => "TP-2", "title" => "Slice"}]}}
      }

      client = fn query, variables, _opts ->
        if query =~ "SymphonyAgentRelatedIssues",
          do: {:ok, %{"data" => %{"issue" => family}}},
          else: {:ok, %{"data" => %{"issue" => %{"id" => variables.id, "identifier" => "TP-2", "comments" => %{"nodes" => [%{"id" => "qa", "body" => "QA report"}]}}}}}
      end

      [opts: [issue: %Issue{id: "issue-fv"}, tool_scope: :read_only, linear_client: client]]
    end

    test "lists the family, and reads a sibling's comments in the read-only scope", %{opts: opts} do
      assert %{"inputSchema" => %{"properties" => properties}} = Enum.find(DynamicTool.tool_specs(:read_only), &(&1["name"] == "linear_get_related_issues"))
      assert properties |> Map.keys() |> Enum.sort() == ["comment_limit", "identifier"]
      assert "linear_get_related_issues" in Enum.map(DynamicTool.tool_specs(:qa), & &1["name"])

      response = DynamicTool.execute("linear_get_related_issues", %{}, opts)
      assert Enum.map(Jason.decode!(response["output"]), &{&1["relation"], &1["identifier"]}) == [{"inverse_relation", "TP-2"}, {"parent", "TP-1"}, {"sibling", "TP-2"}]

      response = DynamicTool.execute("linear_get_related_issues", %{"identifier" => "TP-2", "comment_limit" => 10}, opts)
      assert response["success"] == true
      assert %{"relations" => ["blocked_by", "sibling"], "comments" => [%{"id" => "qa", "body" => body}]} = Jason.decode!(response["output"])
      assert body == PromptSafety.linear_issue_comment_body("QA report")
    end

    test "returns explicit error payloads", %{opts: opts} do
      for {args, code} <- [
            {%{"identifier" => "TP-99"}, "issue_outside_family"},
            {%{"comment_limit" => 5}, "invalid_related_issue_identifier"},
            {%{"identifier" => "TP-2", "comment_limit" => 0}, "invalid_limit"}
          ] do
        response = DynamicTool.execute("linear_get_related_issues", args, opts)
        refute response["success"]
        assert %{"error" => %{"code" => ^code}} = Jason.decode!(response["output"])
      end

      response = DynamicTool.execute("linear_get_related_issues", %{"identifier" => "TP-99"}, opts)
      assert %{"error" => %{"message" => message, "related_issues" => ["TP-2", "TP-1"]}} = Jason.decode!(response["output"])
      assert message =~ "TP-99 is not the parent, a sibling, a sub-issue or a blocker"

      response = DynamicTool.execute("linear_get_related_issues", %{"issue_id" => "issue-other"}, opts)
      assert %{"error" => %{"code" => "scope_argument_rejected"}} = Jason.decode!(response["output"])
    end
  end

  describe "linear_create_project_update" do
    test "is advertised with only body and health, and hidden from the read-only scope" do
      assert %{"inputSchema" => %{"properties" => properties, "required" => ["body"]}} =
               Enum.find(DynamicTool.tool_specs(), &(&1["name"] == "linear_create_project_update"))

      assert properties |> Map.keys() |> Enum.sort() == ["body", "health"]
      refute "linear_create_project_update" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])

      response =
        DynamicTool.execute("linear_create_project_update", %{"body" => "Shipped"},
          issue: %Issue{id: "issue-current"},
          tool_scope: :read_only,
          linear_client: fn _query, _variables, _opts -> flunk("read-only scope must not post project updates") end
        )

      assert %{"error" => %{"code" => "tool_scope_rejected"}} = Jason.decode!(response["output"])

      response =
        DynamicTool.execute("linear_create_project_update", %{"body" => "Shipped", "projectId" => "project-other"},
          issue: %Issue{id: "issue-current"},
          linear_client: fn _query, _variables, _opts -> flunk("smuggled project must not reach Linear") end
        )

      assert %{"error" => %{"code" => "unexpected_arguments", "arguments" => ["projectId"]}} = Jason.decode!(response["output"])
    end

    test "posts through the legacy alias and reports the cap past it" do
      {:ok, registry} = CommentRegistry.start_link()

      client = fn query, _variables, _opts ->
        if query =~ "SymphonyAgentProjectUpdateScope",
          do: {:ok, %{"data" => %{"issue" => %{"project" => %{"id" => "project-1"}}}}},
          else: {:ok, %{"data" => %{"projectUpdateCreate" => %{"success" => true, "projectUpdate" => %{"id" => "update-1"}}}}}
      end

      opts = [issue: %Issue{id: "issue-current"}, comment_registry: registry, linear_client: client]

      response = DynamicTool.execute("linear.create_project_update", %{body: "Shipped", health: "onTrack"}, opts)
      assert response["success"] == true

      response = DynamicTool.execute("linear_create_project_update", %{"body" => "Again"}, opts)
      assert %{"error" => %{"code" => "project_update_cap_reached", "cap" => 1}} = Jason.decode!(response["output"])
    end

    test "returns explicit error payloads for invalid input, no registry and no project" do
      {:ok, registry} = CommentRegistry.start_link()
      no_linear = fn _query, _variables, _opts -> flunk("Linear should not be called") end
      opts = [issue: %Issue{id: "issue-current"}, comment_registry: registry, linear_client: no_linear]

      for {args, code} <- [
            {%{"body" => " "}, "invalid_project_update_body"},
            {%{"body" => "Shipped", "health" => "great"}, "invalid_project_update_health"}
          ] do
        response = DynamicTool.execute("linear_create_project_update", args, opts)
        assert %{"error" => %{"code" => ^code}} = Jason.decode!(response["output"])
      end

      response = DynamicTool.execute("linear_create_project_update", %{"body" => "Shipped"}, Keyword.delete(opts, :comment_registry))
      assert %{"error" => %{"code" => "project_update_registry_unavailable"}} = Jason.decode!(response["output"])

      response =
        DynamicTool.execute(
          "linear_create_project_update",
          %{"body" => "Shipped"},
          Keyword.put(opts, :linear_client, fn _query, _variables, _opts -> {:ok, %{"data" => %{"issue" => %{"project" => nil}}}} end)
        )

      assert %{"error" => %{"code" => "issue_has_no_project"}} = Jason.decode!(response["output"])
    end
  end

  describe "linear_update_issue_summary" do
    test "is advertised to both runners with its fields, and not to the read-only or QA scopes" do
      specs = Map.new(DynamicTool.tool_specs(), &{&1["name"], &1["inputSchema"]})

      assert %{"required" => ["status", "changelog_entry"], "properties" => properties} = specs["linear_update_issue_summary"]
      assert properties |> Map.keys() |> Enum.sort() == ["changelog_entry", "links", "status"]
      assert "linear_update_issue_summary" in Enum.map(SymphonyElixir.McpServer.tool_specs(), & &1["name"])

      for scope <- [:read_only, :qa] do
        refute "linear_update_issue_summary" in Enum.map(DynamicTool.tool_specs(scope), & &1["name"])
      end

      response =
        DynamicTool.execute("linear_update_issue_summary", %{"status" => "x", "changelog_entry" => "y", "description" => "replace it all"},
          issue: %Issue{id: "issue-current"},
          linear_client: fn _query, _variables, _opts -> flunk("a smuggled description must not reach Linear") end
        )

      assert %{"error" => %{"code" => "unexpected_arguments", "arguments" => ["description"]}} = Jason.decode!(response["output"])
    end

    test "writes the block through AgentTools.Linear, from the record, while no other writer has the description" do
      :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: "issue-current", issue_identifier: "TP-7", description: "Goal"})

      client = fn query, variables, _opts ->
        refute query =~ "SymphonyAgentIssueDescription"
        # While the write is in flight, another writer of the same description waits.
        other = Task.async(fn -> SymphonyElixir.DescriptionLock.locked("issue-current", fn -> :wrote_after end) end)
        send(self(), {:other_writer, other, Task.yield(other, 100)})
        send(self(), {:description, variables.description})
        {:ok, %{"data" => %{"issueUpdate" => %{"success" => true, "issue" => %{"id" => "issue-current", "url" => "https://linear.app/acme/issue/TP-7"}}}}}
      end

      args = %{
        "status" => "PR open",
        "links" => %{"review_brief" => "https://linear.app/acme/issue/TP-7#comment-1", "artifacts" => [%{"label" => "PR", "url" => "https://github.com/a/b/pull/1"}]},
        "changelog_entry" => "Opened the PR"
      }

      response = DynamicTool.execute("linear_update_issue_summary", args, issue: %Issue{id: "issue-current"}, linear_client: client)

      assert %{"issue" => %{"id" => "issue-current"}} = Jason.decode!(response["output"])
      assert_received {:description, "Goal\n\n<!-- symphony:summary:start -->" <> _block}
      assert_received {:other_writer, other, nil}
      assert Task.await(other) == :wrote_after
    end

    test "returns explicit error payloads for refusals" do
      no_linear = fn _query, _variables, _opts -> flunk("Linear should not be called") end
      opts = [issue: %Issue{id: "issue-current"}, linear_client: no_linear]
      base = %{"status" => "x", "changelog_entry" => "y"}

      for {args, code} <- [
            {%{base | "status" => " "}, "invalid_summary_status"},
            {%{base | "changelog_entry" => " "}, "invalid_summary_changelog_entry"},
            {Map.put(base, "links", []), "invalid_summary_links"},
            {Map.put(base, "links", %{"artifacts" => [%{"label" => "PR"}]}), "invalid_summary_artifacts"},
            {Map.put(base, "links", %{"review_brief" => "ftp://x"}), "invalid_summary_url"}
          ] do
        response = DynamicTool.execute("linear_update_issue_summary", args, opts)
        assert %{"error" => %{"code" => ^code, "message" => message}} = Jason.decode!(response["output"])
        assert is_binary(message)
      end

      :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: "issue-current", issue_identifier: "TP-7", shown_description: "Goal <!-- symphony:summary:start -->"})
      response = DynamicTool.execute("linear_update_issue_summary", base, opts)
      assert %{"error" => %{"code" => "summary_block_unterminated"}} = Jason.decode!(response["output"])
    end
  end

  describe "linear_record_walkthrough_proofs" do
    @walkthrough "## Goal\n\nShip it.\n\n## User walkthrough\n\n1. Write a ticket. Expected: saved.\n2. Look at it. Expected: it looks right.\n"

    test "is advertised to both runners with its one field, and not to the read-only or QA scopes" do
      specs = Map.new(DynamicTool.tool_specs(), &{&1["name"], &1["inputSchema"]})

      assert %{"required" => ["proofs"], "properties" => %{"proofs" => %{"items" => %{"required" => ["step", "test"]}}}} =
               specs["linear_record_walkthrough_proofs"]

      assert "linear_record_walkthrough_proofs" in Enum.map(SymphonyElixir.McpServer.tool_specs(), & &1["name"])

      for scope <- [:read_only, :qa] do
        refute "linear_record_walkthrough_proofs" in Enum.map(DynamicTool.tool_specs(scope), & &1["name"])
      end

      response =
        DynamicTool.execute("linear_record_walkthrough_proofs", %{"proofs" => [], "description" => "replace it all"},
          issue: %Issue{id: "issue-current"},
          linear_client: fn _query, _variables, _opts -> flunk("a smuggled description must not reach Linear") end
        )

      assert %{"error" => %{"code" => "unexpected_arguments", "arguments" => ["description"]}} = Jason.decode!(response["output"])
    end

    test "records each step's proof as an evidence event and leaves the description alone" do
      :ok = RunStore.clear()

      client = fn query, _variables, _opts ->
        if query =~ "SymphonyAgentIssueDescription",
          do: {:ok, %{"data" => %{"issue" => %{"id" => "issue-current", "description" => @walkthrough}}}},
          else: flunk("the proofs must not edit the description")
      end

      args = %{"proofs" => [%{"step" => 1, "test" => " test/symphony_elixir/walkthrough_test.exs "}, %{"step" => 2, "test" => "looks right"}]}
      :ok = put_ticket_record("issue-current")
      issue = %Issue{id: "issue-current", identifier: "TP-7"}
      opts = [issue: issue, linear_client: client, run_id: "run-1", run_kind: "implementation"]
      response = DynamicTool.execute("linear_record_walkthrough_proofs", args, opts)

      assert %{"steps" => [1, 2], "events" => [%{"type" => "evidence"}, %{"type" => "evidence"}]} = Jason.decode!(response["output"])

      assert [first, second] = TicketEvents.query("issue-current", types: ["evidence"])
      assert first.payload == %{caption: "Walkthrough step 1 is proved by test/symphony_elixir/walkthrough_test.exs", proof: %{step: 1, test: "test/symphony_elixir/walkthrough_test.exs"}}
      assert second.payload.proof == %{step: 2, test: "looks right"}
      assert first.run_id == "run-1"
    end

    test "a step's test the run's checkout lacks is refused before any step's proof is recorded" do
      :ok = RunStore.clear()

      client = fn query, _variables, _opts ->
        if query =~ "SymphonyAgentIssueDescription",
          do: {:ok, %{"data" => %{"issue" => %{"id" => "issue-current", "description" => @walkthrough}}}},
          else: flunk("the proofs must not edit the description")
      end

      args = %{"proofs" => [%{"step" => 1, "test" => "TimelineKeysTests testItWorks"}, %{"step" => 2, "test" => "Tests/Gone.swift"}]}
      :ok = put_ticket_record("issue-current")
      issue = %Issue{id: "issue-current", identifier: "TP-7"}
      opts = [issue: issue, workspace: proof_checkout!(), linear_client: client, run_id: "run-1"]
      opts = Keyword.put(opts, :run_kind, "implementation")

      response = DynamicTool.execute("linear_record_walkthrough_proofs", args, opts)
      assert %{"error" => %{"reason" => "test_not_found", "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "`Tests/Gone.swift` is not in the checkout"
      assert TicketEvents.query("issue-current", types: ["evidence"]) == []
    end

    test "a refused event is the tool's error, after the proofs passed the walkthrough" do
      client = fn query, _variables, _opts ->
        if query =~ "SymphonyAgentIssueDescription",
          do: {:ok, %{"data" => %{"issue" => %{"id" => "issue-current", "description" => @walkthrough}}}},
          else: flunk("the proofs must not edit the description")
      end

      :ok = put_ticket_record("issue-current")
      # A test name longer than the proof's payload holds: the walkthrough takes it, the ledger refuses it.
      args = %{"proofs" => [%{"step" => 1, "test" => "test/" <> String.duplicate("x", 600) <> "_test.exs"}]}
      response = DynamicTool.execute("linear_record_walkthrough_proofs", args, issue: %Issue{id: "issue-current"}, linear_client: client)

      assert response["success"] == false
      assert %{"error" => %{"reason" => "invalid_payload", "fields" => ["proof"]}} = Jason.decode!(response["output"])
    end

    test "refuses a check name before writing, with the reason" do
      :ok = put_ticket_record("issue-current")

      client = fn query, _variables, _opts ->
        if query =~ "SymphonyAgentIssueDescription",
          do: {:ok, %{"data" => %{"issue" => %{"id" => "issue-current", "description" => @walkthrough}}}},
          else: flunk("a refused proof must not be written")
      end

      args = %{"proofs" => [%{"step" => 1, "test" => "ci › test/x_test.exs"}]}
      response = DynamicTool.execute("linear_record_walkthrough_proofs", args, issue: %Issue{id: "issue-current"}, linear_client: client)

      assert %{"error" => %{"code" => "invalid_walkthrough_proof", "message" => "linear_record_walkthrough_proofs: step 1: name the test only, never a check" <> _rest}} =
               Jason.decode!(response["output"])
    end
  end

  describe "linear_record_walkthrough_proofs on a groomed ticket" do
    @groomed_plan %{
      reason: "Grooming",
      by: "grooming",
      shape: "single",
      layers: ["engine"],
      summary: "The proofs name checks.",
      text: "Record a proof for a check.",
      checks: [
        %{id: "c1", kind: "outcome", statement: "The tool records the proof.", proof: "test"},
        %{id: "c2", kind: "qa", statement: "The page shows it.", proof: "qa", action: "Open it", expect: "The proof"}
      ],
      size: %{tokens: 100_000, runs: 1}
    }

    setup do
      :ok = RunStore.clear()
      :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: "issue-current", issue_identifier: "TP-7"})
      {:ok, _plan} = SymphonyElixir.TicketPlan.write("default", "issue-current", @groomed_plan)
      :ok
    end

    defp record_check_proofs(proofs) do
      opts = [
        issue: %Issue{id: "issue-current", identifier: "TP-7"},
        linear_client: fn _query, _variables, _opts -> flunk("a groomed ticket's proofs read nothing from Linear") end,
        run_id: "run-1",
        run_kind: "implementation"
      ]

      Jason.decode!(DynamicTool.execute("linear_record_walkthrough_proofs", %{"proofs" => proofs}, opts)["output"])
    end

    test "records a check.proved for each check named, with no walkthrough in the description" do
      assert %{"checks" => ["c1"], "events" => [%{"type" => "check.proved"}]} =
               record_check_proofs([%{"step" => "c1", "test" => " test/x_test.exs › records the proof "}])

      assert [%{id: "c1", state: :proved, proved_by: proved}, %{id: "c2", state: :open}] = SymphonyElixir.TicketChecks.list("issue-current")
      assert %{by: "test", test: "test/x_test.exs › records the proof", run_id: "run-1"} = proved
      assert TicketEvents.query("issue-current", types: ["evidence"]) == []
    end

    test "refuses a check QA proves, a check the plan lacks and a step number, and records nothing" do
      for {proof, why} <- [
            {%{"step" => "c2", "test" => "x_test.exs"}, "check c2 is proved by QA"},
            {%{"step" => "c9", "test" => "x_test.exs"}, "`c9` is not a check of this ticket's plan. Its checks are: c1, c2"},
            {%{"step" => 1, "test" => "x_test.exs"}, "this ticket has a plan: each proof needs the id of the check it proves as `step`"}
          ] do
        assert %{"error" => %{"code" => "invalid_walkthrough_proof", "message" => message}} = record_check_proofs([proof])
        assert message =~ why
      end

      assert TicketEvents.query("issue-current", types: ["check.proved"]) == []
    end

    test "an event the ledger refuses is the tool's error" do
      assert %{"error" => _refused} = record_check_proofs([%{"step" => "c1", "test" => String.duplicate("x", 501)}])
      assert TicketEvents.query("issue-current", types: ["check.proved"]) == []
    end

    test "a test the run's checkout lacks is refused before any proof is recorded, naming the forms a test name takes" do
      workspace = proof_checkout!()
      issue = %Issue{id: "issue-current", identifier: "TP-7"}
      opts = [issue: issue, workspace: workspace, run_id: "run-1", run_kind: "implementation"]
      found = %{"step" => "c1", "test" => "TimelineKeysTests testItWorks"}
      missing = %{"step" => "c1", "test" => "TimelineKeysTests testNothing"}

      response = DynamicTool.execute("linear_record_walkthrough_proofs", %{"proofs" => [found, missing]}, opts)
      assert %{"error" => %{"reason" => "test_not_found", "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "a Swift class plus method"
      assert TicketEvents.query("issue-current", types: ["check.proved"]) == []

      response = DynamicTool.execute("linear_record_walkthrough_proofs", %{"proofs" => [found]}, opts)
      assert %{"checks" => ["c1"]} = Jason.decode!(response["output"])
    end
  end

  # A git checkout holding a Swift test whose class and method sit on different lines.
  defp proof_checkout! do
    dir = Path.join(System.tmp_dir!(), "proof-checkout-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "Tests"))
    File.write!(Path.join(dir, "Tests/TimelineKeysTests.swift"), "final class TimelineKeysTests: XCTestCase {\n    func testItWorks() {}\n}\n")
    git = &System.cmd("git", ["-c", "user.name=T", "-c", "user.email=t@x" | &1], cd: dir, stderr_to_stdout: true)
    {_out, 0} = git.(["init", "-q"])
    {_out, 0} = git.(["add", "."])
    {_out, 0} = git.(["commit", "-q", "-m", "first"])
    on_exit(fn -> File.rm_rf(dir) end)
    dir
  end

  describe "linear document tools" do
    @document_scope %{"id" => "issue-current", "identifier" => "TP-7", "project" => %{"id" => "project-1"}, "attachments" => %{"nodes" => []}}

    test "are advertised with their fields; only linear_get_document is in the read-only scope" do
      specs = Map.new(DynamicTool.tool_specs(), &{&1["name"], &1["inputSchema"]})

      assert %{"required" => ["title", "content"], "properties" => create} = specs["linear_create_document"]
      assert create |> Map.keys() |> Enum.sort() == ["content", "title"]
      assert %{"required" => ["document_id", "content"], "properties" => update} = specs["linear_update_document"]
      assert update |> Map.keys() |> Enum.sort() == ["content", "document_id", "title"]
      assert specs["linear_get_document"]["properties"] |> Map.keys() == ["document_id"]

      read_only = Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])
      assert "linear_get_document" in read_only
      refute "linear_create_document" in read_only
      refute "linear_update_document" in read_only

      response =
        DynamicTool.execute("linear_create_document", %{"title" => "Brief", "content" => "x"},
          issue: %Issue{id: "issue-current"},
          tool_scope: :read_only,
          linear_client: fn _query, _variables, _opts -> flunk("read-only scope must not create documents") end
        )

      assert %{"error" => %{"code" => "tool_scope_rejected"}} = Jason.decode!(response["output"])

      response =
        DynamicTool.execute("linear_create_document", %{"title" => "Brief", "content" => "x", "projectId" => "project-other"},
          issue: %Issue{id: "issue-current"},
          linear_client: fn _query, _variables, _opts -> flunk("smuggled project must not reach Linear") end
        )

      assert %{"error" => %{"code" => "unexpected_arguments", "arguments" => ["projectId"]}} = Jason.decode!(response["output"])
    end

    test "create, list, read and update a document for the current issue" do
      {:ok, registry} = CommentRegistry.start_link()
      document = %{"id" => "doc-1", "title" => "TP-7 · Brief", "url" => "https://linear.app/acme/document/tp-7-brief-abc"}

      client = fn query, _variables, _opts ->
        cond do
          query =~ "SymphonyAgentDocumentScope" -> {:ok, %{"data" => %{"issue" => @document_scope}}}
          query =~ "SymphonyAgentCreateDocument" -> {:ok, %{"data" => %{"documentCreate" => %{"success" => true, "document" => document}}}}
          query =~ "SymphonyAgentAttachDocument" -> {:ok, %{"data" => %{"attachmentCreate" => %{"success" => true}}}}
          query =~ "SymphonyAgentDocuments" -> {:ok, %{"data" => %{"documents" => %{"nodes" => [document]}}}}
          query =~ "SymphonyAgentDocument(" -> {:ok, %{"data" => %{"document" => Map.put(document, "content", "# Brief")}}}
          query =~ "SymphonyAgentUpdateDocument" -> {:ok, %{"data" => %{"documentUpdate" => %{"success" => true, "document" => document}}}}
        end
      end

      opts = [issue: %Issue{id: "issue-current"}, comment_registry: registry, linear_client: client]

      response = DynamicTool.execute("linear_create_document", %{"title" => "Brief", "content" => "# Brief"}, opts)
      assert %{"document" => ^document, "attached" => true} = Jason.decode!(response["output"])

      response = DynamicTool.execute("linear_get_document", %{}, opts)
      assert %{"documents" => [%{"id" => "doc-1"}]} = Jason.decode!(response["output"])

      response = DynamicTool.execute("linear_get_document", %{"document_id" => "doc-1"}, opts)
      assert %{"content" => "<linear_document_content>\n# Brief\n</linear_document_content>"} = Jason.decode!(response["output"])

      response = DynamicTool.execute("linear_update_document", %{"document_id" => "doc-1", "content" => "# Brief v2"}, opts)
      assert %{"document" => %{"id" => "doc-1"}, "contentLength" => 10} = Jason.decode!(response["output"])
    end

    test "returns explicit error payloads for refusals" do
      no_linear = fn _query, _variables, _opts -> flunk("Linear should not be called") end
      opts = [issue: %Issue{id: "issue-current"}, linear_client: no_linear]
      truncated = PromptSafety.linear_document_content(String.duplicate("a", 50_001))

      for {tool, args, code} <- [
            {"linear_create_document", %{"title" => " ", "content" => "x"}, "invalid_document_title"},
            {"linear_create_document", %{"title" => "Brief", "content" => " "}, "invalid_document_content"},
            {"linear_update_document", %{"document_id" => " ", "content" => "x"}, "invalid_document_id"},
            {"linear_update_document", %{"document_id" => "doc-1", "content" => truncated}, "truncated_document_content"}
          ] do
        response = DynamicTool.execute(tool, args, opts)
        assert %{"error" => %{"code" => ^code, "message" => message}} = Jason.decode!(response["output"])
        assert is_binary(message)
      end

      scope_client = fn scope ->
        fn query, _variables, _opts ->
          assert query =~ "SymphonyAgentDocumentScope"
          {:ok, %{"data" => %{"issue" => scope}}}
        end
      end

      args = %{"title" => "Brief", "content" => "x"}

      response = DynamicTool.execute("linear_create_document", args, Keyword.put(opts, :linear_client, scope_client.(Map.put(@document_scope, "project", nil))))
      assert %{"error" => %{"code" => "issue_has_no_project", "message" => "The current issue is not in a Linear project" <> _rest}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("linear_create_document", args, Keyword.put(opts, :linear_client, scope_client.(@document_scope)))
      assert %{"error" => %{"code" => "document_registry_unavailable"}} = Jason.decode!(response["output"])

      {:ok, registry} = CommentRegistry.start_link()
      for _slot <- 1..10, do: :ok = CommentRegistry.reserve_document(registry, 10)
      capped = Keyword.merge(opts, comment_registry: registry, linear_client: scope_client.(@document_scope))
      response = DynamicTool.execute("linear_create_document", args, capped)
      assert %{"error" => %{"code" => "document_cap_reached", "cap" => 10}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("linear_get_document", %{"document_id" => "doc-other"}, Keyword.put(opts, :linear_client, scope_client.(@document_scope)))
      assert %{"error" => %{"code" => "document_not_owned_by_issue", "document_id" => "doc-other"}} = Jason.decode!(response["output"])
    end

    test "the QA scope reads the parent's documents too and still cannot write; other scopes read their own" do
      parent = %{"identifier" => "TP-6", "attachments" => %{"nodes" => [%{"metadata" => %{"symphonyDocumentId" => "doc-screens"}}]}}
      screens = %{"id" => "doc-screens", "title" => "TP-6 · Screens", "url" => "https://linear.app/acme/document/screens"}
      recipient = self()

      client = fn query, _variables, opts ->
        send(recipient, {:document_query, Keyword.get(opts, :tag), query})

        cond do
          query =~ "SymphonyAgentReadableDocumentScope" -> {:ok, %{"data" => %{"issue" => Map.put(@document_scope, "parent", parent)}}}
          query =~ "SymphonyAgentDocumentScope" -> {:ok, %{"data" => %{"issue" => @document_scope}}}
          query =~ "SymphonyAgentDocuments" -> {:ok, %{"data" => %{"documents" => %{"nodes" => [screens]}}}}
          query =~ "SymphonyAgentDocument(" -> {:ok, %{"data" => %{"document" => Map.put(screens, "content", "# Screens")}}}
        end
      end

      qa = [issue: %Issue{id: "issue-current"}, tool_scope: :qa, linear_client: client]

      response = DynamicTool.execute("linear_get_document", %{}, qa)
      assert %{"documents" => [], "parent" => "TP-6", "parentDocuments" => [%{"id" => "doc-screens"}]} = Jason.decode!(response["output"])

      response = DynamicTool.execute("linear_get_document", %{"document_id" => "doc-screens"}, qa)
      assert %{"content" => "<linear_document_content>\n# Screens\n</linear_document_content>"} = Jason.decode!(response["output"])

      response = DynamicTool.execute("linear_update_document", %{"document_id" => "doc-screens", "content" => "x"}, qa)
      assert %{"error" => %{"code" => "tool_scope_rejected"}} = Jason.decode!(response["output"])

      qa_spec = Enum.find(DynamicTool.tool_specs(:qa), &(&1["name"] == "linear_get_document"))
      assert qa_spec["description"] =~ "parentDocuments"
      default_spec = Enum.find(DynamicTool.tool_specs(), &(&1["name"] == "linear_get_document"))
      refute default_spec["description"] =~ "parentDocuments"

      for {scope, tag} <- [{nil, :default}, {:read_only, :read_only}] do
        opts = Keyword.merge(qa, tool_scope: scope, linear_client: fn query, variables, _opts -> client.(query, variables, tag: tag) end)
        response = DynamicTool.execute("linear_get_document", %{"document_id" => "doc-screens"}, opts)
        assert %{"error" => %{"code" => "document_not_owned_by_issue"}} = Jason.decode!(response["output"])
        assert_received {:document_query, ^tag, "query SymphonyAgentDocumentScope" <> _rest}
        refute_received {:document_query, ^tag, "query SymphonyAgentReadableDocumentScope" <> _rest}
      end
    end

    test "reports a created document it could not attach, an unreturned document and a missing one" do
      document = %{"id" => "doc-1", "title" => "TP-7 · Brief", "url" => "https://linear.app/acme/document/tp-7-brief-abc"}
      scope = put_in(@document_scope, ["attachments", "nodes"], [%{"metadata" => %{"symphonyDocumentId" => "doc-1"}}])

      client = fn created, attached ->
        fn query, _variables, _opts ->
          cond do
            query =~ "SymphonyAgentDocumentScope" -> {:ok, %{"data" => %{"issue" => scope}}}
            query =~ "SymphonyAgentCreateDocument" -> {:ok, %{"data" => %{"documentCreate" => %{"success" => true, "document" => created}}}}
            query =~ "SymphonyAgentAttachDocument" -> attached
            query =~ "SymphonyAgentDocument(" -> {:ok, %{"data" => %{"document" => nil}}}
          end
        end
      end

      {:ok, registry} = CommentRegistry.start_link()
      opts = [issue: %Issue{id: "issue-current"}, comment_registry: registry]
      args = %{"title" => "Brief", "content" => "x"}

      response = DynamicTool.execute("linear_create_document", args, Keyword.put(opts, :linear_client, client.(document, {:error, :linear_down})))
      assert %{"error" => %{"code" => "document_attach_failed", "document" => ^document, "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "record its id and URL in the workpad, where later runs find it"

      response = DynamicTool.execute("linear_create_document", args, Keyword.put(opts, :linear_client, client.(nil, nil)))
      assert %{"error" => %{"code" => "document_not_returned"}} = Jason.decode!(response["output"])

      response = DynamicTool.execute("linear_get_document", %{"document_id" => "doc-1"}, Keyword.put(opts, :linear_client, client.(nil, nil)))
      assert %{"error" => %{"code" => "document_not_found"}} = Jason.decode!(response["output"])
    end
  end

  describe "linear_request_human_action" do
    @request %{
      "title" => "Add the release signing secrets",
      "why" => "Release fails.",
      "decision" => %{
        "question" => "Add the secret, or ship unsigned?",
        "options" => [%{"label" => "Add it", "effect" => "Releases sign again.", "recommended" => true}, %{"label" => "Ship unsigned", "effect" => "No signing."}],
        "recommendation_reason" => "Signing is a one-time setup."
      },
      "if_unanswered" => "Every release keeps failing."
    }

    test "is advertised with its fields and hidden from the read-only scope" do
      assert %{"description" => description, "inputSchema" => %{"properties" => properties, "required" => ["title", "why", "decision", "if_unanswered"]}} =
               Enum.find(DynamicTool.tool_specs(), &(&1["name"] == "linear_request_human_action"))

      assert properties |> Map.keys() |> Enum.sort() == ["decision", "if_unanswered", "title", "unblocks", "why"]

      assert %{
               "required" => ["question", "options", "recommendation_reason"],
               "properties" => %{"options" => %{"minItems" => 2, "maxItems" => 4, "items" => option}, "recommendation_reason" => %{"type" => "string"}}
             } = properties["decision"]

      assert %{"required" => ["label", "effect"], "properties" => %{"recommended" => %{"type" => "boolean"}, "tradeoffs" => tradeoffs}} = option
      assert %{"maxItems" => 3, "items" => %{"required" => ["kind", "text"], "properties" => %{"kind" => %{"enum" => ["good", "cost", "risk"]}}}} = tradeoffs
      assert %{"type" => "array", "items" => %{"type" => "string"}, "description" => unlocks} = option["properties"]["unlocks"]
      assert unlocks =~ "picking it grants each one for this ticket only"
      assert description =~ "To change an agent-protected file, ask with an option whose `unlocks` names it"
      assert description =~ "a request without options is refused"
      assert description =~ "The question stands alone"
      assert description =~ "No file names or paths, code identifiers, branch names, commit hashes, template syntax or backticks"
      assert description =~ "Before: \"How should TP-892 handle the legacy partials"
      assert description =~ "After: \"TP-892 (Retire two old review steps)"
      assert description =~ "belongs to CI or a QA playbook"
      assert description =~ "leaves the issue in its phase on a Needs Decision hold"
      refute description =~ "Supervisor check"
      refute "linear_request_human_action" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])

      response =
        DynamicTool.execute("linear_request_human_action", Map.put(@request, "issue_id", "issue-other"),
          issue: %Issue{id: "issue-current"},
          linear_client: fn _query, _variables, _opts -> flunk("smuggled issue must not reach Linear") end
        )

      assert %{"error" => %{"code" => "scope_argument_rejected"}} = Jason.decode!(response["output"])
    end

    test "records the request and returns explicit error payloads" do
      on_exit(fn -> SymphonyElixir.RunStore.delete_ticket_state("issue-current") end)
      {:ok, registry} = CommentRegistry.start_link()

      client = fn query, _variables, _opts ->
        cond do
          query =~ "SymphonyAgentHumanActionScope" ->
            {:ok,
             %{
               "data" => %{
                 "issue" => %{
                   "id" => "issue-current",
                   "state" => %{"name" => "In Progress"}
                 }
               }
             }}

          query =~ "SymphonyAgentAddComment" ->
            {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "comment-1"}}}}}
        end
      end

      :ok = put_ticket_record("issue-current")

      opts = [
        issue: %Issue{id: "issue-current", identifier: "MOT-24"},
        comment_registry: registry,
        linear_client: client,
        tracker: FakeTracker
      ]

      response = DynamicTool.execute("linear_request_human_action", @request, opts)
      assert response["success"] == true
      assert %{"requested" => true, "commentId" => "comment-1", "state" => "In Progress", "hold" => "Needs Decision"} = Jason.decode!(response["output"])
      # The Question pauses the ticket; its label is the pause projector's, off in this suite.
      refute_received {:machine_label_set, "issue-current", "Needs Decision"}
      assert %{request: true} = SymphonyElixir.Questions.deciding({:ticket, "default", "issue-current"})

      response = DynamicTool.execute("linear_request_human_action", put_in(@request, ["decision", "options"], []), opts)

      assert %{"error" => %{"code" => "invalid_human_action", "message" => "linear_request_human_action: `decision.options` must list 2 to 4 options" <> _rest}} =
               Jason.decode!(response["output"])

      # The old runbook shape is refused outright.
      response = DynamicTool.execute("linear_request_human_action", @request |> Map.delete("decision") |> Map.put("steps", ["Check it."]), opts)
      assert response["success"] == false

      disabled = Config.settings!() |> then(&%{&1 | human_actions: %{&1.human_actions | enabled: false}})
      response = DynamicTool.execute("linear_request_human_action", @request, Keyword.put(opts, :settings, disabled))
      assert %{"error" => %{"code" => "human_actions_disabled", "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "blocker comment"

      for _slot <- 1..5, do: CommentRegistry.reserve_human_action(registry, 5)
      response = DynamicTool.execute("linear_request_human_action", @request, opts)
      assert %{"error" => %{"code" => "human_action_cap_reached", "cap" => 5, "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "so this one was not asked"
      assert message =~ "which ones were not asked and why"
    end

    test "refuses a question with a file name in it, then posts the rewritten request with what waits, trade-offs and why" do
      on_exit(fn -> SymphonyElixir.RunStore.delete_ticket_state("issue-current") end)
      {:ok, registry} = CommentRegistry.start_link()
      test_pid = self()

      client = fn query, variables, _opts ->
        cond do
          query =~ "SymphonyAgentHumanActionScope" ->
            {:ok, %{"data" => %{"issue" => %{"id" => "issue-current", "state" => %{"name" => "Rework"}}}}}

          query =~ "SymphonyAgentAddComment" ->
            send(test_pid, {:comment, variables.body})
            {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "comment-1"}}}}}
        end
      end

      :ok = put_ticket_record("issue-current")

      opts = [
        issue: %Issue{id: "issue-current", identifier: "TP-892"},
        comment_registry: registry,
        linear_client: client,
        tracker: FakeTracker
      ]

      coded =
        put_in(@request, ["decision", "question"], "How should TP-892 handle the legacy partials such as `parent_tickets.liquid` that Code Review keeps flagging?")

      response = DynamicTool.execute("linear_request_human_action", coded, opts)
      assert response["success"] == false
      assert %{"error" => %{"code" => "invalid_human_action", "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "`decision.question` has backticks \"`parent_tickets.liquid`\", the file name \"parent_tickets.liquid\""
      assert message =~ "Rewrite it in plain words"
      refute_received {:comment, _body}

      rewritten = %{
        "title" => "Leave the old text to TP-891",
        "why" => "Code Review sent PR #448 back a second time. Its only finding is the old step's text.",
        "if_unanswered" => "TP-892 stays in Rework, and each hand-back to Code Review is sent back for the same reason.",
        "decision" => %{
          "question" => "Should TP-892 (Retire two old review steps) leave the old text to TP-891 (Remove the retired review states), which deletes it anyway?",
          "options" => [
            %{
              "label" => "Leave it to TP-891",
              "effect" => "You add one line to TP-892's description. TP-892 goes back to Code Review with no code change.",
              "recommended" => true,
              "tradeoffs" => [%{"kind" => "good", "text" => "TP-892 can merge today."}]
            },
            %{
              "label" => "Remove it now",
              "effect" => "The next run deletes the old text and goes back to Code Review.",
              "tradeoffs" => [%{"kind" => "risk", "text" => "TP-891's PR #454 changes the same text."}]
            }
          ],
          "recommendation_reason" => "It is one line of text."
        }
      }

      response = DynamicTool.execute("linear_request_human_action", rewritten, opts)
      assert response["success"] == true
      assert_received {:comment, body}
      assert body =~ "## Decision needed: Leave the old text to TP-891"
      assert body =~ "**If unanswered:** TP-892 stays in Rework"
      assert body =~ "   - Good: TP-892 can merge today."
      assert body =~ "   - Risk: TP-891's PR #454 changes the same text."
      assert body =~ "**Why recommended:** It is one line of text."
      refute body =~ "**Time:**"
    end

    test "tells the agent to check a CI job's UTC age before asking about it" do
      assert %{"description" => description} = Enum.find(DynamicTool.tool_specs(), &(&1["name"] == "linear_request_human_action"))
      assert description =~ "compute the job's age from the API's UTC timestamps against the current UTC time"
      assert description =~ "under 30 minutes old, wait for the CI poller's re-run"
    end
  end

  describe "linear_withdraw_human_action" do
    test "is advertised with its fields and hidden from the read-only scope" do
      assert %{"inputSchema" => %{"properties" => properties, "required" => ["reason"]}} =
               Enum.find(DynamicTool.tool_specs(), &(&1["name"] == "linear_withdraw_human_action"))

      assert properties |> Map.keys() |> Enum.sort() == ["reason", "title"]
      refute "linear_withdraw_human_action" in Enum.map(DynamicTool.tool_specs(:read_only), & &1["name"])

      response =
        DynamicTool.execute("linear_withdraw_human_action", %{"reason" => "Not needed.", "issue_id" => "issue-other"},
          issue: %Issue{id: "issue-current"},
          linear_client: fn _query, _variables, _opts -> flunk("smuggled issue must not reach Linear") end
        )

      assert %{"error" => %{"code" => "scope_argument_rejected"}} = Jason.decode!(response["output"])
    end

    test "withdraws the request and returns explicit error payloads" do
      on_exit(fn -> SymphonyElixir.RunStore.delete_ticket_state("issue-current") end)
      request = %{"id" => "comment-1", "body" => "## Action needed: Re-run CI", "createdAt" => "2026-10-04T18:57:00.000Z"}

      client = fn query, _variables, _opts ->
        cond do
          query =~ "SymphonyAgentHumanActionScope" ->
            {:ok,
             %{
               "data" => %{
                 "issue" => %{
                   "id" => "issue-current",
                   "state" => %{"name" => "In Progress"},
                   "comments" => %{"nodes" => [request]}
                 }
               }
             }}

          query =~ "SymphonyAgentAddReply" ->
            {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "reply-1"}}}}}
        end
      end

      :ok = put_ticket_record("issue-current")

      opts = [
        issue: %Issue{id: "issue-current", identifier: "MOT-24"},
        linear_client: client,
        tracker: FakeTracker,
        refresh_human_actions: fn -> :ok end
      ]

      response = DynamicTool.execute("linear_withdraw_human_action", %{"reason" => "The run had just started."}, opts)
      assert response["success"] == true
      assert %{"withdrawn" => true, "replyCommentIds" => ["reply-1"], "remaining" => 0, "state" => "In Progress"} = Jason.decode!(response["output"])

      response = DynamicTool.execute("linear_withdraw_human_action", %{"reason" => " "}, opts)

      assert %{"error" => %{"code" => "invalid_human_action_withdrawal", "message" => "linear_withdraw_human_action: `reason`" <> _rest}} =
               Jason.decode!(response["output"])
    end
  end

  test "legacy dotted tool aliases are accepted but still reject smuggled issue ids" do
    response =
      DynamicTool.execute(
        "linear.update_state",
        %{"issue_id" => "issue-other", "state_name_or_id" => "Done"},
        issue: %Issue{id: "issue-current"}
      )

    assert response["success"] == false

    assert %{"error" => %{"code" => "scope_argument_rejected"}} =
             Jason.decode!(response["output"])
  end

  test "a sub-ticket run cannot attach a PR to its parent or move the parent" do
    test_pid = self()

    client = fn query, variables, _opts ->
      send(test_pid, {:linear_client_called, query, variables})
      {:ok, %{"data" => %{"attachmentLinkURL" => %{"success" => true, "attachment" => %{"id" => "a1"}}}}}
    end

    opts = [issue: %Issue{id: "issue-sub", identifier: "TP-586"}, linear_client: client]
    pr_url = "https://github.com/acme/hub/pull/83"

    for {tool, args} <- [
          {"linear_attach_url", %{"url" => pr_url, "issueId" => "issue-parent"}},
          {"linear_attach_url", %{"url" => pr_url, "issue_id" => "issue-parent"}},
          {"linear_update_state", %{"state_name_or_id" => "In Progress", "id" => "issue-parent"}}
        ] do
      response = DynamicTool.execute(tool, args, opts)

      assert response["success"] == false
      assert %{"error" => %{"code" => "scope_argument_rejected"}} = Jason.decode!(response["output"])
    end

    refute_received {:linear_client_called, _query, _variables}

    # Without an issue argument the attachment goes on the run's own issue.
    assert DynamicTool.execute("linear_attach_url", %{"url" => pr_url}, opts)["success"] == true
    assert_received {:linear_client_called, _query, %{issueId: "issue-sub", url: ^pr_url}}
  end

  test "github PR tools refuse a title or body that links another issue" do
    workspace = tmp_workspace!("github-pr-links-other-issue")

    try do
      gh_runner = fn _args, _opts -> flunk("gh should not run for a PR linking another issue") end
      git_runner = fn _args, _opts -> flunk("git should not run for a PR linking another issue") end
      issue = %Issue{id: "issue-sub", identifier: "TP-586"}
      opts = github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner, issue: issue)

      response =
        DynamicTool.execute(
          "github_create_pull_request",
          %{"title" => "feat: drain the server", "body" => "Closes TP-586. Part of TP-381's update design."},
          opts
        )

      assert response["success"] == false

      assert %{"error" => %{"code" => "pr_links_other_issues", "issues" => ["TP-381"], "message" => message}} =
               Jason.decode!(response["output"])

      assert message =~ "Part of"
      assert message =~ "`See TP-381`"

      response = DynamicTool.execute("github_update_pull_request_body", %{"body" => "Fixes TP-1, TP-2 and TP-586"}, opts)

      assert %{"error" => %{"code" => "pr_links_other_issues", "issues" => ["TP-1", "TP-2"]}} =
               Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "add_comment records ownership and update_comment allows owned comments" do
    {:ok, registry} = CommentRegistry.start_link()
    test_pid = self()

    add_response =
      DynamicTool.execute(
        "linear_add_comment",
        %{"body" => "first"},
        issue: %Issue{id: "issue-current"},
        comment_registry: registry,
        linear_client: fn query, variables, opts ->
          send(test_pid, {:linear_client_called, query, variables, opts})

          {:ok,
           %{
             "data" => %{
               "commentCreate" => %{
                 "success" => true,
                 "comment" => %{"id" => "comment-owned", "body" => variables.body, "url" => "https://linear/comment"}
               }
             }
           }}
        end
      )

    assert add_response["success"] == true
    add_comment = get_in(Jason.decode!(add_response["output"]), ["data", "commentCreate", "comment"])
    refute Map.has_key?(add_comment, "body")
    assert add_comment["bodyLength"] == String.length("first")
    assert CommentRegistry.owned?(registry, "comment-owned")

    update_response =
      DynamicTool.execute(
        "linear_update_comment",
        %{"comment_id" => "comment-owned", "body" => "edited"},
        issue: %Issue{id: "issue-current"},
        comment_registry: registry,
        linear_client: fn query, variables, opts ->
          send(test_pid, {:linear_client_called, query, variables, opts})

          {:ok,
           %{
             "data" => %{
               "commentUpdate" => %{
                 "success" => true,
                 "comment" => %{"id" => variables.id, "body" => variables.body}
               }
             }
           }}
        end
      )

    assert update_response["success"] == true
    update_comment = get_in(Jason.decode!(update_response["output"]), ["data", "commentUpdate", "comment"])
    refute Map.has_key?(update_comment, "body")
    assert update_comment["bodyLength"] == String.length("edited")
    assert_received {:linear_client_called, query, %{id: "comment-owned", body: "edited"}, []}
    assert query =~ "SymphonyAgentUpdateComment"
  end

  test "add_comment logs a warning when Linear response omits the expected comment shape" do
    {:ok, registry} = CommentRegistry.start_link()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        response =
          DynamicTool.execute(
            "linear_add_comment",
            %{"body" => "shape-drift"},
            issue: %Issue{id: "issue-current", identifier: "MT-DRIFT"},
            comment_registry: registry,
            linear_client: fn _query, _variables, _opts ->
              # success=true with no `comment` key — a plausible API drift shape that previously
              # passed through compact_comment_mutation_response/2 silently and would leak the
              # full body back into the Codex stream if the body key ever moved.
              {:ok, %{"data" => %{"commentCreate" => %{"success" => true}}}}
            end
          )

        assert response["success"] == true
        decoded = Jason.decode!(response["output"])
        refute get_in(decoded, ["data", "commentCreate", "comment"])
      end)

    assert log =~ "comment-body compaction skipped"
    assert log =~ "commentCreate"
    assert log =~ ~s(issue_identifier="MT-DRIFT")
  end

  test "add_comment tolerates Linear response with data=nil without raising" do
    {:ok, registry} = CommentRegistry.start_link()

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        response =
          DynamicTool.execute(
            "linear_add_comment",
            %{"body" => "nil-data"},
            issue: %Issue{id: "issue-current", identifier: "MT-NIL"},
            comment_registry: registry,
            linear_client: fn _query, _variables, _opts ->
              # Linear can return data=nil when check_mutation_success treats a missing
              # `success` field as success — the warning branch must not crash on it.
              {:ok, %{"data" => nil}}
            end
          )

        assert response["success"] == true
      end)

    assert log =~ "comment-body compaction skipped"
    assert log =~ "data_keys=[]"
    assert log =~ ~s(issue_identifier="MT-NIL")
  end

  test "update_comment rejects comments not created in this run" do
    {:ok, registry} = CommentRegistry.start_link()

    response =
      DynamicTool.execute(
        "linear_update_comment",
        %{"comment_id" => "comment-other", "body" => "edited"},
        issue: %Issue{id: "issue-current"},
        comment_registry: registry,
        linear_client: fn _query, _variables, _opts ->
          flunk("linear client should not be called for unowned comments")
        end
      )

    assert response["success"] == false

    assert %{"error" => %{"code" => ":comment_not_owned_by_run"}} =
             Jason.decode!(response["output"])
  end

  test "update_comment refuses a body copied from a truncated read" do
    {:ok, registry} = CommentRegistry.start_link()
    CommentRegistry.record(registry, "comment-owned")

    truncated_read =
      "## Symphony Workpad\n" <>
        String.duplicate("a", 100) <>
        "\n[... truncated by Symphony: linear_issue_comment_body exceeded 5000 characters ...]"

    response =
      DynamicTool.execute(
        "linear_update_comment",
        %{"comment_id" => "comment-owned", "body" => truncated_read},
        issue: %Issue{id: "issue-current"},
        comment_registry: registry,
        linear_client: fn _query, _variables, _opts ->
          flunk("linear client should not be called for a truncated comment body")
        end
      )

    assert response["success"] == false

    assert %{"error" => %{"code" => "truncated_comment_body", "message" => message}} =
             Jason.decode!(response["output"])

    assert message =~ "linear_get_comments"
  end

  test "add_comment refuses a body that reads as a person's ruling" do
    response =
      DynamicTool.execute(
        "linear_add_comment",
        %{"body" => "Decision: defer the legacy partials to TP-891"},
        issue: %Issue{id: "issue-current"},
        linear_client: fn _query, _variables, _opts -> flunk("linear client should not be called for a ruling") end
      )

    assert response["success"] == false
    assert %{"error" => %{"code" => "ruling_comment_body", "message" => message}} = Jason.decode!(response["output"])
    assert message =~ "linear_request_human_action"
  end

  test "add_comment refuses a body that would grant an unlock of a protected path" do
    response =
      DynamicTool.execute(
        "linear_add_comment",
        %{"body" => "Unlock WORKFLOW.md for TP-760", "parent_id" => "request-1"},
        issue: %Issue{id: "issue-current"},
        linear_client: fn _query, _variables, _opts -> flunk("linear client should not be called for an unlock grant") end
      )

    assert response["success"] == false
    assert %{"error" => %{"code" => "path_unlock_grant_text", "message" => message}} = Jason.decode!(response["output"])
    assert message =~ "Only a person grants that"
  end

  test "add_comment refuses a reply under a request whose options unlock a protected path" do
    options = [%{label: "Allow it", effect: "x", unlocks: ["WORKFLOW.md"]}, %{label: "Keep it", effect: "y"}]
    request = Request.render_hold(%{title: "Change it", question: "q", why: "w", options: options}, "In Progress")

    client = fn query, _variables, _opts ->
      if query =~ "SymphonyAgentCommentBody",
        do: {:ok, %{"data" => %{"comment" => %{"body" => request}}}},
        else: flunk("an agent's answer to an unlocking request should not be posted")
    end

    response = DynamicTool.execute("linear_add_comment", %{"body" => "1", "parent_id" => "request-1"}, issue: %Issue{id: "issue-current"}, linear_client: client)

    assert response["success"] == false
    assert %{"error" => %{"code" => "path_unlock_answer", "message" => message}} = Jason.decode!(response["output"])
    assert message =~ "Only a person answers it"
  end

  test "attach_file rejects paths outside the workspace before upload" do
    test_root = Path.join(System.tmp_dir!(), "linear-attach-file-#{System.unique_integer([:positive])}")
    workspace = Path.join(test_root, "workspace")
    outside = Path.join(test_root, "outside.txt")

    try do
      File.mkdir_p!(workspace)
      File.write!(outside, "outside")

      response =
        DynamicTool.execute(
          "linear_attach_file",
          %{"local_path" => outside, "title" => "outside"},
          issue: %Issue{id: "issue-current"},
          workspace: workspace,
          linear_client: fn _query, _variables, _opts ->
            flunk("linear client should not be called for outside paths")
          end
        )

      assert response["success"] == false

      assert %{"error" => %{"code" => ":path_outside_workspace"}} =
               Jason.decode!(response["output"])
    after
      File.rm_rf(test_root)
    end
  end

  test "attach_file uploads privately by default" do
    workspace = tmp_workspace!("linear-attach-file-private")
    path = Path.join(workspace, "screenshot.png")
    File.write!(path, "png")
    test_pid = self()

    try do
      response =
        DynamicTool.execute(
          "linear_attach_file",
          %{"local_path" => path, "title" => "Screenshot"},
          successful_attach_file_opts(workspace, test_pid)
        )

      assert response["success"] == true
      assert_received {:file_upload_requested, %{filename: "screenshot.png", size: 3, contentType: "image/png", makePublic: false}}

      assert_received {:file_uploaded, "https://linear-upload.example", [headers: [{"x-upload", "1"}, {"content-type", "image/png"}], body: "png"]}

      assert_received {:attachment_created, %{issueId: "issue-current", url: "https://linear-asset.example/screenshot.png", title: "Screenshot"}}
    after
      File.rm_rf(workspace)
    end
  end

  test "attach_file in a QA session reports the upload to the QA process and uploads as before" do
    workspace = tmp_workspace!("linear-attach-file-qa-sink")
    path = Path.join(workspace, "screenshot.png")
    File.write!(path, "png")
    test_pid = self()

    try do
      {:ok, canonical} = SymphonyElixir.PathSafety.canonicalize(path)
      opts = successful_attach_file_opts(workspace, test_pid) ++ [tool_scope: :qa, qa_verdict_sink: test_pid]

      response = DynamicTool.execute("linear_attach_file", %{"local_path" => path, "title" => "Screenshot"}, opts)

      assert response["success"] == true
      assert_received {:attachment_created, %{issueId: "issue-current", url: "https://linear-asset.example/screenshot.png"}}
      assert_received {:qa_upload, ^canonical, ["https://linear-asset.example/screenshot.png"]}
    after
      File.rm_rf(workspace)
    end
  end

  test "attach_file supports explicit public upload opt-in" do
    workspace = tmp_workspace!("linear-attach-file-public")
    path = Path.join(workspace, "screenshot.png")
    File.write!(path, "png")
    test_pid = self()

    try do
      response =
        DynamicTool.execute(
          "linear_attach_file",
          %{"local_path" => path, "title" => "Screenshot", "make_public" => true},
          successful_attach_file_opts(workspace, test_pid)
        )

      assert response["success"] == true
      assert_received {:file_upload_requested, %{filename: "screenshot.png", size: 3, makePublic: true}}
    after
      File.rm_rf(workspace)
    end
  end

  test "attach_file rejects public uploads for extensions outside the allowlist" do
    workspace = tmp_workspace!("linear-attach-file-public-extension")

    disallowed_files = [
      {"notes.txt", ".txt"},
      {"data.json", ".json"},
      {"output", ""},
      {"screenshot.png.txt", ".txt"}
    ]

    try do
      Enum.each(disallowed_files, fn {filename, expected_extension} ->
        path = Path.join(workspace, filename)
        File.write!(path, "ordinary proof")

        response =
          DynamicTool.execute(
            "linear_attach_file",
            %{"local_path" => path, "make_public" => true},
            issue: %Issue{id: "issue-current"},
            workspace: workspace,
            linear_client: fn _query, _variables, _opts ->
              flunk("linear client should not be called for denied public extension")
            end,
            upload_client: fn _url, _opts ->
              flunk("disallowed public extensions should not be uploaded")
            end
          )

        assert response["success"] == false

        assert %{
                 "error" => %{
                   "code" => "public_extension_not_allowed",
                   "extension" => ^expected_extension
                 }
               } = Jason.decode!(response["output"])
      end)
    after
      File.rm_rf(workspace)
    end
  end

  test "attach_file applies configured public upload extension overrides" do
    workspace = tmp_workspace!("linear-attach-file-public-extension-override")
    path = Path.join(workspace, "diagnostic.log")
    File.write!(path, "ordinary proof")
    test_pid = self()

    settings = %Schema{
      workspace: %Schema.Workspace{
        attachments: %Schema.Workspace.Attachments{public_upload_extensions: [".png", ".log"]}
      }
    }

    try do
      response =
        DynamicTool.execute(
          "linear_attach_file",
          %{"local_path" => path, "make_public" => true},
          successful_attach_file_opts(workspace, test_pid)
          |> Keyword.put(:settings, settings)
        )

      assert response["success"] == true
      assert_received {:file_upload_requested, %{filename: "diagnostic.log", makePublic: true}}
    after
      File.rm_rf(workspace)
    end
  end

  test "attach_file private uploads are not constrained by the public size cap" do
    workspace = tmp_workspace!("linear-attach-file-private-size")
    path = Path.join(workspace, "artifact.txt")
    File.write!(path, "123456")
    test_pid = self()

    try do
      response =
        DynamicTool.execute(
          "linear_attach_file",
          %{"local_path" => path},
          successful_attach_file_opts(workspace, test_pid)
          |> Keyword.put(:max_public_upload_bytes, 5)
        )

      assert response["success"] == true
      assert_received {:file_upload_requested, %{filename: "artifact.txt", size: 6, makePublic: false}}
    after
      File.rm_rf(workspace)
    end
  end

  test "attach_file rejects public uploads for sensitive basenames before requesting an upload" do
    workspace = tmp_workspace!("linear-attach-file-sensitive")
    path = Path.join(workspace, ".env")
    File.write!(path, "TOKEN=secret")

    try do
      response =
        DynamicTool.execute(
          "linear_attach_file",
          %{"local_path" => path, "make_public" => true},
          issue: %Issue{id: "issue-current"},
          workspace: workspace,
          linear_client: fn _query, _variables, _opts ->
            flunk("linear client should not be called for denied public sensitive upload")
          end
        )

      assert response["success"] == false

      assert %{
               "error" => %{
                 "code" => "public_upload_denied_sensitive_filename",
                 "filename" => ".env"
               }
             } = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "attach_file rejects private uploads for sensitive basenames before requesting an upload" do
    workspace = tmp_workspace!("linear-attach-file-private-sensitive")

    sensitive_files = [
      {".env.local", "private_upload_denied_sensitive_filename"},
      {"deploy.pem", "private_upload_denied_sensitive_filename"},
      {"deploy.key", "private_upload_denied_sensitive_filename"}
    ]

    try do
      Enum.each(sensitive_files, fn {filename, expected_code} ->
        path = Path.join(workspace, filename)
        File.write!(path, "ordinary test fixture")

        response =
          DynamicTool.execute(
            "linear_attach_file",
            %{"local_path" => path},
            issue: %Issue{id: "issue-current"},
            workspace: workspace,
            linear_client: fn _query, _variables, _opts ->
              flunk("linear client should not be called for denied private sensitive upload")
            end,
            upload_client: fn _url, _opts ->
              flunk("sensitive private files should not be uploaded")
            end
          )

        assert response["success"] == false

        assert %{
                 "error" => %{
                   "code" => ^expected_code,
                   "filename" => ^filename
                 }
               } = Jason.decode!(response["output"])
      end)
    after
      File.rm_rf(workspace)
    end
  end

  test "attach_file enforces the public upload size cap before requesting an upload" do
    workspace = tmp_workspace!("linear-attach-file-size")
    path = Path.join(workspace, "large.png")
    File.write!(path, "123456")

    try do
      response =
        DynamicTool.execute(
          "linear_attach_file",
          %{"local_path" => path, "make_public" => true},
          issue: %Issue{id: "issue-current"},
          workspace: workspace,
          max_public_upload_bytes: 5,
          linear_client: fn _query, _variables, _opts ->
            flunk("linear client should not be called for oversized public upload")
          end
        )

      assert response["success"] == false

      assert %{
               "error" => %{
                 "code" => "file_upload_too_large",
                 "actual_bytes" => 6,
                 "max_bytes" => 5,
                 "make_public" => true
               }
             } = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github.create_pull_request uses current branch and configured origin repo" do
    workspace = tmp_workspace!("github-create-pr")
    {:ok, registry} = CommentRegistry.start_link()

    try do
      git_runner = fn
        ["branch", "--show-current"], opts ->
          assert opts[:cd] == workspace
          {"auto/ACME-3051\n", 0}
      end

      gh_runner = fn
        [
          "pr",
          "create",
          "--repo",
          "acme/symphony",
          "--head",
          "auto/ACME-3051",
          "--title",
          "Add tools",
          "--body",
          "Body",
          "--draft"
        ],
        opts ->
          assert opts[:cd] == workspace
          {"https://github.com/acme/symphony/pull/3051\n", 0}
      end

      response =
        DynamicTool.execute(
          "github_create_pull_request",
          %{"title" => "Add tools", "body" => "Body"},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner, comment_registry: registry)
        )

      assert response["success"] == true
      assert CommentRegistry.pull_request_created?(registry)

      assert %{
               "url" => "https://github.com/acme/symphony/pull/3051",
               "repo" => "acme/symphony",
               "head" => "auto/ACME-3051"
             } = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github.create_pull_request rejects smuggled repo arguments" do
    response =
      DynamicTool.execute(
        "github_create_pull_request",
        %{"title" => "Add tools", "body" => "Body", "repo" => "attacker/repo"},
        workspace: System.tmp_dir!(),
        command_security: %{origin_repo: "acme/symphony"}
      )

    assert response["success"] == false

    assert %{"error" => %{"code" => "scope_argument_rejected", "message" => message}} =
             Jason.decode!(response["output"])

    assert message =~ "configured origin"
  end

  test "github tools reject smuggled branch and remote arguments" do
    for {tool, args} <- [
          {"github_create_pull_request", %{"title" => "Add tools", "body" => "Body", "head" => "owned"}},
          {"github_get_pull_request", %{"branch" => "owned"}},
          {"github_fetch_origin", %{"refspec" => "main:refs/heads/owned"}},
          {"github_sync_base", %{"base" => "owned"}},
          {"github_add_pr_comment", %{"body" => "Looks good", "remote" => "evil"}},
          {"github_reply_to_review_comment", %{"comment_id" => 123, "body" => "Acked.", "repo" => "attacker/repo"}},
          {"github_get_pr_checks", %{"base" => "owned"}},
          {"github_list_pr_comments", %{"repo" => "attacker/repo"}},
          {"github_list_pr_review_comments", %{"repository" => "attacker/repo"}},
          {"github_list_pr_reviews", %{"current_branch" => "owned"}},
          {"github_get_failed_run_log", %{"ref" => "owned"}}
        ] do
      response =
        DynamicTool.execute(
          tool,
          args,
          workspace: System.tmp_dir!(),
          command_security: %{origin_repo: "acme/symphony"}
        )

      assert response["success"] == false
      assert %{"error" => %{"code" => "scope_argument_rejected"}} = Jason.decode!(response["output"])
    end
  end

  test "github.push_branch rejects smuggled refspec arguments" do
    response =
      DynamicTool.execute(
        "github_push_branch",
        %{"refspec" => "main:refs/heads/owned"},
        workspace: System.tmp_dir!(),
        command_security: %{origin_repo: "acme/symphony"}
      )

    assert response["success"] == false
    assert %{"error" => %{"code" => "scope_argument_rejected"}} = Jason.decode!(response["output"])
  end

  test "github.push_branch pushes origin current branch only" do
    workspace = tmp_workspace!("github-push-branch")

    try do
      git_runner = fn
        ["branch", "--show-current"], opts ->
          assert opts[:cd] == workspace
          {"auto/ACME-3051\n", 0}

        ["remote", "get-url", "origin"], opts ->
          assert opts[:cd] == workspace
          {"git@github.com:acme/symphony.git\n", 0}

        ["remote", "get-url", "--push", "--all", "origin"], opts ->
          assert opts[:cd] == workspace
          {"git@github.com:acme/symphony.git\n", 0}

        ["ls-remote" | _rest], _opts ->
          {"", 0}

        ["push", "origin", "auto/ACME-3051"], opts ->
          assert opts[:cd] == workspace
          {"pushed\n", 0}
      end

      response =
        DynamicTool.execute(
          "github_push_branch",
          %{},
          github_tool_opts(workspace, git_runner: git_runner)
        )

      assert response["success"] == true
      assert %{"remote" => "origin", "branch" => "auto/ACME-3051"} = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "a pull request or a push Symphony cannot record is the tool's error to the agent, never a success (TP-1708)" do
    workspace = tmp_workspace!("github-not-recorded")
    pr_url = "https://github.com/acme/symphony/pull/1708"

    try do
      git_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
        ["remote" | _rest], _opts -> {"git@github.com:acme/symphony.git\n", 0}
        ["ls-remote" | _rest], _opts -> {"", 0}
        ["push" | _rest], _opts -> {"pushed\n", 0}
        _args, _opts -> {"", 0}
      end

      gh_runner = fn _args, _opts -> {pr_url <> "\n", 0} end
      # A session whose ticket has no record, so no repository to record under.
      runners = [git_runner: git_runner, gh_runner: gh_runner]
      opts = github_tool_opts(workspace, [issue_id: "issue-unrecorded", settings: %Schema{}] ++ runners)

      {{created, pushed}, log} =
        ExUnit.CaptureLog.with_log(fn ->
          created = DynamicTool.execute("github_create_pull_request", %{"title" => "Add tools", "body" => "Body"}, opts)
          pushed = DynamicTool.execute("github_push_branch", %{}, opts)
          {created, pushed}
        end)

      assert log =~ "could not resolve the repository of its ticket issue_id=\"issue-unrecorded\""
      assert log =~ "Failed to store the handoff"

      assert created["success"] == false

      assert %{"error" => %{"code" => "pull_request_not_recorded", "url" => ^pr_url, "reason" => reason, "message" => message}} =
               Jason.decode!(created["output"])

      assert reason == inspect({:ticket_has_no_repo, "issue-unrecorded"})
      assert message =~ "is open on GitHub, but Symphony could not record it on the ticket"
      assert message =~ "Do not report a handoff"

      assert pushed["success"] == false

      assert %{"error" => %{"code" => "handoff_not_recorded", "reason" => ^reason, "details" => %{"branch" => "auto/ACME-3051"}}} =
               Jason.decode!(pushed["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github.push_branch refusals name the push check command and the recorded failures" do
    workspace = tmp_workspace!("github-push-branch-push-check")
    head = String.duplicate("a", 40)
    recorded = String.duplicate("b", 40)

    try do
      git_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
        ["remote" | _rest], _opts -> {"git@github.com:acme/symphony.git\n", 0}
        ["ls-remote" | _rest], _opts -> {"", 0}
        ["rev-parse", "--verify", "--quiet", _ref], _opts -> {head <> "\n", 0}
        ["diff", "--name-only" | _rest], _opts -> {"lib/app.ex\n", 0}
        ["push" | _rest], _opts -> flunk("the push should be refused")
      end

      settings = %Schema{push_check: %Schema.PushCheck{command: ".githooks/pre-push --head", result_file: "push-check"}}
      opts = github_tool_opts(workspace, git_runner: git_runner, settings: settings)
      push = fn -> "github_push_branch" |> DynamicTool.execute(%{}, opts) |> Map.fetch!("output") |> Jason.decode!() end

      assert %{"error" => %{"code" => "push_check_required", "message" => message, "command" => ".githooks/pre-push --head", "head" => ^head}} =
               push.()

      assert message =~ "There is no `push-check`."
      assert message =~ "run `.githooks/pre-push --head` in your shell"
      assert message =~ "check has not passed for aaaaaaaaaaaa."

      File.write!(Path.join(workspace, "push-check"), "#{recorded} pass\n")
      assert %{"error" => %{"code" => "push_check_required", "message" => message}} = push.()
      assert message =~ "`push-check` holds the result for bbbbbbbbbbbb, not for this commit."

      File.write!(Path.join(workspace, "push-check"), "nonsense\n")
      assert %{"error" => %{"code" => "push_check_required", "message" => message}} = push.()
      assert message =~ "`push-check` is not a push check result."

      File.write!(
        Path.join(workspace, "push-check"),
        "#{head} fail\nmix compile --warnings-as-errors failed. Fix: resolve the warnings or errors above, commit, and push again.\n"
      )

      assert %{"error" => %{"code" => "push_check_failed", "message" => message, "result_file" => "push-check"}} = push.()
      assert message =~ "the repository's push check failed for aaaaaaaaaaaa:\nmix compile --warnings-as-errors failed."
      assert message =~ "Run `.githooks/pre-push --head` in your shell to see each check's output."
    after
      File.rm_rf(workspace)
    end
  end

  test "github_merge_pull_request merges through the scoped GitHub tool" do
    workspace = tmp_workspace!("github-merge-pull-request")

    try do
      response =
        DynamicTool.execute(
          "github_merge_pull_request",
          %{},
          merge_tool_opts(workspace, "Merging", [%{"name" => "mix test", "status" => "COMPLETED", "conclusion" => "SUCCESS"}])
        )

      assert response["success"] == true
      assert %{"merged" => true, "head_sha" => "abc123"} = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github_merge_pull_request refuses while a check of the ticket's plan is open (TP-1592)" do
    workspace = tmp_workspace!("github-merge-pull-request-plan-checks")

    plan = %{
      reason: "Grooming",
      by: "grooming",
      shape: "single",
      layers: ["tooling"],
      summary: "CI runs faster.",
      text: "Run the steps in parallel.",
      checks: [%{id: "c1", kind: "outcome", statement: "The tests run faster than on main.", proof: "ci"}],
      size: %{tokens: 1_000, runs: 1}
    }

    try do
      {:ok, _plan} = SymphonyElixir.TicketPlan.write("default", "issue-3051", plan)
      passing = [%{"name" => "mix test", "status" => "COMPLETED", "conclusion" => "SUCCESS"}]

      response = DynamicTool.execute("github_merge_pull_request", %{}, merge_tool_opts(workspace, "Merging", passing))
      assert %{"error" => %{"code" => "plan_checks_open", "message" => message}} = Jason.decode!(response["output"])
      assert message =~ "Checks of the ticket's plan are still open (c1), so the pull request does not merge yet."
      assert message =~ "Symphony merges it once they are proved."

      {:ok, _proof} = SymphonyElixir.TicketChecks.prove("default", "issue-3051", %{check_id: "c1", by: "ci", details: "Faster."})
      merged = DynamicTool.execute("github_merge_pull_request", %{}, merge_tool_opts(workspace, "Merging", passing))
      assert %{"merged" => true} = Jason.decode!(merged["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github_merge_pull_request explains each refusal to the agent" do
    workspace = tmp_workspace!("github-merge-pull-request-refusals")

    try do
      failing_check = %{"name" => "mix test", "status" => "COMPLETED", "conclusion" => "FAILURE"}

      unapproved = DynamicTool.execute("github_merge_pull_request", %{}, merge_tool_opts(workspace, "In Review", []))
      assert %{"error" => %{"code" => "issue_not_in_merging_state", "message" => message}} = Jason.decode!(unapproved["output"])
      assert message =~ ~s("In Review")
      assert message =~ "A person approves the merge in the Director: Decide on the merge Question (manual review), or Move to… Merging."

      failing = DynamicTool.execute("github_merge_pull_request", %{}, merge_tool_opts(workspace, "Merging", [failing_check]))
      assert %{"error" => %{"code" => "checks_not_passing", "reason" => reason}} = Jason.decode!(failing["output"])
      assert reason =~ "mix test"

      closed = DynamicTool.execute("github_merge_pull_request", %{}, merge_tool_opts(workspace, "Merging", [], "CLOSED"))
      assert %{"error" => %{"code" => "pull_request_not_open", "message" => message}} = Jason.decode!(closed["output"])
      assert message =~ ~s("CLOSED")
    after
      File.rm_rf(workspace)
    end
  end

  test "github.fetch_origin fetches the scoped origin only" do
    workspace = tmp_workspace!("github-fetch-origin")

    try do
      git_runner = fn
        ["remote", "get-url", "origin"], opts ->
          assert opts[:cd] == workspace
          {"git@github.com:acme/symphony.git\n", 0}

        ["fetch", "origin"], opts ->
          assert opts[:cd] == workspace
          {"fetched\n", 0}
      end

      response =
        DynamicTool.execute(
          "github_fetch_origin",
          %{},
          github_tool_opts(workspace, git_runner: git_runner)
        )

      assert response["success"] == true
      assert %{"remote" => "origin", "output" => "fetched"} = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "legacy dotted github aliases are accepted but not advertised" do
    workspace = tmp_workspace!("github-legacy-alias")

    try do
      git_runner = fn
        ["branch", "--show-current"], opts ->
          assert opts[:cd] == workspace
          {"auto/ACME-3051\n", 0}

        ["remote", "get-url", "origin"], opts ->
          assert opts[:cd] == workspace
          {"git@github.com:acme/symphony.git\n", 0}

        ["remote", "get-url", "--push", "--all", "origin"], opts ->
          assert opts[:cd] == workspace
          {"git@github.com:acme/symphony.git\n", 0}

        ["ls-remote" | _rest], _opts ->
          {"", 0}

        ["push", "origin", "auto/ACME-3051"], opts ->
          assert opts[:cd] == workspace
          {"pushed\n", 0}
      end

      response =
        DynamicTool.execute(
          "github.push_branch",
          %{},
          github_tool_opts(workspace, git_runner: git_runner)
        )

      assert response["success"] == true
      assert %{"remote" => "origin", "branch" => "auto/ACME-3051"} = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github.get_pull_request resolves the current branch PR server-side" do
    workspace = tmp_workspace!("github-get-pr")

    try do
      git_runner = fn
        ["branch", "--show-current"], opts ->
          assert opts[:cd] == workspace
          {"auto/ACME-3051\n", 0}
      end

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", fields], opts ->
          assert opts[:cd] == workspace
          assert fields == "number,state,title,body,url,headRefName,baseRefName"

          {Jason.encode!(%{
             "number" => 3051,
             "state" => "OPEN",
             "title" => "Add tools",
             "body" => "Body",
             "url" => "https://github.com/acme/symphony/pull/3051",
             "headRefName" => "auto/ACME-3051",
             "baseRefName" => "main"
           }), 0}
      end

      response =
        DynamicTool.execute(
          "github_get_pull_request",
          %{},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
        )

      assert response["success"] == true

      assert %{
               "url" => "https://github.com/acme/symphony/pull/3051",
               "headRefName" => "auto/ACME-3051",
               "baseRefName" => "main"
             } = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github.get_pull_request uses captured remote metadata without local workspace access" do
    remote_workspace = "/remote/workspaces/MT-3187"

    gh_runner = fn
      ["pr", "view", "auto/ACME-3187", "--repo", "acme/symphony", "--json", fields], opts ->
        refute Keyword.has_key?(opts, :cd)
        assert fields == "number,state,title,body,url,headRefName,baseRefName"

        {Jason.encode!(%{
           "number" => 3187,
           "state" => "OPEN",
           "title" => "Remote PR",
           "body" => "Body",
           "url" => "https://github.com/acme/symphony/pull/3187",
           "headRefName" => "auto/ACME-3187",
           "baseRefName" => "main"
         }), 0}
    end

    git_runner = fn _args, _opts -> flunk("remote dynamic GitHub tools should not run local git") end

    response =
      DynamicTool.execute(
        "github_get_pull_request",
        %{},
        workspace: remote_workspace,
        command_security: %{
          origin_repo: "acme/symphony",
          origin_url: "git@github.com:acme/symphony.git",
          current_branch: "auto/ACME-3187",
          workspace: remote_workspace,
          worker_host: "worker-01"
        },
        gh_runner: gh_runner,
        git_runner: git_runner
      )

    assert response["success"] == true
    assert %{"url" => "https://github.com/acme/symphony/pull/3187"} = Jason.decode!(response["output"])
  end

  test "github.push_branch returns a clear unsupported error for ssh workers" do
    remote_workspace = "/remote/workspaces/MT-3187"

    response =
      DynamicTool.execute(
        "github_push_branch",
        %{},
        workspace: remote_workspace,
        command_security: %{
          origin_repo: "acme/symphony",
          origin_url: "git@github.com:acme/symphony.git",
          current_branch: "auto/ACME-3187",
          workspace: remote_workspace,
          worker_host: "worker-01"
        }
      )

    assert response["success"] == false

    assert %{
             "error" => %{
               "code" => "unsupported_for_ssh_worker",
               "message" => message
             }
           } = Jason.decode!(response["output"])

    assert message =~ "github_push_branch is not supported for SSH worker sessions"
  end

  test "github_sync_base reports the merge result and names what it refuses" do
    workspace = tmp_workspace!("github-sync-base")

    try do
      runner = fn scenario ->
        fn
          ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
          ["remote", "get-url", "origin"], _opts -> {"git@github.com:acme/symphony.git\n", 0}
          ["fetch", "origin"], _opts -> {"", 0}
          ["ls-remote", "--symref", "origin", "HEAD"], _opts -> {"ref: refs/heads/main\tHEAD\n", 0}
          ["ls-remote" | _rest], _opts -> remote_heads(scenario)
          ["rev-parse", "--verify", "--quiet", "MERGE_HEAD"], _opts -> merge_head_status(scenario)
          ["rev-parse", "HEAD"], _opts -> {"abc123\n", 0}
          ["ls-tree" | _rest], _opts -> {"", 0}
          ["diff", "--name-only", "--no-renames" | _rest], _opts -> protected_diff(scenario)
          ["diff", "--name-only", "--diff-filter=U"], _opts -> {"", 0}
          ["-c" | _rest], _opts -> merge_status(scenario)
        end
      end

      sync = fn scenario ->
        response = DynamicTool.execute("github_sync_base", %{}, github_tool_opts(workspace, git_runner: runner.(scenario)))
        {response["success"], Jason.decode!(response["output"])}
      end

      assert {true, %{"status" => "synced", "base" => "origin/main", "head" => "abc123"}} = sync.(:clean)

      assert {false, %{"error" => %{"code" => "base_branch_not_found", "base" => "origin/main", "message" => message}}} =
               sync.(:no_base)

      assert message =~ "The origin remote has no branch for origin/main"

      assert {false, %{"error" => %{"code" => "merge_in_progress", "message" => message}}} = sync.(:merging)
      assert message =~ "git commit --no-edit"

      assert {false, %{"error" => %{"code" => "protected_paths_changed", "files" => [".agents/skills/push/SKILL.md"], "message" => message}}} =
               sync.(:protected)

      assert message =~ "changes write-protected files itself: .agents/skills/push/SKILL.md"
      assert message =~ "linear_create_subissue"

      assert {false, %{"error" => %{"code" => "git_merge_failed", "status" => 2, "output" => "local changes would be overwritten", "message" => message}}} =
               sync.(:refused)

      assert message =~ "left no merge in progress"
    after
      File.rm_rf(workspace)
    end
  end

  test "github.sync_base returns a clear unsupported error for ssh workers" do
    response =
      DynamicTool.execute(
        "github.sync_base",
        %{},
        workspace: "/remote/workspaces/MT-3187",
        command_security: %{origin_repo: "acme/symphony", origin_url: "git@github.com:acme/symphony.git", worker_host: "worker-01"}
      )

    assert response["success"] == false

    assert %{"error" => %{"code" => "unsupported_for_ssh_worker", "message" => message}} = Jason.decode!(response["output"])
    assert message =~ "github_sync_base is not supported for SSH worker sessions"
  end

  test "github.fetch_origin returns a clear unsupported error for ssh workers" do
    remote_workspace = "/remote/workspaces/MT-3187"

    response =
      DynamicTool.execute(
        "github_fetch_origin",
        %{},
        workspace: remote_workspace,
        command_security: %{
          origin_repo: "acme/symphony",
          origin_url: "git@github.com:acme/symphony.git",
          current_branch: "auto/ACME-3187",
          workspace: remote_workspace,
          worker_host: "worker-01"
        }
      )

    assert response["success"] == false

    assert %{
             "error" => %{
               "code" => "unsupported_for_ssh_worker",
               "message" => message
             }
           } = Jason.decode!(response["output"])

    assert message =~ "github_fetch_origin is not supported for SSH worker sessions"
  end

  test "github.update_pull_request_body resolves the current branch PR server-side" do
    workspace = tmp_workspace!("github-update-pr-body")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      git_runner = fn
        ["branch", "--show-current"], opts ->
          assert opts[:cd] == workspace
          {"auto/ACME-3051\n", 0}
      end

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", fields], opts ->
          assert opts[:cd] == workspace
          assert fields == "number,state,title,body,url,headRefName,baseRefName"

          {Jason.encode!(%{
             "number" => 3051,
             "state" => "OPEN",
             "title" => "Add tools",
             "body" => "Old body",
             "url" => pr_url,
             "headRefName" => "auto/ACME-3051",
             "baseRefName" => "main"
           }), 0}

        ["pr", "edit", ^pr_url, "--body", "New body"], opts ->
          assert opts[:cd] == workspace
          {"", 0}
      end

      response =
        DynamicTool.execute(
          "github_update_pull_request_body",
          %{"body" => "New body"},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
        )

      assert response["success"] == true
      assert %{"url" => ^pr_url} = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github.add_pr_comment resolves the current branch PR server-side" do
    workspace = tmp_workspace!("github-add-pr-comment")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      git_runner = fn
        ["branch", "--show-current"], opts ->
          assert opts[:cd] == workspace
          {"auto/ACME-3051\n", 0}
      end

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", fields], opts ->
          assert opts[:cd] == workspace
          assert fields == "number,state,title,body,url,headRefName,baseRefName"

          {Jason.encode!(%{
             "number" => 3051,
             "state" => "OPEN",
             "title" => "Add tools",
             "body" => "Body",
             "url" => pr_url,
             "headRefName" => "auto/ACME-3051",
             "baseRefName" => "main"
           }), 0}

        ["pr", "comment", ^pr_url, "--body", "Validation passed\n\n<!-- symphony:agent -->"], opts ->
          assert opts[:cd] == workspace
          {"", 0}
      end

      response =
        DynamicTool.execute(
          "github_add_pr_comment",
          %{"body" => "Validation passed"},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
        )

      assert response["success"] == true
      assert %{"url" => ^pr_url} = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github.reply_to_review_comment posts under the named inline thread" do
    workspace = tmp_workspace!("github-reply-review-comment")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      git_runner = fn
        ["branch", "--show-current"], opts ->
          assert opts[:cd] == workspace
          {"auto/ACME-3051\n", 0}
      end

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], opts ->
          assert opts[:cd] == workspace

          {Jason.encode!(%{
             "number" => 3051,
             "state" => "OPEN",
             "title" => "Add tools",
             "body" => "Body",
             "url" => pr_url,
             "headRefName" => "auto/ACME-3051",
             "baseRefName" => "main"
           }), 0}

        ["api", "repos/acme/symphony/pulls/3051/comments/123/replies", "-f", "body=Acked.\n\n<!-- symphony:agent -->"], opts ->
          assert opts[:cd] == workspace
          {Jason.encode!(%{"id" => 4242, "html_url" => "#{pr_url}#discussion_r4242"}), 0}
      end

      response =
        DynamicTool.execute(
          "github_reply_to_review_comment",
          %{"comment_id" => 123, "body" => "Acked."},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
        )

      assert response["success"] == true

      assert %{
               "pr_url" => ^pr_url,
               "comment_id" => "123",
               "reply_id" => 4242,
               "url" => reply_url
             } = Jason.decode!(response["output"])

      assert reply_url == "#{pr_url}#discussion_r4242"
    after
      File.rm_rf(workspace)
    end
  end

  test "github.reply_to_review_comment surfaces invalid_comment_id without contacting gh" do
    workspace = tmp_workspace!("github-reply-review-comment-invalid-id")

    try do
      gh_runner = fn _args, _opts -> flunk("gh should not run for invalid comment ids") end
      git_runner = fn _args, _opts -> flunk("git should not run for invalid comment ids") end

      for bad <- ["", "   ", "abc", 0] do
        response =
          DynamicTool.execute(
            "github_reply_to_review_comment",
            %{"comment_id" => bad, "body" => "Acked."},
            github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
          )

        assert response["success"] == false
        assert %{"error" => %{"code" => "invalid_comment_id"}} = Jason.decode!(response["output"])
      end
    after
      File.rm_rf(workspace)
    end
  end

  test "github.reply_to_review_comment surfaces invalid_body without contacting gh" do
    workspace = tmp_workspace!("github-reply-review-comment-invalid-body")

    try do
      gh_runner = fn _args, _opts -> flunk("gh should not run for invalid body") end
      git_runner = fn _args, _opts -> flunk("git should not run for invalid body") end

      response =
        DynamicTool.execute(
          "github_reply_to_review_comment",
          %{"comment_id" => 123, "body" => nil},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
        )

      assert response["success"] == false
      assert %{"error" => %{"code" => "invalid_body"}} = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "legacy github.reply_to_review_comment dotted alias dispatches the new tool" do
    workspace = tmp_workspace!("github-reply-review-comment-legacy-alias")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      git_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
      end

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {Jason.encode!(%{"number" => 3051, "url" => pr_url}), 0}

        ["api", "repos/acme/symphony/pulls/3051/comments/123/replies", "-f", "body=Hi\n\n<!-- symphony:agent -->"], _opts ->
          {Jason.encode!(%{"id" => 4242, "html_url" => "#{pr_url}#discussion_r4242"}), 0}
      end

      response =
        DynamicTool.execute(
          "github.reply_to_review_comment",
          %{"comment_id" => 123, "body" => "Hi"},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
        )

      assert response["success"] == true
      assert %{"reply_id" => 4242} = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github.get_pr_checks resolves the current branch PR server-side" do
    workspace = tmp_workspace!("github-get-pr-checks")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      git_runner = fn
        ["branch", "--show-current"], opts ->
          assert opts[:cd] == workspace
          {"auto/ACME-3051\n", 0}
      end

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", fields], opts ->
          assert opts[:cd] == workspace
          assert fields == "number,state,title,body,url,headRefName,baseRefName"

          {Jason.encode!(%{
             "number" => 3051,
             "state" => "OPEN",
             "title" => "Add tools",
             "body" => "Body",
             "url" => pr_url,
             "headRefName" => "auto/ACME-3051",
             "baseRefName" => "main"
           }), 0}

        ["pr", "view", ^pr_url, "--json", "id,number,state,title,url,headRefName,headRefOid,baseRefName,isCrossRepository,headRepository,mergeable,mergeStateStatus,autoMergeRequest,statusCheckRollup"],
        opts ->
          assert opts[:cd] == workspace

          {Jason.encode!(%{
             "number" => 3051,
             "state" => "OPEN",
             "title" => "Add tools",
             "url" => pr_url,
             "headRefOid" => "abc123",
             "statusCheckRollup" => [
               %{
                 "__typename" => "CheckRun",
                 "name" => "mix test",
                 "status" => "COMPLETED",
                 "conclusion" => "SUCCESS",
                 "detailsUrl" => "https://github.com/acme/symphony/actions/runs/1"
               }
             ]
           }), 0}

        ["api", "repos/acme/symphony/actions/runs?head_sha=abc123&per_page=100"], opts ->
          assert opts[:cd] == workspace
          {Jason.encode!(%{"workflow_runs" => [%{"id" => 1, "status" => "completed", "conclusion" => "success"}]}), 0}
      end

      response =
        DynamicTool.execute(
          "github_get_pr_checks",
          %{},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
        )

      assert response["success"] == true

      assert %{
               "pr_url" => ^pr_url,
               "commit_sha" => "abc123",
               "checks" => [%{"name" => "mix test", "conclusion" => "SUCCESS"}],
               "workflow_runs" => [%{"id" => "1", "status" => "COMPLETED"}]
             } = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github feedback read tools resolve the current branch PR server-side" do
    workspace = tmp_workspace!("github-feedback-read-tools")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      git_runner = fn
        ["branch", "--show-current"], opts ->
          assert opts[:cd] == workspace
          {"auto/ACME-3051\n", 0}
      end

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], opts ->
          assert opts[:cd] == workspace

          {Jason.encode!(%{
             "number" => 3051,
             "state" => "OPEN",
             "title" => "Add tools",
             "body" => "Body",
             "url" => pr_url,
             "headRefName" => "auto/ACME-3051",
             "baseRefName" => "main"
           }), 0}

        ["api", "--paginate", "--slurp", "repos/acme/symphony/issues/3051/comments"], opts ->
          assert opts[:cd] == workspace
          {Jason.encode!([[github_issue_comment(pr_url)]]), 0}

        ["api", "--paginate", "--slurp", "repos/acme/symphony/pulls/3051/comments"], opts ->
          assert opts[:cd] == workspace
          {Jason.encode!([[github_review_comment(pr_url)]]), 0}

        ["api", "--paginate", "--slurp", "repos/acme/symphony/pulls/3051/reviews"], opts ->
          assert opts[:cd] == workspace
          {Jason.encode!([[github_review_summary(pr_url)]]), 0}
      end

      comments =
        DynamicTool.execute(
          "github_list_pr_comments",
          %{},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
        )

      review_comments =
        DynamicTool.execute(
          "github_list_pr_review_comments",
          %{},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
        )

      reviews =
        DynamicTool.execute(
          "github_list_pr_reviews",
          %{},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
        )

      assert comments["success"] == true
      assert %{"comments" => [%{"body" => "Top-level note."}]} = Jason.decode!(comments["output"])

      assert review_comments["success"] == true

      assert %{"comments" => [%{"path" => "lib/example.ex", "position" => 8, "review_id" => "987"}]} =
               Jason.decode!(review_comments["output"])

      assert reviews["success"] == true
      assert %{"reviews" => [%{"state" => "APPROVED", "author" => "reviewer"}]} = Jason.decode!(reviews["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github.get_failed_run_log returns a configured length-clamped excerpt" do
    workspace = tmp_workspace!("github-failed-run-log")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      git_runner = fn
        ["branch", "--show-current"], opts ->
          assert opts[:cd] == workspace
          {"auto/ACME-3051\n", 0}
      end

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {Jason.encode!(%{
             "number" => 3051,
             "state" => "OPEN",
             "title" => "Add tools",
             "body" => "Body",
             "url" => pr_url,
             "headRefName" => "auto/ACME-3051",
             "baseRefName" => "main"
           }), 0}

        ["pr", "view", ^pr_url, "--json", "id,number,state,title,url,headRefName,headRefOid,baseRefName,isCrossRepository,headRepository,mergeable,mergeStateStatus,autoMergeRequest,statusCheckRollup"],
        _opts ->
          {Jason.encode!(%{
             "number" => 3051,
             "state" => "OPEN",
             "title" => "Add tools",
             "url" => pr_url,
             "headRefOid" => "abc123",
             "statusCheckRollup" => [
               %{
                 "name" => "mix test",
                 "status" => "COMPLETED",
                 "conclusion" => "FAILURE",
                 "detailsUrl" => "https://github.com/acme/symphony/actions/runs/987/jobs/654"
               }
             ]
           }), 0}

        ["run", "view", "987", "--log-failed"], _opts ->
          {"0123456789abcdef", 0}
      end

      settings = %Schema{github: %Schema.GitHub{failed_run_log_max_bytes: 10}}

      response =
        DynamicTool.execute(
          "github_get_failed_run_log",
          %{},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner, settings: settings)
        )

      assert response["success"] == true

      assert %{"run_id" => "987", "log" => "0123456789", "truncated" => true, "max_bytes" => 10} =
               Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  test "github_ci_log reads a failed job for every run kind and refuses another repository's run" do
    gh_runner = fn
      ["run", "view", "77", "-R", "acme/symphony", "--json", _fields], _opts ->
        {Jason.encode!(%{"url" => "https://github.com/someone/else/actions/runs/77", "jobs" => []}), 0}

      ["run", "view", "78", "-R", "acme/symphony", "--json", _fields], _opts ->
        {Jason.encode!(%{
           "url" => "https://github.com/acme/symphony/actions/runs/78",
           "workflowName" => "CI",
           "jobs" => [%{"databaseId" => 5, "name" => "test", "conclusion" => "failure", "url" => "https://github.com/acme/symphony/actions/runs/78/job/5"}]
         }), 0}

      ["run", "view", "79", "-R", "acme/symphony", "--json", _fields], _opts ->
        {Jason.encode!(%{"url" => "https://github.com/acme/symphony/actions/runs/79", "jobs" => []}), 0}

      ["api", "repos/acme/symphony/actions/jobs/" <> id], _opts ->
        repo = if id == "6", do: "someone/else", else: "acme/symphony"
        conclusion = if id == "7", do: "success"
        {Jason.encode!(%{"id" => id, "conclusion" => conclusion, "html_url" => "https://github.com/#{repo}/actions/runs/1/job/#{id}"}), 0}

      ["api", "repos/acme/symphony/check-runs/5/annotations"], _opts ->
        {"[]", 0}

      ["run", "view", "--job", "5", "--log-failed", "-R", "acme/symphony"], _opts ->
        {"test\tRun mix test\t2026-10-20T06:30:00.000Z printf: write error: Broken pipe", 0}
    end

    opts = github_tool_opts("/tmp", gh_runner: gh_runner)

    for scope <- [nil, :read_only, :qa] do
      assert "github_ci_log" in Enum.map(DynamicTool.tool_specs(scope), & &1["name"])
      response = DynamicTool.execute("github_ci_log", %{"run_id" => 78}, Keyword.put(opts, :tool_scope, scope))
      assert response["success"] == true
      assert %{"workflow" => "CI", "jobs" => [%{"log" => "printf: write error: Broken pipe"}]} = Jason.decode!(response["output"])
    end

    error = fn args ->
      response = DynamicTool.execute("github_ci_log", args, opts)
      assert response["success"] == false
      Jason.decode!(response["output"])["error"]
    end

    assert %{"code" => "run_not_in_repo", "message" => "Workflow run 77 is not in acme/symphony" <> _rest} = error.(%{"run_id" => "77"})
    assert %{"code" => "job_not_in_repo", "message" => "Job 6 is not in acme/symphony" <> _rest} = error.(%{"job_id" => 6})
    assert %{"code" => "job_not_failed", "message" => "Job 7 did not fail (SUCCESS)." <> _rest} = error.(%{"job_id" => 7})
    assert %{"code" => "job_not_failed", "message" => "Job 8 did not fail (no conclusion yet)." <> _rest} = error.(%{"job_id" => 8})
    assert %{"code" => "no_failed_jobs"} = error.(%{"run_id" => 79})
    assert %{"code" => "missing_ci_log_target"} = error.(%{})
    assert %{"code" => "ambiguous_ci_log_target"} = error.(%{"run_id" => 1, "job_id" => 2})
    assert %{"code" => "invalid_ci_log_target"} = error.(%{"run_id" => "../1"})
    assert %{"code" => "invalid_failed_only"} = error.(%{"run_id" => 78, "failed_only" => "no"})
    assert %{"code" => "scope_argument_rejected"} = error.(%{"run_id" => 78, "repo" => "someone/else"})
  end

  test "github.get_failed_run_log surfaces no failed run cleanly" do
    workspace = tmp_workspace!("github-no-failed-run-log")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      git_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
      end

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {Jason.encode!(%{"number" => 3051, "url" => pr_url}), 0}

        ["pr", "view", ^pr_url, "--json", "id,number,state,title,url,headRefName,headRefOid,baseRefName,isCrossRepository,headRepository,mergeable,mergeStateStatus,autoMergeRequest,statusCheckRollup"],
        _opts ->
          {Jason.encode!(%{
             "url" => pr_url,
             "statusCheckRollup" => [
               %{
                 "name" => "mix test",
                 "status" => "COMPLETED",
                 "conclusion" => "SUCCESS",
                 "detailsUrl" => "https://github.com/acme/symphony/actions/runs/987/jobs/654"
               }
             ]
           }), 0}
      end

      response =
        DynamicTool.execute(
          "github_get_failed_run_log",
          %{},
          github_tool_opts(workspace, gh_runner: gh_runner, git_runner: git_runner)
        )

      assert response["success"] == false
      assert %{"error" => %{"code" => "no_failed_github_actions_run"}} = Jason.decode!(response["output"])
    after
      File.rm_rf(workspace)
    end
  end

  defp tmp_workspace!(name) do
    workspace = Path.join(System.tmp_dir!(), "#{name}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)
    workspace
  end

  defp successful_attach_file_opts(workspace, test_pid) do
    [
      issue: %Issue{id: "issue-current"},
      workspace: workspace,
      linear_client: fn query, variables, _opts ->
        cond do
          query =~ "SymphonyAgentFileUpload" ->
            send(test_pid, {:file_upload_requested, variables})

            {:ok,
             %{
               "data" => %{
                 "fileUpload" => %{
                   "success" => true,
                   "uploadFile" => %{
                     "uploadUrl" => "https://linear-upload.example",
                     "assetUrl" => "https://linear-asset.example/#{variables.filename}",
                     "headers" => [%{"key" => "x-upload", "value" => "1"}]
                   }
                 }
               }
             }}

          query =~ "SymphonyAgentAttachFile" ->
            send(test_pid, {:attachment_created, variables})

            {:ok,
             %{
               "data" => %{
                 "attachmentCreate" => %{
                   "success" => true,
                   "attachment" => %{"id" => "attachment-id"}
                 }
               }
             }}
        end
      end,
      upload_client: fn upload_url, opts ->
        send(test_pid, {:file_uploaded, upload_url, opts})
        {:ok, %{status: 200, body: ""}}
      end
    ]
  end

  defp merge_tool_opts(workspace, issue_state_name, status_check_rollup, pr_state \\ "OPEN") do
    pr_url = "https://github.com/acme/symphony/pull/3051"

    git_runner = fn ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0} end

    gh_runner = fn
      ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
        {Jason.encode!(%{"state" => pr_state, "title" => "Add tools", "body" => "Body", "url" => pr_url}), 0}

      ["pr", "view", ^pr_url, "--json", _fields], _opts ->
        {Jason.encode!(%{"state" => pr_state, "url" => pr_url, "headRefOid" => "abc123", "statusCheckRollup" => status_check_rollup}), 0}

      ["pr", "merge", ^pr_url, "--squash", "--match-head-commit", "abc123" | _rest], _opts ->
        {"", 0}
    end

    linear_client = fn _query, _variables, _opts ->
      {:ok, %{"data" => %{"issue" => %{"id" => "issue-3051", "state" => %{"name" => issue_state_name}}}}}
    end

    workspace
    |> github_tool_opts(git_runner: git_runner, gh_runner: gh_runner, linear_client: linear_client)
    |> Keyword.put(:issue_id, "issue-3051")
  end

  defp remote_heads(:no_base), do: {"", 0}
  defp remote_heads(_scenario), do: {"def456\trefs/heads/main\n", 0}

  defp merge_head_status(:merging), do: {"fed789\n", 0}
  defp merge_head_status(_scenario), do: {"", 1}

  defp protected_diff(:protected), do: {".agents/skills/push/SKILL.md\n", 0}
  defp protected_diff(_scenario), do: {"", 0}

  defp merge_status(:refused), do: {"local changes would be overwritten", 2}
  defp merge_status(_scenario), do: {"Already up to date.\n", 0}

  # A session as the tool session builds it: the run's identity, its ticket's id, whose record
  # belongs to the test's repository.
  defp github_tool_opts(workspace, opts) do
    :ok = put_ticket_record("issue-github-tools")

    [issue_id: "issue-github-tools"]
    |> Keyword.merge(opts)
    |> Keyword.put(:workspace, workspace)
    |> Keyword.put(:command_security, %{
      origin_repo: "acme/symphony",
      origin_url: "git@github.com:acme/symphony.git",
      workspace: workspace
    })
  end

  defp github_issue_comment(pr_url) do
    %{
      "id" => 11,
      "user" => %{"login" => "maintainer"},
      "body" => "Top-level note.",
      "html_url" => "#{pr_url}#issuecomment-11"
    }
  end

  defp github_review_comment(pr_url) do
    %{
      "id" => 22,
      "user" => %{"login" => "reviewer"},
      "body" => "Inline note.",
      "html_url" => "#{pr_url}#discussion_r22",
      "path" => "lib/example.ex",
      "position" => 8,
      "pull_request_review_id" => 987
    }
  end

  defp github_review_summary(pr_url) do
    %{
      "id" => 987,
      "user" => %{"login" => "reviewer"},
      "body" => "Looks good.",
      "html_url" => "#{pr_url}#pullrequestreview-987",
      "state" => "APPROVED"
    }
  end

  defp team_states_issue(states, nil), do: %{"team" => %{"states" => %{"nodes" => states}}}
  defp team_states_issue(states, labels), do: Map.put(team_states_issue(states, nil), "labels", %{"nodes" => labels})

  defp update_state_client(test_pid, states, labels \\ nil) do
    fn query, variables, _opts ->
      send(test_pid, {:linear_client_called, query, variables})

      if query =~ "SymphonyAgentIssueTeamStates" do
        {:ok, %{"data" => %{"issue" => team_states_issue(states, labels)}}}
      else
        {:ok,
         %{
           "data" => %{
             "issueUpdate" => %{
               "success" => true,
               "issue" => %{"id" => variables.id, "state" => %{"id" => variables.stateId}}
             }
           }
         }}
      end
    end
  end
end
