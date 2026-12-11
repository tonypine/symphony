defmodule SymphonyElixir.CodeReview.TraceReviewTest do
  @moduledoc """
  One story of a change through Code Review, with the real parts and a scripted reviewer: a review
  finds a major gap, the rework run on a host is told of it, and the next review closes it.
  """

  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{CodeReview, PhaseSteps, RepoManifest, ReviewAgent, StepList}
  alias SymphonyElixir.Codex.DynamicTool
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.PhaseSteps.RemoteSink
  alias SymphonyElixir.RemoteRuns.TicketContext
  alias SymphonyElixir.Runner.ReportBuffer
  alias SymphonyElixir.TestSupport.ReviewTrace

  # Each turn makes the next scripted `review_verdict` call, as an agent's tool call does.
  defmodule ScriptedReviewer do
    def start_session(workspace, opts), do: {:ok, %{workspace: workspace, opts: opts}}

    def run_turn(_session, prompt, issue, opts) do
      [verdict | rest] = Process.get(:scripted_verdicts)
      Process.put(:scripted_verdicts, rest)
      send(self(), {:review_turn, prompt})
      response = DynamicTool.execute("review_verdict", verdict, [issue: issue] ++ Keyword.take(opts, [:tool_scope, :review_verdict_sink]))
      if not response["success"], do: raise(response["output"])
      {:ok, %{result: "Done."}}
    end

    def stop_session(_session), do: :ok
  end

  defmodule RealReview do
    def evaluate(issue, workspace, settings, opts), do: ReviewAgent.evaluate(issue, workspace, settings, [review_agent_module: ScriptedReviewer] ++ opts)
  end

  defmodule FakeTracker do
    def update_issue_state(issue_id, state), do: send(self(), {:moved, issue_id, state}) && :ok
    def create_comment(issue_id, body), do: send(self(), {:commented, issue_id, body}) && :ok
  end

  defmodule RunsQa do
    def decide(_issue, _settings, _opts), do: {:run, [], "the change is on screen"}
  end

  setup do
    root = Path.join(System.tmp_dir!(), "trace-review-#{System.unique_integer([:positive])}")
    issue_id = "issue-trace-review-#{System.unique_integer([:positive])}"
    write_workflow_file!(Workflow.workflow_file_path(), review_agent: %{enabled: true, kind: "codex", command: "codex app-server"})

    on_exit(fn ->
      RunStore.delete_ticket_state(issue_id)
      File.rm_rf(root)
    end)

    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q", "-b", "main"])
    commit!(repo, "README.md", "base\n")
    git!(repo, ["update-ref", "refs/remotes/origin/main", "HEAD"])
    commit!(repo, "feature.txt", "a change\n")

    issue = %Issue{id: issue_id, identifier: "TP-9", title: "Trace it", description: "Trace it.", state: "Code Review", repo_key: "default"}
    %{root: root, repo: repo, issue: issue}
  end

  test "a major gap sends the change to Rework, the host's rework is told of it, and the review that closes it approves", ctx do
    assert :ok = review(ctx, [%{"verdict" => "request_changes", "trace" => ReviewTrace.trace_with_gap()}])
    assert_received {:moved, _issue_id, "Rework"}
    assert_received {:commented, _issue_id, findings}
    assert findings =~ "The runner never gets the key."

    assert {:turn, %{id: "code"} = code, carry} = host_findings(ctx)
    gap = "r#{request_seq(ctx)}g1"
    assert PhaseSteps.prompt_section(code, carry) =~ "- [#{gap}] The runner never gets the key. Suggested fix: Grant the key at dispatch."

    # Judged again on its own, the change holds, but the gap is still open: Rework once more.
    left_open = earlier([{gap, "open"}])
    assert :ok = review(ctx, [approve(), %{"verdict" => "request_changes", "trace" => left_open}])
    assert_received {:moved, _issue_id, "Rework"}
    assert {:turn, _code, %{output: "- [" <> left}} = host_findings(ctx)
    assert String.starts_with?(left, gap)

    commit!(ctx.repo, "feature.txt", "a change that grants the key\n")
    flush_turns()
    assert :ok = review(ctx, [approve(), approve(earlier([{gap, "closed"}]))])

    assert_received {:review_turn, first}
    refute first =~ "The runner never gets the key."
    assert_received {:review_turn, second}
    assert second =~ "- [#{gap}] The runner never gets the key."
    assert_received {:moved, _issue_id, "QA"}

    verdicts = RunStore.list_ticket_events(ctx.issue.id, types: ["verdict.recorded"])
    assert Enum.map(verdicts, & &1.payload.outcome) == ["request_changes", "request_changes", "approve"]
    assert %{trace: %{earlier: [%{id: ^gap, state: "closed"}]}} = List.last(verdicts).payload
    assert {:turn, _code, nil} = host_findings(ctx)
  end

  test "an approve is no verdict while what the earlier reviews asked for cannot be read", ctx do
    assert :ok = review(ctx, [%{"verdict" => "request_changes", "trace" => ReviewTrace.trace_with_gap()}])
    assert_received {:moved, _issue_id, "Rework"}

    run_store_table_unreadable(:symphony_run_store_ticket_events, fn ->
      assert {:error, {:code_review_failed, {:earlier_reviews_unreadable, _reason}}} = review(ctx, [approve()])
    end)

    refute_received {:moved, _issue_id, _state}
  end

  test "an id the reviewer marks that nobody asked for is left out, whichever turn marks it", ctx do
    finding = %{"summary" => "Untested.", "file" => "feature.txt", "line_range" => [1, 1], "quoted_snippet" => "a change", "suggested_fix" => "Test it."}
    verdict = %{"verdict" => "request_changes", "findings" => [finding], "trace" => ReviewTrace.trace()}
    # The self-check's turn, which is given no earlier request.
    assert :ok = review(ctx, [verdict, %{verdict | "trace" => earlier([{"r9f9", "open"}])}])

    assert_received {:moved, _issue_id, "Rework"}
    assert [%{payload: %{comments: [_finding], trace: %{segments: [_segment]} = trace}}] = RunStore.list_ticket_events(ctx.issue.id, types: ["verdict.recorded"])
    assert Map.get(trace, :earlier, []) == []
  end

  # The ticket's first change request, whose place among its events names what it asked for.
  defp request_seq(ctx), do: hd(RunStore.list_ticket_events(ctx.issue.id, types: ["verdict.recorded"])).seq

  defp review(ctx, verdicts) do
    Process.put(:scripted_verdicts, verdicts)
    result = CodeReview.run(ctx.issue, ctx.repo, repo_key: "default", review_agent: RealReview, tracker: FakeTracker, qa_policy: RunsQa, settings: Config.settings!())
    assert Process.get(:scripted_verdicts) == []
    result
  end

  # The findings step of a rework run on a host, which has only what dispatch sent it.
  defp host_findings(ctx) do
    sent = TicketContext.gather(%{repo_key: "default", issue_id: ctx.issue.id}, :rework, run_id: "run-rework", phase: "Rework")
    received = sent |> TicketContext.encode() |> Jason.encode!() |> Jason.decode!() |> TicketContext.decode()
    buffer = :"trace_review_buffer_#{System.unique_integer([:positive])}"
    start_supervised!({ReportBuffer, directory: Path.join(ctx.root, Atom.to_string(buffer)), name: buffer}, id: buffer)

    context = %{
      sink: RemoteSink,
      repo_key: "default",
      issue_id: ctx.issue.id,
      identifier: "TP-9",
      phase: "Rework",
      run_id: "run-rework",
      workspace: ctx.repo,
      changes: %{changed: ["feature.txt"], existing: ["feature.txt"], tests: []},
      report_buffer: buffer,
      ticket_context: received
    }

    steps = StepList.steps(:rework, %RepoManifest{version: 5})
    PhaseSteps.run_machine_steps(steps, Enum.find(steps, &(&1.id == "findings")), context)
  end

  defp approve(trace \\ ReviewTrace.trace()), do: %{"verdict" => "approve", "trace" => trace}

  defp earlier(marks) do
    Map.put(ReviewTrace.trace(), "earlier", for({id, state} <- marks, do: %{"id" => id, "state" => state, "proof" => "Read it."}))
  end

  defp flush_turns do
    receive do
      {:review_turn, _prompt} -> flush_turns()
    after
      0 -> :ok
    end
  end

  defp commit!(repo, file, text) do
    File.write!(Path.join(repo, file), text)
    git!(repo, ["add", "."])
    git!(repo, ["-c", "user.email=t@example.test", "-c", "user.name=T", "commit", "-q", "-m", "change"])
  end

  defp git!(repo, args), do: {_output, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
end
