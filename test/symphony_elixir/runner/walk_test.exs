defmodule SymphonyElixir.Runner.WalkTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{AgentProcesses, HeavyStepsAgent, McpServer, PhaseSteps, PromptBuilder, RepoManifest, StepList}
  alias SymphonyElixir.Artifacts.Transcript
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Conductor
  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.Harnesses.ToolSession
  alias SymphonyElixir.Infrastructure.CommandStream
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.RemoteRuns.{Control, Report, SteppedQa, TicketContext}
  alias SymphonyElixir.Runner.{Answers, ControlSocket, Prepare, QaEvidence, ReportBuffer, RunApiClient}
  alias SymphonyElixir.Runner.{Runtimes, SecretRedaction, Steers, UiSessions, Walk}
  alias SymphonyElixir.TestSupport.ReviewTrace
  alias SymphonyElixir.TicketEvents.{Event, VerdictFacts}
  alias SymphonyElixir.UiDriver.FakeAdapter
  alias SymphonyElixir.UiDriver.FakeAdapter.FixtureApp
  alias SymphonyElixir.UiDriver.Session
  alias SymphonyElixir.Workspace

  # A harness that runs no agent: each turn calls the test's `script` with the prompt, the session's
  # options (the forwarded tools among them) and the turn's.
  defmodule FakeHarness do
    def start_session(workspace, options) do
      case options[:start] do
        nil -> {:ok, %{workspace: workspace, options: options}}
        start -> with :ok <- start.(), do: {:ok, %{workspace: workspace, options: options}}
      end
    end

    def run_turn(session, prompt, _issue, turn_options) do
      send(session.options[:test], {:turn, step_of(prompt), turn_options[:resume_session_id], prompt})
      session.options[:script].(step_of(prompt), prompt, session, turn_options)
    end

    def stop_session(_session), do: :ok

    defp step_of(prompt), do: prompt |> then(&Regex.run(~r/This turn is the `([a-z0-9_]+)` step/, &1)) |> List.last()
  end

  # The host agent's desktop socket, where HomeTests.testDrag fails on any code.
  defmodule FakeDesktop do
    @behaviour Plug

    def init(test), do: test

    def call(conn, test) do
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      %{"cwd" => cwd, "argv" => argv} = Jason.decode!(raw)
      send(test, {:desktop_job, cwd})
      send(test, {:desktop_argv, argv})

      # The suite passes once the code says it is fixed.
      {output, status} =
        if File.read(Path.join(cwd, "a.swift")) == {:ok, "fixed\n"},
          do: {"Test Case '-[SymphonyE2ETests.HomeTests testDrag]' passed (0.1 seconds).\n\t Executed 1 test, with 0 failures (0 unexpected) in 0.1 (0.1) seconds\n** TEST EXECUTE SUCCEEDED **\n", 0},
          else: {"\t Executed 4 tests, with 1 failure (0 unexpected) in 2.3 (2.3) seconds\nFailing tests:\n\tHomeTests.testDrag()\n\n** TEST EXECUTE FAILED **\n", 65}

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{output: output, status: status}))
    end
  end

  setup do
    unique = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "runner-walk-#{unique}")
    on_exit(fn -> File.rm_rf(root) end)

    origin = Path.join(root, "origin.git")
    seed = Path.join(root, "seed")
    File.mkdir_p!(seed)
    git!(root, ["init", "-q", "--bare", "-b", "main", origin])
    git!(seed, ["init", "-q", "-b", "main"])
    File.write!(Path.join(seed, "README.md"), "base\n")
    File.mkdir_p!(Path.join(seed, "fixtures/shop"))
    File.write!(Path.join(seed, "fixtures/shop/orders.json"), "[]\n")
    commit!(seed, "base")
    git!(seed, ["push", "-q", origin, "main"])
    base_commit = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()

    names = %{buffer: :"walk_buffer_#{unique}", client: :"walk_client_#{unique}", answers: :"walk_answers_#{unique}", steers: :"walk_steers_#{unique}", socket: :"walk_socket_#{unique}"}
    {:ok, walker} = Agent.start_link(fn -> nil end)
    {:ok, questions} = Agent.start_link(fn -> 0 end)
    test = self()

    start_supervised!({ReportBuffer, directory: Path.join(root, "buffer"), name: names.buffer, on_append: fn -> RunApiClient.flush(names.client) end}, id: names.buffer)

    start_supervised!(
      {RunApiClient,
       name: names.client,
       buffer: names.buffer,
       api_url: "https://symphony.test/run-api/run-1",
       run_token: fn -> "token" end,
       on_stop: fn _reason -> :ok end,
       req_options: [plug: &run_api(&1, test, questions)]},
      id: names.client
    )

    start_supervised!({Answers, name: names.answers}, id: names.answers)
    start_supervised!({Steers, name: names.steers}, id: names.steers)
    control = Path.join(System.tmp_dir!(), "symphony-walk-#{unique}.sock")

    start_supervised!(
      {ControlSocket,
       path: control,
       name: names.socket,
       on_answer: &Answers.deliver(&1, &2, names.answers),
       on_steer: &Steers.deliver(&1, &2, names.steers),
       on_stop: fn -> Walk.stop(Agent.get(walker, & &1)) end,
       on_cancel: fn -> :ok end},
      id: names.socket
    )

    manifest = %{"version" => 5, "status" => "mapped", "facts_hash" => "0000000000000000", "products" => [], "toolchain" => %{"host" => "linux"}}

    spec = %{
      "run_id" => "run-1",
      "kind" => "implementation",
      # In two parts, as the Claude harness gets it: the first goes out as the system prompt.
      "prompt" => PromptBuilder.two_parts("Rules every ticket shares.", "Change the README."),
      "ticket" => %{"repo_key" => "repo", "issue_id" => "issue-1", "identifier" => "TP-1"},
      "repo" => %{"git_url" => origin, "base_commit" => base_commit, "branch" => "tp-1-change"},
      "manifest" => manifest,
      "steps" => encoded_steps(:implementation, manifest),
      "session" => %{"resume_id" => nil},
      "context" => nil
    }

    %{root: root, origin: origin, workspace: Path.join(root, "workspace"), names: names, walker: walker, control: control, spec: spec}
  end

  test "the agent of every step is told of the files attached to the ticket, where the runner put them", context do
    sha256 = :sha256 |> :crypto.hash("<html>") |> Base.encode16(case: :lower)
    attached = [%{"name" => "prototype", "about" => "The design to build.", "from" => "TP-9", "files" => [%{"path" => "index.html", "sha256" => sha256, "bytes" => 6}]}]
    download = fn ^sha256, path -> File.write(path, "<html>") end

    script = fn
      "code", prompt, session, _turn_options ->
        [_whole, folder] = Regex.run(~r/They are in `([^`]+)\/`/, prompt)
        send(session.options[:test], {:read, File.read(Path.join(folder, "prototype/index.html"))})
        File.write!(Path.join(session.workspace, "README.md"), "changed\n")
        commit!(session.workspace, "change")
        record_step(session, "code", %{outcome: "passed"})
        {:ok, %{}}

      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})
        {:ok, %{}}
    end

    options = context |> walk_options(script) |> Keyword.put(:ticket_file_download, download)
    assert {:done, :handed_off} = Walk.run(Map.put(context.spec, "ticket_files", attached), options)
    assert_received {:turn, "code", nil, prompt}
    assert prompt =~ "- `prototype` (from TP-9): The design to build.\n  `prototype/index.html`"
    assert_received {:read, {:ok, "<html>"}}
    assert_received {:turn, "handoff", _resume_id, handoff_prompt}
    assert handoff_prompt =~ "## Files attached to this ticket"
  end

  test "a rework's code step is told what Code Review asked for, from the ticket's history the spec carries", context do
    issue_id = "issue-walk-review-#{System.unique_integer([:positive])}"
    on_exit(fn -> SymphonyElixir.RunStore.delete_ticket_state(issue_id) end)
    :ok = SymphonyElixir.RunStore.put_ticket_state(%{repo_key: "repo", issue_id: issue_id, issue_identifier: "TP-1", phase: "Rework"})
    finding = %{summary: "The error path is untested.", file: "README.md", line_range: %{start: 1, end: 1}, quoted_snippet: "base", suggested_fix: "Test it."}
    facts = VerdictFacts.review(%{findings: [finding], trace: ReviewTrace.parsed(ReviewTrace.trace_with_gap())})
    :ok = SymphonyElixir.TicketSignals.record_verdict("repo", issue_id, "code_review", "abc1234", "request_changes", %{}, facts: facts)
    [%{seq: seq}] = SymphonyElixir.RunStore.list_ticket_events(issue_id, types: ["verdict.recorded"])

    ticket = %{"repo_key" => "repo", "issue_id" => issue_id, "identifier" => "TP-1"}
    history = TicketContext.gather(%{repo_key: "repo", issue_id: issue_id}, :rework, run_id: "run-1", phase: "Rework")
    carried = history |> TicketContext.encode() |> Jason.encode!() |> Jason.decode!()
    spec = Map.merge(context.spec, %{"kind" => "rework", "ticket" => ticket, "steps" => encoded_steps(:rework, context.spec["manifest"]), "context" => carried})

    script = fn
      "code", _prompt, session, _turn_options ->
        File.write!(Path.join(session.workspace, "README.md"), "changed\n")
        commit!(session.workspace, "change")
        record_step(session, "code", %{outcome: "passed"})

      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})
    end

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
    assert_received {:turn, "code", nil, prompt}
    assert prompt =~ "Code Review asked for these changes."
    assert prompt =~ "- [r#{seq}f1] The error path is untested. (README.md:1-1) Suggested fix: Test it."
    assert prompt =~ "- [r#{seq}g1] The runner never gets the key. Suggested fix: Grant the key at dispatch."
    assert_received {:turn, "handoff", _resume_id, handoff_prompt}
    refute handoff_prompt =~ "Code Review asked for these changes."
  end

  test "a rework's code step ends only once the item the Conductor recorded for it is answered, on Symphony's record", context do
    issue_id = "issue-walk-items-#{System.unique_integer([:positive])}"
    :ok = SymphonyElixir.RunStore.put_ticket_state(%{repo_key: "default", issue_id: issue_id, issue_identifier: "TP-1", phase: "Rework"})
    Application.put_env(:symphony_elixir, :walk_test_ledger, %{issue_id: issue_id, run_kind: "rework"})

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :walk_test_ledger)
      SymphonyElixir.RunStore.delete_ticket_state(issue_id)
    end)

    {:ok, _items} = SymphonyElixir.TicketItems.record("default", issue_id, [%{run_kind: "rework", text: "Keep the old column."}], "after_qa_fail")
    spec = Map.merge(context.spec, %{"kind" => "rework", "steps" => encoded_steps(:rework, context.spec["manifest"])})
    answer = %{"item_id" => "i1", "answer" => "The old column stays.", "evidence" => "README.md:1"}

    script = fn
      "code", _prompt, session, _turn_options ->
        File.write!(Path.join(session.workspace, "README.md"), "changed\n")
        commit!(session.workspace, "change")
        code_passed = %{"type" => "step.completed", "payload" => %{step_id: "code", mode: "delegated", title: "code", outcome: "passed"}}
        refused = session.options[:forward_tool].("ticket_record", code_passed)
        send(session.options[:test], {:code_end_refused, refused})
        send(session.options[:test], {:items, session.options[:forward_tool].("ticket_items", %{})})
        %{"success" => true} = session.options[:forward_tool].("ticket_record", %{"type" => "item.answered", "payload" => answer})
        record_step(session, "code", %{outcome: "passed"})

      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})
    end

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
    assert_received {:code_end_refused, %{"success" => false, "output" => refusal}}
    assert %{"error" => %{"reason" => "items_open", "open" => ["i1"]}} = Jason.decode!(refusal)
    assert_received {:items, %{"success" => true, "output" => items}}
    assert %{"open" => ["i1"], "items" => [%{"text" => "Keep the old column."}]} = Jason.decode!(items)
    assert [%{id: "i1", state: :answered}] = SymphonyElixir.TicketItems.list(issue_id)
  end

  describe "a CI Fix run" do
    setup context do
      ran = Path.join(context.root, "ran")
      runner = &%{"name" => &1, "test_files" => ["#{&1}/*.sh"], "run" => &2, "tool" => "shell", "source" => "test"}
      gallery = runner.("gallery", "sh gallery/run.sh {files}")
      unit = Map.put(runner.("unit", "sh unit/run.sh {files}"), "related", "touch related-ran")
      wider = [%{"run" => "touch wider-ran", "when" => ["**"], "source" => "test"}]
      ci = [%{"name" => "gallery", "boxes" => ["tests"], "test_runners" => ["gallery"], "source" => "ci.yml"}]
      manifest = %{"version" => 7, "status" => "empty", "toolchain" => %{"host" => "linux", "tests" => [gallery, unit], "wider" => wider}, "ci" => ci}
      spec = Map.merge(context.spec, %{"kind" => "ci_fix", "manifest" => manifest, "steps" => encoded_steps(:ci_fix, manifest)})

      script = fn
        "fix", prompt, session, _turn_options ->
          if prompt =~ "The `failed_check` step (The failed check) failed." do
            File.write!(Path.join(session.workspace, "fixed.txt"), "")
          else
            for {folder, ends} <- [{"gallery", "test -e fixed.txt"}, {"unit", "true"}] do
              File.mkdir_p!(Path.join(session.workspace, folder))
              File.write!(Path.join([session.workspace, folder, "run.sh"]), "echo #{folder} >>#{ran}; #{ends}\n")
            end
          end

          File.write!(Path.join(session.workspace, "README.md"), "changed\n")
          commit!(session.workspace, "fix")
          record_step(session, "fix", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      %{spec: spec, script: script, ran: ran}
    end

    defp step_ends(context) do
      for %{"type" => "step.completed", "payload" => %{"mode" => "machine"} = payload} <- ReportBuffer.journal(context.names.buffer),
          do: {payload["step_id"], payload["outcome"], payload["reason"]}
    end

    test "runs the test runner of the check that failed on GitHub until it passes, then its changed tests, and leaves the rest to CI", context do
      failure = %{"commit_sha" => "abc1234", "pr_url" => nil, "failed_checks" => [%{"name" => "gallery", "job_id" => nil, "error" => "not read"}]}
      assert run_walk(put_in(context.spec["ci_failure"], failure), context.script) == {:done, :handed_off}

      ends = step_ends(context)
      assert for({"failed_check", outcome, _reason} <- ends, do: outcome) == ["failed", "passed"]
      assert for({id, "skipped", "a CI Fix run tests only what failed on GitHub" <> _rest} <- ends, do: id) == ~w(tests_related tests_wider)
      # The gallery failed, then passed on the fix: the changed tests, on that same commit, run only the unit's file.
      assert File.read!(context.ran) == "gallery\ngallery\nunit\n"
    end

    # The branch and the base branch each change `src/conflicted.txt`; the branch alone changes `src/mine.txt`. The
    # agent merges the base branch and settles both conflicts as it has them: the branch no longer changes those files.
    # `conflict_head` is the head the conflict was found on, the branch's by default.
    defp run_conflict(context, kind, conflict_head \\ nil) do
      seed = Path.join(context.root, "seed")

      write = fn files ->
        for {file, text} <- files do
          File.mkdir_p!(Path.dirname(Path.join(seed, file)))
          File.write!(Path.join(seed, file), text)
        end

        commit!(seed, "change")
      end

      git!(seed, ["checkout", "-q", "-b", "tp-1-change"])
      write.(%{"src/conflicted.txt" => "mine", "src/mine.txt" => "mine", "unit/a.sh" => "mine"})
      git!(seed, ["push", "-q", context.origin, "tp-1-change"])
      head = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()
      git!(seed, ["checkout", "-q", "main"])
      runs = &"echo #{&1} $@ >>#{context.ran}\n"
      write.(%{"src/conflicted.txt" => "main", "unit/a.sh" => "main", "unit/run.sh" => runs.("unit"), "related.sh" => runs.("related")})
      git!(seed, ["push", "-q", context.origin, "main"])

      unit = %{"name" => "unit", "test_files" => ["unit/a.sh"], "run" => "sh unit/run.sh {files}", "related" => "sh related.sh {sources}", "tool" => "shell", "source" => "test"}
      wider = [%{"run" => "touch wider-ran", "when" => ["**"], "source" => "test"}]
      manifest = %{"version" => 7, "status" => "empty", "toolchain" => %{"host" => "linux", "tests" => [unit], "wider" => wider}}
      {:ok, parsed} = RepoManifest.from_document(manifest)
      steps = :ci_fix |> StepList.steps(parsed, conflict?: true) |> Enum.map(&Map.from_struct/1) |> Jason.encode!() |> Jason.decode!()

      spec =
        Map.merge(context.spec, %{
          "kind" => kind,
          "manifest" => manifest,
          "steps" => steps,
          "repo" => Map.put(context.spec["repo"], "base_branch", "main"),
          "pr_conflict" => %{"head_sha" => conflict_head || head, "base_ref" => "main"}
        })

      script = fn
        "fix", _prompt, session, _turn_options ->
          System.cmd("git", ["merge", "-q", "origin/main"], cd: session.workspace, stderr_to_stdout: true)
          git!(session.workspace, ["checkout", "-q", "--theirs", "src/conflicted.txt", "unit/a.sh"])
          commit!(session.workspace, "merge main")
          record_step(session, "fix", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
      step_ends(context)
    end

    test "sent for a merge conflict tests the files that conflicted, the test files among them, and nothing else the branch changes", context do
      ends = run_conflict(context, "ci_fix")

      assert {"failed_check", "skipped", "the run was sent for a merge conflict, and no check failed on GitHub for it"} in ends
      assert Enum.any?(ends, &match?({"tests_wider", "skipped", "a CI Fix run for a merge conflict tests only the files that conflicted" <> _rest}, &1))
      assert File.read!(context.ran) == "unit unit/a.sh\nrelated src/conflicted.txt\n"
    end

    test "sent for a merge conflict whose files cannot be known runs the related tests of the whole branch", context do
      run_conflict(context, "ci_fix", String.duplicate("0", 40))
      assert File.read!(context.ran) == "related src/mine.txt\n"
    end

    test "is the only kind a pull request's conflict narrows the tests of", context do
      run_conflict(context, "rework")
      assert File.read!(context.ran) == "related src/mine.txt\n"
    end
  end

  test "a commit's build is made while the run goes on, from the commit alone", context do
    built = Path.join(context.root, "built")
    build = %{"name" => "site", "run" => "cat README.md > '#{built}.new' && mv '#{built}.new' '#{built}'", "artifact" => "dist", "source" => "Makefile"}
    web = %{"id" => "web", "kind" => "client", "platforms" => ["web"], "paths" => ["README.md"], "delivery" => "deploy", "app" => %{"builds" => [build]}}
    manifest = %{"version" => 7, "status" => "empty", "toolchain" => %{}, "parts" => [web]}
    spec = Map.merge(context.spec, %{"manifest" => manifest, "steps" => encoded_steps(:implementation, manifest)})

    script = fn
      "code", _prompt, session, _turn_options ->
        File.write!(Path.join(session.workspace, "README.md"), "changed\n")
        commit!(session.workspace, "change")
        record_step(session, "code", %{outcome: "passed"})

      "handoff", _prompt, session, _turn_options ->
        assert wait_for(fn -> File.exists?(built) end)
        record_step(session, "handoff", %{outcome: "passed"})
    end

    context = Map.merge(context, %{spec: spec, commit_builds_options: [stored?: true]})
    assert run_walk(context, script) == {:done, :handed_off}
    assert File.read!(built) == "changed\n"
  end

  test "an agent's question blocks the walk until its answer comes on the socket; the walk then goes on to handoff", context do
    script = fn
      "code", prompt, session, turn_options ->
        if prompt =~ "Answer: Use A" do
          # The repository's pre-push hook never runs at the handoff push: it would run with the runner's environment.
          hook = Path.join(session.workspace, ".git/hooks/pre-push")
          File.write!(hook, "#!/bin/sh\necho hook ran >&2\nexit 1\n")
          File.chmod!(hook, 0o755)
          File.write!(Path.join(session.workspace, "README.md"), "changed\n")
          commit!(session.workspace, "change")
          record_step(session, "code", %{outcome: "passed"})
        else
          turn_options[:on_message].(%{event: :session_started, session_id: "session-1"})
          # The agent's session file, which the run's saved work carries.
          session_file = Transcript.session_path(:claude, session.workspace, "session-1")
          File.mkdir_p!(Path.dirname(session_file))
          File.write!(session_file, ~s({"type":"user"}\n))
          turn_options[:on_message].(%{event: :notification, message: "thinking"})
          # The harness streams tuples; the walk reports each count the agent's usage reads as.
          turn_options[:on_message].({:session_started, "session-1"})
          counted = %{input_tokens: 9, uncached_input_tokens: 9, output_tokens: 2, usage_series: 5, other: "dropped"}
          turn_options[:on_message].({:token_usage, counted})
          turn_options[:on_message].({:turn_completed, %{input_tokens: 9, output_tokens: 2, usage_series: 5}})
          turn_options[:on_message].({:agent_text, "Writing the change."})
          turn_options[:on_message].({:tool_use, "Edit", %{"file_path" => "lib/a.ex"}})
          turn_options[:on_message].({:tool_result, String.duplicate("x", 5_000), :failed})
          %{"output" => asked} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
          record_step(session, "code", %{outcome: "paused", question_id: Jason.decode!(asked)["question_id"]})
        end

      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})
    end

    projects = Path.join(context.root, "claude-projects")
    Application.put_env(:symphony_elixir, :claude_projects_dir, projects)
    on_exit(fn -> Application.delete_env(:symphony_elixir, :claude_projects_dir) end)
    context = put_in(context.spec["subject"], %{"type" => "ticket", "issue_id" => "issue-1"})
    task = start_walk(context, script)

    assert_receive {:turn, "code", nil, code_prompt}, 5_000
    assert code_prompt =~ "This turn is the `code` step (Write the code) of the run's step list."
    assert code_prompt =~ "The run's `handoff` step pushes the branch and opens the pull request, after the checks: in this step, commit your work and end the step."
    assert_receive {:question, %{"step_id" => "code", "question" => "Which wording?"}}, 5_000
    refute Task.yield(task, 200)

    send_line(context.control, %{type: "answer", question_id: "q-1", answer: %{text: "Use A", option: 1, label: "A"}})

    assert_receive {:turn, "code", "session-1", prompt}, 5_000
    assert prompt =~ "Answer: Use A"
    refute prompt =~ "already pushed"
    assert prompt =~ "never run git push"
    assert_receive {:turn, "handoff", "session-1", handoff_prompt}, 10_000
    assert handoff_prompt =~ "Symphony has already pushed the branch tp-1-change to GitHub"
    assert Task.await(task, 10_000) == {:done, :handed_off}

    head = context.workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()
    assert context.origin |> git!(["rev-parse", "refs/heads/tp-1-change"]) |> String.trim() == head

    journal = ReportBuffer.journal(context.names.buffer)
    types = journal |> Enum.map(& &1["type"]) |> Enum.uniq()
    assert Enum.all?(types, &(&1 in Report.reportable_types()))
    assert %{"payload" => %{"kind" => "session", "data" => %{"session_id" => "session-1"}}} = Enum.find(journal, &(&1["type"] == "agent.event"))

    assert [%{"payload" => %{"event" => "token_count", "usage" => %{"output_tokens" => 2, "usage_series" => 5} = counted}}, %{"payload" => %{"event" => "turn_completed"}}] =
             Enum.filter(journal, &(&1["type"] == "agent.usage"))

    refute Map.has_key?(counted, "other")

    # What the agent said and did, for the run's live lines: the session, its message, a call and its result, cut short.
    activity = journal |> Enum.filter(&(&1["type"] == "agent.activity")) |> Enum.map(& &1["payload"])
    assert [%{"event" => "session_started", "session_id" => "session-1"} | _] = activity
    assert %{"event" => "agent_text", "text" => "Writing the change.", "at" => at} = Enum.find(activity, &(&1["event"] == "agent_text"))
    assert {:ok, _at, 0} = DateTime.from_iso8601(at)
    assert %{"tool" => "Edit", "file" => "lib/a.ex"} = Enum.find(activity, &(&1["event"] == "tool_use"))
    assert %{"failed" => true, "text" => result} = Enum.find(activity, &(&1["event"] == "tool_result"))
    assert String.length(result) == 4_000
    assert %{"payload" => %{"outcome" => "passed", "head" => ^head, "workspace" => workspace}} = List.last(journal)
    assert %{"head" => ^head, "pushed_head" => ^head, "clean" => true, "unpushed_commits" => 0, "took_base" => false} = workspace
    assert is_binary(workspace["start_head"]) and workspace["start_head"] != head
    assert Enum.count(journal, &(&1["type"] == "run.finished")) == 1
    assert Enum.any?(journal, &(&1["type"] == "run.prepared"))

    # Its work is saved before its end is reported: all of it was pushed, so the session file alone, sent
    # with its SHA-256.
    assert_receive {:saved_piece, "session.jsonl", sha256, ~s({"type":"user"}\n)}
    # Then the session goes whole, for the ticket to keep once the saved work is gone.
    assert [%{"type" => "work.saved"}, %{"type" => "agent.event", "artifact" => session} = sent, %{"type" => "run.finished"}] = Enum.take(journal, -3)
    assert %{"kind" => "transcript", "data" => %{"session_id" => "session-1", "run_ids" => ["run-1"], "part" => 1, "parts" => 1}} = sent["payload"]
    assert Base.decode64!(session) == ~s({"type":"user"}\n)

    assert %{"payload" => %{"head" => ^head, "session_id" => "session-1", "pieces" => [%{"name" => "session.jsonl", "sha256" => ^sha256}]}} =
             Enum.find(journal, &(&1["type"] == "work.saved"))
  end

  test "a ticket's run whose work cannot be saved says why on the ticket, and still reports its end", context do
    script = fn
      "code", _prompt, session, turn_options ->
        turn_options[:on_message].(%{event: :session_started, session_id: "session-2"})
        session_file = Transcript.session_path(:claude, session.workspace, "session-2")
        File.mkdir_p!(Path.dirname(session_file))
        File.write!(session_file, ~s({"type":"user"}\n))
        File.write!(Path.join(session.workspace, "README.md"), "changed\n")
        commit!(session.workspace, "change")
        record_step(session, "code", %{outcome: "passed"})

      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})
    end

    Application.put_env(:symphony_elixir, :claude_projects_dir, Path.join(context.root, "claude-projects"))
    on_exit(fn -> Application.delete_env(:symphony_elixir, :claude_projects_dir) end)
    context = put_in(context.spec["subject"], %{"type" => "ticket", "issue_id" => "issue-1"})
    options = walk_options(context, script) ++ [save_upload: fn _name, _path, _sha256 -> {:error, :closed} end]

    assert Walk.run(context.spec, options) == {:done, :handed_off}

    journal = ReportBuffer.journal(context.names.buffer)
    assert %{"payload" => %{"error" => "session.jsonl could not be sent: the connection closed before an answer came"}} = Enum.find(journal, &(&1["type"] == "work.save_failed"))
    assert %{"type" => "run.finished", "payload" => %{"outcome" => "passed"}} = List.last(journal)
  end

  describe "a run that loses Symphony" do
    # The tunnel answers 530 while Symphony is away: until `{:for, n}` calls met it, or until it is set back.
    setup context do
      {:ok, symphony} = Agent.start_link(fn -> :there end)
      Application.put_env(:symphony_elixir, :claude_projects_dir, Path.join(context.root, "claude-projects"))
      on_exit(fn -> Application.delete_env(:symphony_elixir, :claude_projects_dir) end)
      %{symphony: symphony, spec: Map.put(context.spec, "subject", %{"type" => "ticket", "issue_id" => "issue-1"})}
    end

    defp restart_client(context, options) do
      test = self()
      {:ok, questions} = Agent.start_link(fn -> 0 end)
      :ok = stop_supervised(context.names.client)

      client = [
        name: context.names.client,
        buffer: context.names.buffer,
        api_url: "https://symphony.test/run-api/run-1",
        run_token: fn -> "token" end,
        on_stop: fn _reason -> :ok end,
        backoff_ms: {1, 4},
        req_options: [plug: &through_tunnel(&1, context.symphony, test, questions)]
      ]

      start_supervised!({RunApiClient, client ++ options}, id: context.names.client)
    end

    defp through_tunnel(conn, symphony, test, questions) do
      # The reports, sent beside the walk's own calls, count for none.
      report? = String.ends_with?(conn.request_path, "/reports")

      answer =
        Agent.get_and_update(symphony, fn
          {:for, 0} -> {:there, :there}
          {:for, n} when not report? -> {:away, {:for, n - 1}}
          {:for, n} -> {:away, {:for, n}}
          state -> {state, state}
        end)

      if answer == :there do
        run_api(conn, test, questions)
      else
        unless report?, do: send(test, {:met_tunnel, conn.request_path})
        Plug.Conn.send_resp(conn, 530, "error code: 1033\n")
      end
    end

    # The agent's session, whose file is part of the work a run saves.
    defp open_session(session, turn_options) do
      turn_options[:on_message].(%{event: :session_started, session_id: "session-2"})
      session_file = Transcript.session_path(:claude, session.workspace, "session-2")
      File.mkdir_p!(Path.dirname(session_file))
      File.write!(session_file, ~s({"type":"user"}\n))
    end

    defp set_symphony(context, state), do: Agent.update(context.symphony, fn _was -> state end)

    defp record_unanswered(session, step_id) do
      payload = %{step_id: step_id, mode: "delegated", title: step_id, outcome: "passed"}
      call = %{"type" => "step.completed", "payload" => payload}
      assert %{"success" => false} = session.options[:forward_tool].("ticket_record", call)
    end

    test "for a while, at a step's record and at its work's save, passes with its work saved and no turn of its agent's lost", context do
      restart_client(context, [])

      script = fn
        "code", _prompt, session, turn_options ->
          open_session(session, turn_options)
          File.write!(Path.join(session.workspace, "README.md"), "changed\n")
          commit!(session.workspace, "change")
          set_symphony(context, {:for, 3})
          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          answer = record_step(session, "handoff", %{outcome: "passed"})
          set_symphony(context, {:for, 3})
          answer
      end

      capture_log(fn -> assert run_walk(context, script) == {:done, :handed_off} end)

      for _call <- 1..3, do: assert_received({:met_tunnel, "/run-api/run-1/tools/ticket_record"})
      assert_received {:saved_piece, _name, _sha256, _bytes}
      assert_received {:turn, "code", _session, _prompt}
      refute_received {:turn, "code", _session, _prompt}

      journal = ReportBuffer.journal(context.names.buffer)
      assert Enum.any?(journal, &(&1["type"] == "work.saved"))
      refute Enum.any?(journal, &(&1["type"] == "work.save_failed"))
      assert %{"type" => "run.finished", "payload" => %{"outcome" => "passed"}} = List.last(journal)
    end

    test "past the wait in a turn runs the turn again, which counts as none without a record", context do
      restart_client(context, unreachable_wait_ms: 0)
      {:ok, turns} = Agent.start_link(fn -> 0 end)

      script = fn
        "code", prompt, session, _turn_options ->
          case Agent.get_and_update(turns, &{&1 + 1, &1 + 1}) do
            1 ->
              set_symphony(context, :away)
              record_unanswered(session, "code")
              set_symphony(context, :there)
              {:ok, %{}}

            2 ->
              assert prompt =~ "Symphony could not be reached in the last turn"
              {:ok, %{}}

            3 ->
              assert prompt =~ "Reminder: the last turn ended without recording"
              record_step(session, "code", %{outcome: "passed"})
          end

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      capture_log(fn -> assert run_walk(context, script) == {:done, :handed_off} end)
    end

    test "for good ends interrupted, not failed: it says why, and saves its work once Symphony is back", context do
      restart_client(context, unreachable_wait_ms: 0)

      script = fn "code", _prompt, session, turn_options ->
        open_session(session, turn_options)
        File.write!(Path.join(session.workspace, "README.md"), "changed\n")
        set_symphony(context, :away)
        record_unanswered(session, "code")
        {:ok, %{}}
      end

      capture_log(fn ->
        walk = start_walk(context, script)
        assert_receive {:met_tunnel, "/run-api/run-1/tools/ticket_record"}, 10_000
        # The step's wait, then the save's, which goes on.
        for _probe <- 1..4, do: assert_receive({:met_tunnel, "/run-api/run-1/path_unlocks"}, 10_000)
        set_symphony(context, :there)
        assert {:interrupted, "code", why} = Task.await(walk, 20_000)
        assert why =~ "could not reach Symphony"
        assert why =~ "The agent did not fail"
      end)

      journal = ReportBuffer.journal(context.names.buffer)
      assert Enum.any?(journal, &(&1["type"] == "work.saved"))
      assert %{"type" => "run.finished", "payload" => %{"outcome" => "stopped", "ended_because" => "symphony_unreachable", "error" => error}} = List.last(journal)
      assert error =~ "could not reach Symphony"
      refute error =~ "without recording how it ended"
      assert_received {:saved_piece, "commits.bundle", _sha256, _bytes}
      # Its work is committed in the clone it goes on from.
      assert git!(context.workspace, ["status", "--porcelain"]) == ""
    end

    test "past the wait in the run's own steps ends interrupted, with no agent's turn on what they could not read", context do
      restart_client(context, unreachable_wait_ms: 0)

      script = fn "code", _prompt, session, turn_options ->
        open_session(session, turn_options)
        File.write!(Path.join(session.workspace, "README.md"), "changed\n")
        answer = record_step(session, "code", %{outcome: "passed"})
        set_symphony(context, :away)
        answer
      end

      capture_log(fn ->
        walk = start_walk(context, script)
        assert_receive {:met_tunnel, "/run-api/run-1/unproved_checks"}, 10_000
        # The end's own wait, to save the work.
        assert_receive {:met_tunnel, "/run-api/run-1/path_unlocks"}, 10_000
        set_symphony(context, :there)
        assert {:interrupted, _step, why} = Task.await(walk, 20_000)
        assert why =~ "could not reach Symphony"
      end)

      assert %{"payload" => %{"ended_because" => "symphony_unreachable"}} = List.last(ReportBuffer.journal(context.names.buffer))
    end

    test "as a step fails ends interrupted too, and a stop then ends the wait for Symphony", context do
      restart_client(context, unreachable_wait_ms: 0)

      script = fn "code", _prompt, session, turn_options ->
        open_session(session, turn_options)
        set_symphony(context, :away)
        record_unanswered(session, "code")
        {:error, :session_gone}
      end

      capture_log(fn ->
        walk = start_walk(context, script)
        for _probe <- 1..3, do: assert_receive({:met_tunnel, "/run-api/run-1/path_unlocks"}, 10_000)
        :ok = Walk.stop(walk.pid)
        assert {:interrupted, "code", why} = Task.await(walk, 20_000)
        assert why =~ "What the code step ended on meanwhile: "
      end)

      journal = ReportBuffer.journal(context.names.buffer)
      assert %{"payload" => %{"error" => error}} = Enum.find(journal, &(&1["type"] == "work.save_failed"))
      assert error =~ "could not be sent: Symphony could not be reached, and the wait for it ran out (last: it answered HTTP 530)"
      assert %{"payload" => %{"ended_because" => "symphony_unreachable"}} = List.last(journal)
    end

    test "past the wait in its last save stays passed, and saves once Symphony is back", context do
      restart_client(context, unreachable_wait_ms: 0)

      script = fn
        "code", _prompt, session, turn_options ->
          open_session(session, turn_options)
          File.write!(Path.join(session.workspace, "README.md"), "changed\n")
          commit!(session.workspace, "change")
          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          answer = record_step(session, "handoff", %{outcome: "passed"})
          set_symphony(context, :away)
          answer
      end

      capture_log(fn ->
        walk = start_walk(context, script)
        assert_receive {:met_tunnel, "/run-api/run-1/saved_work/" <> _name}, 20_000
        assert_receive {:met_tunnel, "/run-api/run-1/path_unlocks"}, 10_000
        set_symphony(context, :there)
        assert Task.await(walk, 20_000) == {:done, :handed_off}
      end)

      journal = ReportBuffer.journal(context.names.buffer)
      assert [%{"type" => "work.saved"}] = Enum.filter(journal, &(&1["type"] in ["work.saved", "work.save_failed"]))
      assert %{"payload" => %{"outcome" => "passed"}} = List.last(journal)
    end
  end

  test "a run that only saves the ticket's work saves the clone and the session as its last run left them, and ends", context do
    # The ticket's last run left a change it did not commit, in a session the spec names.
    git!(context.root, ["clone", "-q", "-b", "main", context.spec["repo"]["git_url"], context.workspace])
    git!(context.workspace, ["checkout", "-q", "-b", "tp-1-change"])
    File.write!(Path.join(context.workspace, "README.md"), "unsaved\n")
    Application.put_env(:symphony_elixir, :claude_projects_dir, Path.join(context.root, "claude-projects"))
    on_exit(fn -> Application.delete_env(:symphony_elixir, :claude_projects_dir) end)
    session_file = Transcript.session_path(:claude, context.workspace, "session-0")
    File.mkdir_p!(Path.dirname(session_file))
    File.write!(session_file, ~s({"type":"user"}\n))

    spec = %{context.spec | "kind" => "save_work", "steps" => [], "manifest" => %{}}
    spec = spec |> Map.put("subject", %{"type" => "ticket", "issue_id" => "issue-1"}) |> Map.put("session", %{"resume_id" => "session-0"})
    # Symphony was never sent the session of an earlier run, which was lost.
    spec = Map.put(spec, "context", %{"unsent_sessions" => [%{"session_id" => "session-0", "run_ids" => ["run-lost"]}]})
    script = fn _step, _prompt, _session, _turn_options -> flunk("a save runs no agent") end

    assert Walk.run(spec, walk_options(context, script)) == {:done, :handed_off}

    assert_receive {:saved_piece, "changes.patch", _sha256, patch}
    assert patch =~ "+unsaved"
    assert_receive {:saved_piece, "session.jsonl", _sha256, ~s({"type":"user"}\n)}
    journal = ReportBuffer.journal(context.names.buffer)
    assert [%{"type" => "work.saved", "payload" => %{"session_id" => "session-0"}}, sent, %{"type" => "run.finished", "payload" => %{"outcome" => "passed"}}] = journal
    assert %{"payload" => %{"kind" => "transcript", "data" => %{"session_id" => "session-0", "run_ids" => ["run-lost"]}}} = sent
  end

  # SY-17: the agent ended its step paused on an id it made up, then asked the question. The walk
  # waits on the question the runner saw it ask, so the answer Symphony sends under that id resumes it.
  test "a step the agent ends paused on an id it made up before asking waits on the question it asked, whose answer resumes it", context do
    script = fn
      "code", prompt, session, _turn_options ->
        if prompt =~ "Answer: Allow" do
          File.write!(Path.join(session.workspace, "README.md"), "changed\n")
          commit!(session.workspace, "change")
          record_step(session, "code", %{outcome: "passed"})
        else
          record_step(session, "code", %{outcome: "paused", question_id: "allow-backend-ci-edit"})
          %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
          {:ok, %{}}
        end

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    task = start_walk(context, script)
    assert_receive {:turn, "code", _session, _asking}, 5_000
    assert_receive {:question, %{"step_id" => "code"}}, 5_000
    refute Task.yield(task, 200)

    send_line(context.control, %{type: "answer", question_id: "q-1", answer: %{text: "Allow", option: 1, label: "A"}})
    assert_receive {:turn, "code", _session, prompt}, 5_000
    assert prompt =~ "Answer: Allow"
    assert Task.await(task, 20_000) == {:done, :handed_off}

    paused = for %{"type" => "step.completed", "payload" => %{"outcome" => "paused"} = payload} <- ReportBuffer.journal(context.names.buffer), do: payload["question_id"]
    assert "q-1" in paused
  end

  test "a turn that asked a question and recorded no end pauses its step on that question, the runner recording the paused end", context do
    script = fn
      "code", prompt, session, _turn_options ->
        if prompt =~ "Answer: Go on" do
          File.write!(Path.join(session.workspace, "README.md"), "changed\n")
          commit!(session.workspace, "change")
          record_step(session, "code", %{outcome: "passed"})
        else
          %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
          {:ok, %{}}
        end

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    task = start_walk(context, script)
    assert_receive {:question, _asked}, 5_000
    refute Task.yield(task, 200)

    assert [%{"step_id" => "code", "question_id" => "q-1"}] =
             for(%{"type" => "step.completed", "payload" => %{"outcome" => "paused"} = payload} <- ReportBuffer.journal(context.names.buffer), do: payload)

    send_line(context.control, %{type: "answer", question_id: "q-1", answer: %{text: "Go on", option: 1, label: "A"}})
    assert Task.await(task, 20_000) == {:done, :handed_off}
  end

  test "a step whose turn asked two questions resumes once both answers came, with each question, the option picked and the words", context do
    script = fn
      "code", prompt, session, _turn_options ->
        if prompt =~ "Answer: " do
          File.write!(Path.join(session.workspace, "README.md"), "changed\n")
          commit!(session.workspace, "change")
          record_step(session, "code", %{outcome: "passed"})
        else
          %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
          %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", put_in(question_arguments(), ["decision", "question"], "Which colour?"))
          record_step(session, "code", %{outcome: "paused", question_id: "q-1"})
        end

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    task = start_walk(context, script)
    assert_receive {:turn, "code", _session, _asking}, 5_000
    assert_receive {:question, _first}, 5_000
    assert_receive {:question, _second}, 5_000

    # The second answer alone resumes nothing.
    send_line(context.control, %{type: "answer", question_id: "q-2", answer: %{text: "Make it green.", option: 2, label: "B", question: "Which colour?"}})
    refute_receive {:turn, "code", _session, _prompt}, 300

    send_line(context.control, %{type: "answer", question_id: "q-1", answer: %{text: "A", option: 1, label: "A", question: "Which wording?"}})
    assert_receive {:turn, "code", _session, prompt}, 5_000
    assert prompt =~ "paused this step on 2 questions"
    assert prompt =~ "Question: Which wording?\n\nAnswer: A"
    assert prompt =~ "Question: Which colour?\n\nPicked: B\n\nAnswer: Make it green."
    assert Task.await(task, 20_000) == {:done, :handed_off}
  end

  test "a question withdrawn while the step waits on it fails the step with why", context do
    script = fn "code", _prompt, session, _turn_options ->
      %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
      record_step(session, "code", %{outcome: "paused", question_id: "q-1"})
    end

    task = start_walk(context, script)
    assert_receive {:question, _asked}, 5_000
    refute Task.yield(task, 200)

    send_line(context.control, %{type: "question_ended", question_id: "q-1", text: "The ticket was cancelled."})
    assert {:failed, "code", reason} = Task.await(task, 10_000)
    assert reason =~ "waited on was withdrawn, so nobody answers it: The ticket was cancelled."
  end

  # SY-31: a grant never reached a run on a host: its sessions denied the path and its prompt never named it.
  test "the ticket's grants reach every turn's session and prompt, and a grant an answer brings reaches the turns after it", context do
    workflow = %{"id" => "D1:WORKFLOW.md", "decision" => "D1", "path" => "WORKFLOW.md", "answer" => "Allow the workflow change"}
    ci = %{"id" => "q-1:.github/workflows/backend-ci.yml", "decision" => "question", "path" => ".github/workflows/backend-ci.yml", "answer" => "Allow"}
    test = self()

    script = fn
      "code", prompt, session, _turn_options ->
        send(test, {:unlocked, session.options[:unlocked_paths], prompt})

        if prompt =~ "Answer: Allow" do
          File.write!(Path.join(session.workspace, "README.md"), "changed\n")
          commit!(session.workspace, "change")
          record_step(session, "code", %{outcome: "passed"})
        else
          %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
          {:ok, %{}}
        end

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    task = start_walk(%{context | spec: Map.put(context.spec, "path_unlocks", [workflow])}, script)
    assert_receive {:unlocked, ["WORKFLOW.md"], first}, 5_000
    assert first =~ "Protected paths unlocked for this run:"
    assert first =~ "- `WORKFLOW.md`, by decision D1"
    refute first =~ "backend-ci.yml"

    assert_receive {:question, _asked}, 5_000
    answer = %{text: "Allow", option: 1, label: "Allow", path_unlocks: [workflow, ci]}
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: answer})

    assert_receive {:unlocked, ["WORKFLOW.md", ".github/workflows/backend-ci.yml"], resumed}, 5_000
    assert resumed =~ "- `.github/workflows/backend-ci.yml`, by a person's answer to a question on this ticket"
    assert Task.await(task, 20_000) == {:done, :handed_off}
  end

  test "a question answered before the turn ended resumes the step at once on that answer, on the host as on the Mac", context do
    on_exit(fn -> Application.delete_env(:symphony_elixir, :walk_test_inline_answer) end)
    Application.put_env(:symphony_elixir, :walk_test_inline_answer, %{"text" => "Use A", "label" => "A", "question" => "Which wording?", "delivery_id" => "q-1"})

    script = fn
      "code", prompt, session, _turn_options ->
        if prompt =~ "Answer: Use A" do
          record_step(session, "code", %{outcome: "passed"})
        else
          %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
          record_step(session, "code", %{outcome: "paused", question_id: "q-1"})
        end

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    assert run_walk(context, script) == {:done, :handed_off}
    assert_received {:turn, "code", _session, _asking}
    assert_received {:turn, "code", _session, resumed}
    assert resumed =~ "Question: Which wording?"
  end

  test "a grant any decision made mid-run reaches the next turn's session and prompt, read from Symphony as it starts", context do
    granted = %{"id" => "D2:WORKFLOW.md", "decision" => "D2", "path" => "WORKFLOW.md", "answer" => "Allow the workflow change"}
    on_exit(fn -> Application.delete_env(:symphony_elixir, :walk_test_grants) end)
    Application.put_env(:symphony_elixir, :walk_test_grants, [])
    test = self()

    script = fn
      "code", prompt, session, _turn_options ->
        send(test, {:unlocked, session.options[:unlocked_paths], prompt})

        if session.options[:unlocked_paths] == [] do
          # Another decision on the ticket grants WORKFLOW.md while this turn runs; the agent ends the turn unrecorded.
          Application.put_env(:symphony_elixir, :walk_test_grants, [granted])
          {:ok, %{}}
        else
          record_step(session, "code", %{outcome: "passed"})
        end

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    task = start_walk(context, script)
    assert_receive {:unlocked, [], _first}, 5_000
    assert_receive {:unlocked, ["WORKFLOW.md"], next}, 5_000
    assert next =~ "- `WORKFLOW.md`, by decision D2"
    assert Task.await(task, 20_000) == {:done, :handed_off}
  end

  test "a step the agent ends paused with no question asked in its turn fails with the plain cause, never waiting", context do
    script = fn "code", _prompt, session, _turn_options -> record_step(session, "code", %{outcome: "paused", question_id: "allow-backend-ci-edit"}) end

    assert {:failed, "code", reason} = run_walk(context, script)
    assert reason =~ "paused on a question, but asked none in its turn"
    refute_received {:question, _asked}
  end

  test "an agent step's transcript rides on its end: a step a turn retried keeps both turns' lines, the next step its own", context do
    projects = Path.join(context.root, "claude-projects")
    previous = Application.get_env(:symphony_elixir, :claude_projects_dir)
    Application.put_env(:symphony_elixir, :claude_projects_dir, projects)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:symphony_elixir, :claude_projects_dir, previous),
        else: Application.delete_env(:symphony_elixir, :claude_projects_dir)
    end)

    say = fn session, text ->
      path = Path.join([projects, String.replace(session.workspace, ~r/[^A-Za-z0-9]/, "-"), "session-t.jsonl"])
      File.mkdir_p!(Path.dirname(path))
      entry = %{type: "assistant", timestamp: "2026-12-10T08:00:00.000Z", message: %{role: "assistant", content: [%{type: "text", text: text}]}}
      File.write!(path, Jason.encode!(entry) <> "\n", [:append])
    end

    script = fn
      "code", prompt, session, turn_options ->
        turn_options[:on_message].(%{event: :session_started, session_id: "session-t"})

        if prompt =~ "Answer: Go on" do
          say.(session, "Changing the README.")
          File.write!(Path.join(session.workspace, "README.md"), "changed\n")
          commit!(session.workspace, "change")
          record_step(session, "code", %{outcome: "passed"})
        else
          say.(session, "Asking first.")
          %{"output" => asked} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
          record_step(session, "code", %{outcome: "paused", question_id: Jason.decode!(asked)["question_id"]})
        end

      step, _prompt, session, _turn_options ->
        say.(session, "Handing off.")
        record_step(session, step, %{outcome: "passed"})
    end

    task = start_walk(context, script)
    assert_receive {:question, _asked}, 5_000
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: %{text: "Go on", option: 1, label: "A"}})
    assert Task.await(task, 20_000) == {:done, :handed_off}

    kept =
      for %{"type" => "step.transcript", "payload" => %{"step_id" => step}, "artifact" => data} <- ReportBuffer.journal(context.names.buffer),
          do: {step, data |> Base.decode64!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!(&1)["text"])}

    assert {"code", ["Asking first."]} in kept
    assert {"code", ["Asking first.", "Changing the README."]} in kept
    assert {"handoff", ["Handing off."]} in kept
  end

  test "a steer that comes down the socket in the run's only code turn is taken by another one, once, before the work is handed off", context do
    script = fn
      "code", prompt, session, _turn_options ->
        guided? = prompt =~ "Guidance from the Conductor"
        File.write!(Path.join(session.workspace, "README.md"), if(guided?, do: "one line\n", else: "changed\n"))
        commit!(session.workspace, "change")

        unless guided? do
          send_line(context.control, %{type: "steer", text: "Keep the README to one line."})
          wait_for_steer(context.names.steers)
        end

        record_step(session, "code", %{outcome: "passed"})

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    task = start_walk(context, script)
    assert_receive {:turn, "code", nil, code_prompt}, 5_000
    refute code_prompt =~ "Guidance from the Conductor"

    assert_receive {:turn, "code", _session, steered_prompt}, 10_000
    # A resumed session keeps its first turn's system prompt, so the steer has to open the message.
    assert {"Rules every ticket shares.", message} = PromptBuilder.split(steered_prompt)
    assert message =~ ~r/\AGuidance from the Conductor/
    assert message =~ "<conductor_guidance>\nKeep the README to one line.\n</conductor_guidance>"
    assert message =~ "Change the README."

    assert Task.await(task, 20_000) == {:done, :handed_off}
    assert git!(context.origin, ["show", "tp-1-change:README.md"]) == "one line\n"
    {:messages, messages} = Process.info(self(), :messages)
    assert ["handoff"] = for({:turn, step, _session, _prompt} <- messages, do: step)
    for {:turn, _later_step, _session, prompt} <- messages, do: refute(prompt =~ "Guidance from the Conductor")
  end

  # MA-93: guidance sent 11 minutes before the call it warned of waited for a turn the run never had.
  test "a steer that comes down the socket while the agent works is read with its next tool's answer, and the work is not sent back for it", context do
    test = self()
    mcp_server = :"walk_mcp_#{System.unique_integer([:positive])}"
    start_supervised!({McpServer, name: mcp_server})

    script = fn
      "code", _prompt, session, _turn_options ->
        send_line(context.control, %{type: "steer", text: "Keep the README to one line."})
        wait_for_steer(context.names.steers)
        send(test, {:too_long, session.options[:take_guidance].(50)})
        for _call <- 1..2, do: send(test, {:tool_answer, call_tool!(session, mcp_server, "list_tests", %{"files" => ["README.md"]})})
        File.write!(Path.join(session.workspace, "README.md"), "one line\n")
        commit!(session.workspace, "change")
        record_step(session, "code", %{outcome: "passed"})

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    assert context |> start_walk(script) |> Task.await(20_000) == {:done, :handed_off}
    # Guidance longer than the taker can show stays for one that can.
    assert_received {:too_long, ""}
    assert_received {:tool_answer, %{"content" => [_answer, %{"text" => guidance}]}}
    assert guidance =~ "Guidance from the Conductor"
    assert guidance =~ "<conductor_guidance>\nKeep the README to one line.\n</conductor_guidance>"
    assert_received {:tool_answer, %{"content" => [_answer_alone]}}
    {:messages, messages} = Process.info(self(), :messages)
    assert [{"code", _prompt}, {"handoff", handoff}] = for({:turn, step, _session, prompt} <- messages, do: {step, prompt})
    refute handoff =~ "Guidance from the Conductor"
    refute Enum.any?(ReportBuffer.journal(context.names.buffer), &(&1["type"] == "note" and &1["payload"]["text"] =~ "never read it"))
  end

  # The tests fail once, and a steer comes as they pass (`steer`, a line of the control socket); what
  # the turns of the walk got, in order: `{step, prompt}`.
  defp walk_steered_during_tests(context, steer, handoff \\ fn _turn -> %{outcome: "passed"} end) do
    check = %{"name" => "notes", "check" => "ls notes/ok.txt {files}", "files" => ["notes/**"], "cost" => "fast", "tool" => "other", "source" => "test"}
    manifest = put_in(context.spec["manifest"], ["toolchain", "types"], [check])
    {:ok, turns} = Agent.start_link(fn -> %{"code" => 0, "handoff" => 0} end)

    script = fn step, _prompt, session, _turn_options ->
      turn = Agent.get_and_update(turns, &{&1[step] + 1, Map.update!(&1, step, fn count -> count + 1 end)})

      if step == "code", do: write_note!(session.workspace, turn)
      record_step(session, step, if(step == "handoff", do: handoff.(turn), else: %{outcome: "passed"}))
    end

    {:ok, steered?} = Agent.start_link(fn -> false end)

    run_command = fn command, directory, host, env, timeout_ms ->
      result = Workspace.run_step_command(command, directory, host, env, timeout_ms)

      with true <- command =~ "notes/ok.txt", {:ok, {_output, 0}} <- result, false <- Agent.get_and_update(steered?, &{&1, true}) do
        send_line(context.control, steer)
        wait_for_steer(context.names.steers)
      end

      result
    end

    context = %{context | spec: %{context.spec | "manifest" => manifest, "steps" => encoded_steps(manifest)}}
    options = walk_options(context, script) ++ [run_command: run_command]
    task = Task.async(fn -> Walk.run(context.spec, options) end)
    Agent.update(context.walker, fn _old -> task.pid end)
    assert Task.await(task, 20_000) == {:done, :handed_off}
    {:messages, messages} = Process.info(self(), :messages)
    for {:turn, step, _session, prompt} <- messages, do: {step, prompt}
  end

  defp write_note!(workspace, turn) do
    path = Path.join(workspace, if(turn == 1, do: "notes/n.txt", else: "notes/ok.txt"))
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "turn #{turn}\n")
    commit!(workspace, "turn #{turn}")
  end

  test "a steer on a failed step that passed before it came is read at the handoff, and the work is not sent back for it", context do
    steer = %{type: "steer", text: "Add notes/ok.txt.", failed_step: "types"}
    assert [{"code", _first}, {"code", fix}, {"handoff", handoff}] = walk_steered_during_tests(context, steer)
    refute fix =~ "Guidance from the Conductor"
    assert handoff =~ "<conductor_guidance>\nAdd notes/ok.txt.\n</conductor_guidance>"
    assert handoff =~ "Since that guidance was written, what it answers has passed: `types`."
  end

  test "the agent may still send the work back for a steer on a failed step that passed, which is checked again", context do
    steer = %{type: "steer", text: "Name the file notes/ok.txt, with its reason in it.", failed_step: "types"}
    back_once = fn turn -> if turn == 1, do: %{outcome: "failed", returns_to: "code"}, else: %{outcome: "passed"} end
    assert ["code", "code", "handoff", "code", "handoff"] = context |> walk_steered_during_tests(steer, back_once) |> Enum.map(&elem(&1, 0))
    assert git!(context.origin, ["show", "tp-1-change:notes/ok.txt"]) == "turn 3\n"
  end

  for {what, steer} <- [{"no failed step", %{type: "steer", text: "Say why."}}, {"a step that has not passed", %{type: "steer", text: "Say why.", failed_step: "handoff"}}] do
    @steer steer
    test "a steer that answers #{what} still sends the work back before it is handed off", context do
      assert [{"code", _first}, {"code", _fix}, {"code", steered}, {"handoff", handoff}] = walk_steered_during_tests(context, @steer)
      assert steered =~ "<conductor_guidance>\nSay why.\n</conductor_guidance>"
      refute steered =~ "has passed"
      refute handoff =~ "Guidance from the Conductor"
    end
  end

  test "a stop mid-step ends the walk at that step, commits its work in the sandbox only and reports the run stopped with the clone's facts", context do
    test = self()

    script = fn "code", _prompt, session, _turn_options ->
      File.write!(Path.join(session.workspace, "half-done.txt"), "work\n")
      send(test, :working)
      Process.sleep(:infinity)
    end

    task = start_walk(context, script)
    assert_receive :working, 5_000
    head = context.workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()

    capture_log(fn ->
      send_line(context.control, %{type: "stop"})
      assert Task.await(task, 5_000) == {:stopped, "code"}
    end)

    assert File.read!(Path.join(context.workspace, "half-done.txt")) == "work\n"
    assert context.workspace |> git!(["show", "--name-only", "--format=", "HEAD"]) |> String.trim() == "half-done.txt"
    parked = context.workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()
    assert parked != head
    assert context.workspace |> git!(["log", "-1", "--format=%s"]) |> String.trim() == "WIP: parked by Symphony"
    refute context.origin |> git!(["branch", "--list", "tp-1-change"]) =~ "tp-1-change"

    assert %{"type" => "run.finished", "payload" => %{"outcome" => "stopped", "head" => ^parked, "workspace" => workspace}} = List.last(ReportBuffer.journal(context.names.buffer))
    assert workspace == %{"start_head" => head, "head" => parked, "clean" => true, "unpushed_commits" => 1, "took_base" => false}
  end

  test "a stop waits for the agent's process group to exit before it commits the run's work", context do
    server = start_agent_processes(context, [])
    os_pid = stop_with_agent_running(context, server)

    assert {_output, status} = System.cmd("kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)
    assert status != 0
  end

  test "a stop whose agent outlives the wait says so, and commits the run's work all the same", context do
    # A tracker that never sees the group exit.
    server = start_agent_processes(context, signal: fn _os_pid, _signal -> {"", 0} end)

    log =
      capture_log(fn ->
        os_pid = stop_with_agent_running(context, server, harness_exit_ms: 100)
        System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
      end)

    assert log =~ "Runner walk of run run-1 stopped while its agent process groups still ran"
    assert context.workspace |> git!(["log", "-1", "--format=%s"]) |> String.trim() == "WIP: parked by Symphony"
  end

  defp start_agent_processes(context, options) do
    server = :"walk_agent_processes_#{System.unique_integer([:positive])}"
    start_supervised!({AgentProcesses, [name: server, ledger_path: Path.join(context.root, "#{server}.json"), grace_ms: 200] ++ options}, id: server)
    server
  end

  # Walks to the code step, whose agent leaves a process that outlives its pipes until its group is
  # signalled, then stops the walk; answers the agent's OS pid.
  defp stop_with_agent_running(context, server, options \\ []) do
    test = self()

    script = fn "code", _prompt, session, _turn_options ->
      File.write!(Path.join(session.workspace, "half-done.txt"), "work\n")
      port = Port.open({:spawn_executable, System.find_executable("sh")}, [:binary, args: ["-c", "trap '' HUP; sleep 30"]])
      :ok = AgentProcesses.track(port, workspace: session.workspace, server: server)
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      send(test, {:working, os_pid})
      Process.sleep(:infinity)
    end

    walk_options = walk_options(context, script) ++ [agent_processes: server] ++ options
    task = Task.async(fn -> Walk.run(context.spec, walk_options) end)
    Agent.update(context.walker, fn _old -> task.pid end)
    assert_receive {:working, os_pid}, 5_000

    capture_log(fn ->
      send_line(context.control, %{type: "stop"})
      assert Task.await(task, 5_000) == {:stopped, "code"}
    end)

    os_pid
  end

  test "a machine step's question resumes it as the answer says: again, back to the code, or on past it", context do
    manifest = put_in(context.spec["manifest"], ["toolchain", "lint"], [%{"name" => "slow", "check" => "sleep 5", "files" => ["**/*.txt"], "cost" => "fast", "tool" => "other", "source" => "test"}])
    steps = manifest |> encoded_steps() |> limit_step("fast_checks", %{"timeout_ms" => 300, "no_result_limit" => 1})
    spec = %{context.spec | "manifest" => manifest, "steps" => steps}

    script = fn
      "code", _prompt, session, _turn_options ->
        File.write!(Path.join(session.workspace, "notes.txt"), "notes #{System.unique_integer([:positive])}\n")
        commit!(session.workspace, "notes")
        record_step(session, "code", %{outcome: "passed"})

      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})
    end

    task = start_walk(%{context | spec: spec}, script)

    assert_receive {:question, %{"step_id" => "fast_checks"}}, 10_000
    send_answer(context, "q-1", %{text: "Again", option: 1, label: PhaseSteps.run_again()})

    assert_receive {:question, %{"step_id" => "fast_checks"}}, 10_000
    send_line(context.control, %{type: "answer", question_id: "q-2", answer: %{text: "Make the check fast"}})
    assert_receive {:turn, "code", _session, _first}, 10_000
    assert_receive {:turn, "code", _session, prompt}, 10_000
    assert prompt =~ "Make the check fast"
    # The agent the answer sends the check back to gets what it printed, as after any failure.
    assert prompt =~ ~r/The `fast_checks` step \([^)]+\) paused on that question. Its output is below; Symphony runs it again after this turn./
    assert prompt =~ "$ sleep 5"

    assert_receive {:question, %{"step_id" => "fast_checks"}}, 10_000
    send_answer(context, "q-3", %{text: "Go on", option: 1, label: PhaseSteps.go_on_past()})

    assert Task.await(task, 20_000) == {:done, :handed_off}
    # The answer is the step's result at the head it was given for: the push gate counts it, and it is not asked again.
    ends = for %{"type" => "step.completed", "payload" => %{"step_id" => "fast_checks"}} = ended <- ReportBuffer.journal(context.names.buffer), do: ended
    assert %{"payload" => %{"outcome" => "skipped", "reason" => "a person's answer went on past it"}, "head_sha" => head} = List.last(ends)
    assert head == context.workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()
  end

  test "a desktop suite that fails sends the run back to the code with its failing test, the fix is checked with run_e2e_tests in the turn, and hands off; a check whose inputs the fix missed is not run again",
       context do
    product = %{
      "name" => "App",
      "kind" => "frontend",
      "platform" => "macos",
      "path" => "macos",
      "source" => "test",
      "e2e" => %{"tool" => "xcuitest", "run" => "xcodebuild test -project W.xcodeproj -scheme W", "needs" => ["desktop"]}
    }

    # The notes' check reads only notes/; the app's types check reads macos/.
    toolchain = %{
      "host" => "linux",
      "lint" => [%{"name" => "notes", "check" => "true {files}", "files" => ["notes/**"], "cost" => "fast", "tool" => "other", "source" => "test"}],
      "types" => [%{"name" => "app", "check" => "true", "files" => ["macos/**"], "cost" => "fast", "tool" => "other", "source" => "test"}]
    }

    manifest = %{context.spec["manifest"] | "version" => 6, "products" => [product], "toolchain" => toolchain}
    spec = %{context.spec | "manifest" => manifest, "steps" => encoded_steps(manifest)}

    # The host's desktop jobs: the test fails until the code fixes it.
    test = self()
    start_supervised!({Bandit, plug: {__MODULE__.FakeDesktop, test}, ip: {:local, Path.join(context.root, "desktop.sock")}, port: 0, startup_log: false})
    mcp_server = :"walk_mcp_#{System.unique_integer([:positive])}"
    start_supervised!({McpServer, name: mcp_server})
    # Another ticket builds on the host each time a suite of this one is to run.
    HeavyStepsAgent.start(Path.join(context.root, "agent.sock"), fn _request -> HeavyStepsAgent.turn([["SY-12's build"]]) end)

    script = fn
      "code", prompt, session, _turn_options ->
        file = Path.join(session.workspace, "macos/a.swift")
        send(test, {:code_turn, prompt})
        File.mkdir_p!(Path.dirname(file))
        fixing? = File.exists?(file)
        File.write!(file, if(fixing?, do: "fixed\n", else: "let a = 1\n"))

        # The first round writes the notes too; the fix changes the app alone.
        unless fixing? do
          File.mkdir_p!(Path.join(session.workspace, "notes"))
          File.write!(Path.join(session.workspace, "notes/n.txt"), "notes\n")
        end

        # The fix is checked in the turn: the failing test alone, through the runner's MCP server.
        if fixing?, do: send(test, {:run_e2e_tests, call_tool!(session, mcp_server, "run_e2e_tests", %{"scenario" => "app-e2e", "tests" => ["HomeTests.testDrag()"]})})
        commit!(session.workspace, "change")
        record_step(session, "code", %{outcome: "passed"})

      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})
    end

    task = start_walk(Map.put(%{context | spec: spec}, :agent_socket, Path.join(context.root, "agent.sock")), script)
    assert Task.await(task, 30_000) == {:done, :handed_off}

    # The step twice and the tool in between, each waited for its turn and gave it back.
    for _turn <- 1..3 do
      assert_receive {:heavy_step, %{"name" => "end-to-end tests", "ticket" => "TP-1"}}
      assert_receive {:turn_given_back, "end-to-end tests"}
    end

    waits = for %{"type" => "heavy_step." <> what, "payload" => payload} <- ReportBuffer.journal(context.names.buffer), do: {what, payload["waiting_for"]}
    assert waits == List.flatten(List.duplicate([{"waiting", "SY-12's build"}, {"started", nil}], 3))
    ticket_cwd = Path.join(context.workspace, "macos")
    assert_received {:code_turn, _first}
    assert_received {:code_turn, second}
    assert second =~ "HomeTests.testDrag()"
    # The step's output names the tool as the run's agent calls it.
    assert second =~ "Run a failing end-to-end test alone with the `mcp__symphony__run_e2e_tests` tool"
    assert SymphonyElixir.BareToolNames.in_text(second) == []
    assert_received {:run_e2e_tests, %{"isError" => false, "content" => [%{"text" => answer}]}}
    assert %{"passed" => 1, "failed" => 0, "ran" => ["HomeTests/testDrag"], "recorded" => "runner:" <> _seq} = Jason.decode!(answer)
    assert_received {:desktop_argv, ["xcodebuild", "test", "-project", "W.xcodeproj", "-scheme", "W"]}
    assert_received {:desktop_argv, ["xcodebuild", "test", "-project", "W.xcodeproj", "-scheme", "W", "-only-testing:W/HomeTests/testDrag"]}
    assert_received {:desktop_argv, ["xcodebuild", "test", "-project", "W.xcodeproj", "-scheme", "W"]}
    assert_received {:desktop_job, ^ticket_cwd}
    assert_received {:desktop_job, ^ticket_cwd}
    assert_received {:desktop_job, ^ticket_cwd}
    refute_received {:desktop_job, _elsewhere}
    assert Enum.any?(ReportBuffer.journal(context.names.buffer), &match?(%{"type" => "tests.ran", "payload" => %{"scenario" => "app-e2e", "failed_tests" => []}}, &1))
    assert_received {:turn, "handoff", _session, _prompt}

    # The fix changed only macos/a.swift: the notes' check stands on its first pass, the app's runs again.
    ends = for %{"type" => "step.completed", "payload" => %{"step_id" => id} = payload} <- ReportBuffer.journal(context.names.buffer), id in ["fast_checks", "types"], do: {id, payload}
    assert [{"fast_checks", %{"outcome" => "passed"}}, {"types", %{"outcome" => "passed"}}, {"fast_checks", skipped}, {"types", %{"outcome" => "passed"}}] = ends
    assert %{"outcome" => "skipped", "reason" => "passed on these inputs at " <> _} = skipped
    assert skipped["reason"] =~ "nothing it reads changed since"
  end

  test "a list that ends on a machine step ends handed off past it, also when its question says to go on", context do
    steps = Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code", "types"]))
    script = fn "code", _prompt, session, _turn_options -> record_step(session, "code", %{outcome: "passed"}) end
    assert run_walk(%{context | spec: %{context.spec | "steps" => steps}}, script) == {:done, :handed_off}

    manifest = put_in(context.spec["manifest"], ["toolchain", "lint"], [%{"name" => "slow", "check" => "sleep 5", "files" => ["**/*.txt"], "cost" => "fast", "tool" => "other", "source" => "test"}])
    steps = manifest |> encoded_steps() |> Enum.filter(&(&1["id"] in ["prepare", "code", "fast_checks"])) |> limit_step("fast_checks", %{"timeout_ms" => 300, "no_result_limit" => 1})

    script = fn "code", _prompt, session, _turn_options ->
      File.write!(Path.join(session.workspace, "notes.txt"), "notes\n")
      record_step(session, "code", %{outcome: "passed"})
    end

    task = start_walk(%{context | spec: %{context.spec | "manifest" => manifest, "steps" => steps}}, script)
    assert_receive {:question, %{"step_id" => "fast_checks"}}, 10_000
    send_answer(context, "q-1", %{text: "Go on", option: 1, label: PhaseSteps.go_on_past()})
    assert Task.await(task, 10_000) == {:done, :handed_off}
  end

  test "a machine step's command whose allow-listed program the run lacks gets its runtime first, as run_tests does", context do
    lint = %{"name" => "py", "check" => "python3 lint.py", "files" => ["**/*.txt"], "cost" => "fast", "tool" => "other", "source" => "test"}
    manifest = put_in(context.spec["manifest"], ["toolchain", "lint"], [lint])
    steps = manifest |> encoded_steps() |> Enum.filter(&(&1["id"] in ["prepare", "code", "fast_checks"]))
    test = self()
    {:ok, added} = Agent.start_link(fn -> %{} end)

    # python3 is found only once python is among the command's runtimes.
    run_command = fn command, directory, host, env, timeout_ms ->
      cond do
        command =~ "command -v python3" -> if command =~ "python@", do: {:ok, {"/x/python3", 0}}, else: {:ok, {"", 1}}
        command =~ "python3 lint.py" -> if command =~ "python@", do: {:ok, {"", 0}}, else: {:ok, {"sh: 1: python3: not found\n", 127}}
        true -> Workspace.run_step_command(command, directory, host, env, timeout_ms)
      end
    end

    install = fn {tool, version}, _timeout_ms ->
      send(test, {:installed, tool, version})
      Agent.update(added, &Map.put(&1, tool, version))
    end

    script = fn "code", _prompt, session, _turn_options ->
      File.write!(Path.join(session.workspace, "notes.txt"), "notes\n")
      record_step(session, "code", %{outcome: "passed"})
    end

    context = %{context | spec: %{context.spec | "manifest" => manifest, "steps" => steps}}
    options = walk_options(context, script) ++ [run_command: run_command, install_runtime: install, added_runtimes: fn -> Agent.get(added, & &1) end]
    task = Task.async(fn -> Walk.run(context.spec, options) end)
    Agent.update(context.walker, fn _old -> task.pid end)

    assert Task.await(task, 20_000) == {:done, :handed_off}
    assert_received {:installed, "python", "latest"}

    assert Enum.any?(ReportBuffer.journal(context.names.buffer), fn report ->
             match?(%{"type" => "step.completed", "payload" => %{"step_id" => "fast_checks", "outcome" => "passed"}}, report)
           end)
  end

  test "a machine step that fails with nowhere to go fails the walk, and run.finished says so", context do
    red = %{"name" => "red", "check" => "ls /nonexistent-symphony-path", "files" => ["**/*.txt"], "cost" => "fast", "tool" => "other", "source" => "test"}
    manifest = put_in(context.spec["manifest"], ["toolchain", "lint"], [red])
    steps = manifest |> encoded_steps() |> Enum.filter(&(&1["id"] in ["code", "fast_checks"])) |> limit_step("fast_checks", %{"on_fail" => nil})

    script = fn "code", _prompt, session, _turn_options ->
      File.write!(Path.join(session.workspace, "notes.txt"), "notes\n")
      record_step(session, "code", %{outcome: "passed"})
    end

    assert {:failed, "fast_checks", _reason} = run_walk(%{context | spec: %{context.spec | "manifest" => manifest, "steps" => steps}}, script)
    assert %{"type" => "run.finished", "payload" => %{"outcome" => "failed", "error" => _error}} = List.last(ReportBuffer.journal(context.names.buffer))
  end

  # A check of notes/ alone, which passes once notes/ok.txt is there; `turns` is what the code step does each time.
  defp walk_notes_check(context, turns) do
    check = %{"name" => "notes", "check" => "ls notes/ok.txt {files}", "files" => ["notes/**"], "cost" => "fast", "tool" => "other", "source" => "test"}
    manifest = put_in(context.spec["manifest"], ["toolchain", "types"], [check])
    steps = manifest |> encoded_steps() |> Enum.filter(&(&1["id"] in ["prepare", "code", "types"]))
    {:ok, left} = Agent.start_link(fn -> turns end)

    script = fn "code", _prompt, session, _turn_options ->
      {file, text, commits?, fields} = Agent.get_and_update(left, fn [turn | rest] -> {turn, rest} end)
      path = Path.join(session.workspace, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
      if commits?, do: commit!(session.workspace, "turn")
      record_step(session, "code", Map.put(fields, :outcome, "passed"))
    end

    result = run_walk(%{context | spec: %{context.spec | "manifest" => manifest, "steps" => steps}}, script)
    ends = for %{"type" => "step.completed", "payload" => %{"step_id" => "types"} = ended} <- ReportBuffer.journal(context.names.buffer), do: {ended["outcome"], ended["returns_to"]}
    {result, ends, length(Agent.get(left, & &1))}
  end

  test "a check that fails twice on the same inputs ends the run, with why it failed and what the agent said", context do
    turns = [
      {"notes/n.txt", "broken\n", true, %{}},
      # A commit, of nothing the check reads.
      {"docs/why.md", "why\n", true, %{reason: "No change: the sandbox lacks a browser."}},
      {"docs/why.md", "never reached\n", true, %{}}
    ]

    # The failure that ends the run says so as it is recorded.
    assert {{:failed, "types", why}, [{"failed", "code"}, {"failed", "end"}], 1} = walk_notes_check(context, turns)
    assert why =~ ~r/^The "Types and slow checks" step failed twice on the same inputs: the "Write the code" step changed nothing it reads\. How it failed: .+ What the agent said: /
    assert why =~ "What the agent said: No change: the sandbox lacks a browser."
    ends = for %{"type" => "step.completed", "payload" => %{"step_id" => "types"} = ended} <- ReportBuffer.journal(context.names.buffer), do: ended["signal_details"]
    assert ends == [nil, %{"failed_on_same_inputs" => true}]
    assert %{"type" => "run.finished", "payload" => %{"outcome" => "failed", "error" => ^why}} = List.last(ReportBuffer.journal(context.names.buffer))
  end

  test "a check that fails twice on the same uncommitted files ends the run too, also when the agent gave no reason", context do
    turns = [{"notes/n.txt", "broken\n", false, %{}}, {"notes/n.txt", "broken\n", false, %{}}]
    assert {{:failed, "types", why}, [{"failed", "code"}, {"failed", "end"}], 0} = walk_notes_check(context, turns)
    assert why =~ "What the agent said: nothing."
  end

  test "a check that fails again on inputs the agent did change goes back to it, until it passes", context do
    turns = [
      {"notes/n.txt", "broken\n", false, %{}},
      {"notes/n.txt", "still broken\n", true, %{}},
      {"notes/n.txt", "broken again\n", true, %{}},
      {"notes/ok.txt", "fixed\n", true, %{}}
    ]

    assert walk_notes_check(context, turns) == {{:done, :handed_off}, [{"failed", "code"}, {"failed", "code"}, {"failed", "code"}, {"passed", nil}], 0}
  end

  test "an agent that fails a step back to one the list lacks, or records no end twice, fails the walk", context do
    script = fn "code", _prompt, session, _turn_options -> record_step(session, "code", %{outcome: "failed", returns_to: "nowhere"}) end
    assert {:failed, "code", reason} = run_walk(context, script)
    assert reason =~ "nowhere"

    assert_received {:turn, "code", nil, _failing}

    silent = fn "code", _prompt, _session, _turn_options -> {:ok, %{}} end
    assert {:failed, "code", reason} = run_walk(context, silent)
    assert reason =~ "without recording how it ended"
    assert_received {:turn, "code", nil, first}
    refute first =~ "Reminder"
    assert_received {:turn, "code", nil, reminded}
    assert reminded =~ "Reminder"
  end

  test "an agent that fails a step back to an earlier one, or skips it, walks on from there", context do
    {:ok, turns} = Agent.start_link(fn -> 0 end)

    script = fn
      "code", _prompt, session, _turn_options ->
        if Agent.get_and_update(turns, &{&1, &1 + 1}) == 0,
          do: record_step(session, "code", %{outcome: "skipped", reason: "nothing to change"}),
          else: record_step(session, "code", %{outcome: "passed"})

      "handoff", _prompt, session, _turn_options ->
        if Agent.get_and_update(turns, &{&1, &1 + 1}) == 1,
          do: record_step(session, "handoff", %{outcome: "failed", returns_to: "code"}),
          else: record_step(session, "handoff", %{outcome: "passed"})
    end

    assert run_walk(context, script) == {:done, :handed_off}
  end

  test "a turn the harness fails, a branch that cannot be pushed, and a failed prepare fail the walk", context do
    failing = fn "code", _prompt, _session, _turn_options -> {:error, :port_exit} end
    assert {:failed, "code", "The agent's turn failed: port exit"} = run_walk(context, failing)
    assert %{"type" => "run.finished", "payload" => finished} = List.last(ReportBuffer.journal(context.names.buffer))
    refute Map.has_key?(finished, "usage_limit")

    steps = Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "handoff"]))
    hook = Path.join([context.origin, "hooks", "pre-receive"])
    File.write!(hook, "#!/bin/sh\necho refused\nexit 1\n")
    File.chmod!(hook, 0o755)

    assert {:failed, "handoff", "The branch could not be pushed: " <> _output} =
             run_walk(%{context | spec: %{context.spec | "steps" => steps}}, fn _step, _prompt, _session, _options -> {:ok, %{}} end)

    # Symphony out of reach at the handoff: nothing is taken in, and the push says what is wrong.
    File.rm!(hook)
    unreachable = %{context | spec: %{context.spec | "steps" => Enum.reject(context.spec["steps"], &(&1["id"] == "plan_checks"))}}

    gone = fn "code", _prompt, session, _turn_options ->
      File.rm_rf!(context.origin)
      record_step(session, "code", %{outcome: "passed"})
    end

    assert {:failed, "handoff", "The branch could not be pushed: " <> _output} = run_walk(unreachable, gone)

    File.rm_rf!(context.workspace)
    assert {:failed, "clone", _output} = run_walk(context, fn _step, _prompt, _session, _options -> {:ok, %{}} end)
  end

  describe "wider tests that fail on something the change did not touch" do
    setup context do
      # They pass once `fixed.txt` is in the checkout.
      wider = Path.join(context.root, "wider.sh")
      File.write!(wider, "echo ran >> #{Path.join(context.root, "wider")}; echo the wider tests ran here; test -e fixed.txt\n")

      toolchain = %{
        "host" => "linux",
        "install" => [%{"run" => "echo installed >> #{Path.join(context.root, "installs")}", "source" => "test"}],
        "wider" => [%{"run" => "sh #{wider}", "when" => ["README.md"], "source" => "test"}]
      }

      manifest = Map.put(context.spec["manifest"], "toolchain", toolchain)
      spec = %{context.spec | "manifest" => manifest, "steps" => encoded_steps(manifest), "repo" => Map.put(context.spec["repo"], "base_branch", "main")}
      %{spec: spec}
    end

    # Main gains `file` while the wider tests run for the `run`th time.
    defp move_main_during_wider!(context, run, file) do
      wider = Path.join(context.root, "wider.sh")
      ran = Path.join(context.root, "wider")
      commit = "git add . && git -c user.name=t -c user.email=t@t commit -qm 'main moves' && git push -q #{context.origin} main"

      File.write!(wider, """
      if [ "$(cat #{ran} 2>/dev/null | wc -l)" -eq #{run - 1} ]; then (cd #{Path.join(context.root, "seed")} && echo "main's own" > #{file} && #{commit}); fi
      #{File.read!(wider)}
      """)
    end

    defp lines(context, file), do: context.root |> Path.join(file) |> File.read!() |> String.split("\n", trim: true) |> length()

    test "go to the agent at once when the base moved: it is merged in, and the agent gets the failure, what the merge brought in and what to run first", context do
      move_main_during_wider!(context, 1, "fixed.txt")

      script = fn
        "code", prompt, session, _turn_options ->
          if prompt =~ "After that failure" do
            # The merge fixed them, and the failed test alone tells the agent so: it changes nothing.
            assert File.exists?(Path.join(session.workspace, "fixed.txt"))
            assert lines(context, "wider") == 1
          else
            File.write!(Path.join(session.workspace, "README.md"), "changed\n")
            commit!(session.workspace, "change")
          end

          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      assert run_walk(context, script) == {:done, :handed_off}
      assert_received {:turn, "code", _session, _prompt}
      assert_received {:turn, "code", _session, again}
      refute_received {:turn, "code", _session, _third}
      assert again =~ "The `tests_wider` step (Wider tests) failed."
      assert again =~ "The merge brought in fixed.txt. Run the failed test first"
      assert again =~ "the wider tests ran here"
      assert [_line, path] = Regex.run(~r/The whole output is in (\S+)\./, again)
      assert Path.dirname(path) == ReportBuffer.directory(context.names.buffer)
      assert File.read!(path) =~ "the wider tests ran here"
      assert {lines(context, "wider"), lines(context, "installs")} == {2, 2}
      assert git!(context.origin, ["log", "--format=%s", "tp-1-change"]) =~ "Merge GitHub's main"

      notes = for %{"type" => "note", "payload" => %{"text" => text}} <- ReportBuffer.journal(context.names.buffer), do: text
      assert "Wider tests failed, and main had moved since this run took it in. Symphony merged it into tp-1-change and gave the failure to the agent with the files the merge brought in." in notes
      # A run that takes over before that turn reads the merge from the note.
      assert [%{"step_id" => "tests_wider", "branch" => "main", "files" => ["fixed.txt"], "file_count" => 1}] =
               for(%{"payload" => %{"signal" => "base_merged_after_failure", "signal_details" => merge}} <- ReportBuffer.journal(context.names.buffer), do: merge)
    end

    test "that fail again after the merge, on what the agent did not change, get a turn on the merged branch before the run ends", context do
      turns = :counters.new(1, [])
      move_main_during_wider!(context, 1, "moved.txt")
      File.write!(Path.join(context.root, "install.sh"), "test ! -e moved.txt || { echo the lockfile is out of date; exit 1; }\n")
      install = [%{"run" => "sh #{Path.join(context.root, "install.sh")}", "source" => "test"}]
      context = put_in(context.spec["manifest"]["toolchain"]["install"], install)

      script = fn "code", _prompt, session, _turn_options ->
        :counters.add(turns, 1, 1)

        if :counters.get(turns, 1) == 1 do
          File.write!(Path.join(session.workspace, "README.md"), "changed\n")
          commit!(session.workspace, "change")
        end

        record_step(session, "code", %{outcome: "passed"})
      end

      # The failure before the merge counts against the branch before it: the first one after it is no repeat.
      assert {:failed, "tests_wider", why} = run_walk(context, script)
      assert why =~ "failed twice on the same inputs"
      ends = for %{"type" => "step.completed", "payload" => %{"step_id" => "tests_wider", "returns_to" => to}} <- ReportBuffer.journal(context.names.buffer), do: to
      assert ends == ["code", "code", "end"]
      assert :counters.get(turns, 1) == 3
      assert_received {:turn, "code", _session, _first}
      assert_received {:turn, "code", _session, merged}
      assert merged =~ "The merge brought in moved.txt."
      assert merged =~ "After main was merged in, installing the repository's dependencies failed"
      assert merged =~ "the lockfile is out of date"
      assert_received {:turn, "code", _session, on_merged}
      refute on_merged =~ "After that failure"
    end

    test "go to the agent when the base did not move, and with the files in conflict when it can't be merged", context do
      turns = :counters.new(1, [])
      move_main_during_wider!(context, 2, "README.md")

      script = fn
        "code", _prompt, session, _turn_options ->
          :counters.add(turns, 1, 1)
          turn = :counters.get(turns, 1)
          File.write!(Path.join(session.workspace, "README.md"), "changed #{turn}\n")
          if turn == 3, do: File.write!(Path.join(session.workspace, "fixed.txt"), "")
          commit!(session.workspace, "change #{turn}")
          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      assert run_walk(context, script) == {:done, :handed_off}
      assert_received {:turn, "code", _session, _first}
      assert_received {:turn, "code", _session, same_base}
      refute same_base =~ "git merge origin/main"
      assert_received {:turn, "code", _session, conflicting}
      assert conflicting =~ "GitHub's main has commits this branch does not, and they conflict with it in README.md. Run `git merge origin/main`"
      # It is asked once more about the conflict it left, before the checks run again; then the branch is pushed.
      assert_received {:turn, "code", _session, before_the_checks}
      assert before_the_checks =~ "main moved while you worked, and the two conflict in README.md"
      refute_received {:turn, "code", _session, _again}
      assert {lines(context, "wider"), lines(context, "installs")} == {3, 1}
    end
  end

  describe "a base branch that moved" do
    setup context do
      # `types` reads `notes/` alone, by the files its command is given; the wider tests read everything.
      toolchain = %{
        "host" => "linux",
        "install" => [%{"run" => "sh #{Path.join(context.root, "install.sh")}", "source" => "test"}],
        "types" => [%{"name" => "notes", "check" => "ls {files}", "files" => ["notes/**"], "cost" => "fast", "tool" => "other", "source" => "test"}],
        "wider" => [%{"run" => "sh #{Path.join(context.root, "wider.sh")}", "when" => ["notes/**"], "source" => "test"}]
      }

      File.write!(Path.join(context.root, "install.sh"), "exit 0\n")
      File.write!(Path.join(context.root, "wider.sh"), "exit 0\n")
      %{spec: with_toolchain(context.spec, toolchain)}
    end

    defp with_toolchain(spec, toolchain) do
      manifest = Map.put(spec["manifest"], "toolchain", toolchain)
      %{spec | "manifest" => manifest, "steps" => encoded_steps(manifest), "repo" => Map.put(spec["repo"], "base_branch", "main")}
    end

    # The run's agent writes `notes/a.txt` in its first turn, then `then_do` runs; what its later turns do is `later`.
    defp notes_script(then_do, later \\ fn _workspace -> :ok end) do
      turns = :counters.new(1, [])

      fn
        "code", _prompt, session, turn_options ->
          :counters.add(turns, 1, 1)

          if :counters.get(turns, 1) == 1 do
            turn_options[:on_message].(%{event: :session_started, session_id: "session-1"})
            write_and_commit!(session.workspace, "notes/a.txt", "the run's\n")
            then_do.()
          else
            later.(session.workspace)
          end

          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end
    end

    defp write_and_commit!(directory, file, text) do
      File.mkdir_p!(Path.dirname(Path.join(directory, file)))
      File.write!(Path.join(directory, file), text)
      commit!(directory, "change #{file}")
    end

    defp move_main!(context, file, text) do
      seed = Path.join(context.root, "seed")
      write_and_commit!(seed, file, text)
      git!(seed, ["push", "-q", context.origin, "main"])
    end

    # Main gains `files` once, while the wider tests run: the checks started on a base that had not moved.
    defp move_main_during_checks!(context, files) do
      moved = Path.join(context.root, "moved")
      write = for file <- files, do: "mkdir -p #{Path.dirname(file)} && echo \"main's\" > #{file} && "

      File.write!(Path.join(context.root, "wider.sh"), [
        "test -e #{moved} && exit 0\ntouch #{moved}\ncd #{Path.join(context.root, "seed")} && ",
        write,
        "git add . && git -c user.name=t -c user.email=t@t commit -qm main && git push -q #{context.origin} main\n"
      ])
    end

    defp step_outcomes(context, step_id),
      do: for(%{"type" => "step.completed", "payload" => %{"step_id" => ^step_id} = ended} <- ReportBuffer.journal(context.names.buffer), do: ended["outcome"])

    defp base_notes(context),
      do: for(%{"type" => "note", "payload" => %{"signal" => signal} = note} <- ReportBuffer.journal(context.names.buffer), do: {signal, note["signal_details"]})

    defp pushed_with_main?(context), do: git!(context.origin, ["merge-base", "tp-1-change", "main"]) == git!(context.origin, ["rev-parse", "main"])

    test "while the agent worked is merged in before the checks, which run once, on what is pushed", context do
      assert run_walk(context, notes_script(fn -> move_main!(context, "docs/main.md", "main's\n") end)) == {:done, :handed_off}

      # The agent had nothing to do about it.
      assert_received {:turn, "code", _session, _prompt}
      refute_received {:turn, "code", _session, _prompt}
      assert {step_outcomes(context, "types"), step_outcomes(context, "tests_wider")} == {["passed"], ["passed"]}
      assert pushed_with_main?(context)

      assert [{"base_merged_before_push", %{"branch" => "main", "files" => ["docs/main.md"], "reason" => reason}}] = base_notes(context)
      assert reason == "main had moved since this run took it in, so Symphony merged it into tp-1-change before its checks."
    end

    # MA-131, 2026-12-29: seven minutes of checks ran before the agent was told of a conflict main already had.
    test "while the agent worked, in conflict with its work, goes back to it before any check runs", context do
      later = fn workspace ->
        {_output, 1} = System.cmd("git", ["merge", "origin/main"], cd: workspace, stderr_to_stdout: true)
        write_and_commit!(workspace, "notes/a.txt", "the run's and main's\n")
      end

      assert run_walk(context, notes_script(fn -> move_main!(context, "notes/a.txt", "main's\n") end, later)) == {:done, :handed_off}
      assert_received {:turn, "code", nil, _first}
      assert_received {:turn, "code", "session-1", asked}
      refute_received {:turn, "code", _session, _third}

      assert asked =~ "- Your work is done, but main moved while you worked, and the two conflict in notes/a.txt. Nothing is pushed yet. "
      assert asked =~ "- After this turn Symphony runs the checks, then pushes the branch."
      assert {step_outcomes(context, "types"), step_outcomes(context, "tests_wider")} == {["passed"], ["passed"]}
      assert [{"base_conflict_before_push", %{"files" => ["notes/a.txt"]}}] = base_notes(context)
      assert pushed_with_main?(context)
    end

    test "but did not, leaves the push as it was", context do
      assert run_walk(context, notes_script(fn -> :ok end)) == {:done, :handed_off}
      assert {step_outcomes(context, "types"), step_outcomes(context, "tests_wider")} == {["passed"], ["passed"]}
      assert base_notes(context) == []
      assert git!(context.origin, ["log", "--format=%s", "main..tp-1-change"]) == "change notes/a.txt\n"
    end

    test "during the checks is merged in, and only the steps that read what it brought run again before the push", context do
      move_main_during_checks!(context, ["docs/main.md"])
      assert run_walk(context, notes_script(fn -> :ok end)) == {:done, :handed_off}

      # The agent had nothing to do about it.
      assert_received {:turn, "code", _session, _prompt}
      refute_received {:turn, "code", _session, _prompt}
      assert {step_outcomes(context, "types"), step_outcomes(context, "tests_wider")} == {["passed", "skipped"], ["passed", "passed"]}
      assert pushed_with_main?(context)
      assert git!(context.origin, ["show", "tp-1-change:docs/main.md"]) == "main's\n"

      assert [{"base_merged_before_push", merge}] = base_notes(context)
      assert %{"branch" => "main", "files" => ["docs/main.md"], "step_id" => "handoff", "head_before" => <<_sha::binary-size(40)>>} = merge

      assert merge["reason"] ==
               "main had moved since this run took it in, so Symphony merged it into tp-1-change before the push. The steps that read what the merge brought in run again."
    end

    test "during the checks is taken in twice at most, so one that moves faster than the steps run does not hold the push", context do
      # Main gains a commit each time the wider tests run.
      wider =
        "cd #{Path.join(context.root, "seed")} && mkdir -p docs && echo x >> docs/main.md && git add . && " <>
          "git -c user.name=t -c user.email=t@t commit -qm more && git push -q #{context.origin} main\n"

      File.write!(Path.join(context.root, "wider.sh"), wider)

      assert run_walk(context, notes_script(fn -> :ok end)) == {:done, :handed_off}
      assert step_outcomes(context, "tests_wider") == ["passed", "passed", "passed"]
      assert [{"base_merged_before_push", _first}, {"base_merged_before_push", _second}] = base_notes(context)
      refute pushed_with_main?(context)
    end

    test "during the checks, whose dependencies do not install, goes to the agent with why", context do
      move_main_during_checks!(context, ["lock/main.lock"])
      File.write!(Path.join(context.root, "install.sh"), "test ! -e lock/main.lock || test -e lock/ours.lock || { echo the lockfile is out of date; exit 1; }\n")
      later = &write_and_commit!(&1, "lock/ours.lock", "")

      assert run_walk(context, notes_script(fn -> :ok end, later)) == {:done, :handed_off}
      assert_received {:turn, "code", _session, _first}
      assert_received {:turn, "code", "session-1", failed}
      assert failed =~ "After main was merged in, installing the repository's dependencies failed"
      assert failed =~ "the lockfile is out of date"
      assert pushed_with_main?(context)
    end

    # MA-39, 2026-12-25: MA-53 merged a change of the same file a minute before MA-39's handoff opened its pull
    # request, and a whole new run (R14) resolved in 21 seconds what this run's agent could have.
    test "during the checks, in conflict with the run's work, goes to the agent of the same session, and its resolution is checked and pushed", context do
      move_main_during_checks!(context, ["docs/main.md", "notes/a.txt"])

      later = fn workspace ->
        {_output, 1} = System.cmd("git", ["merge", "origin/main"], cd: workspace, stderr_to_stdout: true)
        write_and_commit!(workspace, "notes/a.txt", "the run's and main's\n")
      end

      assert run_walk(context, notes_script(fn -> :ok end, later)) == {:done, :handed_off}
      assert_received {:turn, "code", nil, _first}
      assert_received {:turn, "code", "session-1", asked}
      refute_received {:turn, "code", _session, _third}

      assert asked =~
               "- Your work is done and checked, but main moved while you worked, and the two conflict in notes/a.txt. Nothing is pushed yet. " <>
                 "Run `git merge origin/main`, resolve the conflict keeping both sides' work, and commit the merge."

      assert asked =~ "- main changed docs/main.md, notes/a.txt. `git diff HEAD...origin/main -- notes/a.txt` shows its side of the conflict."
      refute asked =~ "was refused"

      assert {step_outcomes(context, "types"), step_outcomes(context, "tests_wider")} == {["passed", "passed"], ["passed", "passed"]}
      assert [{"base_conflict_before_push", %{"files" => ["notes/a.txt"], "base_files" => ["docs/main.md", "notes/a.txt"], "reason" => reason}}] = base_notes(context)

      assert reason ==
               "main had moved since this run took it in, and it conflicts with tp-1-change in notes/a.txt. Nothing was pushed yet: this run's agent resolves the conflict first."

      # GitHub's branch holds main, so the pull request opens with no conflict for the watcher to fix.
      assert pushed_with_main?(context)
      assert git!(context.origin, ["show", "tp-1-change:notes/a.txt"]) == "the run's and main's\n"
    end

    test "in conflict the agent leaves as it is, is asked about once; the branch is then pushed as it was", context do
      assert run_walk(context, notes_script(fn -> move_main!(context, "notes/a.txt", "main's\n") end)) == {:done, :handed_off}
      assert_received {:turn, "code", _session, _first}
      assert_received {:turn, "code", _session, _asked}
      refute_received {:turn, "code", _session, _third}
      refute pushed_with_main?(context)
      assert git!(context.origin, ["log", "--format=%s", "main..tp-1-change"]) == "change notes/a.txt\n"
    end

    test "during the checks, in conflict with a list whose handoff goes back nowhere, does not hold the push", context do
      move_main_during_checks!(context, ["notes/a.txt"])
      steps = limit_step(context.spec["steps"], "handoff", %{"on_fail" => nil})
      assert run_walk(put_in(context.spec["steps"], steps), notes_script(fn -> :ok end)) == {:done, :handed_off}
      assert base_notes(context) == []
      refute pushed_with_main?(context)
    end

    test "is left alone by a run with nothing to push, so its pull request does not go through CI again", context do
      git!(Path.join(context.root, "seed"), ["push", "-q", context.origin, "main:tp-1-change"])
      before = git!(context.origin, ["rev-parse", "tp-1-change"])

      script = fn
        "code", _prompt, session, _turn_options ->
          move_main!(context, "docs/main.md", "main's\n")
          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      assert run_walk(context, script) == {:done, :handed_off}
      assert git!(context.origin, ["rev-parse", "tp-1-change"]) == before
      assert base_notes(context) == []
    end
  end

  describe "what the agent's step leaves for the checks:" do
    setup context do
      # Each command leaves its name in `ran`.
      for name <- ~w(install format types), do: File.write!(Path.join(context.root, "#{name}.sh"), "echo #{name} >> #{Path.join(context.root, "ran")}\n")
      script = &"sh #{Path.join(context.root, &1 <> ".sh")}"

      toolchain = %{
        "host" => "linux",
        "install" => [%{"run" => script.("install"), "source" => "test"}],
        "format" => [%{"name" => "format", "check" => script.("format"), "cost" => "fast", "tool" => "other", "source" => "test"}],
        "types" => [%{"name" => "types", "check" => script.("types"), "cost" => "fast", "tool" => "other", "source" => "test"}]
      }

      %{spec: with_toolchain(context.spec, toolchain), key: "sk-ant-" <> String.duplicate("a", 24)}
    end

    defp ran(context), do: context.root |> Path.join("ran") |> File.read!() |> String.split("\n", trim: true)

    # The agent's code turns, one after another; a turn past the last does nothing.
    defp code_turns(turns) do
      {:ok, left} = Agent.start_link(fn -> turns end)

      fn
        "code", _prompt, session, _turn_options ->
          turn = Agent.get_and_update(left, &{List.first(&1, fn _workspace -> :ok end), Enum.drop(&1, 1)})
          turn.(session.workspace)
          record_step(session, "code", %{outcome: "passed"})

        step, _prompt, session, _turn_options ->
          record_step(session, step, %{outcome: "passed"})
      end
    end

    defp setup_states(context),
      do: for(%{"type" => "run.setup_step", "payload" => %{"step" => "Install dependencies", "state" => state}} <- ReportBuffer.journal(context.names.buffer), do: state)

    defp note_texts(context), do: for(%{"type" => "note", "payload" => %{"text" => text}} <- ReportBuffer.journal(context.names.buffer), do: text)

    test "a dependency file it changed, committed or not, is installed from before the first check, once", context do
      for change <- [&write_and_commit!(&1, "apps/api/package.json", "{}"), &File.write!(Path.join(&1, "pnpm-lock.yaml"), "changed")] do
        File.rm_rf!(context.workspace)
        File.rm_rf!(Path.join(context.root, "ran"))
        commit_left = &if(File.exists?(Path.join(&1, "pnpm-lock.yaml")), do: commit!(&1, "lockfile"))
        assert run_walk(context, code_turns([change, commit_left])) == {:done, :handed_off}
        assert Enum.take(ran(context), 4) == ["install", "install", "format", "types"]
        assert Enum.count(ran(context), &(&1 == "install")) == 2
      end

      assert setup_states(context) == List.duplicate(["running", "done"], 4) |> List.flatten()
    end

    test "no dependency file changed installs nothing again", context do
      assert run_walk(context, code_turns([&write_and_commit!(&1, "src/a.ts", "a\n")])) == {:done, :handed_off}
      assert ran(context) == ["install", "format", "types"]
    end

    test "dependencies that don't install go to the agent with why, before a check runs, and are not tried again on the same files", context do
      install = "echo install >> #{Path.join(context.root, "ran")}; test ! -e package.json || { echo the lockfile is out of date; exit 1; }\n"
      File.write!(Path.join(context.root, "install.sh"), install)

      assert run_walk(context, code_turns([&write_and_commit!(&1, "package.json", "{}")])) == {:done, :handed_off}
      assert_received {:turn, "code", _session, _first}
      assert_received {:turn, "code", _session, told}
      refute_received {:turn, "code", _session, _third}
      assert told =~ "- The `fast_checks` step (Format and lint) has not run on your work yet: fix what is below first."
      assert told =~ "After package.json changed, installing the repository's dependencies failed, so they may be missing. Run the repository's own install command until it passes."
      assert told =~ "the lockfile is out of date"
      assert ran(context) == ["install", "install", "format", "types"]
      assert setup_states(context) == ["running", "done", "running", "failed"]
    end

    test "a merge that changed the dependency files too is installed from once", context do
      script = code_turns([fn workspace -> write_and_commit!(workspace, "src/a.ts", "a\n") && move_main!(context, "package.json", "{}") end])
      assert run_walk(context, script) == {:done, :handed_off}
      assert pushed_with_main?(context)
      assert Enum.count(ran(context), &(&1 == "install")) == 2
    end

    test "a line that looks like a secret goes back to it by file and line before a check runs, and the fix is checked once and pushed", context do
      add = &write_and_commit!(&1, "test/env.test.ts", "one\nkey = #{context.key}\n")
      fix = &write_and_commit!(&1, "test/env.test.ts", "one\nkey = placeholder\n")
      assert run_walk(context, code_turns([add, fix])) == {:done, :handed_off}

      assert_received {:turn, "code", _session, _first}
      assert_received {:turn, "code", _session, told}
      refute_received {:turn, "code", _session, _third}
      assert told =~ "- The `fast_checks` step (Format and lint) has not run on your work yet: fix what is below first."
      assert told =~ "Symphony's push of the branch to GitHub would be refused: it adds a line that looks like a secret: test/env.test.ts line 2"
      assert ran(context) == ["install", "format", "types"]
      assert git!(context.origin, ["show", "tp-1-change:test/env.test.ts"]) =~ "placeholder"

      assert note_texts(context) == [
               "tp-1-change can't be pushed as it is: it adds a line that looks like a secret: test/env.test.ts line 2. This run's agent settles that before the checks run."
             ]

      refute told =~ context.key
      refute inspect(ReportBuffer.journal(context.names.buffer), limit: :infinity, printable_limit: :infinity) =~ context.key
    end

    test "a protected path nobody allowed goes back to it before a check runs; its question's pick lets the change through", context do
      allowed = %{"id" => "q-1:.github/workflows/ci.yml", "decision" => "question", "path" => ".github/workflows/ci.yml", "answer" => "Allow"}

      script = fn
        "code", prompt, session, _turn_options ->
          cond do
            prompt =~ "Answer: Allow" -> record_step(session, "code", %{outcome: "passed"})
            prompt =~ "would be refused" -> {:ok, session.options[:forward_tool].("linear_request_human_action", question_arguments())}
            true -> write_and_commit!(session.workspace, ".github/workflows/ci.yml", "on: push\n") && record_step(session, "code", %{outcome: "passed"})
          end

        step, _prompt, session, _turn_options ->
          record_step(session, step, %{outcome: "passed"})
      end

      task = start_walk(context, script)
      assert_receive {:question, _asked}, 5_000
      assert ran(context) == ["install"]
      answer = %{text: "Allow", option: 1, label: "Allow", path_unlocks: [allowed]}
      send_line(context.control, %{type: "answer", question_id: "q-1", answer: answer})
      assert Task.await(task, 20_000) == {:done, :handed_off}

      assert_received {:turn, "code", _session, _first}
      assert_received {:turn, "code", _session, told}
      assert told =~ "- The `fast_checks` step (Format and lint) has not run on your work yet: fix what is below first."
      assert told =~ "Symphony's push of the branch to GitHub would be refused: it changes protected paths (.github/workflows/ci.yml)."
      # The words of a push refused at the handoff: another way first, then the question.
      assert told =~ "do the work without changing any of them when there is a way, and drop those changes."
      assert told =~ "When there is none, ask the Director with your question tool, an option whose `unlocks` names them"
      assert note_texts(context) == ["tp-1-change can't be pushed as it is: .github/workflows/ci.yml is protected. This run's agent settles that before the checks run."]
      assert ran(context) == ["install", "format", "types"]
      assert git!(context.origin, ["show", "tp-1-change:.github/workflows/ci.yml"]) == "on: push\n"
    end

    test "a protected path allowed while it worked is not refused, and one allowed no more is", context do
      on_exit(fn -> Application.delete_env(:symphony_elixir, :walk_test_grants) end)
      allowed = %{"id" => "D1:WORKFLOW.md", "decision" => "D1", "path" => "WORKFLOW.md", "answer" => "Allow"}

      change = fn grants ->
        fn workspace ->
          write_and_commit!(workspace, "WORKFLOW.md", "changed\n")
          Application.put_env(:symphony_elixir, :walk_test_grants, grants)
        end
      end

      assert run_walk(context, code_turns([change.([allowed])])) == {:done, :handed_off}
      assert note_texts(context) == []

      File.rm_rf!(context.workspace)
      git!(context.origin, ["branch", "-D", "tp-1-change"])
      spec = Map.put(context.spec, "path_unlocks", [allowed])
      assert {:failed, "fast_checks", reason} = run_walk(%{context | spec: spec}, code_turns([change.([])]))
      assert reason =~ "The branch could not be pushed: it changes protected paths (WORKFLOW.md)"
    end

    test "a manifest Symphony does not take goes back to it with the loader's problems before a check runs", context do
      break = &write_and_commit!(&1, ".symphony/manifest.yml", "version: 6\nstatus: mapped\nservices: {}\n")
      fix = &write_and_commit!(&1, ".symphony/manifest.yml", "version: 6\nstatus: empty\n")
      assert run_walk(context, code_turns([break, fix])) == {:done, :handed_off}

      assert_received {:turn, "code", _session, _first}
      assert_received {:turn, "code", _session, told}
      refute_received {:turn, "code", _session, _third}
      assert told =~ "- The `fast_checks` step (Format and lint) has not run on your work yet: fix what is below first."
      assert told =~ "Symphony does not take its .symphony/manifest.yml"
      assert told =~ "#/services: Type mismatch. Expected Array but got Object."
      assert told =~ "Fix the manifest with a new commit"
      assert ran(context) == ["install", "format", "types"]
      assert [note] = note_texts(context)
      assert note =~ "tp-1-change can't be pushed as it is: Symphony does not take its .symphony/manifest.yml"
    end

    test "a line taken out and not committed is told so; one left as it is ends the run, as the refused push would", context do
      add = &write_and_commit!(&1, "env.ts", context.key)
      take_out = &File.write!(Path.join(&1, "env.ts"), "placeholder")
      assert run_walk(context, code_turns([add, take_out, &commit!(&1, "taken out")])) == {:done, :handed_off}
      assert_received {:turn, "code", _session, _first}
      assert_received {:turn, "code", _session, _told}
      assert_received {:turn, "code", _session, uncommitted}
      assert uncommitted =~ "it adds a line that looks like a secret: env.ts line 1\nThese files are not committed"

      File.rm_rf!(context.workspace)
      git!(context.origin, ["branch", "-D", "tp-1-change"])
      File.rm_rf!(Path.join(context.root, "ran"))

      assert run_walk(context, code_turns([add])) ==
               {:failed, "fast_checks", "The branch could not be pushed: it adds a line that looks like a secret: env.ts line 1"}

      assert ran(context) == ["install"]
    end
  end

  test "dependencies that don't install are the agent's to fix in a coding run; a QA run ends", context do
    toolchain = %{"host" => "linux", "install" => [%{"run" => "test -e lockfile || { echo the lockfile is out of date; exit 1; }", "source" => "test"}]}
    context = put_in(context.spec["manifest"]["toolchain"], toolchain)

    script = fn
      "code", _prompt, session, _turn_options ->
        File.write!(Path.join(session.workspace, "lockfile"), "")
        commit!(session.workspace, "lockfile")
        record_step(session, "code", %{outcome: "passed"})

      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})
    end

    assert {:failed, "install", "the lockfile is out of date" <> _rest} = run_walk(put_in(context.spec["kind"], "qa"), script)
    refute_received {:turn, _step, _session, _prompt}

    assert run_walk(context, script) == {:done, :handed_off}
    assert_received {:turn, "code", _session, prompt}
    assert prompt =~ "Installing the repository's dependencies failed before this run's first step"
    assert prompt =~ "The end of its output:\nthe lockfile is out of date"
    journal = ReportBuffer.journal(context.names.buffer)
    assert %{"error" => "the lockfile is out of date" <> _rest} = Enum.find_value(journal, &(&1["payload"]["state"] == "failed" && &1["payload"]))
    assert Enum.any?(journal, &(&1["type"] == "run.prepared"))
  end

  test "a coding run that names the web adapter's browser points its commands at it after prepare, tells the agent, and leaves another version's Playwright tests to CI with a note",
       context do
    tree = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    adapters = Path.join(context.root, "adapters")
    browsers = Path.join(adapters, "web-playwright-#{tree}/node_modules/playwright-core/.local-browsers")
    File.mkdir_p!(browsers)
    File.write!(Path.join(adapters, "web-playwright-#{tree}/node_modules/playwright-core/package.json"), ~s({"version": "1.66.1"}))
    previous = System.get_env("PLAYWRIGHT_BROWSERS_PATH")
    passed = :persistent_term.get(SymphonyElixir.AgentEnv, [])

    on_exit(fn ->
      restore_env("PLAYWRIGHT_BROWSERS_PATH", previous)
      :persistent_term.put(SymphonyElixir.AgentEnv, passed)
      :persistent_term.erase(SymphonyElixir.Runner.PlaywrightBrowser)
    end)

    # Prepare installs a site of the adapter's Playwright and an admin package of another.
    installed = fn workspace ->
      File.write!(Path.join(workspace, ".git/info/exclude"), "site/\nadmin/\n", [:append])

      for {dir, version} <- [{"site", "1.66.1"}, {"admin", "1.60.0"}] do
        File.mkdir_p!(Path.join([workspace, dir, "node_modules/playwright-core"]))
        File.write!(Path.join([workspace, dir, "package.json"]), Jason.encode!(%{name: dir, devDependencies: %{"playwright-core" => version}}))
        File.write!(Path.join([workspace, dir, "node_modules/playwright-core/package.json"]), Jason.encode!(%{version: version}))
      end
    end

    prepare = fn spec, options ->
      result = Prepare.run(spec, options)
      installed.(Keyword.fetch!(options, :workspace))
      result
    end

    tests = [
      %{"name" => "site e2e", "tool" => "shell", "dir" => "site", "test_files" => ["site/e2e/**"], "run" => "npx playwright test", "source" => "test"},
      %{"name" => "admin e2e", "tool" => "shell", "dir" => "admin", "test_files" => ["admin/e2e/**"], "run" => "npx playwright test", "source" => "test"}
    ]

    manifest = put_in(context.spec["manifest"], ["toolchain"], %{"host" => "linux", "tests" => tests})
    spec = %{context.spec | "manifest" => manifest} |> Map.put("browser_adapter", %{"name" => "web-playwright", "tree" => tree, "artifact" => nil})
    test = self()

    script = fn
      "code", _prompt, session, _turn_options ->
        send(test, {:browsers_path, System.get_env("PLAYWRIGHT_BROWSERS_PATH")})
        record_step(session, "code", %{outcome: "passed"})

      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})
    end

    browser = [adapters_root: adapters, probe: fn _path, _ms -> :ok end]
    options = walk_options(context, script) ++ [prepare: prepare, playwright_browser: browser]
    task = Task.async(fn -> Walk.run(spec, options) end)
    Agent.update(context.walker, fn _old -> task.pid end)
    assert Task.await(task, 20_000) == {:done, :handed_off}

    assert_received {:turn, "code", _session, prompt}
    assert prompt =~ "## Playwright in this run"
    assert prompt =~ "Only headless Chromium (Playwright's headless shell"
    assert prompt =~ "- The package in admin installs Playwright 1.60.0, and the browser here is for Playwright 1.66.1"
    assert_received {:browsers_path, ^browsers}
    assert {~c"PLAYWRIGHT_BROWSERS_PATH", String.to_charlist(browsers)} in SymphonyElixir.AgentEnv.build(System.get_env())

    notes = for %{"type" => "note", "payload" => %{"text" => text}} <- ReportBuffer.journal(context.names.buffer), do: text

    assert "The test steps skip this entry: the package in admin installs Playwright 1.60.0, and the only browser here is for Playwright 1.66.1, so the Playwright tests of the test entry \"admin e2e\" are left to CI." in notes
  end

  test "a coding run that may reach Playwright's download site gets another version's browser from that version's own installer, and leaves nothing to CI",
       context do
    adapter = %{"name" => "web-playwright", "tree" => "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "artifact" => nil}
    names = ~w(PLAYWRIGHT_BROWSERS_PATH PLAYWRIGHT_SKIP_BROWSER_GC PLAYWRIGHT_DOWNLOAD_HOST PATH)
    previous = Map.new(names, &{&1, System.get_env(&1)})
    passed = :persistent_term.get(SymphonyElixir.AgentEnv, [])

    on_exit(fn ->
      for {name, value} <- previous, do: restore_env(name, value)
      :persistent_term.put(SymphonyElixir.AgentEnv, passed)
      :persistent_term.erase(SymphonyElixir.Runner.PlaywrightBrowser)
    end)

    # A `node` that stands in for the installer: it puts a browser where it is told.
    bin = Path.join(context.root, "bin")
    File.mkdir_p!(bin)
    File.write!(Path.join(bin, "node"), "#!/bin/sh\necho \"$@\" > \"$PLAYWRIGHT_BROWSERS_PATH/chromium_headless_shell-1200\"\n")
    File.chmod!(Path.join(bin, "node"), 0o755)
    System.put_env("PATH", "#{bin}:#{previous["PATH"]}")

    prepare = fn spec, options ->
      result = Prepare.run(spec, options)
      workspace = Keyword.fetch!(options, :workspace)
      File.write!(Path.join(workspace, ".git/info/exclude"), "admin/\n", [:append])
      File.mkdir_p!(Path.join(workspace, "admin/node_modules/playwright-core"))
      File.write!(Path.join(workspace, "admin/package.json"), Jason.encode!(%{name: "admin", devDependencies: %{"playwright-core" => "1.60.0"}}))
      File.write!(Path.join(workspace, "admin/node_modules/playwright-core/package.json"), Jason.encode!(%{version: "1.60.0"}))
      result
    end

    tests = [%{"name" => "admin e2e", "tool" => "shell", "dir" => "admin", "test_files" => ["admin/e2e/**"], "run" => "npx playwright test", "source" => "test"}]
    manifest = put_in(context.spec["manifest"], ["toolchain"], %{"host" => "linux", "tests" => tests})
    spec = Map.merge(context.spec, %{"manifest" => manifest, "browser_adapter" => adapter, "egress" => ["cdn.playwright.dev"]})
    script = fn step, _prompt, session, _turn_options -> record_step(session, step, %{outcome: "passed"}) end
    options = walk_options(context, script) ++ [prepare: prepare, playwright_browser: [adapters_root: Path.join(context.root, "adapters")]]
    task = Task.async(fn -> Walk.run(spec, options) end)
    Agent.update(context.walker, fn _old -> task.pid end)
    assert Task.await(task, 20_000) == {:done, :handed_off}

    browsers = Prepare.beside_workspace(options[:workspace], "playwright-browsers")
    assert File.read!(Path.join(browsers, "chromium_headless_shell-1200")) =~ "admin/node_modules/playwright-core/cli.js install --only-shell chromium"
    assert_received {:turn, "code", _session, prompt}
    assert prompt =~ "It is here for the Playwright this repository installs (1.60.0)"
    refute prompt =~ "left to CI"
    assert {~c"PLAYWRIGHT_BROWSERS_PATH", String.to_charlist(browsers)} in SymphonyElixir.AgentEnv.build(System.get_env())
  end

  test "a push GitHub refuses at the handoff goes back to the code step with the refusal, twice; the third refusal fails the run", context do
    marker = Path.join(context.root, "refuse-push")
    File.write!(marker, "")
    hook = Path.join([context.origin, "hooks", "pre-receive"])
    File.write!(hook, "#!/bin/sh\nif [ -e #{marker} ]; then echo 'changes protected paths (.github/workflows/ci.yml)'; exit 1; fi\n")
    File.chmod!(hook, 0o755)
    test = self()

    script = fn
      "code", prompt, session, _turn_options ->
        send(test, {:code_prompt, prompt})
        if prompt =~ "was refused", do: File.rm!(marker)
        record_step(session, "code", %{outcome: "passed"})

      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})
    end

    assert run_walk(context, script) == {:done, :handed_off}
    assert_received {:code_prompt, first}
    refute first =~ "was refused"
    assert_received {:code_prompt, refused}
    assert refused =~ "Symphony's push of the branch to GitHub was refused"
    assert refused =~ ".github/workflows/ci.yml"
    # Another way first, then the question the refusal itself names; never a note nobody answers.
    assert refused =~ ~r/without changing any of them when there is a way, and drop those changes\. When there is none, ask the Director with your question tool/
    assert refused =~ "an option whose `unlocks` names them"

    File.write!(marker, "")
    # Each code turn commits, so every handoff has something new to push.
    always = fn
      "code", _prompt, session, _turn_options ->
        File.write!(Path.join(session.workspace, "turn-#{System.unique_integer([:positive])}.txt"), "")
        {_output, 0} = System.cmd("git", ["add", "-A"], cd: session.workspace)
        {_output, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "turn"], cd: session.workspace)
        record_step(session, "code", %{outcome: "passed"})

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    assert {:failed, "handoff", "The branch could not be pushed: " <> output} = run_walk(context, always)
    assert output =~ "changes protected paths"
  end

  test "a turn a usage limit ended fails the walk, and run.finished carries the limit for Symphony to hold", context do
    info = %{provider: "anthropic", scope: :all, source: :rate_limit_event, window: "seven_day", resets_at: ~U[2026-10-19 16:00:00Z], utilization: nil}
    limited = fn "code", _prompt, _session, _turn_options -> {:error, {:usage_limited, info}} end
    assert {:failed, "code", _reason} = run_walk(context, limited)

    assert %{"type" => "run.finished", "payload" => %{"outcome" => "failed", "usage_limit" => reported}} = List.last(ReportBuffer.journal(context.names.buffer))
    assert reported == %{"provider" => "anthropic", "scope" => "all", "source" => "rate_limit_event", "window" => "seven_day", "resets_at" => "2026-10-19T16:00:00Z"}
  end

  test "a run whose reports Symphony refuses fails at the handoff, and nothing is pushed", context do
    unique = System.unique_integer([:positive])
    buffer = :"walk_refused_buffer_#{unique}"
    client = :"walk_refused_client_#{unique}"
    test = self()
    {:ok, questions} = Agent.start_link(fn -> 0 end)

    refusing = fn conn ->
      if String.ends_with?(conn.request_path, "/reports"),
        do: conn |> Plug.Conn.put_status(404) |> Req.Test.json(%{"error" => %{}}),
        else: run_api(conn, test, questions)
    end

    start_supervised!({ReportBuffer, directory: Path.join(context.root, "refused-buffer"), name: buffer, on_append: fn -> RunApiClient.flush(client) end}, id: buffer)

    api = [api_url: "https://symphony.test/run-api/run-1", run_token: fn -> "token" end, req_options: [plug: refusing]]
    start_supervised!({RunApiClient, [name: client, buffer: buffer, on_stop: fn _reason -> :ok end] ++ api}, id: client)

    steps = Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "handoff"]))
    options = context |> walk_options(fn _step, _prompt, _session, _options -> {:ok, %{}} end) |> Keyword.merge(report_buffer: buffer, run_api: client)

    capture_log(fn ->
      assert {:failed, "handoff", "The branch could not be pushed: Symphony did not take the run's reports: unknown run"} = Walk.run(%{context.spec | "steps" => steps}, options)
    end)

    assert {_output, status} = System.cmd("git", ["--git-dir", context.origin, "rev-parse", "--verify", "--quiet", "refs/heads/tp-1-change"])
    assert status != 0
  end

  test "a spec whose steps or manifest cannot be read fails at prepare; a list with nothing past prepare is handed off", context do
    assert {:failed, "prepare", "The spec's step list could not be read" <> _rest} = run_walk(%{context | spec: %{context.spec | "steps" => [%{"id" => "x"}]}}, nil)
    assert {:failed, "prepare", "The spec carries no step list."} = run_walk(%{context | spec: Map.delete(context.spec, "steps")}, nil)
    assert {:failed, "prepare", "The spec's manifest could not be read" <> _rest} = run_walk(%{context | spec: %{context.spec | "manifest" => %{"version" => 5}}}, nil)

    only_prepare = Enum.filter(context.spec["steps"], &(&1["id"] == "prepare"))
    assert run_walk(%{context | spec: %{context.spec | "steps" => only_prepare}}, nil) == {:done, :handed_off}
  end

  test "the agent starts with the spec's model and effort; a spec naming another harness than Claude Code fails at prepare", context do
    spec = %{context.spec | "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))}
    spec = Map.put(spec, "agent", %{"harness" => "claude", "model" => "claude-test-model", "effort" => "high"})

    script = fn "code", _prompt, session, _turn_options ->
      assert session.options[:run_profile] == %{model: "claude-test-model", effort: "high"}
      record_step(session, "code", %{outcome: "passed"})
    end

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
    assert_received {:turn, "code", nil, _prompt}

    codex = put_in(spec, ["agent", "harness"], "codex")
    assert {:failed, "prepare", reason} = run_walk(%{context | spec: codex}, nil)
    assert reason == "The runner runs Claude Code only, and the run's agent is codex: set runs.implementation.harness to claude."
  end

  test "a QA run's agent gets the runner's ui_* tools, answered by one pass of UI sessions that ends with the walk", context do
    web = %{"name" => "Web", "kind" => "frontend", "platform" => "web", "path" => ".", "source" => "package.json", "ui" => %{"target" => %{"base_url" => "http://web.test"}}}
    manifest = %{context.spec["manifest"] | "version" => 6, "status" => "empty", "products" => [web]}
    spec = %{context.spec | "kind" => "qa", "manifest" => manifest, "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))}
    test = self()
    folder = QaEvidence.folder(context.workspace, context.spec["ticket"]["issue_id"])
    evidence = Path.join(folder, "old-1.png")

    script = fn "code", _prompt, session, _turn_options ->
      %{specs: specs, call: call} = session.options[:runner_tools]
      assert "ui_look" in Enum.map(specs, & &1["name"])
      # What an earlier pass left is gone, whatever steps this one walks.
      refute File.exists?(evidence)
      # The run carries no adapter: the fault is answered, and kept as the run's evidence.
      assert %{"success" => true, "output" => output} = call.("ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
      assert output =~ "the run carries no web-playwright adapter for this host"
      # The call holds the pass's process: the test watches it end with the walk.
      {:env, environment} = :erlang.fun_info(call, :env)
      send(test, {:ui_sessions, Enum.find(List.flatten(environment), &is_pid/1)})
      record_step(session, "code", %{outcome: "passed"})
    end

    # The sandbox is there from a run of the ticket that was lost, with the evidence of its pass.
    File.mkdir_p!(folder)
    File.write!(evidence, "a picture")

    # A pass that goes on with a lost runner's session keeps what that session wrote.
    resume = %{"entry_step" => "code", "answers" => [], "awaiting" => [], "session_id" => "session-1"}

    resumed = fn "code", _prompt, session, _turn_options ->
      assert File.read!(evidence) == "a picture"
      record_step(session, "code", %{outcome: "passed"})
    end

    assert run_walk(%{context | spec: Map.put(spec, "resume", resume)}, resumed) == {:done, :handed_off}
    refute File.exists?(folder)
    File.mkdir_p!(folder)
    File.write!(evidence, "a picture")

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
    assert_received {:ui_sessions, ui_sessions}
    monitor = Process.monitor(ui_sessions)
    assert_receive {:DOWN, ^monitor, :process, ^ui_sessions, _reason}

    # Another kind of run has only runtime_add and the two services tools.
    script = fn "code", _prompt, session, _turn_options ->
      assert Enum.map(session.options[:runner_tools].specs, & &1["name"]) == ["runtime_add", "services", "start_service"]
      record_step(session, "code", %{outcome: "passed"})
    end

    assert run_walk(%{context | spec: %{spec | "kind" => "implementation"}}, script) == {:done, :handed_off}
  end

  describe "a QA pass's apps when the walk ends" do
    # A server that takes a second to go once told to: an end that did not wait for it would find it
    # still running.
    @slow_server "echo $$ > server.pid; trap 'sleep 1; exit 0' TERM; while :; do sleep 0.1; done"

    defp app_spec(context) do
      app = %{"start" => %{"run" => @slow_server, "source" => "package.json"}, "foreground" => true, "ready" => "test -f server.pid"}
      web = %{"name" => "Web", "kind" => "frontend", "platform" => "web", "path" => ".", "source" => "package.json", "app" => app, "ui" => %{"target" => %{"base_url" => "http://web.test"}}}
      manifest = %{context.spec["manifest"] | "version" => 6, "status" => "empty", "products" => [web]}
      %{context.spec | "kind" => "qa", "manifest" => manifest, "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))}
    end

    # The pass's sessions open on a fake adapter, and the app environment keeps its records here.
    defp app_options(context, script) do
      fake = FixtureApp.start(evidence_directory: Path.join(context.root, "evidence"))

      open_session = fn _product ->
        {:ok, session} = Session.open(fake.connect)
        {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}}
      end

      Keyword.put(walk_options(context, script), :ui_sessions_options,
        open_session: open_session,
        # No runtime the host added wraps the start: `$$` is then the group the test signals.
        app_options: [records_dir: Path.join(context.root, "records"), added_runtimes: %{}]
      )
    end

    defp server_alive?(context) do
      pid = context.workspace |> Path.join("server.pid") |> File.read!() |> String.trim()
      match?({_output, 0}, System.cmd("kill", ["-0", "--", "-#{pid}"], stderr_to_stdout: true))
    end

    test "a walk that hands off has stopped every app its pass started by the time it reports run.finished", context do
      test = self()

      script = fn "code", _prompt, session, _turn_options ->
        assert %{"success" => true} = session.options[:runner_tools].call.("ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
        send(test, {:running, server_alive?(context)})
        record_step(session, "code", %{outcome: "passed"})
      end

      spec = app_spec(context)
      assert Walk.run(spec, app_options(context, script)) == {:done, :handed_off}
      assert_received {:running, true}
      refute server_alive?(context)
      assert %{"type" => "run.finished", "payload" => %{"outcome" => "passed"}} = List.last(ReportBuffer.journal(context.names.buffer))
    end

    test "a UI tool that crashes has its error on the ticket, under the reference its answer gives", context do
      script = fn "code", _prompt, session, _turn_options ->
        assert crashed_reference(session) == ticket_crash_reference(context)
        record_step(session, "code", %{outcome: "passed"})
      end

      capture_log(fn -> assert Walk.run(app_spec(context), with_raising_sessions(app_options(context, script))) == {:done, :handed_off} end)
    end

    test "a stopped walk has stopped every app its pass started by the time it reports run.finished", context do
      test = self()

      script = fn "code", _prompt, session, _turn_options ->
        assert %{"success" => true} = session.options[:runner_tools].call.("ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
        send(test, :working)
        Process.sleep(:infinity)
      end

      options = app_options(context, script)
      task = Task.async(fn -> Walk.run(app_spec(context), options) end)
      Agent.update(context.walker, fn _old -> task.pid end)
      assert_receive :working, 10_000
      assert server_alive?(context)

      capture_log(fn ->
        send_line(context.control, %{type: "stop"})
        assert Task.await(task, 10_000) == {:stopped, "code"}
      end)

      refute server_alive?(context)
      assert %{"type" => "run.finished", "payload" => %{"outcome" => "stopped"}} = List.last(ReportBuffer.journal(context.names.buffer))
    end
  end

  describe "the files of a QA pass" do
    # An app on a fake adapter that writes its pictures in the pass's evidence folder, as a container's does.
    defp evidence_options(context, script) do
      folder = QaEvidence.folder(context.workspace, context.spec["ticket"]["issue_id"])
      fake = FixtureApp.start(evidence_directory: folder)
      send(self(), {:app, fake})

      open_session = fn _product ->
        {:ok, session} = Session.open(fake.connect)
        {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}}
      end

      {folder, Keyword.put(walk_options(context, script), :ui_sessions_options, open_session: open_session)}
    end

    defp tool!(call, name, arguments) do
      assert %{"success" => true, "output" => output} = call.(name, arguments)
      Jason.decode!(output)
    end

    # What an agent does in a pass: a transcript and a copy for the app to open, a look, the verdict.
    defp walk_as_an_agent(session, folder) do
      %{call: call} = session.options[:runner_tools]
      File.write!(Path.join(folder, "cli-transcript.md"), "$ bin/x\nexit: 0\n")
      assert %{"written" => opened} = tool!(call, "ui_write_workspace_file", %{"path" => "config/symphony.yml", "content" => "a: 1\n"})
      assert opened == Path.join(folder, "config/symphony.yml")
      tool!(call, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
      %{"picture" => picture} = tool!(call, "ui_look", %{"target" => "window"})
      evidence = [Path.join(folder, "cli-transcript.md"), picture, Path.join(folder, "gone.png"), "https://ci/7"]
      step = %{"name" => "Open it", "status" => "pass", "details" => "shown", "evidence" => evidence}
      tool!(call, "qa_verdict", %{"verdict" => "pass", "summary" => "Saved.", "steps" => [step]})
      picture
    end

    defp notes(context), do: for(%{"type" => "note", "payload" => %{"text" => text}} = note <- ReportBuffer.journal(context.names.buffer), do: {text, note["artifact_meta"] != nil})

    defp assert_pass_left_the_clone(context, spec, turn) do
      script = fn _step, prompt, session, turn_options -> turn.(prompt, session, turn_options) end
      {folder, options} = evidence_options(context, script)

      capture_log(fn -> assert Walk.run(spec, options) == {:done, :handed_off} end)
      assert_received {:picture, picture}

      assert git!(context.workspace, ["status", "--porcelain", "--ignored"]) == ""
      refute File.exists?(folder)

      notes = notes(context)
      assert {"QA report: cli-transcript.md", true} in notes
      assert Enum.count(notes, &(&1 == {"QA picture: #{picture}", true})) == 1
      assert Enum.any?(notes, fn {text, _artifact} -> text =~ "QA pass: gone.png, named as evidence, could not be kept: gone.png cannot be read: no such file" end)

      # The verdict names each file as the ticket does.
      %{"type" => "run.finished", "payload" => %{"qa" => qa}} = List.last(ReportBuffer.journal(context.names.buffer))
      %{"steps" => [%{"evidence" => named}]} = get_in(qa, ["stepped", "result"]) || qa["verdict"]
      assert named == ["cli-transcript.md", picture, "gone.png", "https://ci/7"]
    end

    test "are on the ticket and never in the clone after a pass of one session", context do
      test = self()
      folder = QaEvidence.folder(context.workspace, context.spec["ticket"]["issue_id"])

      turn = fn prompt, session, _turn_options ->
        assert prompt =~ "Append to `#{folder}/cli-transcript.md`."
        send(test, {:picture, walk_as_an_agent(session, folder)})
        record_step(session, "qa_pass", %{outcome: "passed"})
      end

      spec = Map.put(qa_spec(context, []), "prompt", "Append to `{{evidence_folder}}/cli-transcript.md`.")
      assert_pass_left_the_clone(context, spec, turn)
    end

    # A Linux host's sandbox: the clone is the root of its volume, beside which the user may not write.
    defp linux_sandbox(context) do
      previous = System.get_env("HOME")
      container = Path.join(context.root, "container")
      workspace = Path.join(container, "work")
      home = Path.join(context.root, "home")
      File.mkdir_p!(workspace)
      File.mkdir_p!(home)
      File.chmod!(container, 0o555)
      System.put_env("HOME", home)

      on_exit(fn ->
        System.put_env("HOME", previous)
        File.chmod!(container, 0o755)
        File.rm_rf!(context.root)
      end)

      %{context | workspace: workspace}
    end

    test "a stepped pass in a Linux host's sandbox keeps them in the user's home, with the file it resumes from", context do
      context = linux_sandbox(context)
      home = Path.join(context.root, "home")
      folder = Path.join(home, "qa-evidence-issue-1")
      test = self()

      turn = fn prompt, session, turn_options ->
        turn_options[:on_message].(%{event: :session_started, session_id: "session-1"})

        if prompt =~ "This turn is the `plan` step" do
          answer = %{needs_app: false, walk: [], screens: []}
          File.write!(Path.join(session.options[:agent_tmp_dir], "symphony-step-answer-plan.json"), Jason.encode!(answer))
        else
          assert prompt =~ "Write every file under `#{folder}/` or under `$TMPDIR`."
          send(test, {:resumed_from, File.exists?(Path.join(home, "qa-pass-issue-1.term"))})
          send(test, {:picture, walk_as_an_agent(session, folder)})
        end

        {:ok, %{session_id: "session-1"}}
      end

      plan = Enum.find(Phases.app_qa_steps("web"), &(&1.id == "plan"))
      assert_pass_left_the_clone(context, stepped_spec(context, [plan, review_step()]), turn)
      assert_received {:resumed_from, true}
    end

    test "are on the ticket and never in the clone after a stepped pass", context do
      test = self()
      folder = QaEvidence.folder(context.workspace, context.spec["ticket"]["issue_id"])

      turn = fn prompt, session, turn_options ->
        assert prompt =~ "Write every file under `#{folder}/` or under `$TMPDIR`."
        refute prompt =~ "{{evidence_folder}}"
        turn_options[:on_message].(%{event: :session_started, session_id: "session-review"})
        send(test, {:picture, walk_as_an_agent(session, folder)})
        {:ok, %{session_id: "session-review"}}
      end

      assert_pass_left_the_clone(context, stepped_spec(context, [review_step()]), turn)
    end

    test "without the run's secrets: a file that is not text and holds one is refused, and a secret too short to look for is named", context do
      unique = System.unique_integer([:positive])
      [token, flag] = names = ["WALK_TOKEN_#{unique}", "WALK_FLAG_#{unique}"]
      System.put_env(%{token => "tok-123456", flag => "true"})
      SecretRedaction.hold(["tok-123456"])

      on_exit(fn ->
        SecretRedaction.hold([])
        Enum.each(names, &System.delete_env/1)
      end)

      spec = put_in(qa_spec(context, []), ["manifest", "toolchain", "secrets"], names)
      folder = QaEvidence.folder(context.workspace, context.spec["ticket"]["issue_id"])
      {:ok, {_name, trace}} = :zip.create(~c"trace.zip", [{~c"trace.txt", "token=tok-123456"}], [:memory, uncompress: :all])

      turn = fn "qa_pass", _prompt, session, _turn_options ->
        %{call: call} = session.options[:runner_tools]
        for name <- ["trace.zip", "named.zip"], do: File.write!(Path.join(folder, name), trace)
        assert %{"success" => false, "output" => refused} = call.("ui_keep_file", %{"path" => "trace.zip"})
        assert refused =~ "trace.zip is not kept: it holds the value of one of the run's secrets"
        step = %{"name" => "Open it", "status" => "pass", "details" => "shown", "evidence" => ["named.zip"]}
        tool!(call, "qa_verdict", %{"verdict" => "pass", "summary" => "Saved.", "steps" => [step]})
        record_step(session, "qa_pass", %{outcome: "passed"})
      end

      {^folder, options} = evidence_options(context, turn)
      capture_log(fn -> assert Walk.run(spec, options) == {:done, :handed_off} end)

      assert [{short, false} | notes] = notes(context)
      assert short =~ "too short to be taken out" and String.ends_with?(short, ": #{flag}")

      for name <- ["trace.zip", "named.zip"] do
        assert Enum.any?(notes, fn {text, file?} -> text =~ "#{name} could not be kept: it holds the value of one of the run's secrets" and not file? end)
      end
    end

    test "leave the ticket's next run its own work alone to commit", context do
      folder = QaEvidence.folder(context.workspace, context.spec["ticket"]["issue_id"])

      pass = fn "qa_pass", _prompt, session, _turn_options ->
        walk_as_an_agent(session, folder)
        record_step(session, "qa_pass", %{outcome: "passed"})
      end

      # The pass is a run of its own, with its own reports.
      client = context.names.client
      buffer = :"qa_#{context.names.buffer}"
      directory = Path.join(context.root, "qa-buffer")
      start_supervised!({ReportBuffer, directory: directory, name: buffer, on_append: fn -> RunApiClient.flush(client) end}, id: buffer)
      {^folder, options} = evidence_options(context, pass)

      capture_log(fn ->
        assert Walk.run(qa_spec(context, []), Keyword.put(options, :report_buffer, buffer)) == {:done, :handed_off}
      end)

      working = fn "code", _prompt, session, _turn_options ->
        File.write!(Path.join(session.workspace, "own-work.txt"), "work\n")
        record_step(session, "code", %{outcome: "failed", returns_to: "nowhere"})
      end

      capture_log(fn -> assert {:failed, "code", _why} = run_walk(context, working) end)
      assert git!(context.workspace, ["status", "--porcelain"]) == ""
      assert context.workspace |> git!(["show", "--name-only", "--format=", "HEAD"]) |> String.trim() == "own-work.txt"
    end

    test "stay while the pass can go on: a usage limit that ended it keeps them for the ticket's next run", context do
      folder = QaEvidence.folder(context.workspace, context.spec["ticket"]["issue_id"])

      script = fn "qa_pass", _prompt, _session, _turn_options ->
        File.write!(Path.join(folder, "cli-transcript.md"), "$ bin/x\n")
        print_app_log(context)
        {:error, {:usage_limited, %{window: "five_hour", resets_at: DateTime.utc_now(), harness: "claude", message: "limit"}}}
      end

      capture_log(fn -> assert {:failed, "qa_pass", _why} = run_walk(%{context | spec: qa_spec(context, [])}, script) end)
      assert File.read!(Path.join(folder, "cli-transcript.md")) == "$ bin/x\n"
      refute File.exists?(QaEvidence.log_folder(folder)), "what the app printed, which may hold its secrets, outlives its pass"
    end
  end

  # What an app of the pass printed, where its environment writes it.
  defp print_app_log(context) do
    folder = context.workspace |> QaEvidence.folder(context.spec["ticket"]["issue_id"]) |> QaEvidence.log_folder()
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "app-Web.log"), "token=tok-123456\n")
    folder
  end

  describe "the closing gate of a QA pass, whatever ended it" do
    # A relayed session on a fake adapter, and a host that names an app still running. Each step of
    # the end is told to the test, with whether the run's end was reported by then.
    defp gate_options(context, script) do
      test = self()
      fake = FixtureApp.start(evidence_directory: Path.join(context.root, "evidence"))

      open_session = fn _product ->
        {:ok, session} = Session.open(fake.connect)
        {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities, fetch_evidence: fn _name -> {:error, :enoent} end}}
      end

      end_pass = fn ->
        stopped? = List.last(FakeAdapter.calls(fake)) == {"stop", %{}}
        finished? = Enum.any?(ReportBuffer.journal(context.names.buffer), &(&1["type"] == "run.finished"))
        send(test, {:host_asked, stopped?, finished?})
        {:not_closed, "on its host, App (pid 7) still running 5s after SIGKILL"}
      end

      Keyword.put(walk_options(context, script), :ui_sessions_options, open_session: open_session, end_pass: end_pass)
    end

    defp gate_spec(context) do
      web = %{"name" => "Web", "kind" => "frontend", "platform" => "web", "path" => ".", "source" => "package.json", "ui" => %{"target" => %{"base_url" => "http://web.test"}}}
      manifest = %{context.spec["manifest"] | "version" => 6, "status" => "empty", "products" => [web]}
      %{context.spec | "kind" => "qa", "manifest" => manifest, "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))}
    end

    defp start_app(session) do
      assert %{"success" => true} = session.options[:runner_tools].call.("ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
    end

    defp assert_gate(context) do
      assert_received {:host_asked, true, false}, "the host is asked once the app was told to stop, before the run's end is reported"
      journal = ReportBuffer.journal(context.names.buffer)
      notes = for %{"type" => "note", "payload" => %{"text" => text}} <- journal, do: text
      assert "QA environment fault: web: on its host, App (pid 7) still running 5s after SIGKILL" in notes
      %{"type" => "run.finished", "payload" => payload} = List.last(journal)
      payload
    end

    test "a pass that passed keeps its result, with the app left running as its fault", context do
      script = fn "code", _prompt, session, _turn_options ->
        start_app(session)
        record_step(session, "code", %{outcome: "passed"})
      end

      assert Walk.run(gate_spec(context), gate_options(context, script)) == {:done, :handed_off}
      assert %{"outcome" => "passed", "qa" => %{"app_started" => true, "faults" => [%{"kind" => "not_closed", "product" => "web"}]}} = assert_gate(context)
    end

    for {ended, reason} <- [{"agent crashed", {:port_exit, 137}}, {"turn timed out", :turn_timeout}] do
      @reason reason
      test "a pass whose #{ended}", context do
        script = fn "code", _prompt, session, _turn_options ->
          start_app(session)
          {:error, @reason}
        end

        capture_log(fn -> assert {:failed, "code", _why} = Walk.run(gate_spec(context), gate_options(context, script)) end)
        assert %{"outcome" => "failed", "qa" => %{"faults" => [%{"kind" => "not_closed"}]}} = assert_gate(context)
      end
    end

    test "a pass whose step failed", context do
      script = fn "code", _prompt, session, _turn_options ->
        start_app(session)
        record_step(session, "code", %{outcome: "failed", returns_to: "nowhere"})
      end

      assert {:failed, "code", _why} = Walk.run(gate_spec(context), gate_options(context, script))
      assert %{"outcome" => "failed", "qa" => %{"faults" => [%{"kind" => "not_closed"}]}} = assert_gate(context)
    end

    test "a pass that was stopped", context do
      test = self()

      script = fn "code", _prompt, session, _turn_options ->
        start_app(session)
        send(test, :working)
        Process.sleep(:infinity)
      end

      options = gate_options(context, script)
      task = Task.async(fn -> Walk.run(gate_spec(context), options) end)
      Agent.update(context.walker, fn _old -> task.pid end)
      assert_receive :working, 10_000

      capture_log(fn ->
        send_line(context.control, %{type: "stop"})
        assert Task.await(task, 10_000) == {:stopped, "code"}
      end)

      assert %{"outcome" => "stopped"} = assert_gate(context)
    end

    test "a stop that comes while the pass closes waits for its end, which is told once", context do
      test = self()

      end_pass = fn ->
        send(test, {:host_asked, self()})
        receive do: (:answer -> {:not_closed, "on its host, App (pid 7) still running 5s after SIGKILL"})
      end

      script = fn "code", _prompt, session, _turn_options ->
        start_app(session)
        record_step(session, "code", %{outcome: "passed"})
      end

      options = context |> gate_options(script) |> Keyword.update!(:ui_sessions_options, &Keyword.put(&1, :end_pass, end_pass))
      task = Task.async(fn -> Walk.run(gate_spec(context), options) end)
      assert_receive {:host_asked, sessions}, 10_000
      :ok = Walk.stop(task.pid)
      send(sessions, :answer)
      assert Task.await(task, 10_000) == {:done, :handed_off}
      refute_received {:host_asked, _sessions}
      journal = ReportBuffer.journal(context.names.buffer)
      assert ["QA environment fault: " <> _app] = for(%{"type" => "note", "payload" => %{"text" => "QA" <> _rest = text}} <- journal, do: text)
      assert %{"payload" => %{"outcome" => "passed", "qa" => %{"faults" => [%{"kind" => "not_closed"}]}}} = List.last(journal)
    end

    test "a pass stopped in the middle of a tool call is cut short and its host asked", context do
      test = self()

      script = fn "code", _prompt, session, _turn_options ->
        start_app(session)
        send(test, :working)
        session.options[:runner_tools].call.("ui_wait_for", %{"text" => "never shown", "timeout_ms" => 60_000})
      end

      options = context |> gate_options(script) |> Keyword.update!(:ui_sessions_options, &Keyword.put(&1, :close_waits_ms, %{calling: 50}))
      options = Keyword.update!(options, :ui_sessions_options, &Keyword.put(&1, :end_pass, fn -> {:not_closed, "on its host, App (pid 7)"} end))
      task = Task.async(fn -> Walk.run(gate_spec(context), options) end)
      assert_receive :working, 10_000
      Process.sleep(200)

      capture_log(fn ->
        :ok = Walk.stop(task.pid)
        assert Task.await(task, 5_000) == {:stopped, "code"}
      end)

      notes = for %{"type" => "note", "payload" => %{"text" => text}} <- ReportBuffer.journal(context.names.buffer), do: text
      assert "QA environment fault: web: its UI sessions were ended in the middle of a tool call; on its host, App (pid 7)" in notes
    end

    test "a pass whose walk crashed is closed before its end is reported, and the crash goes on", context do
      script = fn "code", _prompt, session, _turn_options ->
        start_app(session)
        exit(:harness_broke)
      end

      options = gate_options(context, script)

      capture_log(fn ->
        {walker, monitor} = spawn_monitor(fn -> Walk.run(gate_spec(context), options) end)
        assert_receive {:DOWN, ^monitor, :process, ^walker, :harness_broke}, 10_000
      end)

      assert %{"outcome" => "failed", "error" => "The runner's walk crashed: :harness_broke", "qa" => %{"app_started" => true, "faults" => [%{"kind" => "not_closed"}]}} = assert_gate(context)
    end

    test "a walk whose runner ends goes with it, and its pass is still closed", context do
      test = self()

      script = fn "code", _prompt, session, _turn_options ->
        start_app(session)
        send(test, :working)
        Process.sleep(:infinity)
      end

      options = gate_options(context, script)
      runner = spawn(fn -> send(test, {:walker, spawn_link(fn -> Walk.run(gate_spec(context), options) end)}) && Process.sleep(:infinity) end)
      assert_receive {:walker, walker}
      monitor = Process.monitor(walker)
      assert_receive :working, 10_000
      Process.exit(runner, :gone)
      assert_receive {:DOWN, ^monitor, :process, ^walker, :gone}, 5_000
      assert_receive {:host_asked, true, false}, 5_000
    end

    test "a pass stopped while its base's sessions are open asks the host of both", context do
      test = self()

      script = fn "code", _prompt, session, _turn_options ->
        start_app(session)
        print_app_log(context)
        send(test, :working)
        Process.sleep(:infinity)
      end

      options = gate_options(context, script)
      task = Task.async(fn -> Walk.run(gate_spec(context), options) end)
      assert_receive :working, 10_000
      # The stepped pass starts its base's sessions with the walker as their owner, and tells it of them.
      {:ok, manifest} = RepoManifest.from_document(gate_spec(context)["manifest"])

      {:ok, base} =
        options[:ui_sessions_options]
        |> Keyword.merge(
          manifest: manifest,
          workspace: context.root,
          evidence_directory: base_folder(context),
          owner: task.pid,
          announce: &send(task.pid, {Walk, :base_sessions, &1}),
          end_pass: fn ->
            # Slow enough that a result sent before the base's end would be in the journal by now.
            Process.sleep(300)
            finished? = Enum.any?(ReportBuffer.journal(context.names.buffer), &(&1["type"] == "run.finished"))
            send(test, {:asked_of_the_base, finished?})
            :closed
          end
        )
        |> UiSessions.start()

      assert File.dir?(base_folder(context))
      assert %{"success" => true} = UiSessions.call_tool(base, "ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})

      capture_log(fn ->
        :ok = Walk.stop(task.pid)
        assert Task.await(task, 10_000) == {:stopped, "code"}
      end)

      assert_received {:asked_of_the_base, false}, "the walk closed the base's sessions, and before it told the run's end"
      refute Process.alive?(base)
      refute File.exists?(base_folder(context))
      assert Path.wildcard(Path.join(context.root, "*-app-logs")) == []
      assert %{"outcome" => "stopped"} = assert_gate(context)
    end

    # Where the stepped pass draws the base's Gallery (`QaSteps.driver_options/3`).
    defp base_folder(context), do: QaEvidence.folder(context.workspace, context.spec["ticket"]["issue_id"]) <> ".qa-base"

    test "a walk that crashed as it drew the base's Gallery leaves none of its pictures, nor what the apps printed", context do
      script = fn "code", _prompt, _session, _turn_options ->
        File.mkdir_p!(base_folder(context))
        File.write!(Path.join(base_folder(context), "button-1-dark.png"), "png")
        print_app_log(context)
        exit(:drawing_broke)
      end

      capture_log(fn -> assert catch_exit(Walk.run(gate_spec(context), gate_options(context, script))) == :drawing_broke end)
      refute File.exists?(base_folder(context))
      assert Path.wildcard(Path.join(context.root, "*-app-logs")) == []
    end

    test "a pass stopped as it starts its sessions closes them, told to the walk after the stop", context do
      test = self()

      # The walk reads the stop before the sessions' pid, both there before it goes on.
      announce = fn ui_sessions ->
        walker = Agent.get(context.walker, & &1)
        true = :erlang.suspend_process(walker)
        send(walker, {Walk, :stop})
        send(walker, {Walk, :ui_sessions, ui_sessions})
        send(test, {:sessions, ui_sessions})
        true = :erlang.resume_process(walker)
      end

      script = fn "code", _prompt, _session, _turn_options -> Process.sleep(:infinity) end
      options = context |> gate_options(script) |> Keyword.update!(:ui_sessions_options, &[{:announce, announce} | &1])

      task =
        Task.async(fn ->
          walker = self()
          Agent.update(context.walker, fn _old -> walker end)
          Walk.run(gate_spec(context), options)
        end)

      capture_log(fn -> assert {:stopped, _step} = Task.await(task, 10_000) end)
      assert_received {:sessions, ui_sessions}
      refute Process.alive?(ui_sessions)
      refute_received {:host_asked, _stopped?, _finished?}, "no app was started, so the host has nothing to end"
    end

    test "a runner whose walk dies still has its sessions closed", context do
      test = self()

      script = fn "code", _prompt, session, _turn_options ->
        start_app(session)
        {:env, environment} = :erlang.fun_info(session.options[:runner_tools].call, :env)
        send(test, {:working, Enum.find(List.flatten(environment), &is_pid/1)})
        Process.sleep(:infinity)
      end

      options = gate_options(context, script)
      walker = spawn(fn -> Walk.run(gate_spec(context), options) end)
      assert_receive {:working, ui_sessions}, 10_000
      monitor = Process.monitor(ui_sessions)
      Process.exit(walker, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^ui_sessions, :normal}, 5_000
    end
  end

  # The host agent's app services, as the walk asks for them: each call told to the test.
  defmodule FakeAppServices do
    def start(socket, services, pass_id) do
      send(:walk_test, {:services_started, socket, services, pass_id})
      if Enum.any?(services, &(&1.name == "nosuch")), do: {:error, "the host could not start the app services nosuch (501): no Linux host"}, else: :ok
    end

    def add(socket, services, pass_id, _timeout_ms \\ nil) do
      send(:walk_test, {:services_added, socket, services, pass_id})

      cond do
        Enum.any?(services, &(&1.name == "nosuch")) -> {:error, {:refused, 501, "no container runtime"}}
        Enum.any?(services, &(&1.name == "unasked")) -> {:error, {:unreachable, "connection refused"}}
        true -> :ok
      end
    end

    def stop(socket, pass_id) do
      send(:walk_test, {:services_stopped, socket, pass_id})
      if pass_id == "run-1", do: :ok, else: {:error, "gone"}
    end
  end

  defp qa_spec(context, services) do
    app = %{"services" => Enum.map(services, & &1["name"])}
    web = %{"name" => "Web", "kind" => "frontend", "platform" => "web", "path" => ".", "source" => "package.json", "app" => app, "ui" => %{"target" => %{"base_url" => "http://web.test"}}}
    manifest = Map.merge(context.spec["manifest"], %{"version" => 6, "status" => "empty", "products" => [web], "services" => services})
    qa_pass = %{"id" => "qa_pass", "title" => "QA pass", "mode" => "delegated"}
    %{context.spec | "kind" => "qa", "manifest" => manifest, "steps" => [hd(context.spec["steps"]), qa_pass]}
  end

  defp declaring(spec, services), do: put_in(spec["manifest"], Map.merge(spec["manifest"], %{"version" => 6, "status" => "empty", "products" => [], "services" => services}))

  test "a code run starts no service unasked; its agent reads the catalogue and starts the one it needs, which goes with the run", context do
    Process.register(self(), :walk_test)
    redis = %{"name" => "redis", "version" => "7", "source" => "compose.yml", "required_by" => [%{"stage" => "qa"}]}
    home = Path.join(context.root, "home")

    script = fn
      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})

      "code", prompt, session, _turn_options ->
        refute prompt =~ "redis"
        %{call: call, specs: specs} = session.options[:runner_tools]
        assert Enum.map(specs, & &1["name"]) == ["runtime_add", "services", "start_service"]

        assert %{"services" => [%{"service" => "redis", "image" => "redis:7", "declared" => true, "running" => false}]} = Jason.decode!(call.("services", %{})["output"])
        started = Jason.decode!(call.("start_service", %{"service" => "redis"})["output"])

        assert started == %{
                 "service" => "redis",
                 "image" => "redis:7",
                 "declared" => true,
                 "running" => true,
                 "host" => "redis",
                 "port" => 6379,
                 "env" => %{"REDIS_URL" => "redis://redis:6379"},
                 "tests_env" => %{"REDIS_URL" => "redis://redis:6379/1"}
               }

        assert Jason.decode!(call.("services", %{"service" => "redis"})["output"]) == started
        # The agent's shell has the variables from its next command.
        assert %{"REDIS_URL" => "redis://redis:6379"} = Runtimes.variables(home)
        record_step(session, "code", %{outcome: "passed"})
    end

    options = Keyword.merge(walk_options(context, script), app_services: FakeAppServices, agent_socket: Path.join(context.root, "agent.sock"))
    assert Walk.run(declaring(context.spec, [redis]), options) == {:done, :handed_off}
    socket = Path.join(context.root, "agent.sock")
    refute_received {:services_started, _socket, _services, _pass}
    assert_received {:set_env, none} when none == %{}
    assert_received {:services_added, ^socket, [%{name: "redis", image: "redis:7"}], "run-1"}
    assert_received {:set_env, %{"REDIS_URL" => "redis://redis:6379"}}
    assert_received {:services_stopped, ^socket, "run-1"}

    assert [{"redis", "redis:7", "agent"}] =
             for(%{"type" => "service.started", "payload" => payload} <- ReportBuffer.journal(context.names.buffer), do: {payload["service"], payload["image"], payload["by"]})
  end

  test "a test runner's services start before it, by run_tests and by the Changed tests step, and one that cannot start is no failed test", context do
    Process.register(self(), :walk_test)
    socket = Path.join(context.root, "agent.sock")
    needed = &%{"name" => &1, "version" => "17", "source" => "compose.yml", "required_by" => [%{"stage" => "tests"}]}
    # Each command tells the database it was given.
    tells = &"sh tell.sh #{&1}"

    runner =
      &%{"name" => &1, "test_files" => ["#{&1}/*.sh"], "tool" => "shell", "source" => "test", "run" => tells.(&1), "before" => [%{"run" => tells.("before"), "source" => "test"}], "services" => &2}

    toolchain = %{"host" => "linux", "tests" => [runner.("site", ["postgres"]), runner.("broken", ["nosuch"])]}
    manifest = Map.merge(context.spec["manifest"], %{"version" => 7, "status" => "empty", "services" => Enum.map(~w(postgres nosuch), needed), "toolchain" => toolchain}) |> Map.delete("products")
    steps = Enum.filter(encoded_steps(manifest), &(&1["id"] in ["prepare", "code", "tests_changed"]))

    mcp_server = :"walk_mcp_#{System.unique_integer([:positive])}"
    start_supervised!({McpServer, name: mcp_server})
    test = self()

    script = fn "code", _prompt, session, _turn_options ->
      File.write!(Path.join(session.workspace, "tell.sh"), "echo $1 $DATABASE_URL >>#{context.root}/ran\n")

      for folder <- ~w(site broken) do
        file = Path.join([session.workspace, folder, "a.sh"])
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, "")
      end

      send(test, {:broken, call_tool!(session, mcp_server, "run_tests", %{"files" => ["broken/a.sh"]})})
      File.rm_rf!(Path.join(session.workspace, "broken"))
      commit!(session.workspace, "change")
      record_step(session, "code", %{outcome: "passed"})
    end

    spec = %{context.spec | "manifest" => manifest, "steps" => steps}
    options = Keyword.merge(walk_options(context, script), app_services: FakeAppServices, agent_socket: socket)
    assert Walk.run(spec, options) == {:done, :handed_off}

    assert_received {:broken, %{"content" => [%{"text" => answer}]}}
    assert %{"ran" => false, "failures" => [], "errors" => [%{"reason" => reason}]} = Jason.decode!(answer)
    assert reason =~ "the service nosuch, which these tests need, did not start, so none of them ran: This run's host starts no service containers"

    database = "postgres://postgres@postgres:5432/tests"
    assert File.read!(Path.join(context.root, "ran")) == "before #{database}\nsite #{database}\n"
    assert_received {:services_added, ^socket, [%{name: "nosuch"}], "run-1"}
    assert_received {:services_added, ^socket, [%{name: "postgres", image: "postgres:17"}], "run-1"}
    assert_received {:services_stopped, ^socket, "run-1"}
    journal = ReportBuffer.journal(context.names.buffer)
    assert [{"postgres", "manifest"}] = for(%{"type" => "service.started", "payload" => payload} <- journal, do: {payload["service"], payload["by"]})
  end

  test "a code run starts with the services attached to its ticket's runs: running before its agent, and recorded as the Conductor's", context do
    Process.register(self(), :walk_test)
    attached = [%{"name" => "redis", "image" => "redis:7", "env" => %{}, "port" => 6379}]

    script = fn
      "handoff", _prompt, session, _turn_options ->
        record_step(session, "handoff", %{outcome: "passed"})

      "code", _prompt, session, _turn_options ->
        read = Jason.decode!(session.options[:runner_tools].call.("services", %{"service" => "redis"})["output"])
        assert %{"service" => "redis", "image" => "redis:7", "running" => true, "env" => %{"REDIS_URL" => "redis://redis:6379"}} = read
        record_step(session, "code", %{outcome: "passed"})
    end

    options = Keyword.merge(walk_options(context, script), app_services: FakeAppServices)
    assert Walk.run(Map.put(context.spec, "services", attached), options) == {:done, :handed_off}
    assert_received {:services_started, nil, [%{name: "redis", image: "redis:7", env: %{}, port: 6379}], "run-1"}
    assert_received {:set_env, %{"REDIS_URL" => "redis://redis:6379"}}
    assert_received {:services_stopped, nil, "run-1"}
    assert [{"redis", "conductor"}] = for(%{"type" => "service.started", "payload" => p} <- ReportBuffer.journal(context.names.buffer), do: {p["service"], p["by"]})
  end

  test "a QA run starts its products' app services before the walk, passes on the verdict it holds, and reports the pass", context do
    Process.register(self(), :walk_test)
    postgres = %{"name" => "postgres", "version" => "16", "source" => "compose.yml", "required_by" => [%{"stage" => "qa"}]}
    spec = qa_spec(context, [postgres])
    verdict = %{"verdict" => "pass", "summary" => "Saved.", "steps" => [%{"name" => "Save", "status" => "pass"}]}

    spec = %{spec | "prompt" => "Drive it through the `{{tool_family:ui_}}` tools and end with `{{tool:qa_verdict}}`. Keep files under {{evidence_folder}}/."}

    script = fn "qa_pass", prompt, session, _turn_options ->
      assert prompt =~ "the `qa_pass` step"
      # The pass's prompt names each tool as the runner's harness, Claude Code, spells it, and its folder.
      assert prompt =~ "Drive it through the `mcp__symphony__ui_*` tools and end with `mcp__symphony__qa_verdict`. Keep files under /"
      refute prompt =~ "{{"
      %{call: call} = session.options[:runner_tools]
      assert %{"success" => true} = call.("qa_verdict", verdict)
      {:ok, %{}}
    end

    options = Keyword.merge(walk_options(context, script), app_services: FakeAppServices, agent_socket: Path.join(context.root, "agent.sock"))
    assert Walk.run(spec, options) == {:done, :handed_off}
    socket = Path.join(context.root, "agent.sock")
    assert_received {:services_started, ^socket, [%{name: "postgres", image: "postgres:16"}], "run-1"}
    assert_received {:services_stopped, ^socket, "run-1"}

    assert %{"type" => "run.finished", "payload" => %{"outcome" => "passed", "qa" => qa} = payload} = List.last(ReportBuffer.journal(context.names.buffer))
    assert qa == %{"verdict" => verdict, "gaps" => [], "evidence" => [], "app_started" => false, "faults" => []}
    refute Map.has_key?(payload, "workspace")
  end

  test "a QA pass builds its product with the started services' connection variables, the ones the host could not start left out", context do
    Process.register(self(), :walk_test)
    postgres = %{"name" => "postgres", "version" => "16", "source" => "compose.yml", "required_by" => [%{"stage" => "qa"}]}
    # A migrate step that, like pnpm migrate, fails without DATABASE_URL.
    migrate = %{"run" => ~S(echo "$DATABASE_URL|$REDIS_URL" > urls; test -n "$DATABASE_URL"), "source" => "package.json"}
    with_migrate = fn spec -> update_in(spec, ["manifest", "products"], fn [web] -> [put_in(web, ["app", "prepare"], [migrate])] end) end
    urls = Path.join(context.workspace, "urls")

    script = fn "qa_pass", _prompt, session, _turn_options ->
      session.options[:runner_tools].call.("ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
      {:ok, %{}}
    end

    # The product declares postgres; redis is attached to the ticket. Both started before the build.
    attached = [%{"name" => "redis", "image" => "redis:7", "env" => %{}, "port" => 6379}]
    spec = context |> qa_spec([postgres]) |> with_migrate.() |> Map.put("services", attached)
    capture_log(fn -> Walk.run(spec, Keyword.merge(walk_options(context, script), app_services: FakeAppServices)) end)
    assert_received {:services_started, nil, [%{name: "postgres"}, %{name: "redis"}], "run-1"}
    assert File.read!(urls) == "postgres://postgres@postgres:5432/postgres|redis://redis:6379\n"
    # Both run already as the app starts: none is asked for again.
    refute_received {:services_added, _socket, _services, _pass}

    finished = context.names.buffer |> ReportBuffer.journal() |> Enum.find(&(&1["type"] == "run.finished"))
    refute Enum.any?(finished["payload"]["qa"]["faults"], &(&1["kind"] in ["build", "services"]))

    # The host could not start one attached service: the pass goes on with the others, and the ticket says why.
    File.rm!(urls)
    attached = [%{"name" => "postgres", "image" => "postgres:16", "env" => %{}, "port" => 5432}, %{"name" => "nosuch", "image" => "nosuch:latest", "env" => %{}}]
    spec = %{(context |> qa_spec([]) |> with_migrate.() |> Map.put("services", attached)) | "run_id" => "run-2"}
    capture_log(fn -> Walk.run(spec, Keyword.merge(walk_options(context, script), app_services: FakeAppServices)) end)
    assert_received {:services_started, nil, [%{name: "postgres"}, %{name: "nosuch"}], "run-2"}
    assert_received {:services_added, nil, [%{name: "postgres"}], "run-2"}
    assert_received {:services_added, nil, [%{name: "nosuch"}], "run-2"}
    assert File.read!(urls) == "postgres://postgres@postgres:5432/postgres|\n"
    notes = for %{"type" => "note", "payload" => %{"text" => text}} <- ReportBuffer.journal(context.names.buffer), do: text
    assert [note] = Enum.filter(notes, &(&1 =~ "nosuch"))
    assert note =~ "The service nosuch did not start for this run, which goes on without it: "
    assert note =~ "no container runtime"

    # A product that declares a service the host could not start is refused before any prepare step runs.
    File.rm!(urls)
    nosuch = %{"name" => "nosuch", "source" => "compose.yml", "required_by" => [%{"stage" => "qa"}]}
    spec = %{(context |> qa_spec([postgres, nosuch]) |> with_migrate.()) | "run_id" => "run-3"}
    capture_log(fn -> Walk.run(spec, Keyword.merge(walk_options(context, script), app_services: FakeAppServices)) end)
    assert_received {:services_started, nil, [%{name: "postgres"}, %{name: "nosuch"}], "run-3"}
    refute File.exists?(urls)
  end

  describe "a coding run that looks at its web app" do
    @postgres %{"name" => "postgres", "version" => "16", "source" => "compose.yml", "required_by" => [%{"stage" => "qa"}]}
    @redis %{"name" => "redis", "version" => "7", "source" => "compose.yml", "required_by" => [%{"stage" => "qa"}]}
    @window %{"window" => %{"width" => 1280, "height" => 800}}

    # A manifest with a web product and a Mac app; the spec carries the web adapter, as the dispatcher gives it.
    defp coding_spec(context, options \\ []) do
      root = context.root
      prepare = ~s(echo "$DATABASE_URL|$REDIS_URL" >> #{root}/prepares; ) <> Keyword.get(options, :prepare, "true")

      app = %{
        "prepare" => [%{"run" => prepare, "source" => "package.json"}],
        "start" => %{"run" => "echo $$ > #{root}/server.pid; trap 'exit 0' TERM; while :; do sleep 0.1; done", "source" => "package.json"},
        "foreground" => true,
        "ready" => "test -f #{root}/server.pid",
        "services" => Keyword.get(options, :needs, [])
      }

      web = %{"name" => "Web", "kind" => "frontend", "platform" => "web", "path" => ".", "source" => "package.json", "app" => app, "ui" => %{"target" => %{"base_url" => "http://web.test"}}}
      mac = %{"name" => "Mac", "kind" => "frontend", "platform" => "macos", "path" => "macos", "source" => "Package.swift", "app" => %{"foreground" => true}}
      services = Keyword.get(options, :services, [])
      # A test command the agent's shell refuses, as any coding run's.
      tests = [%{"name" => "suite", "tool" => "shell", "test_files" => ["README.md"], "run" => "suite test {files}", "source" => "test"}]
      toolchain = %{"host" => "linux", "tests" => tests}
      manifest = Map.merge(context.spec["manifest"], %{"version" => 6, "status" => "empty", "products" => [web, mac], "services" => services, "toolchain" => toolchain})
      adapters = Keyword.get(options, :adapters, [%{"name" => "web-playwright", "tree" => "tree", "artifact" => nil}])
      %{context.spec | "manifest" => manifest, "kind" => Keyword.get(options, :kind, "implementation")} |> Map.put("adapters", adapters)
    end

    defp coding_options(context, script) do
      test = self()
      folder = QaEvidence.coding_folder(context.workspace, context.spec["ticket"]["issue_id"])
      fake = FixtureApp.start(evidence_directory: folder)

      open_session = fn product ->
        send(test, {:opened, product.name})
        {:ok, session} = Session.open(fake.connect)
        {:ok, %{session: session, adapter: "web-fake", capabilities: Session.hello(session).capabilities}}
      end

      walk_options(context, script)
      # No build store: the commits' builds are none of these tests' business.
      |> Keyword.merge(app_services: FakeAppServices, agent_socket: Path.join(context.root, "agent.sock"), commit_builds_options: [stored?: false])
      |> Keyword.put(:ui_sessions_options, open_session: open_session, app_options: [records_dir: Path.join(context.root, "records"), added_runtimes: %{}])
    end

    defp coding_server_alive?(context) do
      pid = context.root |> Path.join("server.pid") |> File.read!() |> String.trim()
      match?({_output, 0}, System.cmd("kill", ["-0", "--", "-#{pid}"], stderr_to_stdout: true))
    end

    defp tool_output(result), do: Jason.decode!(result["output"])

    test "two turns share one set of UI sessions: nothing starts before the first ui_* call, its services are added once, and the walk's end stops it all",
         context do
      Process.register(self(), :walk_test)
      test = self()
      socket = Path.join(context.root, "agent.sock")
      attached = [%{"name" => "redis", "image" => "redis:7", "env" => %{}, "port" => 6379}]

      script = fn
        "code", _prompt, session, _turn_options ->
          %{call: call, specs: specs} = session.options[:runner_tools]
          names = Enum.map(specs, & &1["name"])
          assert "ui_start_app" in names and "ui_look" in names
          refute "qa_verdict" in names
          # The shell keeps its test-command wrappers, as any coding run's.
          assert Map.has_key?(session.options[:extra_env], "BASH_ENV")
          refute_received {:services_added, _socket, _services, _pass}
          refute_received {:opened, _product}

          # The Mac app is never this run's to drive; the web product is the one started unnamed.
          assert %{"error" => %{"code" => "invalid_params", "detail" => refused}} = tool_output(call.("ui_start_app", Map.put(@window, "product", "Mac")))
          assert refused =~ "web; Mac is not one of them"
          assert %{"state" => "running"} = tool_output(call.("ui_start_app", @window))
          assert %{"picture" => _picture} = tool_output(call.("ui_look", %{"target" => "window"}))
          send(test, {:running, coding_server_alive?(context)})
          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          %{call: call} = session.options[:runner_tools]
          assert %{"state" => "running", "reused" => true} = tool_output(call.("ui_start_app", @window))
          refute_received {:services_added, _socket, _services, _pass}
          record_step(session, "handoff", %{outcome: "passed"})
      end

      spec = context |> coding_spec(needs: ["postgres", "redis"], services: [@postgres, @redis]) |> Map.put("services", attached)
      assert Walk.run(spec, coding_options(context, script)) == {:done, :handed_off}

      assert_received {:services_started, ^socket, [%{name: "redis"}], "run-1"}
      assert_received {:opened, "web"}
      # The attached redis kept running: only postgres was added, and the app got both.
      assert_received {:services_added, ^socket, [%{name: "postgres", image: "postgres:16"}], "run-1"}
      assert File.read!(Path.join(context.root, "prepares")) == "postgres://postgres@postgres:5432/postgres|redis://redis:6379\n"
      assert_received {:running, true}
      refute coding_server_alive?(context)
      assert_received {:services_stopped, ^socket, "run-1"}
      refute File.exists?(QaEvidence.coding_folder(context.workspace, "issue-1"))

      journal = ReportBuffer.journal(context.names.buffer)
      assert %{"type" => "run.finished", "payload" => %{"outcome" => "passed"} = finished} = List.last(journal)
      refute Map.has_key?(finished, "qa")
      notes = for %{"type" => "note", "payload" => %{"text" => text}} <- journal, do: text
      assert Enum.any?(notes, &String.starts_with?(&1, "Coding run picture: "))
      refute Enum.any?(notes, &(&1 =~ "QA"))
      assert [{"postgres", "manifest"}] = for(%{"type" => "service.started", "payload" => p} <- journal, p["service"] == "postgres", do: {p["service"], p["by"]})
    end

    test "a UI tool that crashes has its error on the ticket, under the reference its answer gives", context do
      Process.register(self(), :walk_test)

      script = fn
        "code", _prompt, session, _turn_options ->
          assert crashed_reference(session) == ticket_crash_reference(context)
          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      capture_log(fn -> assert Walk.run(coding_spec(context), with_raising_sessions(coding_options(context, script))) == {:done, :handed_off} end)
    end

    test "a build that fails is the tool's answer, with its output, and the run goes on with no fault reported", context do
      Process.register(self(), :walk_test)

      script = fn
        "code", _prompt, session, _turn_options ->
          %{call: call} = session.options[:runner_tools]
          result = call.("ui_start_app", @window)
          assert result["success"] == false
          assert %{"error" => %{"code" => "build_failed", "detail" => detail}} = tool_output(result)
          assert detail =~ "exited with status 3: the page does not compile"
          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      spec = coding_spec(context, prepare: "echo the page does not compile; exit 3")
      capture_log(fn -> assert Walk.run(spec, coding_options(context, script)) == {:done, :handed_off} end)
      assert %{"type" => "run.finished", "payload" => %{"outcome" => "passed"} = finished} = List.last(ReportBuffer.journal(context.names.buffer))
      refute Map.has_key?(finished, "qa")
    end

    test "the agent opens the app it added to its workspace's manifest, and a manifest it broke is the tools' answer", context do
      Process.register(self(), :walk_test)
      spec = coding_spec(context)
      path = Path.join(context.workspace, ".symphony/manifest.yml")

      script = fn
        "code", _prompt, session, _turn_options ->
          %{call: call} = session.options[:runner_tools]
          File.mkdir_p!(Path.dirname(path))
          [web, mac] = spec["manifest"]["products"]
          docs = %{web | "name" => "Docs", "path" => "docs"}
          File.write!(path, Jason.encode!(%{spec["manifest"] | "products" => [web, docs, mac]}))
          assert %{"state" => "running"} = tool_output(call.("ui_start_app", Map.put(@window, "product", "docs")))

          File.write!(path, "version: 7\nstatus: mapped\n")
          assert %{"error" => %{"code" => "invalid_params", "detail" => detail}} = tool_output(call.("ui_open", %{"route" => "/"}))
          assert detail =~ ".symphony/manifest.yml of the workspace is not a manifest Symphony takes: "
          File.rm!(path)
          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      assert Walk.run(spec, coding_options(context, script)) == {:done, :handed_off}
      refute coding_server_alive?(context)
    end

    test "a service the branch's own manifest makes the app need comes up as the app starts, with no call of the agent's", context do
      Process.register(self(), :walk_test)
      spec = coding_spec(context, needs: ["postgres"], services: [@postgres, @redis])
      path = Path.join(context.workspace, ".symphony/manifest.yml")

      needing = fn services ->
        [web, mac] = spec["manifest"]["products"]
        nosuch = %{"name" => "nosuch", "source" => "compose.yml", "required_by" => [%{"stage" => "qa"}]}
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, Jason.encode!(%{spec["manifest"] | "products" => [put_in(web, ["app", "services"], services), mac], "services" => [@postgres, @redis, nosuch]}))
      end

      script = fn
        "code", _prompt, session, _turn_options ->
          %{call: call} = session.options[:runner_tools]
          assert %{"state" => "running"} = tool_output(call.("ui_start_app", @window))

          needing.(["postgres", "nosuch"])
          assert %{"environment_fault" => %{"detail" => detail}} = tool_output(call.("ui_start_app", @window))
          assert detail =~ "the service nosuch, which the app of web needs, did not start"

          needing.(["postgres", "redis"])
          assert %{"state" => "running"} = tool_output(call.("ui_start_app", @window))
          File.rm!(path)
          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      assert Walk.run(spec, coding_options(context, script)) == {:done, :handed_off}
      database = "postgres://postgres@postgres:5432/postgres"
      assert File.read!(Path.join(context.root, "prepares")) == "#{database}|\n#{database}|redis://redis:6379\n"
      journal = ReportBuffer.journal(context.names.buffer)
      assert [{"postgres", "manifest"}, {"redis", "manifest"}] = for(%{"type" => "service.started", "payload" => p} <- journal, do: {p["service"], p["by"]})
      assert_received {:services_stopped, _socket, "run-1"}
    end

    test "services the host could not start are the products' answer, and the run goes on with no fault reported", context do
      Process.register(self(), :walk_test)

      services_script = fn
        "code", _prompt, session, _turn_options ->
          %{call: call} = session.options[:runner_tools]
          assert %{"environment_fault" => %{"detail" => detail}} = tool_output(call.("ui_start_app", @window))
          assert detail =~ "the service nosuch, which the app of web needs, did not start, so web was not started: This run's host starts no service containers: no container runtime"
          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      nosuch = %{"name" => "nosuch", "source" => "compose.yml", "required_by" => [%{"stage" => "qa"}]}
      spec = coding_spec(context, needs: ["nosuch"], services: [nosuch])
      capture_log(fn -> assert Walk.run(spec, coding_options(context, services_script)) == {:done, :handed_off} end)
      assert_received {:services_added, _socket, [%{name: "nosuch"}], "run-1"}
      assert %{"type" => "run.finished", "payload" => %{"outcome" => "passed"} = finished} = List.last(ReportBuffer.journal(context.names.buffer))
      refute Map.has_key?(finished, "qa")
    end

    test "a host agent that cannot be asked for the services is the products' answer too", context do
      Process.register(self(), :walk_test)

      script = fn
        "code", _prompt, session, _turn_options ->
          %{call: call} = session.options[:runner_tools]
          assert %{"environment_fault" => %{"detail" => detail}} = tool_output(call.("ui_start_app", @window))
          assert detail =~ "the service unasked, which the app of web needs, did not start, so web was not started: The host agent could not be asked: connection refused"
          record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      unasked = %{"name" => "unasked", "source" => "compose.yml", "required_by" => [%{"stage" => "qa"}]}
      spec = coding_spec(context, needs: ["unasked"], services: [unasked])
      capture_log(fn -> assert Walk.run(spec, coding_options(context, script)) == {:done, :handed_off} end)
    end

    test "a run that is stopped stops its app and services and removes its folder", context do
      Process.register(self(), :walk_test)
      test = self()

      script = fn "code", _prompt, session, _turn_options ->
        assert %{"state" => "running"} = tool_output(session.options[:runner_tools].call.("ui_start_app", @window))
        send(test, :working)
        Process.sleep(:infinity)
      end

      spec = coding_spec(context, needs: ["postgres"], services: [@postgres])
      task = Task.async(fn -> Walk.run(spec, coding_options(context, script)) end)
      Agent.update(context.walker, fn _old -> task.pid end)
      assert_receive :working, 10_000
      assert coding_server_alive?(context)

      capture_log(fn ->
        send_line(context.control, %{type: "stop"})
        assert Task.await(task, 10_000) == {:stopped, "code"}
      end)

      refute coding_server_alive?(context)
      assert_received {:services_stopped, _socket, "run-1"}
      refute File.exists?(QaEvidence.coding_folder(context.workspace, "issue-1"))
    end

    test "a run whose walk crashes stops its app and services and removes its folder", context do
      Process.register(self(), :walk_test)

      crashing = fn "code", _prompt, session, _turn_options ->
        assert %{"state" => "running"} = tool_output(session.options[:runner_tools].call.("ui_start_app", @window))
        exit(:harness_broke)
      end

      spec = coding_spec(context, needs: ["postgres"], services: [@postgres])
      options = coding_options(context, crashing)

      capture_log(fn ->
        {walker, monitor} = spawn_monitor(fn -> Walk.run(spec, options) end)
        assert_receive {:DOWN, ^monitor, :process, ^walker, :harness_broke}, 10_000
      end)

      refute coding_server_alive?(context)
      assert_received {:services_stopped, _socket, "run-1"}
      refute File.exists?(QaEvidence.coding_folder(context.workspace, "issue-1"))
    end

    defp assert_no_ui_tools(context, options) do
      test = self()

      script = fn step, _prompt, session, _turn_options ->
        names = Enum.map(session.options[:runner_tools].specs, & &1["name"])
        send(test, {:ui_tools, step, Enum.filter(names, &String.starts_with?(&1, "ui_"))})
        record_step(session, step, %{outcome: "passed"})
      end

      assert Walk.run(coding_spec(context, options), coding_options(context, script)) == {:done, :handed_off}
      assert_received {:ui_tools, "code", []}
      refute_received {:ui_tools, _step, [_ | _]}
      refute_received {:opened, _product}
    end

    test "a coding run whose spec carries no web adapter gets no ui_* tools", context do
      assert_no_ui_tools(context, adapters: [])
    end

    test "a CI Fix run gets no ui_* tools, though its repository has a web product", context do
      assert_no_ui_tools(context, kind: "ci_fix")
    end
  end

  describe "a stepped QA pass" do
    defp stepped_spec(context, steps, of_pass \\ %{}) do
      job = %{
        issue: %Issue{id: "issue-1", identifier: "TP-1", title: "A page", description: "1. Open it.", state: "QA"},
        sha: "abc123",
        repo_key: "repo",
        run_id: "run-1",
        on_host: true,
        playbooks: [%{kind: "web", prompt: "Intro."}],
        journey: %{source: "the ticket", text: "1. Open it.", steps: []},
        proofs: [],
        token_limit: nil,
        run_profile: nil,
        prompt_parts: %{intro: "You verify TP-1.", issue: "The ticket.", design: "They are in `{{ticket_files_folder}}/`.", ticket_files: "Files: `{{ticket_files_folder}}/`."},
        design_checks: [],
        pages: ["home"]
      }

      blob = %{job: Map.merge(job, of_pass), steps: steps, parent: nil} |> :erlang.term_to_binary() |> Base.encode64()
      spec = qa_spec(context, [])
      Map.put(spec, "qa", %{"stepped" => %{"pass" => blob}})
    end

    # A site's own settings: its data is a folder of `fixtures`, by a name that is not Symphony's.
    defp launch_settings do
      %{"data" => %{"description" => "The shop's data", "directory" => "fixtures", "effect" => %{"route" => "/?data={value}"}}}
    end

    defp review_step do
      %Phases.Step{id: "review", title: "Review", mode: "orchestrated", prompt: "Give the verdict."}
    end

    test "walks Symphony's steps with the run's tools, its app put on the place a check starts from, and its end rides on run.finished", context do
      verdict = %{"verdict" => "pass", "summary" => "Saved.", "steps" => [%{"name" => "Open it", "status" => "pass", "details" => "shown"}]}
      test = self()
      mcp_server = :"walk_mcp_#{System.unique_integer([:positive])}"
      start_supervised!({McpServer, name: mcp_server})
      folder = QaEvidence.folder(context.workspace, context.spec["ticket"]["issue_id"])

      script = fn step, prompt, session, turn_options ->
        %{call: call} = session.options[:runner_tools]
        turn_options[:on_message].(%{event: :session_started, session_id: "session-1"})
        answer = &File.write!(Path.join(session.options[:agent_tmp_dir], "symphony-step-answer-#{&1}.json"), Jason.encode!(&2))

        case step do
          "plan" ->
            # What the Conductor says while the step works is read with its next tool's answer, and opens no later step.
            send_line(context.control, %{type: "steer", text: "Walk the phone too."})
            wait_for_steer(context.names.steers)
            send(test, {:planned, prompt, call_tool!(session, mcp_server, "ui_places", %{})})
            brief = %{step: 1, where: "Other", do: "Open it", expect: "It shows", screenshots: []}
            answer.("plan", %{needs_app: true, walk: [brief], screens: []})

          "walk_1" ->
            %{"success" => true, "output" => places} = call.("ui_places", %{})
            send(test, {:walked, prompt, Jason.decode!(places)})
            %{"picture" => picture} = tool!(call, "ui_look", %{"target" => "window"})
            send(test, {:picture, picture})
            File.write!(Path.join(folder, "transcript.md"), "$ bin/x\n")
            # Named with what each shows, as an agent does unasked; told so, by its path alone.
            refused? = prompt =~ "Your last answer was refused"
            file = Path.join(session.options[:agent_tmp_dir], "symphony-step-answer-walk_1.json")
            if refused?, do: send(test, {:refused, prompt, File.read(file)})
            shows = if refused?, do: "", else: " (c1 open page)"
            evidence = for name <- [picture, "transcript.md"], do: Path.join(folder, name) <> shows
            answer.("walk_1", %{status: "pass", expected: "It shows", actual: "It shows", details: "shown", evidence: evidence})

          "review" ->
            send(test, {:stepped_turn, prompt, session.options})
            assert %{"success" => true} = call.("qa_verdict", verdict)
        end

        {:ok, %{session_id: "session-1"}}
      end

      # The list every app's pass walks, on the web here.
      steps = Enum.reject(Phases.app_qa_steps("web"), &(&1.id == "review")) ++ [review_step()]
      setting = %{source: "fixture", fixture: "fixtures/shop", place: %{name: "other", params: %{}}, window: %{width: 1440, height: 900}}
      walked = %{number: 1, text: "1. Open it.", check_id: "c1", setting: setting}
      journey = %{source: "the plan", text: "1. Open it.", steps: [walked]}
      playbooks = [%{kind: "web", prompt: "Intro."}]
      spec = stepped_spec(context, steps, %{playbooks: playbooks, journey: journey})
      places = Map.take(FixtureApp.fixture()["places"], ["home", "other"])
      ui = %{"app_id" => "http://web.test", "target" => %{"test_id_attribute" => "data-cy"}, "places" => places, "launch_settings" => launch_settings()}
      site = %{"id" => "web", "kind" => "client", "platforms" => ["web"], "paths" => ["**"], "delivery" => "deploy", "source" => "package.json", "ui" => %{"web" => ui}}
      manifest = %{"version" => 7, "status" => "mapped", "facts_hash" => "0123456789abcdef", "parts" => [site], "toolchain" => spec["manifest"]["toolchain"]}
      spec = %{spec | "manifest" => manifest}
      {^folder, options} = evidence_options(context, script)

      assert Walk.run(spec, options) == {:done, :handed_off}

      # Each step is told the folder the ticket's files are in, which Symphony could not know.
      ticket_files = Path.join(context.root, "ticket-files-issue-1")
      assert_received {:planned, planned, %{"content" => [_places, %{"text" => guidance}]}}
      assert guidance =~ "<conductor_guidance>\nWalk the phone too.\n</conductor_guidance>"
      assert planned =~ "They are in `#{ticket_files}/`."

      # The walk's session finds the app there.
      assert_received {:walked, prompt, %{"showing" => showing}}
      assert "other" in Enum.map(showing, & &1["place"])
      assert prompt =~ "Symphony put it on the place your step starts from"
      refute prompt =~ "Walk the phone too."
      assert prompt =~ "Files: `#{ticket_files}/`."
      # On the check's fixture, in the setting the site declares for it.
      assert prompt =~ "in this step's setting: on the fixture `fixtures/shop`"
      assert_received {:app, fake}
      assert "/?data=fixtures/shop" in for({"start", started} <- FakeAdapter.calls(fake), do: started["target"]["start_route"])
      # Each tool as the runner's harness, Claude Code, spells it to the session.
      assert prompt =~ "You drive web on web, through the `mcp__symphony__ui_*` tools, which its web-playwright adapter answers."

      assert_received {:stepped_turn, prompt, options}
      assert prompt =~ "Give the verdict."
      assert prompt =~ "Files: `#{ticket_files}/`."
      assert options[:sandbox] == :host_provided

      # The captioned entries were told to the walk's session: its corrected answer keeps each file, with no false note.
      assert_received {:picture, first}
      assert_received {:picture, picture}
      assert_received {:refused, refused, {:ok, left}}
      # The refused answer is still in its file, for the agent to read and correct.
      assert %{"status" => "pass", "evidence" => [_picture, _transcript]} = Jason.decode!(left)

      assert refused =~
               "Your last answer was refused: `#{Path.join(folder, first)} (c1 open page)`, `#{Path.join(folder, "transcript.md")} (c1 open page)` in `evidence` " <>
                 "names no file: each `evidence` entry is one path of a file in #{folder}/, nothing after it; what a picture shows goes in `details`. The file is as you left it"

      refute prompt =~ "Named as evidence but not written"
      notes = notes(context)
      assert Enum.count(notes, &(&1 == {"QA picture: #{picture}", true})) == 1
      assert Enum.count(notes, &(&1 == {"QA report: transcript.md", true})) == 1
      refute Enum.any?(notes, fn {text, _file?} -> text =~ "named as evidence" end)

      journal = ReportBuffer.journal(context.names.buffer)
      assert %{"type" => "run.finished", "payload" => %{"outcome" => "passed", "qa" => %{"stepped" => stepped}}} = List.last(journal)
      assert %{"result" => %{"verdict" => "pass"}} = stepped
      assert {:ok, %{result: %{verdict: :pass, steps: [%{name: "Open it", status: "pass"} | _]}}} = SteppedQa.read_result(Jason.decode!(Jason.encode!(stepped)))
      assert Enum.any?(journal, &(&1["type"] == "agent.event"))
    end

    # What the Conductor's watch says to the pass, down the way it goes: Symphony's command to the run's host, and
    # the line the host's agent writes to the runner's control socket.
    defp steer_as_the_conductor!(context, words) do
      answer = Jason.encode!(%{instructions: nil, steer: %{message: words, when: "now"}})
      profile = %{kind: :qa, model: "m", harness: "claude"}
      run = %{issue_id: context.issue_id, run_id: "run-1", repo_key: "default", run_profile: profile}
      {:ok, _pending} = Control.connect(context.host_id, nil)
      assert Conductor.watch(run, "qa_step_answer", turn: fn _plan, _issue, _run_id, _prompt -> {:ok, [answer], 5} end) == :ok
      assert_receive {CommandStream, :command, %{id: id, type: "run.steer", run_id: "run-1"} = command}
      send_line(context.control, command |> Map.take([:text, :failed_step]) |> Map.put(:type, "steer"))
      wait_for_steer(context.names.steers)
      assert {:ok, _command} = Control.acknowledge(context.host_id, id)
    end

    test "the Conductor's words open the pass's next step, and what came during its last one is said in a note", context do
      issue_id = "issue-walk-steer-#{System.unique_integer([:positive])}"
      :ok = RunStore.put_ticket_state(%{repo_key: "default", issue_id: issue_id, issue_identifier: "TP-1", phase: "QA"})
      context = Map.merge(context, %{issue_id: issue_id, host_id: "hst_#{issue_id}"})
      ticket = %{repo_key: "default", issue_id: issue_id}
      :ok = RunStore.put_run_spec("run-1", %{run_id: "run-1", host_id: context.host_id, ticket: ticket})

      on_exit(fn ->
        RunStore.delete_run_spec("run-1")
        RunStore.delete_ticket_state(issue_id)
      end)

      script = fn step, _prompt, session, _turn_options ->
        case step do
          "plan" ->
            steer_as_the_conductor!(context, "Judge the empty state too.")
            answer = %{needs_app: false, walk: [], screens: []}
            File.write!(Path.join(session.options[:agent_tmp_dir], "symphony-step-answer-plan.json"), Jason.encode!(answer))

          "review" ->
            steer_as_the_conductor!(context, "Look at the footer.")
            verdict = %{"verdict" => "pass", "summary" => "Saved.", "steps" => [%{"name" => "Open it", "status" => "pass", "details" => "shown"}]}
            assert %{"success" => true} = session.options[:runner_tools].call.("qa_verdict", verdict)
        end

        {:ok, %{session_id: "session-1"}}
      end

      plan = Enum.find(Phases.app_qa_steps("web"), &(&1.id == "plan"))
      assert run_walk(%{context | spec: stepped_spec(context, [plan, review_step()])}, script) == {:done, :handed_off}

      assert_received {:turn, "plan", _session, planned}
      refute planned =~ "Guidance from the Conductor"
      assert_received {:turn, "review", _session, reviewed}
      assert reviewed =~ "<conductor_guidance>\nJudge the empty state too.\n</conductor_guidance>"

      notes = for %{"type" => "note", "payload" => %{"text" => text}} <- ReportBuffer.journal(context.names.buffer), do: text
      assert ["The Conductor's guidance came too late in this run, so its agent never read it: Look at the footer."] = Enum.filter(notes, &(&1 =~ "guidance"))
    end

    test "a pass that cannot end, or cannot be read, fails the run", context do
      script = fn _step, _prompt, _session, _turn_options -> {:error, :port_exit} end
      assert {:failed, "qa", reason} = run_walk(%{context | spec: stepped_spec(context, [review_step()])}, script)
      assert reason =~ "The QA pass could not end"
      assert %{"payload" => %{"qa" => %{"stepped" => %{"error" => error}}}} = List.last(ReportBuffer.journal(context.names.buffer))
      assert error == "qa agent failed: port exit"

      unread = put_in(qa_spec(context, []), ["qa"], %{"stepped" => %{"pass" => "not base64!"}})
      assert run_walk(%{context | spec: unread}, nil) == {:failed, "qa", "The spec's stepped QA pass could not be read."}
    end
  end

  test "a pass that ends on what its host could not give it reports the fault, and whose it is", context do
    Process.register(self(), :walk_test)
    nosuch = %{"name" => "nosuch", "source" => "compose.yml", "required_by" => [%{"stage" => "qa"}]}

    script = fn "qa_pass", _prompt, session, _turn_options ->
      %{call: call} = session.options[:runner_tools]
      call.("ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
      {:ok, %{}}
    end

    capture_log(fn -> Walk.run(qa_spec(context, [nosuch]), Keyword.merge(walk_options(context, script), app_services: FakeAppServices)) end)

    assert %{"type" => "run.finished", "payload" => %{"qa" => %{"faults" => [fault]}}} =
             context.names.buffer |> ReportBuffer.journal() |> Enum.find(&(&1["type"] == "run.finished"))

    assert %{"kind" => "services", "product" => "web", "detail" => "web needs the service nosuch, which the host did not start: " <> _why} = fault
  end

  test "a pass whose change builds silently and fails reports a build fault Symphony accepts at the run's end", context do
    script = fn "qa_pass", _prompt, session, _turn_options ->
      %{call: call} = session.options[:runner_tools]
      assert %{"success" => false, "output" => output} = call.("ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
      assert output =~ "build_failed"
      {:ok, %{}}
    end

    spec = update_in(qa_spec(context, []), ["manifest", "products"], fn [web] -> [put_in(web, ["app", "prepare"], [%{"run" => "exit 3", "source" => "test"}])] end)
    capture_log(fn -> Walk.run(spec, walk_options(context, script)) end)

    finished = context.names.buffer |> ReportBuffer.journal() |> Enum.find(&(&1["type"] == "run.finished"))
    assert %{"payload" => %{"qa" => %{"faults" => [%{"kind" => "build", "command" => "exit 3", "exit_status" => 3} = fault]}}} = finished
    refute Map.has_key?(fault, "output")
    assert {:ok, [_report]} = Report.validate("run-1", [finished])
  end

  test "app services the host cannot start leave the products a fault; a stop removes them; a QA run with none asks nothing", context do
    Process.register(self(), :walk_test)
    nosuch = %{"name" => "nosuch", "source" => "compose.yml", "required_by" => [%{"stage" => "qa"}]}
    spec = %{qa_spec(context, [nosuch]) | "run_id" => "run-2"}
    test = self()

    script = fn "qa_pass", _prompt, session, _turn_options ->
      %{call: call} = session.options[:runner_tools]
      assert %{"success" => true, "output" => output} = call.("ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
      assert output =~ "web needs the service nosuch, which the host did not start: the host could not start the app services nosuch"
      send(test, :working)
      Process.sleep(:infinity)
    end

    options = Keyword.merge(walk_options(context, script), app_services: FakeAppServices)

    log =
      capture_log(fn ->
        task = Task.async(fn -> Walk.run(spec, options) end)
        Agent.update(context.walker, fn _old -> task.pid end)
        assert_receive :working, 10_000
        send_line(context.control, %{type: "stop"})
        assert Task.await(task, 10_000) == {:stopped, "qa_pass"}
      end)

    assert log =~ "could not start its service nosuch"
    assert_received {:services_started, nil, [%{name: "nosuch", image: "nosuch:latest"}], "run-2"}
    assert log =~ "could not remove its app services: gone"
    assert_received {:services_stopped, nil, "run-2"}
    # A stopped pass reached no verdict: its end carries none.
    assert %{"type" => "run.finished", "payload" => %{"outcome" => "stopped"} = stopped} = List.last(ReportBuffer.journal(context.names.buffer))
    refute Map.has_key?(stopped, "qa")

    # A QA run whose products name none asks the host for nothing.
    spec = qa_spec(context, [])

    script = fn "qa_pass", _prompt, _session, _turn_options -> {:ok, %{}} end
    capture_log(fn -> Walk.run(spec, Keyword.merge(walk_options(context, script), app_services: FakeAppServices)) end)
    refute_received {:services_started, _socket, _services, _pass}
    refute_received {:services_stopped, _socket, _pass}
  end

  test "a ticket whose last run stopped mid-step goes on at that step, resuming its session", context do
    started = %Event{id: "event-0", seq: 1, at: DateTime.utc_now(), type: "step.started", actor: %{kind: :machine}, run_id: "run-0"}
    started = %{started | payload: %{step_id: "code"}}
    ticket_context = TicketContext.empty() |> Map.merge(%{events: [started], interrupted_run: %{run_id: "run-0", session_id: "session-0", state: "In Progress"}}) |> TicketContext.encode()
    spec = %{context.spec | "context" => ticket_context, "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))}

    script = fn "code", prompt, session, _turn_options ->
      assert prompt =~ "This run was cut off"
      record_step(session, "code", %{outcome: "passed"})
    end

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
    assert_received {:turn, "code", "session-0", _prompt}
  end

  test "a run that takes over between a failure's merge and the agent's turn tells the agent of both", context do
    details = %{step_id: "code_checks", branch: "main", files: ["fixed.txt"], file_count: 41, head_before: "abc123", reason: "merged"}
    failed = %{step_id: "fast_checks", title: "Fast checks", mode: "machine", outcome: "failed", returns_to: "code"}
    merged = %{text: "merged", signal: PhaseSteps.base_merged_signal(), signal_details: %{details | step_id: "fast_checks"}}
    recorded = [{"note", merged}, {"step.completed", failed}, {"note", merged}, {"note", %{merged | signal_details: details}}, {"note", %{text: "Another."}}]

    events =
      for {{type, payload}, seq} <- Enum.with_index(recorded, 1) do
        %{
          Event.normalize(%{id: "event-#{seq}", type: type, payload: payload, run_id: "run-0"})
          | seq: seq,
            at: DateTime.add(~U[2026-12-25 10:00:00.000000Z], seq),
            artifacts: if(type == "step.completed", do: ["artifact-0"], else: [])
        }
      end

    interrupted = %{run_id: "run-0", session_id: "session-0", state: "In Progress"}
    past = %{TicketContext.empty() | events: events, interrupted_run: interrupted, artifacts: %{"artifact-0" => "$ check\n1 test failed\n"}}
    spec = %{context.spec | "context" => TicketContext.encode(past), "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code", "fast_checks"]))}

    script = fn "code", prompt, session, _turn_options ->
      assert prompt =~ "The `fast_checks` step"
      assert prompt =~ "1 test failed"
      assert prompt =~ "After that failure Symphony merged main into this branch"
      assert prompt =~ "The merge brought in fixed.txt and 40 more (`git diff --name-only abc123 HEAD` lists them). Run the failed test first"
      record_step(session, "code", %{outcome: "passed"})
    end

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
  end

  test "a run whose ticket still owes its pull request is told to open it", context do
    ticket_context = TicketContext.encode(%{TicketContext.empty() | pull_request_owed: true})
    spec = %{context.spec | "context" => ticket_context, "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))}

    script = fn "code", prompt, session, _turn_options ->
      assert prompt =~ "ended without opening one, and Symphony does not open it: open it with `mcp__symphony__github_create_pull_request`"
      record_step(session, "code", %{outcome: "passed"})
    end

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
  end

  test "a spec that resumes a question a lost run asked enters at its step with the answer, in that run's session, and asks nothing", context do
    resume = %{"entry_step" => "code", "answer" => %{"text" => "Use A", "option" => 1, "label" => "A"}, "session_id" => "session-0"}
    spec = %{context.spec | "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))} |> Map.put("resume", resume)

    script = fn "code", prompt, session, _turn_options ->
      assert prompt =~ "Answer: Use A"
      record_step(session, "code", %{outcome: "passed"})
    end

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
    assert_received {:turn, "code", "session-0", _prompt}
    refute_received {:question, _body}
  end

  # A lost run's turn asked two questions; one was answered before the new run started.
  test "a spec that resumes a lost run's step waits for its questions still open, then resumes with every answer", context do
    first = %{"text" => "Use A", "option" => 1, "label" => "A", "question" => "Which layout?", "question_id" => "q-1", "delivery_id" => "q-1"}
    resume = %{"entry_step" => "code", "answer" => first, "answers" => [first], "awaiting" => ["q-2"], "session_id" => "session-0"}
    spec = %{context.spec | "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))} |> Map.put("resume", resume)
    test = self()

    script = fn "code", prompt, session, _turn_options ->
      send(test, {:resumed, prompt})
      record_step(session, "code", %{outcome: "passed"})
    end

    task = start_walk(%{context | spec: spec}, script)
    refute_receive {:resumed, _prompt}, 300
    send_line(context.control, %{type: "answer", question_id: "q-2", answer: %{text: "Green", option: 2, label: "Green", question: "Which colour?"}})

    assert_receive {:resumed, prompt}, 5_000
    assert prompt =~ "paused this step on 2 questions"
    assert prompt =~ "Question: Which layout?\n\nPicked: A\n\nAnswer: Use A"
    assert prompt =~ "Question: Which colour?\n\nAnswer: Green"
    assert Task.await(task, 20_000) == {:done, :handed_off}
    refute_received {:question, _body}
  end

  test "a spec's answer taken back while the walk waits on its questions still open is waited on again", context do
    first = %{"text" => "Use A", "option" => 1, "label" => "A", "question" => "Which layout?", "question_id" => "q-1", "delivery_id" => "q-1"}
    resume = %{"entry_step" => "code", "answers" => [first], "awaiting" => ["q-2"], "session_id" => "session-0"}
    spec = %{context.spec | "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))} |> Map.put("resume", resume)
    test = self()

    script = fn "code", prompt, session, _turn_options ->
      send(test, {:resumed, prompt})
      record_step(session, "code", %{outcome: "passed"})
    end

    task = start_walk(%{context | spec: spec}, script)
    refute_receive {:resumed, _prompt}, 300
    notice = %{question: "Which layout?", question_id: "q-1", delivery_id: "q-1:1:back", was: "Use A", taken_back: true}
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: notice})
    Process.sleep(100)
    green = %{text: "Green", question: "Which colour?", question_id: "q-2", delivery_id: "q-2"}
    send_line(context.control, %{type: "answer", question_id: "q-2", answer: green})

    # q-1 has no answer now: the step waits on it again.
    refute_receive {:resumed, _prompt}, 500
    given_again = Map.merge(first, %{"text" => "Use B", "option" => 2, "label" => "B", "delivery_id" => "q-1:1", "was" => "Use A"})
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: given_again})

    assert_receive {:resumed, prompt}, 5_000
    assert prompt =~ "Question: Which layout?\n\nPicked: B\n\nAnswer: Use B"
    refute prompt =~ "Answer: Use A"
    refute prompt =~ "took back"
    assert Task.await(task, 20_000) == {:done, :handed_off}

    # The spec's answer was taken as the run started; the new one and q-2 as the turn read its corrections.
    taken = for %{"type" => "question.answer_delivered", "payload" => payload} <- ReportBuffer.journal(context.names.buffer), do: payload["delivery_id"]
    assert taken == ["q-1", "q-1:1", "q-2"]
  end

  test "an Undo once Symphony heard the run took the answer reaches the turn after it: the resumed turn read its corrections first", context do
    on_exit(fn -> Application.delete_env(:symphony_elixir, :walk_test_on_taken) end)
    test = self()

    script = fn
      "code", prompt, session, _turn_options ->
        send(test, {:turn, prompt})

        cond do
          prompt =~ "took back an answer" ->
            record_step(session, "code", %{outcome: "passed"})

          prompt =~ "Answer: Use A" ->
            {:ok, %{}}

          true ->
            %{"output" => asked} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
            record_step(session, "code", %{outcome: "paused", question_id: Jason.decode!(asked)["question_id"]})
        end

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    # Symphony hears the run took the answer; the Director's Undo follows at once.
    Application.put_env(:symphony_elixir, :walk_test_on_taken, fn ->
      notice = %{"question" => "Which wording?", "question_id" => "q-1", "delivery_id" => "q-1:1:back", "was" => "Use A", "taken_back" => true}
      :ok = Answers.deliver("q-1", notice, context.names.answers)
    end)

    task = start_walk(context, script)
    assert_receive {:question, _asked}, 5_000
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: %{text: "Use A", option: 1, label: "A", delivery_id: "q-1"}})

    assert_receive {:turn, _first}, 5_000
    assert_receive {:turn, resumed}, 5_000
    assert resumed =~ "Answer: Use A"
    refute resumed =~ "took back an answer"
    assert_receive {:turn, told}, 5_000
    assert told =~ "took back an answer"
    Task.shutdown(task, :brutal_kill)
  end

  test "an answer changed after the step went on from it opens the next turn as a correction, recorded on the ticket", context do
    first = %{"text" => "Use A", "option" => 1, "label" => "A", "question" => "Which layout?", "question_id" => "q-1", "delivery_id" => "q-1"}
    resume = %{"entry_step" => "code", "answers" => [first], "awaiting" => [], "session_id" => nil}
    spec = %{context.spec | "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))} |> Map.put("resume", resume)
    changed = Map.merge(first, %{"text" => "Use B", "option" => 2, "label" => "B", "delivery_id" => "q-1:1", "was" => "Use A"})
    test = self()

    script = fn "code", prompt, session, _turn_options ->
      send(test, {:turn_prompt, prompt})

      if prompt =~ "The person changed an answer" do
        record_step(session, "code", %{outcome: "passed"})
      else
        # The person takes the answer back and gives another while the turn works; the same delivery again is no change.
        :ok = Answers.deliver("q-1", first, context.names.answers)
        :ok = Answers.deliver("q-1", changed, context.names.answers)
        {:ok, %{}}
      end
    end

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
    assert_received {:turn_prompt, resumed}
    refute resumed =~ "The person changed an answer"
    assert_received {:turn_prompt, corrected}
    assert {"Rules every ticket shares.", message} = PromptBuilder.split(corrected)
    assert message =~ "Redo what depended on the earlier answer"
    assert message =~ "Question: Which layout?\n\nPicked: B\n\nAnswer: Use B\n\nAnswer taken back: Use A"

    assert [%{"question_id" => "q-1", "delivery_id" => "q-1:1"}] =
             for(%{"type" => "question.answer_corrected", "payload" => payload} <- ReportBuffer.journal(context.names.buffer), do: payload)

    # The resumed answer and the changed one are each recorded as taken, with the run's kind.
    assert [%{"delivery_id" => "q-1", "kind" => kind}, %{"delivery_id" => "q-1:1"}] =
             for(%{"type" => "question.answer_delivered", "payload" => payload} <- ReportBuffer.journal(context.names.buffer), do: payload)

    assert kind == context.spec["kind"]
  end

  test "an answer taken back with none given yet opens the next turn, which pauses the step on the question until the new answer", context do
    first = %{"text" => "Use A", "option" => 1, "label" => "A", "question" => "Which layout?", "question_id" => "q-1", "delivery_id" => "q-1"}
    resume = %{"entry_step" => "code", "answers" => [first], "awaiting" => [], "session_id" => nil}
    spec = %{context.spec | "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))} |> Map.put("resume", resume)
    notice = %{"question" => "Which layout?", "question_id" => "q-1", "delivery_id" => "q-1:1:back", "was" => "Use A", "taken_back" => true}
    changed = Map.merge(first, %{"text" => "Use B", "option" => 2, "label" => "B", "delivery_id" => "q-1:1", "was" => "Use A"})
    test = self()

    script = fn "code", prompt, session, _turn_options ->
      send(test, {:turn_prompt, prompt})

      cond do
        prompt =~ "Answer: Use B" ->
          record_step(session, "code", %{outcome: "passed"})

        prompt =~ "The person took back an answer" ->
          # The agent stops and ends the turn; the step waits for the new answer, which then comes.
          send(test, :told)
          {:ok, %{}}

        true ->
          # The person takes the answer back while the turn works, and gives none yet; the turn ends unrecorded.
          :ok = Answers.deliver("q-1", notice, context.names.answers)
          {:ok, %{}}
      end
    end

    task = Task.async(fn -> run_walk(%{context | spec: spec}, script) end)
    assert_receive :told, 5_000
    assert_receive {:turn_prompt, _resumed}
    assert_receive {:turn_prompt, told}
    assert told =~ "Stop any work that depends on it"
    assert told =~ "Question: Which layout?\n\nAnswer taken back: Use A"
    refute told =~ "Redo what depended on the earlier answer"

    SymphonyElixir.TestSupport.eventually(fn ->
      Enum.any?(ReportBuffer.journal(context.names.buffer), &match?(%{"type" => "step.completed", "payload" => %{"outcome" => "paused", "question_id" => "q-1"}}, &1))
    end)

    :ok = Answers.deliver("q-1", changed, context.names.answers)
    assert Task.await(task, 20_000) == {:done, :handed_off}
    assert_received {:turn_prompt, resumed_again}
    assert resumed_again =~ "Answer: Use B"

    journal = ReportBuffer.journal(context.names.buffer)
    assert [%{"delivery_id" => "q-1:1:back"}] = for(%{"type" => "question.answer_corrected", "payload" => payload} <- journal, do: payload)
    # The notice is no answer the walk took; the resumed one and the new one are.
    assert ["q-1", "q-1:1"] = for(%{"type" => "question.answer_delivered", "payload" => payload} <- journal, do: payload["delivery_id"])
  end

  test "a changed answer a run before this one never took opens its first turn", context do
    changed = %{"text" => "Use B", "label" => "B", "option" => 2, "question" => "Which layout?", "question_id" => "q-1", "delivery_id" => "q-1:1", "was" => nil}
    spec = %{context.spec | "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))} |> Map.put("corrections", [changed])
    test = self()

    script = fn "code", prompt, session, _turn_options ->
      send(test, {:turn_prompt, prompt})
      record_step(session, "code", %{outcome: "passed"})
    end

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
    assert_received {:turn_prompt, prompt}
    assert prompt =~ "Answer taken back: (not kept)"
    assert [_corrected] = for(%{"type" => "question.answer_corrected"} <- ReportBuffer.journal(context.names.buffer), do: :corrected)
  end

  test "a changed answer is taken only once a turn's session started with it", context do
    changed = %{"text" => "Use B", "label" => "B", "option" => 2, "question" => "Which layout?", "question_id" => "q-1", "delivery_id" => "q-1:1", "was" => "Use A"}
    spec = %{context.spec | "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))} |> Map.put("corrections", [changed])
    script = fn "code", _prompt, session, _turn_options -> record_step(session, "code", %{outcome: "passed"}) end
    options = walk_options(%{context | spec: spec}, script)
    options = Keyword.update!(options, :session_options, &Keyword.put(&1, :start, fn -> {:error, :no_harness} end))

    assert {:failed, "code", _why} = Walk.run(spec, options)
    assert for(%{"type" => type} <- ReportBuffer.journal(context.names.buffer), type in ["question.answer_corrected", "question.answer_delivered"], do: type) == []
  end

  test "the walk records each answer it takes, as it stands when it goes on: one changed while it waited on another is no correction", context do
    script = fn
      "code", prompt, session, _turn_options ->
        if prompt =~ "Answer: " do
          record_step(session, "code", %{outcome: "passed"})
        else
          %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
          %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", put_in(question_arguments(), ["decision", "question"], "Which colour?"))
          record_step(session, "code", %{outcome: "paused", question_id: "q-1"})
        end

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    task = start_walk(context, script)
    assert_receive {:turn, "code", _session, _asking}, 5_000
    assert_receive {:question, _first}, 5_000
    assert_receive {:question, _second}, 5_000

    # q-1 is answered, taken back and answered again while the walk still waits on q-2.
    first = %{text: "A", option: 1, label: "A", question: "Which wording?", question_id: "q-1", delivery_id: "q-1"}
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: first})
    Process.sleep(100)
    changed = %{first | text: "B", option: 2, label: "B", delivery_id: "q-1:1"}
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: changed})
    Process.sleep(100)
    green = %{text: "Green", question: "Which colour?", question_id: "q-2", delivery_id: "q-2"}
    send_line(context.control, %{type: "answer", question_id: "q-2", answer: green})

    assert_receive {:turn, "code", _session, prompt}, 5_000
    assert prompt =~ "Question: Which wording?\n\nAnswer: B"
    refute prompt =~ "Answer: A"
    refute prompt =~ "The person changed an answer"
    assert Task.await(task, 20_000) == {:done, :handed_off}

    taken = for %{"type" => "question.answer_delivered", "payload" => payload} <- ReportBuffer.journal(context.names.buffer), do: payload["delivery_id"]
    assert taken == ["q-1:1", "q-2"]
    assert for(%{"type" => "question.answer_corrected"} <- ReportBuffer.journal(context.names.buffer), do: :corrected) == []
  end

  test "an answer taken back with none given yet while the walk waited on another question of the pause is waited on again", context do
    script = fn
      "code", prompt, session, _turn_options ->
        if prompt =~ "Answer: " do
          record_step(session, "code", %{outcome: "passed"})
        else
          %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
          %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", put_in(question_arguments(), ["decision", "question"], "Which colour?"))
          record_step(session, "code", %{outcome: "paused", question_id: "q-1"})
        end

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    task = start_walk(context, script)
    assert_receive {:turn, "code", _session, _asking}, 5_000
    assert_receive {:question, _first}, 5_000
    assert_receive {:question, _second}, 5_000

    # q-1 is answered, then taken back while the walk waits on q-2; q-2 is answered.
    first = %{text: "A", option: 1, label: "A", question: "Which wording?", question_id: "q-1", delivery_id: "q-1"}
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: first})
    Process.sleep(100)
    notice = %{question: "Which wording?", question_id: "q-1", delivery_id: "q-1:1:back", was: "A", taken_back: true}
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: notice})
    Process.sleep(100)
    green = %{text: "Green", question: "Which colour?", question_id: "q-2", delivery_id: "q-2"}
    send_line(context.control, %{type: "answer", question_id: "q-2", answer: green})

    # The step waits on q-1 again: no turn resumes on the answer taken back.
    refute_receive {:turn, "code", _session, _prompt}, 500
    given_again = %{first | text: "B", option: 2, label: "B", delivery_id: "q-1:1"}
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: given_again})

    assert_receive {:turn, "code", _session, prompt}, 5_000
    assert prompt =~ "Question: Which wording?\n\nAnswer: B"
    refute prompt =~ "Answer: A"
    refute prompt =~ "took back"
    assert Task.await(task, 20_000) == {:done, :handed_off}

    taken = for %{"type" => "question.answer_delivered", "payload" => payload} <- ReportBuffer.journal(context.names.buffer), do: payload["delivery_id"]
    assert taken == ["q-1:1", "q-2"]
    assert for(%{"type" => "question.answer_corrected"} <- ReportBuffer.journal(context.names.buffer), do: :corrected) == []
  end

  test "an answer taken back while the walk waited on another, then withdrawn, fails the step with why", context do
    script = fn "code", _prompt, session, _turn_options ->
      %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
      %{"success" => true} = session.options[:forward_tool].("linear_request_human_action", put_in(question_arguments(), ["decision", "question"], "Which colour?"))
      record_step(session, "code", %{outcome: "paused", question_id: "q-1"})
    end

    task = start_walk(context, script)
    assert_receive {:question, _first}, 5_000
    assert_receive {:question, _second}, 5_000
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: %{text: "A", question_id: "q-1", delivery_id: "q-1"}})
    Process.sleep(100)
    notice = %{question_id: "q-1", delivery_id: "q-1:1:back", taken_back: true}
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: notice})
    Process.sleep(100)
    send_line(context.control, %{type: "answer", question_id: "q-2", answer: %{text: "Green", question_id: "q-2", delivery_id: "q-2"}})
    refute Task.yield(task, 300)

    send_line(context.control, %{type: "question_ended", question_id: "q-1", text: "The ticket was cancelled."})
    assert {:failed, "code", reason} = Task.await(task, 10_000)
    assert reason =~ "waited on was withdrawn, so nobody answers it: The ticket was cancelled."
  end

  test "the turn an answer resumes reads the ticket's grants before the run records it took the answer, and once", context do
    on_exit(fn -> Application.delete_env(:symphony_elixir, :walk_test_grants_probe) end)
    Application.put_env(:symphony_elixir, :walk_test_grants_probe, {self(), context.names.buffer})

    script = fn
      "code", prompt, session, _turn_options ->
        if prompt =~ "Answer: Use A" do
          record_step(session, "code", %{outcome: "passed"})
        else
          %{"output" => asked} = session.options[:forward_tool].("linear_request_human_action", question_arguments())
          record_step(session, "code", %{outcome: "paused", question_id: Jason.decode!(asked)["question_id"]})
        end

      step, _prompt, session, _turn_options ->
        record_step(session, step, %{outcome: "passed"})
    end

    task = start_walk(context, script)
    assert_receive {:grants_read, []}, 5_000
    assert_receive {:question, _asked}, 5_000
    send_line(context.control, %{type: "answer", question_id: "q-1", answer: %{text: "Use A", option: 1, label: "A", delivery_id: "q-1"}})

    # Read with the answer not yet recorded as taken: an Undo once it is takes the grant back at the next turn.
    assert_receive {:grants_read, []}, 5_000
    assert_receive {:turn, "code", _session, _resumed}, 5_000
    assert Task.await(task, 20_000) == {:done, :handed_off}
    # The resumed turn did not read them again; the handoff turn did.
    assert_received {:grants_read, [%{"delivery_id" => "q-1"}]}
    refute_received {:grants_read, _taken}
  end

  test "a spec that resumes a machine step's question hands the person's words to the step it fails to", context do
    steps = Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code", "fast_checks"]))
    resume = %{"entry_step" => "fast_checks", "answer" => %{"text" => "Make the check fast"}, "session_id" => nil}
    paused = %{step_id: "fast_checks", title: "Fast checks", mode: "machine", outcome: "paused", question_id: "q-0"}
    event = %{id: "event-1", seq: 1, at: DateTime.utc_now(), type: "step.completed", run_id: "run-0", payload: paused}
    event = event |> Map.put(:artifacts, ["artifact-0"]) |> Event.normalize()
    past = %{TicketContext.empty() | events: [event], artifacts: %{"artifact-0" => "$ check-all\nstill compiling\n"}}
    spec = context.spec |> Map.merge(%{"steps" => steps, "context" => TicketContext.encode(past)}) |> Map.put("resume", resume)

    script = fn "code", prompt, session, _turn_options ->
      assert prompt =~ "Make the check fast"
      assert prompt =~ "paused on that question. Its output is below"
      assert prompt =~ "$ check-all\nstill compiling"
      record_step(session, "code", %{outcome: "passed"})
    end

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
    assert_received {:turn, "code", nil, _prompt}
    refute_received {:question, _body}
  end

  test "a spec that resumes a step its list does not have walks from where the last run stopped", context do
    spec = %{context.spec | "steps" => Enum.filter(context.spec["steps"], &(&1["id"] in ["prepare", "code"]))} |> Map.put("resume", %{"entry_step" => "gone"})
    script = fn "code", _prompt, session, _turn_options -> record_step(session, "code", %{outcome: "passed"}) end

    assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
    assert_received {:turn, "code", nil, _prompt}
  end

  test "the walk runs in the runner by default with Claude Code and the real prepare", context do
    assert {:failed, "prepare", _reason} = Walk.run(Map.delete(context.spec, "steps"), workspace: context.workspace, report_buffer: context.names.buffer, run_api: context.names.client)
  end

  # The agent's shell as Claude Code gives it: the real session and launch path, with a stand-in for the
  # CLI alone, or the CLI itself with a scripted model. `suite` is the repository's test program.
  describe "the agent's shell refuses the repository's test commands" do
    setup context do
      bin = Path.join(context.root, "bin")
      home = Path.join(context.root, "home")
      Enum.each([bin, home], &File.mkdir_p!/1)
      executable!(Path.join(bin, "suite"), "#!/bin/sh\necho \"$*\" >>#{context.root}/suite-ran\necho \"suite $1\"\n")

      previous = Map.new(["PATH", "HOME", "ANTHROPIC_API_KEY", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"], &{&1, System.get_env(&1)})
      on_exit(fn -> Enum.each(previous, fn {name, value} -> restore_env(name, value) end) end)
      System.put_env("PATH", bin <> ":" <> System.get_env("PATH", ""))
      # A throwaway HOME, which keeps a run off the operator's Claude config, history and login. A machine step's
      # login shell reads its profile: Debian's own sets the PATH anew, so this one adds `bin` again.
      File.write!(Path.join(home, ".profile"), "PATH=#{bin}:$PATH\n")
      System.put_env("HOME", home)

      tests = [%{"name" => "suite", "tool" => "shell", "test_files" => ["README.md"], "run" => "suite test {files}", "source" => "test"}]
      manifest = %{context.spec["manifest"] | "version" => 6, "toolchain" => %{"host" => "linux", "tests" => tests}}
      spec = %{context.spec | "manifest" => manifest, "steps" => Enum.filter(encoded_steps(manifest), &(&1["id"] in ["prepare", "code"]))}
      %{bin: bin, spec: spec}
    end

    defmodule ClaudeHarness do
      alias SymphonyElixir.ClaudeCode.AppServer

      # Claude Code's own session and turn, then the test's `script`, which acts as its agent's tools do.
      def start_session(workspace, options) do
        with {:ok, session} <- AppServer.start_session(workspace, options) do
          {:ok, %{claude: session, workspace: workspace, options: options}}
        end
      end

      def run_turn(session, prompt, issue, turn_options) do
        with {:ok, _turn} = result <- AppServer.run_turn(session.claude, prompt, issue, turn_options) do
          session.options[:script].(session)
          result
        end
      end

      def stop_session(session), do: AppServer.stop_session(session.claude)
    end

    test "a test command is refused and recorded, also from a script; any other call and run_tests reach the real program", context do
      # A command too long to keep whole, cut where it holds a secret.
      on_exit(fn -> SecretRedaction.hold([]) end)
      SecretRedaction.hold(["Zq7Xv9Kw3Rt5"])
      kept = String.duplicate("x", 1_983)
      long = kept <> "Zq7Xv9Kw3Rt5"

      # What Claude Code does for the agent's Bash tool: its env file, then the command.
      executable!(Path.join(context.bin, "claude"), """
      #!/bin/sh
      say() { printf '%s\\n' "$1"; }
      agent_runs() {
        bash -c '. "$CLAUDE_ENV_FILE" && eval "$1"' agent "$1" >>"#{context.root}/shell" 2>&1
        say '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t","content":"ran"}]}}'
      }
      say '{"type":"system","subtype":"init","session_id":"s-1","cwd":"/tmp","tools":[],"mcp_servers":[],"model":"m","permissionMode":"default","apiKeySource":"env"}'
      agent_runs "suite test 'a b'"
      agent_runs "suite test #{long}"
      agent_runs "suite build"
      agent_runs "printf 'suite test inner' >check.sh; bash check.sh; rm check.sh"
      say '{"type":"result","subtype":"success","duration_ms":5,"duration_api_ms":4,"is_error":false,"num_turns":1,"result":"Done.","session_id":"s-1","total_cost_usd":0,"usage":{"input_tokens":1,"output_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":0}}'
      """)

      mcp_server = :"walk_mcp_#{System.unique_integer([:positive])}"
      start_supervised!({McpServer, name: mcp_server})
      test = self()

      script = fn session ->
        send(test, {:run_tests, call_tool!(session, mcp_server, "run_tests", %{"files" => ["README.md"]})})
        record_step(session, "code", %{outcome: "passed"})
      end

      assert Walk.run(context.spec, Keyword.put(walk_options(context, script), :harness, ClaudeHarness)) == {:done, :handed_off}

      shell = File.read!(Path.join(context.root, "shell"))
      assert shell =~ "suite build\n"
      assert shell =~ "run_tests"
      assert_received {:run_tests, %{"isError" => false, "content" => [%{"text" => answer}]}}
      assert %{"passed" => 1, "failed" => 0} = Jason.decode!(answer)
      # The real program ran for the build and for run_tests alone.
      assert File.read!(Path.join(context.root, "suite-ran")) == "build\ntest README.md\n"

      journal = ReportBuffer.journal(context.names.buffer)
      assert refused_commands(journal) == ["suite test 'a b'", "suite test " <> kept, "suite test inner"]
      # Each is told as the agent's command ended, before the tests it then ran with the tool.
      types = for %{"type" => type, "payload" => payload} <- journal, type in ["agent.event", "tests.ran"], payload["kind"] != "session", do: type
      assert types == ["agent.event", "agent.event", "agent.event", "tests.ran"]
      # Symphony takes the report as it stands.
      reports = for %{"type" => "agent.event"} = report <- journal, do: report
      assert {:ok, _checked} = Report.validate("run-1", reports)
    end

    @tag :real_claude
    @tag timeout: 120_000
    test "in the installed Claude Code, its model scripted, each shell its agent may use refuses them, and a steer is read after a shell command", context do
      assert System.find_executable("claude"), "claude is not on PATH"
      bash = fn command -> %{"type" => "tool_use", "name" => "Bash", "input" => %{"command" => command, "description" => "Runs a command"}} end
      done = %{"type" => "step.completed", "payload" => %{"step_id" => "code", "mode" => "delegated", "title" => "code", "outcome" => "passed"}}

      replies =
        [
          bash.("suite test plain"),
          bash.("bash -lc 'suite test bash-login'"),
          bash.("bash -c 'suite test bash'"),
          bash.("zsh -lc 'suite test zsh-login'"),
          bash.("zsh -c 'suite test zsh'"),
          bash.("suite build && command -v suite"),
          %{"type" => "tool_use", "name" => "mcp__symphony__run_tests", "input" => %{"files" => ["README.md"]}},
          %{"type" => "tool_use", "name" => "mcp__symphony__ticket_record", "input" => done}
        ]

      script_file = Path.join(context.root, "replies.json")
      # The model holds its first reply until the steer waits, so the next tool to end is the shell.
      [first | others] = Enum.map(replies, &[&1])
      File.write!(script_file, Jason.encode!([[%{"type" => "wait", "signal" => "steered"} | first] | others]))
      requests = Path.join(context.root, "requests.jsonl")
      model = Path.expand("../../../scripts/ci/host-e2e/scripted_model.py", __DIR__)
      port = Port.open({:spawn_executable, System.find_executable("python3")}, [:binary, args: ["-I", model, "--script", script_file, "--log", requests, "--signals", context.root]])
      {:os_pid, model_pid} = Port.info(port, :os_pid)
      on_exit(fn -> System.cmd("kill", [Integer.to_string(model_pid)]) end)
      assert_receive {^port, {:data, "scripted model listening on " <> url}}, 10_000

      System.put_env("ANTHROPIC_API_KEY", "not-a-real-key")
      spec = Map.merge(context.spec, %{"agent" => %{"base_url" => String.trim(url)}, "credentials" => ["ANTHROPIC_API_KEY"]})
      options = context |> walk_options(nil) |> Keyword.merge(harness: SymphonyElixir.ClaudeCode.AppServer, session_options: [])

      walk = Task.async(fn -> Walk.run(spec, options) end)
      wait_for_file(Path.join(context.root, "waiting-steered"))
      send_line(context.control, %{type: "steer", text: "Keep the README to one line."})
      wait_for_steer(context.names.steers)
      File.write!(Path.join(context.root, "steered"), "")
      assert Task.await(walk, 110_000) == {:done, :handed_off}

      # Read with the result of that first command, and of no other.
      requests_after_tools = for line <- File.stream!(requests), %{"after_last_tool_result" => text} = request when is_binary(text) <- [Jason.decode!(line)], do: request
      assert for(%{"reply" => reply, "after_last_tool_result" => text} <- requests_after_tools, text =~ "Keep the README to one line.", do: reply) == [1]
      assert refused_commands(ReportBuffer.journal(context.names.buffer)) == Enum.map(~w(plain bash-login bash zsh-login zsh), &"suite test #{&1}")
      assert File.read!(Path.join(context.root, "suite-ran")) == "build\ntest README.md\n"
      results = for line <- File.stream!(requests), %{"last_tool_result" => result} when is_binary(result) <- [Jason.decode!(line)], do: result
      assert Enum.count(results, &(&1 =~ "Call the mcp__symphony__run_tests tool")) == 5
      assert Enum.any?(results, &(&1 =~ ~r{test-commands/suite/suite}))
    end

    test "the shell of a QA run, or of a repository with no toolchain, is left as it is, and wrappers that cannot be written are told on the ticket", context do
      test = self()

      script = fn _step, _prompt, session, _turn_options ->
        send(test, {:env, session.options[:extra_env]})
        record_step(session, "code", %{outcome: "passed"})
      end

      options = fn changes -> context |> walk_options(script) |> Keyword.update!(:session_options, &(&1 ++ changes)) end
      assert Walk.run(context.spec, options.(tool_scope: :qa)) == {:done, :handed_off}
      assert_received {:env, env}
      assert Map.keys(env) == ["CLAUDE_ENV_FILE"]

      # A repository with no toolchain has no test command to refuse.
      no_toolchain = %{context.spec | "manifest" => %{"version" => 6, "status" => "empty"}}
      assert Walk.run(no_toolchain, options.([])) == {:done, :handed_off}
      assert_received {:env, env}
      assert Map.keys(env) == ["CLAUDE_ENV_FILE"]

      # A folder in the way that can be neither removed nor written in.
      folder = Path.join(ReportBuffer.directory(context.names.buffer), "test-commands")
      File.mkdir_p!(Path.join(folder, "held"))
      File.chmod!(folder, 0o500)
      on_exit(fn -> File.chmod(folder, 0o700) end)
      assert Walk.run(context.spec, options.([])) == {:done, :handed_off}
      assert_received {:env, %{"CLAUDE_ENV_FILE" => _runtimes} = unwrapped}
      refute Map.has_key?(unwrapped, "BASH_ENV")

      assert Enum.any?(ReportBuffer.journal(context.names.buffer), fn report ->
               match?(%{"payload" => %{"kind" => "test_commands_not_wrapped"}}, report) and report["payload"]["text"] =~ "permission denied"
             end)
    end

    defp refused_commands(journal), do: for(%{"type" => "agent.event", "payload" => %{"kind" => "test_command_refused", "text" => text}} <- journal, do: text)

    defp executable!(path, contents) do
      File.write!(path, contents)
      File.chmod!(path, 0o755)
    end
  end

  describe "a session saved on another host that Claude Code cannot resume (SY-132)" do
    @not_found %{session_id: "session-0", message: "No conversation found with session ID: session-0"}

    test "the turn runs again in a new session on the same workspace, the ticket is told why, and the run goes on to its steps", context do
      spec = Map.put(context.spec, "session", %{"resume_id" => "session-0"})

      script = fn
        "code", _prompt, session, turn_options ->
          if turn_options[:resume_session_id] == "session-0",
            do: {:error, {:resume_not_found, @not_found}},
            else: record_step(session, "code", %{outcome: "passed"})

        "handoff", _prompt, session, _turn_options ->
          record_step(session, "handoff", %{outcome: "passed"})
      end

      assert run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
      assert_received {:turn, "code", "session-0", resumed_prompt}
      assert_received {:turn, "code", nil, new_session_prompt}
      assert new_session_prompt == resumed_prompt
      assert_received {:turn, "handoff", nil, _prompt}

      assert [text] = for(%{"type" => "agent.event", "payload" => %{"kind" => "session_not_resumed", "text" => text}} <- ReportBuffer.journal(context.names.buffer), do: text)
      assert text == "Started a new session: saved session session-0 could not be resumed (No conversation found with session ID: session-0)."
    end

    test "a turn that fails for any other reason, or with no session to resume, is not run again in a new session", context do
      cases = [
        {"session-0", {:exit_status, 1, %{stderr: "boom"}}},
        {"session-0", {:turn_failed, "boom"}},
        {nil, {:resume_not_found, @not_found}}
      ]

      for {resume_id, failure} <- cases do
        spec = Map.put(context.spec, "session", %{"resume_id" => resume_id})
        script = fn "code", _prompt, _session, _turn_options -> {:error, failure} end

        refute run_walk(%{context | spec: spec}, script) == {:done, :handed_off}
        assert_received {:turn, "code", ^resume_id, _prompt}
        refute_received {:turn, "code", _any, _prompt}
      end

      refute Enum.any?(ReportBuffer.journal(context.names.buffer), &match?(%{"payload" => %{"kind" => "session_not_resumed"}}, &1))
    end
  end

  defp start_walk(context, script) do
    options = walk_options(context, script)
    task = Task.async(fn -> Walk.run(context.spec, options) end)
    Agent.update(context.walker, fn _old -> task.pid end)
    task
  end

  # UI sessions whose adapter can't be opened: the tool that needs one raises.
  defp with_raising_sessions(options),
    do: Keyword.update!(options, :ui_sessions_options, &Keyword.put(&1, :open_session, fn _product -> raise "relay broke" end))

  defp crashed_reference(session) do
    %{"success" => false, "output" => output} = session.options[:runner_tools].call.("ui_start_app", %{"window" => %{"width" => 1280, "height" => 800}})
    [_whole, reference] = Regex.run(~r/reference ([0-9A-F]{8})/, output)
    reference
  end

  defp ticket_crash_reference(context) do
    [%{"tool" => "ui_start_app", "error" => "** (RuntimeError) relay broke" <> _trace, "reference" => reference}] =
      for %{"type" => "tool.crashed", "payload" => payload} <- ReportBuffer.journal(context.names.buffer), do: payload

    reference
  end

  defp run_walk(context, script), do: context |> start_walk(script) |> Task.await(20_000)

  defp walk_options(context, script) do
    test = self()

    [
      workspace: context.workspace,
      harness: FakeHarness,
      session_options: [script: script, test: self()],
      run_token: nil,
      report_buffer: context.names.buffer,
      run_api: context.names.client,
      answers: context.names.answers,
      steers: context.names.steers,
      commit_builds_options: Map.get(context, :commit_builds_options, []),
      run_services: [home: Path.join(context.root, "home"), set_env: &send(test, {:set_env, &1}), app_services: __MODULE__.FakeAppServices],
      # No host agent serves one here: a desktop end-to-end suite could not run.
      desktop_socket: Path.join(context.root, "desktop.sock"),
      agent_socket: context[:agent_socket]
    ]
  end

  # A tool call as the agent makes it: through the runner's MCP server, in a tool session started
  # with the turn's session options.
  defp call_tool!(session, server, name, arguments) do
    {:ok, tool_session} = ToolSession.start(session.workspace, nil, "claude", session.options ++ [mcp_server: server, mcp_shim_path: "/tmp/shim"])

    {family, address} =
      if tool_session.transport == :unix,
        do: {:local, %{family: :local, path: tool_session.socket_path}},
        else: {:inet, %{family: :inet, addr: {127, 0, 0, 1}, port: tool_session.tcp_port}}

    {:ok, socket} = :socket.open(family, :stream)

    try do
      :ok = :socket.connect(socket, address)
      :ok = :socket.send(socket, "symphony-session-token: #{tool_session.token}\r\n\r\n")
      request = %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/call", "params" => %{"name" => name, "arguments" => arguments}}
      :ok = :socket.send(socket, Jason.encode!(request) <> "\n")
      read_response!(socket, "")["result"]
    after
      :socket.close(socket)
      McpServer.stop_session(tool_session, server: server)
    end
  end

  defp read_response!(socket, buffer) do
    case String.split(buffer, "\n", parts: 2) do
      [line, _rest] when line != "" ->
        Jason.decode!(line)

      _more ->
        {:ok, data} = :socket.recv(socket)
        read_response!(socket, String.trim_leading(buffer) <> data)
    end
  end

  # The agent's end of a step, recorded through the forwarded ledger tool as the agent would.
  defp record_step(session, step_id, fields) do
    payload = Map.merge(%{step_id: step_id, mode: "delegated", title: step_id}, fields)
    %{"success" => true} = session.options[:forward_tool].("ticket_record", %{"type" => "step.completed", "payload" => payload})
    {:ok, %{}}
  end

  defp question_arguments do
    %{
      "title" => "Pick the wording",
      "why" => "Two fit",
      "decision" => %{"question" => "Which wording?", "options" => [%{"label" => "A", "effect" => "Uses A", "recommended" => true}, %{"label" => "B", "effect" => "Uses B"}]}
    }
  end

  # The ticket's grants now, when a test set them; else Symphony answers none it knows of. A test that
  # watches when the walk reads them hears of each read, with the answers taken by then.
  defp grants_read do
    with {probe, buffer} <- Application.get_env(:symphony_elixir, :walk_test_grants_probe),
         do: send(probe, {:grants_read, for(%{"type" => "question.answer_delivered", "payload" => taken} <- ReportBuffer.journal(buffer), do: taken)})

    case Application.get_env(:symphony_elixir, :walk_test_grants) do
      nil -> %{"no" => "grants"}
      grants -> %{"path_unlocks" => grants}
    end
  end

  # Symphony's Run API, as the runner sees it.
  defp run_api(conn, test, questions) do
    {:ok, raw, conn} = Plug.Conn.read_body(conn)
    # A piece of saved work is bytes, not JSON.
    body = if raw == "" or conn.method == "PUT", do: nil, else: Jason.decode!(raw)

    reply =
      case {conn.method, conn.request_path} do
        {"POST", "/run-api/run-1/reports"} ->
          # A test that acts when Symphony hears the run took an answer does so once.
          with true <- Enum.any?(body["reports"], &(&1["type"] == "question.answer_delivered")),
               on_taken when is_function(on_taken, 0) <- Application.get_env(:symphony_elixir, :walk_test_on_taken) do
            Application.delete_env(:symphony_elixir, :walk_test_on_taken)
            on_taken.()
          end

          %{"applied_through" => body["reports"] |> List.last() |> Map.fetch!("seq")}

        {"PUT", "/run-api/run-1/saved_work/" <> name} ->
          [sha256] = Plug.Conn.get_req_header(conn, "x-sha256")
          send(test, {:saved_piece, name, sha256, raw})
          %{"kept" => true}

        {"POST", "/run-api/run-1/questions"} ->
          send(test, {:question, body})
          answer = Application.get_env(:symphony_elixir, :walk_test_inline_answer)
          %{"question_id" => "q-#{Agent.get_and_update(questions, &{&1 + 1, &1 + 1})}", "answer" => answer}

        {"GET", "/run-api/run-1/unproved_checks"} ->
          %{"unproved_checks" => [], "refused_checks_answer" => "retry"}

        # The ticket's grants now, when a test set them; else Symphony answers none it knows of.
        {"GET", "/run-api/run-1/path_unlocks"} ->
          grants_read()

        # A test that gives the run a ticket of Symphony's has its ledger tools answered by Symphony's
        # own, on that ticket's record, as the Run API forwards them.
        {"POST", "/run-api/run-1/tools/" <> tool} when tool in ["ticket_items", "ticket_record"] ->
          forwarded_ticket_tool(tool, body)
      end

    Req.Test.json(conn, reply)
  end

  defp forwarded_ticket_tool(tool, body) do
    case Application.get_env(:symphony_elixir, :walk_test_ledger) do
      %{issue_id: issue_id, run_kind: run_kind} ->
        # As Symphony's side takes it: the workspace's head the runner read is the session's, never an argument.
        {workspace_head, body} = Map.pop(body, "workspace_head")
        session = [issue_id: issue_id, run_id: "run-1", run_kind: run_kind, workspace_head: workspace_head]
        response = DynamicTool.execute(tool, body, session)
        %{"content" => [%{"type" => "text", "text" => response["output"]}], "isError" => not response["success"]}

      nil when tool == "ticket_items" ->
        %{"content" => [%{"type" => "text", "text" => Jason.encode!(%{"items" => [], "open" => []})}], "isError" => false}

      nil ->
        canned_ticket_record(body)
    end
  end

  defp canned_ticket_record(body) do
    event = %{
      "id" => "agent-#{System.unique_integer([:positive])}",
      "seq" => nil,
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "type" => body["type"],
      "actor" => %{"kind" => "agent", "run_id" => "run-1", "run_kind" => "implementation"},
      "run_id" => "run-1",
      "head_sha" => nil,
      "parent" => nil,
      "summary" => nil,
      "payload" => body["payload"],
      "artifacts" => []
    }

    %{"content" => [%{"type" => "text", "text" => Jason.encode!(%{"event" => event})}], "isError" => false}
  end

  defp encoded_steps(kind \\ :implementation, manifest) do
    {:ok, manifest} = RepoManifest.from_document(manifest)
    kind |> StepList.steps(manifest) |> Enum.map(&Map.from_struct/1) |> Jason.encode!() |> Jason.decode!()
  end

  defp limit_step(steps, id, fields), do: Enum.map(steps, &if(&1["id"] == id, do: Map.merge(&1, fields), else: &1))

  defp send_answer(context, question_id, answer), do: send_line(context.control, %{type: "answer", question_id: question_id, answer: answer})

  defp wait_for(done?, tries \\ 200) do
    cond do
      done?.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(50)
        wait_for(done?, tries - 1)
    end
  end

  defp wait_for_steer(steers, tries \\ 200) do
    cond do
      Agent.get(steers, & &1) != [] -> :ok
      tries == 0 -> flunk("the steer never reached the runner's queue")
      true -> Process.sleep(10) && wait_for_steer(steers, tries - 1)
    end
  end

  defp wait_for_file(path, tries \\ 3_000) do
    cond do
      File.exists?(path) -> :ok
      tries == 0 -> flunk("#{path} was never written")
      true -> Process.sleep(10) && wait_for_file(path, tries - 1)
    end
  end

  defp send_line(path, command) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])
    :ok = :gen_tcp.send(socket, Jason.encode!(command) <> "\n")
    :gen_tcp.close(socket)
  end

  defp commit!(directory, message) do
    git!(directory, ["add", "."])
    git!(directory, ["-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", message])
  end

  defp git!(directory, args) do
    {output, 0} = System.cmd("git", args, cd: directory, stderr_to_stdout: true)
    output
  end
end
