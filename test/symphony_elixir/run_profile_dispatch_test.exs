defmodule SymphonyElixir.RunProfileDispatchTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Codex.AppServer, as: CodexAppServer
  alias SymphonyElixir.Config.Runs.Run

  @run_profiles %{"landing" => %{"effort" => "high"}}

  defmodule FakeQaVerification do
    def run(issue, workspace, opts) do
      recipient = Application.fetch_env!(:symphony_elixir, :qa_verification_recipient)
      send(recipient, {:qa_verification, issue, workspace, opts})
      Application.fetch_env!(:symphony_elixir, :qa_verification_result)
    end

    # A pass that goes to a host: its guards run on Symphony's clone, with no workspace.
    def run_on_host(issue, opts) do
      recipient = Application.fetch_env!(:symphony_elixir, :qa_verification_recipient)
      send(recipient, {:qa_verification_on_host, issue, opts})
      Application.fetch_env!(:symphony_elixir, :qa_verification_result)
    end
  end

  defmodule FakeEpicReview do
    def run(issue, workspace, opts) do
      recipient = Application.fetch_env!(:symphony_elixir, :epic_review_recipient)
      send(recipient, {:epic_review, issue, workspace, opts})
      Application.fetch_env!(:symphony_elixir, :epic_review_result)
    end
  end

  defmodule FailingCommentTracker do
    def create_comment(_issue_id, _body), do: {:error, :linear_down}
  end

  setup do
    test_root = Path.join(System.tmp_dir!(), "symphony-run-profile-#{System.unique_integer([:positive])}")
    fake_claude = Path.join(test_root, "fake-claude")
    argv_trace = Path.join(test_root, "argv.trace")
    File.mkdir_p!(test_root)

    # Appends one line per Claude invocation: its argv, space-separated.
    File.write!(fake_claude, """
    #!/bin/sh
    cat > /dev/null
    printf '%s\\n' "$*" >> "#{argv_trace}"
    # A test that creates the gate file holds the first turn here until it removes it.
    while [ -e "#{argv_trace}.gate" ]; do sleep 0.02; done
    printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-profile","cwd":"/tmp","tools":[],"mcp_servers":[{"name":"symphony","status":"connected"}],"model":"claude-opus-5-5","permissionMode":"default","apiKeySource":"env"}'
    printf '%s\\n' '{"type":"result","subtype":"success","duration_ms":5,"duration_api_ms":4,"is_error":false,"num_turns":1,"result":"Done.","session_id":"sess-profile","total_cost_usd":0.0,"usage":{"input_tokens":1,"output_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}'
    exit 0
    """)

    File.chmod!(fake_claude, 0o755)

    on_exit(fn ->
      stop_orchestrator_agent_tasks()
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      File.rm_rf(test_root)
    end)

    %{test_root: test_root, fake_claude: fake_claude, argv_trace: argv_trace}
  end

  defp write_profile_workflow!(ctx, overrides \\ []) do
    write_workflow_file!(
      Workflow.workflow_file_path(),
      Keyword.merge(
        [
          workspace_root: Path.join(ctx.test_root, "workspaces"),
          agent_kind: "claude",
          agent_command: ctx.fake_claude,
          max_turns: 1,
          agent_model: "claude-opus-5-5",
          agent_effort: "medium",
          agent_run_profiles: @run_profiles,
          tracker_active_states: ["Todo", "In Progress", "Merging"]
        ],
        overrides
      )
    )
  end

  defp argv_lines(argv_trace) do
    if File.exists?(argv_trace), do: argv_trace |> File.read!() |> String.split("\n", trim: true), else: []
  end

  defp wait_for_argv_lines(argv_trace, count, timeout_ms \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_argv_lines(argv_trace, count, deadline)
  end

  defp do_wait_for_argv_lines(argv_trace, count, deadline) do
    lines = argv_lines(argv_trace)

    cond do
      length(lines) >= count ->
        lines

      System.monotonic_time(:millisecond) > deadline ->
        flunk("expected #{count} Claude invocation(s), got #{inspect(lines)}")

      true ->
        Process.sleep(25)
        do_wait_for_argv_lines(argv_trace, count, deadline)
    end
  end

  # The run of `issue_id` RunStore lists, once it lists one; fails naming the issue when none
  # shows up within the timeout.
  defp wait_for_run(issue_id, timeout_ms \\ 10_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_for_run(issue_id, deadline)
  end

  defp do_wait_for_run(issue_id, deadline) do
    runs = RunStore.list_runs()

    cond do
      run = is_list(runs) && Enum.find(runs, &(&1.issue_id == issue_id)) ->
        run

      System.monotonic_time(:millisecond) > deadline ->
        listed = if is_list(runs), do: Enum.map(runs, & &1.issue_id), else: runs
        flunk("expected RunStore to list a run of #{issue_id} within the timeout, it listed #{inspect(listed)}")

      true ->
        Process.sleep(25)
        do_wait_for_run(issue_id, deadline)
    end
  end

  defp issue(id, identifier, attrs \\ %{}) do
    struct!(
      %Issue{
        id: id,
        identifier: identifier,
        title: "Run profile #{identifier}",
        description: "Pick the model and effort for this run",
        state: "Todo",
        team: %{key: "Test"},
        labels: [],
        url: "https://example.org/issues/#{identifier}"
      },
      attrs
    )
  end

  describe "AgentRunner.run_profile/3" do
    test "resolves the run kind and its model and effort from the settings", ctx do
      write_profile_workflow!(ctx)
      settings = Config.settings!()

      run = %Run{
        kind: :landing,
        harness: "claude",
        command: ctx.fake_claude,
        provider: "anthropic",
        model: "claude-opus-5-5",
        effort: "high",
        small_model: "small-test"
      }

      assert AgentRunner.run_profile(issue("i-3", "MT-3", %{state: "Merging"}), settings) == run
      assert AgentRunner.run_profile(issue("i-2", "MT-2"), settings) == %{run | kind: :implementation, effort: "medium"}
      # A `plan` (or `breakdown`) label names no run kind of its own.
      labelled = issue("i-1", "MT-1", %{labels: ["breakdown"]})
      assert AgentRunner.run_profile(labelled, settings) == %{run | kind: :implementation, effort: "medium"}
    end

    test "takes the first candidate whose provider can take the run, and the entry's own choice when none can", ctx do
      fallbacks = [%{"provider" => "openrouter", "model" => "acme/chat"}, %{"model" => "claude-sonnet-5-5"}]
      write_profile_workflow!(ctx, agent_run_profiles: %{"implementation" => %{"fallbacks" => fallbacks}})
      settings = Config.settings!()
      issue = issue("i-1", "MT-1")

      assert [%Run{fallback: nil}, %Run{fallback: 0}, %Run{fallback: 1}] = Config.runs(settings, :implementation)
      assert %Run{fallback: nil, provider: "anthropic"} = AgentRunner.run_profile(issue, settings)

      assert %Run{fallback: 0, provider: "openrouter", model: "acme/chat"} =
               AgentRunner.run_profile(issue, settings, available?: &(&1.provider != "anthropic"))

      assert %Run{fallback: 1, model: "claude-sonnet-5-5"} =
               AgentRunner.run_profile(issue, settings, available?: &(&1.model == "claude-sonnet-5-5"))

      assert %Run{fallback: nil} = AgentRunner.run_profile(issue, settings, available?: fn _run -> false end)
      assert_raise ArgumentError, ~r/runs.qa resolves no harness/, fn -> Config.runs(%{settings | runs: %{}}, :qa) end
    end

    test "resolves runs.default's model and no effort when no entry sets an effort", ctx do
      write_profile_workflow!(ctx, agent_model: nil, agent_effort: nil, agent_run_profiles: nil)

      assert AgentRunner.run_profile(issue("i-1", "MT-1"), Config.settings!()) ==
               %Run{
                 kind: :implementation,
                 harness: "claude",
                 command: ctx.fake_claude,
                 provider: "anthropic",
                 model: "claude-test",
                 effort: nil,
                 small_model: "small-test"
               }
    end
  end

  describe "dispatch" do
    # A coding run starts on a host, so the runs here are landing runs, which start on this Mac.
    test "starts each run with its kind's flags, records them, and reads the workflow on each dispatch", ctx do
      write_profile_workflow!(ctx, agent_run_profiles: %{"landing" => %{"effort" => "high"}})
      breakdown = issue("issue-profile-breakdown", "MT-PROFILE-1", %{labels: ["breakdown"], state: "Merging"})
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [breakdown])
      file_tickets!([breakdown])

      orchestrator_name = Module.concat(__MODULE__, :DispatchOrchestrator)
      {:ok, pid} = Orchestrator.start_link(name: orchestrator_name)

      on_exit(fn -> stop_process(pid) end)

      {first_run, log} =
        with_log(fn ->
          send(pid, :run_poll_cycle)
          assert [first] = wait_for_argv_lines(ctx.argv_trace, 1)
          assert String.ends_with?(first, "--print --model claude-opus-5-5 --effort high")
          wait_for_run("issue-profile-breakdown")
        end)

      assert log =~ ~r/Dispatching issue to agent: issue_id=issue-profile-breakdown .* run_kind=landing model=claude-opus-5-5 effort=high/
      assert %{run_kind: "landing", model: "claude-opus-5-5", effort: "high"} = first_run

      refute Map.has_key?(first_run, :reviewer_profile)

      # Edit the workflow while Symphony runs: the next dispatch uses the new profile.
      write_profile_workflow!(ctx,
        agent_model: nil,
        agent_run_profiles: %{"landing" => %{"effort" => "low"}},
        review_agent: %{enabled: true, kind: "claude", command: ctx.fake_claude, model: "claude-sonnet-5-5"}
      )

      # The first run handed its ticket on: Symphony's record leaves the active states, so no
      # continuation of it takes the next run.
      put_ticket_phase(Config.repo_key!(), breakdown.id, "Done")
      sub_ticket = issue("issue-profile-sub", "MT-PROFILE-2", %{state: "Merging"})
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [sub_ticket])
      file_tickets!([sub_ticket])

      # The repo was just polled; ask for its poll at once instead of waiting for the poll interval.
      # A forced poll, not a reset of the due times: a poll already in flight read the tracker before
      # the new ticket was listed, and its result would put the repo's next poll back out of reach.
      # A forcing keeps the repo due past that result (`keep_forced_repo_due/2`).
      {sub_run, log} =
        with_log(fn ->
          :ok = Orchestrator.request_refresh(pid, Config.repo_key!(), due: :now)
          assert [_first, second | _rest] = wait_for_argv_lines(ctx.argv_trace, 2)
          assert String.ends_with?(second, "--print --model claude-test --effort low")
          wait_for_run("issue-profile-sub")
        end)

      assert log =~ ~r/Dispatching issue to agent: issue_id=issue-profile-sub .* run_kind=landing model=claude-test effort=low\n/

      assert %{run_kind: "landing", model: "claude-test", effort: "low"} = sub_run

      # Code Review's reviewer runs only in a Code Review run: a landing run has none.
      refute Map.has_key?(sub_run, :reviewer_profile)
    end

    test "a Code Review run records its reviewer's profile from code_review's model and effort", ctx do
      write_profile_workflow!(ctx,
        review_agent: %{enabled: true, kind: "claude", command: ctx.fake_claude, model: "claude-sonnet-5-5", effort: "low"}
      )

      review_ticket = issue("issue-profile-code-review", "MT-PROFILE-CR", %{state: "Code Review"})
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [review_ticket])
      file_tickets!([review_ticket])
      repo_key = Config.repo_key!()

      # Code Review dispatches on a green head only.
      assert {:ok, :changed} = RunStore.record_ci_state(repo_key, review_ticket.id, "abc123", "green", DateTime.utc_now())
      SymphonyElixir.PrWatchSupport.put_watch!(repo_key, review_ticket.id, head_sha: "abc123", decision: :dispatch)
      on_exit(fn -> RunStore.delete_ticket_state(review_ticket.id) end)

      orchestrator_name = Module.concat(__MODULE__, :CodeReviewDispatchOrchestrator)
      {:ok, pid} = Orchestrator.start_link(name: orchestrator_name)

      on_exit(fn -> stop_process(pid) end)

      {review_run, _log} =
        with_log(fn ->
          send(pid, :run_poll_cycle)
          wait_for_run("issue-profile-code-review")
        end)

      assert %{
               run_kind: "code_review",
               reviewer_profile: %{run_kind: "code_review", model: "claude-sonnet-5-5", effort: "low"}
             } = review_run
    end

    test "dispatches a `plan` ticket like any other: an implementation run with its profile, sent to a host", ctx do
      SymphonyElixir.HostDispatchDouble.install()
      write_profile_workflow!(ctx)
      plan = issue("issue-profile-plan", "MT-PROFILE-3", %{labels: ["Plan"]})
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [plan])
      file_tickets!([plan])

      orchestrator_name = Module.concat(__MODULE__, :PlanDispatchOrchestrator)
      {:ok, pid} = Orchestrator.start_link(name: orchestrator_name)

      on_exit(fn -> stop_process(pid) end)

      {plan_run, log} =
        with_log(fn ->
          send(pid, :run_poll_cycle)
          assert_receive {:host_dispatched, _run_id, %{issue_id: "issue-profile-plan"}, :implementation, _opts}, 10_000
          wait_for_run("issue-profile-plan")
        end)

      assert log =~ ~r/Dispatching issue to agent: issue_id=issue-profile-plan .* run_kind=implementation model=claude-opus-5-5 effort=medium/
      assert %{run_kind: "implementation", effort: "medium"} = plan_run
    end

    test "names the PR comment a review_feedback run answers, and sends the run to a host", ctx do
      SymphonyElixir.HostDispatchDouble.install()
      write_profile_workflow!(ctx)
      issue = issue("issue-profile-review", "MT-PROFILE-3", %{state: "In Progress"})
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])
      file_tickets!([issue])

      :ok =
        RunStore.put_pr_review(%{
          repo_key: Config.repo_key!(),
          issue_id: issue.id,
          issue_identifier: issue.identifier,
          pr_url: "https://github.com/example/repo/pull/3",
          status: "rework_requested",
          pending_reviewer_comments: [
            %{id: "c-1", kind: "comment", author: "reviewer", body: "\nRename this helper.\nIt reads oddly.", created_at: ~U[2026-10-04 04:30:00Z]}
          ]
        })

      orchestrator_name = Module.concat(__MODULE__, :ReviewFeedbackOrchestrator)
      {:ok, pid} = Orchestrator.start_link(name: orchestrator_name)

      on_exit(fn -> stop_process(pid) end)

      log =
        capture_log(fn ->
          send(pid, :run_poll_cycle)
          assert_receive {:host_dispatched, _run_id, %{issue_id: "issue-profile-review"}, :review_feedback, _opts}, 10_000
          wait_for_run("issue-profile-review")
        end)

      assert log =~
               ~s(run_kind=review_feedback model=claude-opus-5-5 effort=medium trigger_comment_id=c-1 trigger_comment_author=reviewer trigger_comment="Rename this helper." pending_comments=1)
    end
  end

  describe "AgentRunner.run/3" do
    test "a run with no profile of its kind gets the agent effort, and a continuation turn keeps the run's profile", ctx do
      write_profile_workflow!(ctx, max_turns: 2, agent_run_profiles: %{})
      workspace = Path.join([ctx.test_root, "workspaces", "MT-CONT"])
      File.mkdir_p!(workspace)
      run_issue = issue("issue-continuation", "MT-CONT", %{state: "In Progress"})

      put_ticket_phase(Config.repo_key!(), run_issue.id, "In Progress")
      gate = ctx.argv_trace <> ".gate"
      File.write!(gate, "")
      on_exit(fn -> SymphonyElixir.RunStore.delete_ticket_state("issue-continuation") end)

      run = Task.async(fn -> AgentRunner.run(on_ticket_record(run_issue), nil, run_profile: local_run_profile(), workspace_path: workspace) end)

      # A config edit mid-run does not change the profile of the running run.
      assert [_first] = wait_for_argv_lines(ctx.argv_trace, 1)
      write_profile_workflow!(ctx, max_turns: 2, agent_run_profiles: %{}, agent_effort: "low")
      File.rm!(gate)

      assert :ok = Task.await(run, 30_000)
      assert [first, second] = argv_lines(ctx.argv_trace)
      assert String.ends_with?(first, "--print --model claude-opus-5-5 --effort medium")
      assert String.ends_with?(second, "--print --model claude-opus-5-5 --effort medium")
    end

    # A Backlog move closed the ticket's pull request; moving it back to QA must not start a run on
    # a workspace built from the base branch.
    test "a QA ticket whose pull request is closed is held before any run starts", ctx do
      write_profile_workflow!(ctx)
      workspace = Path.join([ctx.test_root, "workspaces", "MT-QA-CLOSED"])
      run_issue = issue("issue-qa-closed", "MT-QA-CLOSED", %{state: "QA"})
      repo_key = Config.repo_key!()
      pr_url = "https://github.com/acme/repo/pull/512"
      Application.put_env(:symphony_elixir, :qa_verification_recipient, self())
      Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

      :ok = SymphonyElixir.TicketPullRequest.put(repo_key, "issue-qa-closed", %{pr_url: pr_url})
      :ok = SymphonyElixir.TicketPullRequest.mark_finished(repo_key, pr_url, "closed")

      on_exit(fn ->
        Application.delete_env(:symphony_elixir, :qa_verification_recipient)
        Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
        SymphonyElixir.RunStore.delete_ticket_state("issue-qa-closed")
      end)

      assert :ok =
               AgentRunner.run(on_ticket_record(run_issue), self(),
                 workspace_path: workspace,
                 qa_verification: FakeQaVerification
               )

      refute_received {:qa_verification, _issue, _workspace, _opts}
      assert_received {:memory_tracker_comment, "issue-qa-closed", request}
      assert request =~ "PR #512 closed"
      assert SymphonyElixir.Questions.deciding({:ticket, repo_key, "issue-qa-closed"})
      refute File.exists?(workspace)
      assert argv_lines(ctx.argv_trace) == []
    end

    test "a closed pull request whose decision request cannot be posted fails the run", ctx do
      write_profile_workflow!(ctx)
      run_issue = issue("issue-qa-closed-fail", "MT-QA-CLOSED-FAIL", %{state: "Code Review"})
      repo_key = Config.repo_key!()
      pr_url = "https://github.com/acme/repo/pull/513"

      :ok = SymphonyElixir.TicketPullRequest.put(repo_key, "issue-qa-closed-fail", %{pr_url: pr_url})
      :ok = SymphonyElixir.TicketPullRequest.mark_finished(repo_key, pr_url, "closed")
      on_exit(fn -> SymphonyElixir.RunStore.delete_ticket_state("issue-qa-closed-fail") end)

      assert_raise RuntimeError, ~r/closed_pull_request_hold_failed/, fn ->
        AgentRunner.run(on_ticket_record(run_issue), nil, tracker: FailingCommentTracker)
      end

      assert argv_lines(ctx.argv_trace) == []
    end

    test "a QA ticket the QA verification handles starts no agent", ctx do
      write_profile_workflow!(ctx)
      workspace = Path.join([ctx.test_root, "workspaces", "MT-QA"])
      File.mkdir_p!(workspace)
      run_issue = issue("issue-qa", "MT-QA", %{state: "QA"})
      Application.put_env(:symphony_elixir, :qa_verification_recipient, self())
      Application.put_env(:symphony_elixir, :qa_verification_result, :ok)

      on_exit(fn ->
        Application.delete_env(:symphony_elixir, :qa_verification_recipient)
        Application.delete_env(:symphony_elixir, :qa_verification_result)
      end)

      assert :ok =
               AgentRunner.run(on_ticket_record(run_issue), self(),
                 workspace_path: workspace,
                 qa_verification: FakeQaVerification
               )

      assert_received {:qa_verification, %Issue{identifier: "MT-QA"}, ^workspace, opts}
      assert opts[:worker_host] == nil
      assert %Config.Schema{} = opts[:settings]
      on_message = Keyword.fetch!(opts, :on_message)
      on_message.(%{event: :notification})
      assert_received {:codex_worker_update, "issue-qa", %{event: :notification}}
      assert argv_lines(ctx.argv_trace) == []
    end

    test "a QA ticket whose pass goes to a host builds no workspace here, and a usage limit or a host's hold on its run is held as on the Mac",
         ctx do
      write_profile_workflow!(ctx)
      workspace = Path.join([ctx.test_root, "workspaces", "MT-QA-HOST"])
      run_issue = issue("issue-qa-host", "MT-QA-HOST", %{state: "QA"})
      Application.put_env(:symphony_elixir, :qa_verification_recipient, self())
      Application.put_env(:symphony_elixir, :qa_verification_result, :ok)

      on_exit(fn ->
        Application.delete_env(:symphony_elixir, :qa_verification_recipient)
        Application.delete_env(:symphony_elixir, :qa_verification_result)
      end)

      run = fn -> AgentRunner.run(on_ticket_record(run_issue), self(), workspace_path: workspace, qa_verification: FakeQaVerification, qa_on_host: true) end
      assert :ok = run.()

      refute_received {:qa_verification, _issue, _workspace, _opts}
      assert_received {:qa_verification_on_host, %Issue{identifier: "MT-QA-HOST"}, opts}
      assert %Config.Schema{} = opts[:settings]
      assert opts[:host_run_recipient] == self()
      refute opts[:linear_comment_registry]
      opts[:on_message].(%{event: :notification})
      assert_received {:codex_worker_update, "issue-qa-host", %{event: :notification}}
      refute File.exists?(workspace)
      assert argv_lines(ctx.argv_trace) == []

      info = %{provider: "anthropic", scope: :all, source: :rate_limit_event, window: "seven_day", resets_at: nil}
      Application.put_env(:symphony_elixir, :qa_verification_result, {:error, {:usage_limited, info}})
      assert catch_exit(capture_log(run)) == {:usage_limited, info}

      # A pass whose host refuses runs is held, as a coding run's is: the orchestrator holds its ticket.
      held = {:host_held, {:start_refused, "mac-vm", "this host has no runner cache"}}
      Application.put_env(:symphony_elixir, :qa_verification_result, {:error, held})
      assert catch_exit(capture_log(run)) == {:shutdown, held}
    end

    test "a designed epic parent the epic review handles starts no agent", ctx do
      write_profile_workflow!(ctx)
      workspace = Path.join([ctx.test_root, "workspaces", "MT-EPIC"])
      File.mkdir_p!(workspace)

      run_issue =
        %Issue{
          id: "issue-epic",
          identifier: "MT-EPIC",
          title: "Land the epic path",
          state: "Epic Review",
          labels: ["plan"],
          sub_issues: [%{id: "c1", identifier: "MT-EPIC-1", state: "Done"}]
        }

      Application.put_env(:symphony_elixir, :epic_review_recipient, self())
      Application.put_env(:symphony_elixir, :epic_review_result, :ok)

      on_exit(fn ->
        Application.delete_env(:symphony_elixir, :epic_review_recipient)
        Application.delete_env(:symphony_elixir, :epic_review_result)
      end)

      assert :ok =
               AgentRunner.run(on_ticket_record(run_issue), self(),
                 workspace_path: workspace,
                 epic_review: FakeEpicReview
               )

      assert_received {:epic_review, %Issue{identifier: "MT-EPIC"}, ^workspace, opts}
      assert opts[:worker_host] == nil
      assert %Config.Schema{} = opts[:settings]
      on_message = Keyword.fetch!(opts, :on_message)
      on_message.(%{event: :notification})
      assert_received {:codex_worker_update, "issue-epic", %{event: :notification}}
      # The designed epic never reaches an executor turn.
      assert argv_lines(ctx.argv_trace) == []
    end

    test "with no effort or run kind entries, Claude's argv gets runs.default's model and no effort", ctx do
      write_profile_workflow!(ctx, agent_model: nil, agent_effort: nil, agent_run_profiles: nil)
      workspace = Path.join([ctx.test_root, "workspaces", "MT-PLAIN"])
      File.mkdir_p!(workspace)
      run_issue = issue("issue-plain", "MT-PLAIN", %{state: "In Progress"})

      assert :ok =
               AgentRunner.run(on_ticket_record(run_issue), nil, run_profile: local_run_profile(), workspace_path: workspace)

      assert [argv] = argv_lines(ctx.argv_trace)
      assert String.ends_with?(argv, "--plugin-dir #{plugin_dir_from(argv)} --exclude-dynamic-system-prompt-sections --verbose --output-format stream-json --print --model claude-test")
      refute argv =~ "--effort"
    end
  end

  describe "Codex harness" do
    test "applies the run profile as codex config overrides and warns only about effort", ctx do
      fake_codex = Path.join(ctx.test_root, "fake-codex")

      File.write!(fake_codex, """
      #!/bin/sh
      printf '%s\\n' "$*" >> "#{ctx.argv_trace}"
      exit 3
      """)

      File.chmod!(fake_codex, 0o755)
      write_profile_workflow!(ctx, agent_kind: "codex", agent_command: fake_codex <> " app-server")
      workspace = Path.join([ctx.test_root, "workspaces", "app", "MT-CODEX"])
      File.mkdir_p!(workspace)
      run_issue = issue("issue-codex", "MT-CODEX")

      {result, log} =
        with_log(fn ->
          CodexAppServer.start_session(workspace,
            issue: run_issue,
            run_profile: %{kind: :implementation, model: "kimi-k3", effort: nil, provider: "opencode-go"}
          )
        end)

      assert {:error, reason} = result

      argv =
        Enum.find_value(1..50, fn _ ->
          Process.sleep(100)

          case argv_lines(ctx.argv_trace) do
            [line | _] -> line
            [] -> nil
          end
        end)

      assert argv != nil, "the fake codex never started; start reason: #{inspect(reason, pretty: true, limit: 25)}"
      assert argv =~ ~s(model="kimi-k3")
      assert argv =~ "model_provider=opencode-go"
      assert argv =~ ~s(model_providers.opencode-go.base_url="https://opencode.ai/inference/go/openai/v1")
      assert argv =~ ~s(model_providers.opencode-go.env_key="OPENCODE_API_KEY")
      assert argv =~ ~s(model_providers.opencode-go.wire_api="responses")
      refute log =~ "effort is not applied"

      log =
        capture_log(fn ->
          assert {:error, _reason} =
                   CodexAppServer.start_session(workspace,
                     issue: run_issue,
                     run_profile: %{kind: :implementation, model: "gpt-test", effort: "high", provider: "openai"}
                   )
        end)

      assert log =~ "A run's effort is not applied on the codex harness; set model_reasoning_effort in execution.harnesses.codex.command"
      refute log =~ "Ignoring agent.model"
    end
  end

  defp plugin_dir_from(argv) do
    [_, plugin_dir] = Regex.run(~r/--plugin-dir (\S+)/, argv)
    plugin_dir
  end
end
