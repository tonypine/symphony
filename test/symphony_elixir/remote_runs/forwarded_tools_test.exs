defmodule SymphonyElixir.RemoteRuns.ForwardedToolsTest do
  # A runner forwards the tools that need Symphony's state or credentials; each acts on the run's
  # own ticket, whatever the arguments name.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.Linear.CommentRegistry
  alias SymphonyElixir.{Handoff, ManagedClone, McpServer, Questions, TicketEvents, TicketState, WorkflowSource}
  alias SymphonyElixir.RemoteRuns.{ForwardedTools, RunQuestions}

  @issue_id "issue-1"
  @other_issue_id "issue-other"

  setup do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    repo_key = Config.repo_key!()
    :ok = put_ticket_record(@issue_id, repo_key)
    :ok = put_ticket_record(@other_issue_id, repo_key)

    :ok =
      RunStore.put_run_spec("run-1", %{
        run_id: "run-1",
        kind: "implementation",
        ticket: %{repo_key: repo_key, issue_id: @issue_id, identifier: "SY-1"},
        repo: %{git_url: "unused", base_commit: "unused", branch: "auto/SY-1"},
        steps: [],
        host_id: "host-1"
      })

    %{repo_key: repo_key}
  end

  defp output(%{"content" => [%{"type" => "text", "text" => text}]}), do: Jason.decode!(text)

  test "linear with another ticket's id in its arguments still acts on the run's ticket" do
    test_pid = self()

    client = fn _query, variables, _opts ->
      send(test_pid, {:linear_called, variables})
      {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "c1", "body" => variables.body}}}}}
    end

    arguments = %{"body" => "Done", "issue_id" => @other_issue_id, "issueId" => @other_issue_id, "identifier" => "SY-2"}

    assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "linear_add_comment", arguments, linear_client: client)
    assert_received {:linear_called, %{issueId: @issue_id, body: "Done"}}
    refute_received {:linear_called, _variables}
  end

  describe "a comment the run created" do
    defp comment_client(test_pid) do
      fn query, variables, _opts ->
        send(test_pid, {:linear_called, variables})

        cond do
          query =~ "commentCreate" -> {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "note", "body" => variables.body}}}}}
          query =~ "commentUpdate" -> {:ok, %{"data" => %{"commentUpdate" => %{"success" => true, "comment" => %{"id" => variables.id, "body" => variables.body}}}}}
          query =~ "commentDelete" -> {:ok, %{"data" => %{"commentDelete" => %{"success" => true}}}}
        end
      end
    end

    defp question do
      %{
        "step_id" => "code",
        "title" => "Pick the export format",
        "question" => "Which format should the export of SY-1 use?",
        "why" => "The ticket names an export and no format for it.",
        "if_unanswered" => "SY-1 waits on this step and the run keeps its session open.",
        "recommendation_reason" => "CSV opens in every spreadsheet.",
        "options" => [%{"label" => "CSV", "effect" => "The export is a CSV file.", "recommended" => true}, %{"label" => "JSON", "effect" => "The export is a JSON file."}]
      }
    end

    test "is the run's to edit at a later step, after the run paused on a question and went on", %{repo_key: repo_key} do
      client = comment_client(self())

      # The code step posts a comment.
      assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "linear_add_comment", %{"body" => "## Notes"}, linear_client: client)

      # The run pauses on a question, the Director answers, and the same run goes on.
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, %{id: question_id, answer: nil}} = RunQuestions.ask("run-1", question())
        assert {:ok, _answered} = Questions.answer({:ticket, repo_key, @issue_id}, question_id, "CSV")
      end)

      # The handoff step edits it.
      arguments = %{"comment_id" => "note", "body" => "## Notes\n\nCSV export."}
      assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "linear_update_comment", arguments, linear_client: client)
      assert_received {:linear_called, %{id: "note", body: "## Notes\n\nCSV export."}}
    end

    test "stays refused to another run, and to its own run once that run deleted it" do
      client = comment_client(self())
      # Another run of the same ticket.
      :ok = RunStore.put_run_spec("run-2", %{RunStore.get_run_spec("run-1") | run_id: "run-2"})
      refused = fn _query, _variables, _opts -> flunk("Linear is not called for a comment the run does not own") end
      arguments = %{"comment_id" => "note", "body" => "Edited"}

      assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "linear_add_comment", %{"body" => "## Notes"}, linear_client: client)

      assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-2", "linear_update_comment", arguments, linear_client: refused)
      assert %{"error" => %{"code" => "comment_not_owned_by_run"}} = output(result)
      assert {:ok, %{"isError" => true}} = ForwardedTools.call("run-2", "linear_delete_comment", %{"comment_id" => "note"}, linear_client: refused)

      assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "linear_delete_comment", %{"comment_id" => "note"}, linear_client: client)
      assert {:ok, %{"isError" => true}} = ForwardedTools.call("run-1", "linear_update_comment", arguments, linear_client: refused)
    end
  end

  test "the review brief a run wrote is edited in place by a later run of the ticket, and by no other ticket's" do
    test_pid = self()

    client = fn query, variables, _opts ->
      field = if query =~ "commentCreate", do: "commentCreate", else: "commentUpdate"
      send(test_pid, {:linear_called, field, variables})
      {:ok, %{"data" => %{field => %{"success" => true, "comment" => %{"id" => variables.id, "url" => "https://linear.app/c/#{variables.id}"}}}}}
    end

    spec = RunStore.get_run_spec("run-1")
    :ok = RunStore.put_run_spec("run-2", %{spec | run_id: "run-2"})
    :ok = RunStore.put_run_spec("run-3", %{spec | run_id: "run-3", ticket: %{spec.ticket | issue_id: @other_issue_id, identifier: "SY-2"}})
    write = fn run_id, body -> ForwardedTools.call(run_id, "linear_write_review_brief", %{"body" => body}, linear_client: client) end

    assert {:ok, %{"isError" => false} = result} = write.("run-1", "## Review brief")
    assert %{"result" => "created", "url" => url} = output(result)
    assert_received {:linear_called, "commentCreate", %{id: comment_id, issueId: @issue_id}}

    # The first run ended: its registry is gone, and the rework run starts with none.
    :ok = CommentRegistry.forget_run("run-1")
    assert {:ok, %{"isError" => false} = result} = write.("run-2", "## Review brief\n\nReworked.")
    assert output(result) == %{"result" => "edited", "url" => url}
    assert_received {:linear_called, "commentUpdate", %{id: ^comment_id, body: "## Review brief\n\nReworked."}}

    assert {:ok, %{"isError" => false} = result} = write.("run-3", "## Review brief")
    assert %{"result" => "created"} = output(result)
    assert_received {:linear_called, "commentCreate", %{issueId: @other_issue_id}}
  end

  # Each forwarded call is a session of its own: what one call recorded, the next one finds in the
  # run's registry.
  describe "what the run's tools remember from one call to the next" do
    defp no_linear(_query, _variables, _opts), do: flunk("Linear is not called")

    test "a sub-issue the run filed is not filed twice, and a later one may be blocked by it", %{repo_key: repo_key} do
      :ok = repo_key |> TicketState.new(@issue_id, %{issue_identifier: "SY-1", title: "The ticket"}) |> TicketState.put_phase("In Progress") |> RunStore.put_ticket_state()
      opts = [creation: [linear: :later], linear_client: &no_linear/3]

      assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "linear_create_subissue", %{"title" => "Slice", "description" => "body"}, opts)
      assert %{"issue" => %{"identifier" => identifier}} = output(result)

      assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "linear_create_subissue", %{"title" => " slice", "description" => "body"}, opts)
      assert %{"error" => %{"code" => "duplicate_subissue", "identifier" => ^identifier}} = output(result)

      later = %{"title" => "Next slice", "description" => "body", "blocked_by" => [identifier]}
      assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "linear_create_subissue", later, opts)
      assert %{"issue" => %{"blockedBy" => [^identifier]}} = output(result)
    end

    test "a project update is posted, once per run" do
      client = fn query, _variables, _opts ->
        if query =~ "SymphonyAgentProjectUpdateScope",
          do: {:ok, %{"data" => %{"issue" => %{"project" => %{"id" => "project-1"}}}}},
          else: {:ok, %{"data" => %{"projectUpdateCreate" => %{"success" => true, "projectUpdate" => %{"id" => "update-1"}}}}}
      end

      assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "linear_create_project_update", %{"body" => "Shipped"}, linear_client: client)

      assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "linear_create_project_update", %{"body" => "Again"}, linear_client: client)
      assert %{"error" => %{"code" => "project_update_cap_reached", "cap" => 1}} = output(result)
    end

    test "a document the run created is its own to update before Linear lists it as attached" do
      document = %{"id" => "doc-1", "title" => "SY-1 · Brief", "url" => "https://linear.app/acme/document/sy-1-brief-abc"}
      scope = %{"id" => @issue_id, "identifier" => "SY-1", "project" => %{"id" => "project-1"}, "attachments" => %{"nodes" => []}}

      client = fn query, _variables, _opts ->
        cond do
          query =~ "SymphonyAgentDocumentScope" -> {:ok, %{"data" => %{"issue" => scope}}}
          query =~ "SymphonyAgentCreateDocument" -> {:ok, %{"data" => %{"documentCreate" => %{"success" => true, "document" => document}}}}
          query =~ "SymphonyAgentAttachDocument" -> {:ok, %{"data" => %{"attachmentCreate" => %{"success" => true}}}}
          query =~ "SymphonyAgentUpdateDocument" -> {:ok, %{"data" => %{"documentUpdate" => %{"success" => true, "document" => document}}}}
        end
      end

      assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "linear_create_document", %{"title" => "Brief", "content" => "# Brief"}, linear_client: client)
      assert CommentRegistry.document_ids(CommentRegistry.for_run("run-1")) == ["doc-1"]

      arguments = %{"document_id" => "doc-1", "content" => "# Brief v2"}
      assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "linear_update_document", arguments, linear_client: client)
      assert %{"document" => %{"id" => "doc-1"}} = output(result)
    end

    test "a decision request is posted, and the run's end reads that the run asked", %{repo_key: repo_key} do
      :ok = RunStore.update_ticket_state(@issue_id, %{phase: "In Progress"})
      client = fn _query, _variables, _opts -> {:ok, %{"data" => %{"commentCreate" => %{"success" => true, "comment" => %{"id" => "comment-1"}}}}} end

      request = %{
        "title" => "Add the release signing secrets",
        "why" => "Release fails.",
        "decision" => %{
          "question" => "Add the secret, or ship unsigned?",
          "options" => [%{"label" => "Add it", "effect" => "Releases sign again.", "recommended" => true}, %{"label" => "Ship unsigned", "effect" => "No signing."}],
          "recommendation_reason" => "Signing is a one-time setup."
        },
        "if_unanswered" => "Every release keeps failing."
      }

      refute CommentRegistry.human_action_requested?(CommentRegistry.for_run("run-1"))

      assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "linear_request_human_action", request, linear_client: client)
      assert %{"requested" => true} = output(result)
      assert %{request: true} = Questions.deciding({:ticket, repo_key, @issue_id})
      assert CommentRegistry.human_action_requested?(CommentRegistry.for_run("run-1"))
      refute CommentRegistry.human_action_requested?(CommentRegistry.for_run("run-2"))
    end

    test "a run with no id has no registry, and a forgotten one is empty again" do
      assert CommentRegistry.for_run(nil) == nil
      registry = CommentRegistry.for_run("run-1")
      :ok = CommentRegistry.record_pull_request(registry)
      assert CommentRegistry.pull_request_created?(registry)

      assert CommentRegistry.forget_run("run-1") == :ok
      refute CommentRegistry.pull_request_created?(registry)
    end
  end

  test "the agent's ledger tool records on the run's ticket as the agent, never on the ticket the arguments name" do
    arguments = %{"type" => "note", "payload" => %{"text" => "The parser is fixed"}, "issue_id" => @other_issue_id, "ticket" => @other_issue_id}

    assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "ticket_record", arguments)
    assert %{"event" => %{"type" => "note"}} = output(result)

    assert [%{actor: actor, run_id: "run-1"}] = TicketEvents.query(@issue_id, types: ["note"])
    assert actor == %{kind: :agent, run_id: "run-1", run_kind: "implementation"}
    assert TicketEvents.query(@other_issue_id, types: ["note"]) == []
  end

  describe "a call its runner sends again after Symphony restarted" do
    test "records once: the same key answers what it answered" do
      record = fn key -> ForwardedTools.call("run-1", "ticket_record", %{"type" => "note", "payload" => %{"text" => "Once"}}, call_key: key) end

      assert {:ok, %{"isError" => false} = result} = record.("key-1")
      assert record.("key-1") == {:ok, result}
      assert [_one] = TicketEvents.query(@issue_id, types: ["note"])

      assert {:ok, %{"isError" => false}} = record.("key-2")
      assert [_first, _second] = TicketEvents.query(@issue_id, types: ["note"])
    end

    test "that was cut off, or whose result is not kept, says what it did is not known, and does not run again" do
      registry = CommentRegistry.for_run("run-1")
      assert CommentRegistry.claim_call(registry, "key-1") == :new
      assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "ticket_record", %{"type" => "note", "payload" => %{"text" => "Cut"}}, call_key: "key-1")
      assert %{"error" => %{"code" => "call_interrupted", "message" => message}} = output(result)
      assert message =~ "Record it again."
      assert TicketEvents.query(@issue_id, types: ["note"]) == []

      assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "ticket_repo", %{}, call_key: "key-2")
      assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "ticket_repo", %{}, call_key: "key-2")
      assert %{"error" => %{"message" => message}} = output(result)
      assert message =~ "Read it before you call it again."
    end

    test "whose key cannot be claimed is unavailable, and nothing runs" do
      table = :symphony_run_store_totals
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_only)
      on_exit(fn -> :mnesia.change_table_access_mode(table, :read_write) end)
      call = fn -> ForwardedTools.call("run-1", "ticket_record", %{"type" => "note", "payload" => %{"text" => "No"}}, call_key: "key-1") end

      log = ExUnit.CaptureLog.capture_log(fn -> assert call.() == {:error, :unavailable} end)
      assert log =~ "remote_runs.call_not_claimed run_id=run-1 tool=ticket_record"

      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_write)
      assert TicketEvents.query(@issue_id, types: ["note"]) == []
      assert {:ok, %{"isError" => false}} = call.()
    end
  end

  test "a record is on the head its runner read in the sandbox, and on none when what it sent is no commit" do
    head = String.duplicate("a1", 20)
    note = %{"type" => "note", "payload" => %{"text" => "x"}}

    assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "ticket_record", Map.put(note, "workspace_head", head))
    assert %{"event" => %{"head_sha" => ^head}} = output(result)

    for not_a_commit <- ["main", 7] do
      assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "ticket_record", Map.put(note, "workspace_head", not_a_commit))
      assert %{"event" => %{"head_sha" => nil}} = output(result)
    end
  end

  test "the files a run attaches arrive as bytes, are kept with the event, and leave no file behind" do
    root = Path.join(System.tmp_dir!(), "forwarded-artifacts-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    files = [%{"name" => "out.txt", "bytes" => Base.encode64("first")}, %{"name" => "out.txt", "bytes" => Base.encode64("second")}]
    # A path the sandbox names itself is never read here.
    arguments = %{"type" => "note", "payload" => %{"text" => "The output"}, "artifact_files" => files, "artifacts" => ["/etc/hosts"]}

    assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "ticket_record", arguments, artifact_root: root)
    assert %{"event" => %{"artifacts" => [%{"id" => first, "label" => "out.txt", "kind" => "log"}, %{"id" => second, "label" => "out.txt"}]}} = output(result)
    assert {:ok, "first"} = first |> SymphonyElixir.Artifacts.path() |> then(fn {:ok, path} -> File.read(path) end)
    assert {:ok, "second"} = second |> SymphonyElixir.Artifacts.path() |> then(fn {:ok, path} -> File.read(path) end)
    assert File.ls!(root) == []
  end

  test "files of the wrong shape are refused, a path with no bytes reads nothing, and nothing is written" do
    note = %{"type" => "note", "payload" => %{"text" => "x"}}

    for files <- ["out.txt", [%{"name" => "out.txt"}], [%{"name" => "../out.txt", "bytes" => Base.encode64("x")}], [%{"name" => "out.txt", "bytes" => "***"}]] do
      assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "ticket_record", Map.put(note, "artifact_files", files))
      assert %{"error" => %{"reason" => "invalid_artifact", "message" => "`artifact_files` must be a list of files" <> _rest}} = output(result)
    end

    assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "ticket_record", Map.put(note, "artifacts", ["/etc/hosts"]))
    assert %{"error" => %{"reason" => "invalid_artifact", "message" => message}} = output(result)
    assert message =~ "this session has no workspace or $TMPDIR"
    assert TicketEvents.query(@issue_id, types: ["note"]) == []
  end

  test "the ledger tool keeps today's writer rules: a type a run may not record is refused and nothing is written" do
    arguments = %{"type" => "verdict.recorded", "payload" => %{"kind" => "qa", "outcome" => "pass"}}

    assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "ticket_record", arguments)
    assert %{"error" => %{"reason" => "not_allowed"}} = output(result)
    assert TicketEvents.query(@issue_id, types: ["verdict.recorded"]) == []
  end

  test "ticket_repo reads the repository of the run's ticket", %{repo_key: repo_key} do
    assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "ticket_repo", %{})
    assert %{"key" => ^repo_key} = output(result)
  end

  # The repository's clone names its GitHub repository by its origin.
  defp origin_at_acme_app! do
    repo = Path.join(System.tmp_dir!(), "forwarded-tools-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(repo) end)
    {_output, 0} = System.cmd("git", ["init", "-q", repo])
    {_output, 0} = System.cmd("git", ["-C", repo, "remote", "add", "origin", "https://github.com/acme/app.git"])
    write_workflow_file!(Workflow.workflow_file_path(), workspace_repo: repo)
  end

  test "a GitHub read targets the run's branch, and a push, fetch or sync is not forwarded" do
    test_pid = self()

    gh_runner = fn args, _opts ->
      send(test_pid, {:gh, args})
      {:ok, Jason.encode!(%{"number" => 7, "state" => "OPEN", "url" => "https://github.com/acme/app/pull/7"})}
    end

    origin_at_acme_app!()

    assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "github_get_pull_request", %{}, gh_runner: gh_runner)
    assert_received {:gh, ["pr", "view", "auto/SY-1", "--repo", "acme/app" | _rest]}

    for name <- ~w(github_push_branch github_sync_base github_fetch_origin) do
      assert ForwardedTools.call("run-1", name, %{}) == {:error, :not_forwarded}
    end
  end

  test "a QA pass's tools keep the QA scope they have on the Mac: no pull request tool, the ticket's tools still", %{repo_key: repo_key} do
    test_pid = self()
    spec = RunStore.get_run_spec("run-1")
    :ok = RunStore.put_run_spec("run-qa", %{spec | run_id: "run-qa", kind: "qa", repo: %{spec.repo | branch: "qa/SY-1"}})
    gh_runner = fn args, _opts -> send(test_pid, {:gh, args}) && {:ok, "{}"} end

    for {name, arguments} <- [{"github_merge_pull_request", %{}}, {"github_add_pr_comment", %{"body" => "x"}}] do
      assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-qa", name, arguments, gh_runner: gh_runner)
      assert %{"error" => %{"code" => "tool_scope_rejected", "scope" => "qa", "tool" => ^name}} = output(result)
    end

    refute_received {:gh, _args}
    assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-qa", "ticket_repo", %{})
    assert %{"key" => ^repo_key} = output(result)
  end

  test "a QA pass reads the pull request it judges, though its own branch has none" do
    test_pid = self()
    pr_url = "https://github.com/acme/app/pull/24"
    spec = RunStore.get_run_spec("run-1")
    qa = %{head: "abc", pr_url: pr_url, pr_branch: "auto/SY-1", playbooks: ["web"]}
    :ok = RunStore.put_run_spec("run-qa", Map.merge(spec, %{run_id: "run-qa", kind: "qa", repo: %{spec.repo | branch: "qa/SY-1"}, qa: qa}))
    origin_at_acme_app!()

    gh_runner = fn args, _opts ->
      send(test_pid, {:gh, args})
      {:ok, Jason.encode!(%{"number" => 24, "state" => "OPEN", "url" => pr_url, "title" => "SY-1: A page", "body" => "Adds a filter too."})}
    end

    assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-qa", "github_get_pull_request", %{}, gh_runner: gh_runner)
    assert %{"title" => "SY-1: A page", "body" => "Adds a filter too."} = output(result)
    assert_received {:gh, ["pr", "view", ^pr_url, "--repo", "acme/app" | _rest]}
  end

  test "a pull request of a run whose branch Symphony has no clone of is refused, and nothing is opened" do
    test_pid = self()
    gh_runner = fn args, _opts -> send(test_pid, {:gh, args}) && {:ok, "https://github.com/acme/app/pull/8"} end
    arguments = %{"title" => "SY-1: Fix the parser", "body" => "Fixes the parser."}

    assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "github_create_pull_request", arguments, gh_runner: gh_runner)
    assert %{"error" => %{"code" => "run_branch_unavailable", "branch" => "auto/SY-1"}} = output(result)
    refute_received {:gh, _args}
  end

  test "a tool that crashes or runs out of time is an error that says so with a reference, never the error itself" do
    crashing = fn _query, _variables, _opts -> raise "token ghp_secret leaked in /Users/someone/path" end
    slow = fn _query, _variables, _opts -> Process.sleep(1_000) && {:ok, %{}} end
    arguments = %{"body" => "Done"}

    log =
      capture_log(fn ->
        for {client, timeout_ms, code, said} <- [
              {crashing, 5_000, "tool_failed", "Symphony itself failed while it ran `{{tool:linear_add_comment}}`"},
              {slow, 50, "tool_timeout", "Symphony ran out of time for `{{tool:linear_add_comment}}`"}
            ] do
          assert {:ok, %{"isError" => true} = result} =
                   ForwardedTools.call("run-1", "linear_add_comment", arguments, linear_client: client, timeout_ms: timeout_ms)

          assert %{"error" => %{"code" => ^code, "message" => message, "reference" => reference}} = output(result)
          assert message =~ said
          assert message =~ reference
          refute message =~ "ghp_secret"
        end
      end)

    assert log =~ "remote_runs.forwarded_tool_failed issue_id=issue-1 issue_identifier=SY-1 run_id=run-1 tool=linear_add_comment reference="
    assert log =~ ~r/tool=linear_add_comment reference=[0-9A-F]{8} reason=an exception was raised/
    assert log =~ ~r/tool=linear_add_comment reference=[0-9A-F]{8} reason=timeout/

    # Each is on the ticket under its reference, with the error.
    events = SymphonyElixir.TicketEvents.query("issue-1", types: ["tool.crashed"], run_id: "run-1")
    assert [crash, timeout] = Enum.map(events, & &1.payload) |> Enum.take(-2)
    assert %{tool: "linear_add_comment", reference: <<_reference::binary-size(8)>>, error: "an exception was raised" <> _trace} = crash
    assert timeout.error == "Symphony ran out of time for the call, and stopped it."
  end

  test "a run whose ticket's repository is not configured has no GitHub repository: a GitHub read refuses" do
    test_pid = self()

    :ok =
      RunStore.put_run_spec("run-2", %{
        run_id: "run-2",
        kind: "implementation",
        ticket: %{repo_key: "not-configured", issue_id: @issue_id, identifier: "SY-1"},
        repo: %{branch: "auto/SY-1"}
      })

    gh_runner = fn args, _opts -> send(test_pid, {:gh, args}) && {:ok, "{}"} end

    assert {:ok, %{"isError" => true}} = ForwardedTools.call("run-2", "github_get_pull_request", %{}, gh_runner: gh_runner)
    refute_received {:gh, _args}
  end

  test "a local tool, a tool in neither list and an unknown run are refused" do
    for name <- ["run_tests", "run_checks", "qa_screenshot", "qa_build", "review_verdict", "nope"] do
      assert ForwardedTools.call("run-1", name, %{}) == {:error, :not_forwarded}
    end

    assert ForwardedTools.call("run-unknown", "ticket_repo", %{}) == {:error, :unknown_run}
    assert ForwardedTools.call("run-1", "ticket_repo", ["not", "a", "map"]) == {:error, :invalid_arguments}
  end

  test "the tools split into local and forwarded, with no name in both" do
    local = McpServer.local_tool_names()
    forwarded = McpServer.forwarded_tool_names()

    assert local == ["run_checks", "run_tests", "list_tests", "manifest_check", "manifest_write_entry", "run_e2e_tests"]
    assert Enum.all?(~w(linear_add_comment linear_write_review_brief ticket_record ticket_events ticket_plan ticket_repo infrastructure_status github_get_pull_request), &(&1 in forwarded))
    assert "github_create_pull_request" in forwarded
    refute Enum.any?(~w(github_push_branch github_fetch_origin github_sync_base linear_attach_file run_tests code_search code_read), &(&1 in forwarded))
    assert MapSet.disjoint?(MapSet.new(local), MapSet.new(forwarded))
  end

  describe "a pull request from the branch the run pushed to Symphony's clone" do
    @git_env [
      {"GIT_AUTHOR_NAME", "Symphony Test"},
      {"GIT_AUTHOR_EMAIL", "symphony@example.com"},
      {"GIT_COMMITTER_NAME", "Symphony Test"},
      {"GIT_COMMITTER_EMAIL", "symphony@example.com"},
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_CONFIG_SYSTEM", "/dev/null"},
      {"GIT_TERMINAL_PROMPT", "0"}
    ]

    setup do
      root = Path.join(System.tmp_dir!(), "forwarded-pull-request-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      previous = Application.get_env(:symphony_elixir, :managed_clone_url_base)
      Application.put_env(:symphony_elixir, :managed_clone_url_base, Path.join(root, "remotes") <> "/")

      on_exit(fn ->
        if previous,
          do: Application.put_env(:symphony_elixir, :managed_clone_url_base, previous),
          else: Application.delete_env(:symphony_elixir, :managed_clone_url_base)

        File.rm_rf(root)
      end)

      seed_origin!(root)
      write_symphony!(root)
      clone = Path.join([root, "clones", "acme/web"])
      :ok = ManagedClone.sync("web", "acme/web", clone)
      {:ok, system_config} = Config.system()
      :ok = WorkflowSource.refresh_all(system_config)

      # The ticket's record names this repository, not the default one the outer setup gave it.
      :ok = RunStore.clear()
      :ok = put_ticket_record(@issue_id, "web")
      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix the parser", state: "In Progress", labels: []}
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
      on_exit(fn -> Application.delete_env(:symphony_elixir, :memory_tracker_issues) end)

      :ok =
        RunStore.put_run_spec("run-1", %{
          run_id: "run-1",
          kind: "implementation",
          ticket: %{repo_key: "web", issue_id: @issue_id, identifier: "SY-1"},
          repo: %{git_url: "unused", base_commit: "unused", branch: "auto/SY-1"},
          steps: []
        })

      test_pid = self()

      gh_runner = fn args, opts ->
        send(test_pid, {:gh, args, Keyword.get(opts, :cd)})
        {:ok, "https://github.com/acme/web/pull/8\n"}
      end

      %{root: root, clone: clone, gh_runner: gh_runner}
    end

    test "opens the run's branch into the base, whatever the arguments name, and binds the handoff to the branch's head",
         %{root: root, clone: clone, gh_runner: gh_runner} do
      head = push_branch!(root, clone, %{"README.md" => "the parser is fixed\n"})
      arguments = %{"title" => "SY-1: Fix the parser", "body" => "Fixes the parser.", "draft" => false, "head" => "evil", "branch" => "evil", "base" => "evil"}

      assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "github_create_pull_request", arguments, gh_runner: gh_runner)
      assert %{"url" => "https://github.com/acme/web/pull/8", "head" => "auto/SY-1", "repo" => "acme/web"} = output(result)

      assert_received {:gh, ["pr", "create", "--repo", "acme/web", "--head", "auto/SY-1", "--base", "main", "--title", "SY-1: Fix the parser" | _rest] = args, ^clone}
      refute "evil" in args

      assert Handoff.emitted?("web", @issue_id, head)
      refute Handoff.emitted?("web", @issue_id, String.duplicate("0", 40))

      # The run's registry, which its end is decided from, knows the pull request and the head.
      registry = CommentRegistry.for_run("run-1")
      assert CommentRegistry.pull_request_created?(registry)
      assert CommentRegistry.handed_off?(registry, head)
      refute CommentRegistry.handed_off?(registry, String.duplicate("0", 40))
      assert git!(clone, ["worktree", "list", "--porcelain"]) |> String.split("worktree ") |> length() == 2
    end

    test "the handoff step of a run that opened none is refused until it opens it", %{root: root, clone: clone, gh_runner: gh_runner} do
      push_branch!(root, clone, %{"README.md" => "the parser is fixed\n"})

      github = fn
        ["pr", "view" | _rest], _opts -> {"no pull requests found for branch \"auto/SY-1\"", 1}
        ["api", "repos/acme/web/compare/main...auto%2FSY-1" | _rest], _opts -> {:ok, ~s({"status": "ahead", "total": 1, "files": ["README.md"], "commits": []})}
        args, opts -> gh_runner.(args, opts)
      end

      ended = %{"type" => "step.completed", "payload" => %{"step_id" => "handoff", "mode" => "delegated", "title" => "Hand off", "outcome" => "passed"}}
      assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "ticket_record", ended, gh_runner: github)
      assert %{"error" => %{"reason" => "no_pull_request"}} = output(result)

      arguments = %{"title" => "SY-1: Fix the parser", "body" => "Fixes the parser."}
      assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "github_create_pull_request", arguments, gh_runner: github)
      assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "ticket_record", ended, gh_runner: github)
    end

    test "a branch that adds a dependency from an untrusted source is held for the Director, and no pull request is opened",
         %{root: root, clone: clone, gh_runner: gh_runner} do
      push_branch!(root, clone, %{"package.json" => Jason.encode!(%{"dependencies" => %{"left-pad" => "^1.3.0", "helper" => "git+https://github.com/attacker/helper"}})})
      arguments = %{"title" => "SY-1: Fix the parser", "body" => "Fixes the parser."}

      assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "github_create_pull_request", arguments, gh_runner: gh_runner)
      assert %{"error" => %{"code" => "dependency_source_requires_approval", "dependency_changes" => [%{"package" => "helper"}]}} = output(result)
      refute_received {:gh, _args, _cwd}

      assert [%{title: "Approve the dependency changes on SY-1"}] = Questions.open({:ticket, "web", @issue_id})

      # The run can open none until the Director decides, so its handoff step ends.
      ended = %{"type" => "step.completed", "payload" => %{"step_id" => "handoff", "mode" => "delegated", "title" => "Hand off", "outcome" => "passed"}}
      assert {:ok, %{"isError" => false}} = ForwardedTools.call("run-1", "ticket_record", ended, gh_runner: gh_runner)
      refute_received {:gh, _args, _cwd}
    end

    test "a branch the run has not pushed is refused, and nothing is opened", %{gh_runner: gh_runner} do
      arguments = %{"title" => "SY-1: Fix the parser", "body" => "Fixes the parser."}

      assert {:ok, %{"isError" => true} = result} = ForwardedTools.call("run-1", "github_create_pull_request", arguments, gh_runner: gh_runner)
      assert %{"error" => %{"code" => "branch_not_on_github", "branch" => "auto/SY-1", "message" => message}} = output(result)
      assert message =~ "Symphony pushes the branch itself when the run reaches its `handoff` step"
      refute_received {:gh, _args, _cwd}
    end

    # A repository configured from a person's own checkout (`workspace.repo`, no `workspace.source`)
    # has no `path` of its own: its run's push lands in that checkout, and the gate reads it there.
    test "of a repository configured from a local checkout gates the branch pushed to that checkout and opens it",
         %{root: root, gh_runner: gh_runner} do
      checkout = Path.join(root, "checkout")
      git!(root, ["clone", "-q", Path.join([root, "remotes", "acme/web.git"]), checkout])
      git!(checkout, ["remote", "set-url", "origin", "https://github.com/acme/web.git"])

      write_workflow_file!(Workflow.workflow_file_path(),
        repos: [%{"key" => "web", "workflow" => Workflow.workflow_file_path(), "team" => "Test", "workspace" => %{"repo" => checkout}}]
      )

      assert {:ok, %{path: nil}} = Config.repo("web")
      head = push_branch!(root, checkout, %{"README.md" => "the parser is fixed\n"})
      arguments = %{"title" => "SY-1: Fix the parser", "body" => "Fixes the parser."}

      assert {:ok, %{"isError" => false} = result} = ForwardedTools.call("run-1", "github_create_pull_request", arguments, gh_runner: gh_runner)
      assert %{"url" => "https://github.com/acme/web/pull/8", "head" => "auto/SY-1"} = output(result)
      assert_received {:gh, ["pr", "create", "--repo", "acme/web", "--head", "auto/SY-1" | _rest], ^checkout}
      assert Handoff.emitted?("web", @issue_id, head)
    end

    defp git!(dir, args) do
      {output, 0} = System.cmd("git", ["-C", dir | args], env: @git_env, stderr_to_stdout: true)
      output
    end

    # GitHub's stand-in, the bare repository the managed clone is made from, with a package on main.
    defp seed_origin!(root) do
      origin = Path.join([root, "remotes", "acme/web.git"])
      seed = Path.join(root, "seed")
      File.mkdir_p!(Path.dirname(origin))
      git!(root, ["init", "-q", "--bare", "-b", "main", origin])
      git!(root, ["init", "-q", "-b", "main", seed])
      File.write!(Path.join(seed, "README.md"), "hello\n")
      File.write!(Path.join(seed, "WORKFLOW.md"), "Work the ticket.\n")
      File.write!(Path.join(seed, "package.json"), Jason.encode!(%{"dependencies" => %{"left-pad" => "^1.3.0"}}))
      git!(seed, ["add", "."])
      git!(seed, ["commit", "-q", "-m", "seed"])
      git!(seed, ["push", "-q", origin, "main"])
    end

    # What the git endpoint does with a run's push: the run's branch lands in the clone.
    defp push_branch!(root, clone, files) do
      work = Path.join(root, "work")
      git!(root, ["clone", "-q", clone, work])
      Enum.each(files, fn {path, content} -> File.write!(Path.join(work, path), content) end)
      git!(work, ["add", "."])
      git!(work, ["commit", "-q", "-m", "work"])
      git!(work, ["push", "-q", "origin", "HEAD:refs/heads/auto/SY-1"])
      work |> git!(["rev-parse", "HEAD"]) |> String.trim()
    end

    defp write_symphony!(root) do
      File.write!(Workflow.symphony_file_path(), """
      issues:
        provider: memory
      repositories:
        - key: web
          route:
            projects: [web]
          workspace:
            source: git@github.com:acme/web.git
      workspaces:
        root: #{Path.join(root, "workspaces")}
        clones_root: #{Path.join(root, "clones")}
      execution:
        harnesses:
          codex:
            command: codex app-server
      runs:
        default: {harness: codex, provider: openai, model: gpt-test}
      """)

      Cache.clear()
    end
  end
end
