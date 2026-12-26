defmodule SymphonyElixir.RemoteRuns.TicketContextTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{Paths, TicketEvents, TicketPlan}
  alias SymphonyElixir.PhaseSteps
  alias SymphonyElixir.PhaseSteps.{Findings, LocalSink}
  alias SymphonyElixir.RemoteRuns.TicketContext
  alias SymphonyElixir.TicketEvents.Event

  @repo_key "symphony"

  setup do
    :ok = RunStore.clear()
    File.rm_rf!(Paths.artifacts_dir())
    on_exit(fn -> File.rm_rf(Paths.artifacts_dir()) end)

    issue_id = "context-#{System.unique_integer([:positive])}"
    :ok = RunStore.put_ticket_state(%{repo_key: @repo_key, issue_id: issue_id, issue_identifier: "SY-9", phase: "In Progress"})
    %{issue_id: issue_id, ticket: %{repo_key: @repo_key, issue_id: issue_id, identifier: "SY-9"}}
  end

  defp record!(issue_id, type, payload, options) do
    {:ok, event} = TicketEvents.record(@repo_key, issue_id, type, payload, options)
    event
  end

  # The run `run-gone`, as Symphony's start ends a run still running when it stopped.
  defp interrupted_run!(issue_id, attrs) do
    run = %{run_id: "run-gone", repo_key: @repo_key, issue_id: issue_id, issue_identifier: "SY-9", state: "In Progress", status: "running"}
    :ok = RunStore.put_run(Map.merge(run, attrs))
    {:ok, _count} = RunStore.interrupt_running_runs(@repo_key, RunStore.restart_error())
  end

  defp round_trip(context), do: context |> TicketContext.encode() |> Jason.encode!() |> Jason.decode!() |> TicketContext.decode()

  test "a ticket with no history carries nothing", %{ticket: ticket} do
    context = TicketContext.gather(ticket, :implementation, run_id: "run-new", phase: "In Progress")

    assert context == TicketContext.empty()
    assert round_trip(context) == TicketContext.empty()
    assert TicketContext.decode(nil) == TicketContext.empty()
  end

  test "the ticket's pull request rides along, so the agent is told it up front", %{issue_id: issue_id, ticket: ticket} do
    :ok = SymphonyElixir.TicketPullRequest.put(@repo_key, issue_id, %{pr_url: "https://github.com/a/b/pull/7", branch: "auto/SY-9", state: "open", source: "created"})

    assert %{pull_request: %{url: "https://github.com/a/b/pull/7", state: "open"}} =
             round_trip(TicketContext.gather(ticket, :implementation, run_id: "run-new", phase: "In Progress"))
  end

  test "the sessions of ended runs no runner sent ride along, so this one looks for them in its sandbox", %{issue_id: issue_id, ticket: ticket} do
    session = %{run_id: "run-lost", kind: "session", data: %{"session_id" => "s-1"}}
    record!(issue_id, "agent.event", session, run_id: "run-lost")
    context = fn -> round_trip(TicketContext.gather(ticket, :implementation, run_id: "run-new", phase: "In Progress")) end
    assert context.().unsent_sessions == []

    record!(issue_id, "run.ended", %{run_id: "run-lost", exit: "lost"}, run_id: "run-lost")
    assert context.().unsent_sessions == [%{session_id: "s-1", run_ids: ["run-lost"]}]
  end

  test "a repository whose settings Symphony reads names the state a handoff moves the ticket to", %{issue_id: issue_id} do
    assert %{handoff_state: state} = TicketContext.gather(%{repo_key: "default", issue_id: issue_id}, :implementation, run_id: "run-new", phase: "In Progress")
    assert is_binary(state)
  end

  test "the largest artifact Symphony keeps rides along, so the runner sets aside what it would refuse" do
    assert TicketContext.empty().artifact_max_bytes == 52_428_800
    assert round_trip(%{TicketContext.empty() | artifact_max_bytes: 1_000}).artifact_max_bytes == 1_000
  end

  test "the step events, phase marks and findings the walker reads ride through JSON as events", %{issue_id: issue_id, ticket: ticket} do
    record!(issue_id, "step.started", %{step_id: "tests", title: "Tests", mode: "machine", command: "mix test"}, run_id: "run-old")
    record!(issue_id, "note", %{text: "not for the walker"}, run_id: "run-old")
    finding = record!(issue_id, "finding.recorded", %{class: "layout", severity: "major", description: "Clipped."}, run_id: "run-qa", actor: {:agent, "run-qa", "qa"})

    context = round_trip(TicketContext.gather(ticket, :rework, run_id: "run-new", phase: "In Progress"))

    assert [%Event{type: "step.started", actor: %{kind: :machine}} = started, %Event{type: "finding.recorded"} = found] = context.events
    assert %{step_id: "tests", command: "mix test"} = started.payload

    assert %DateTime{} = started.at
    assert started.run_id == "run-old"
    assert found.id == finding.id and found.actor == %{kind: :agent, run_id: "run-qa", run_kind: "qa"}
    assert TicketEvents.findings(context.events) |> Enum.map(& &1.state) == [:open]
  end

  test "the change requests that stand ride along, and what else was judged does not", %{issue_id: issue_id, ticket: ticket} do
    finding = %{summary: "Untested.", file: "lib/a.ex", line_range: %{start: 3, end: 4}, quoted_snippet: "x", suggested_fix: "Test it."}
    verdict = &record!(issue_id, "verdict.recorded", Map.merge(%{kind: "code_review"}, &1), [])
    verdict.(%{outcome: "request_changes", findings: [finding]})
    verdict.(%{outcome: "approve"})
    standing = verdict.(%{outcome: "request_changes", findings: [finding]})

    context = round_trip(TicketContext.gather(ticket, :rework, run_id: "run-new", phase: "Rework"))

    assert Enum.map(context.events, & &1.id) == [standing.id]
    assert Findings.requested_changes(context.events) == "- [r#{standing.seq}f1] Untested. (lib/a.ex:3-4) Suggested fix: Test it."
  end

  test "a context cut to the spec's cap names what Code Review asked for as it was named", %{issue_id: issue_id, ticket: ticket} do
    request = fn text, marks ->
      comment = %{kind: "code_review", outcome: "request_changes", comments: [text]}
      trace = %{segments: [%{id: "p1", name: "The list", where: "app", exists: "yes", evidence: "read"}], gaps: [], earlier: marks}
      record!(issue_id, "verdict.recorded", Map.put(comment, :trace, trace), [])
    end

    first = request.(String.duplicate("a", 900), [])
    second = request.("Second.", [])
    third = request.("Third.", [%{id: "r#{second.seq}c1", state: "closed", proof: "Read it."}])

    context = TicketContext.gather(ticket, :rework, run_id: "run-new", phase: "Rework")
    size = context |> TicketContext.encode() |> Jason.encode!() |> byte_size()
    cut = context |> TicketContext.cap(size - 1) |> round_trip()

    assert Enum.map(context.events, & &1.id) == [first.id, second.id, third.id]
    assert Enum.map(cut.events, & &1.id) == [second.id, third.id]
    assert Findings.requested_changes(cut.events) == "- [r#{third.seq}c1] Third."
  end

  test "the ticket's answered questions ride along with their options' labels", %{issue_id: issue_id, ticket: ticket} do
    subject = {:ticket, @repo_key, issue_id}

    request = %{
      title: "Pick a layout",
      question: "One column or two?",
      why: "Both fit.",
      if_unanswered: "The ticket waits.",
      recommendation_reason: "One column matches the app.",
      options: [%{label: "One column", effect: "One column.", recommended: true}, %{label: "Two columns", effect: "Two columns."}]
    }

    {:ok, question} = SymphonyElixir.Questions.ask(subject, request, asked_by: %{kind: :run, name: "The run"}, request: true)
    {:ok, _answered} = SymphonyElixir.Questions.answer(subject, question.id, "1")

    context = round_trip(TicketContext.gather(ticket, :rework, run_id: "run-new", phase: "In Progress"))

    assert [%{asked_at: %DateTime{}, options: [%{label: "One column"}, %{label: "Two columns"}]}] = context.answered_questions
  end

  test "the run a restart interrupted, and the output its failed step kept, ride along", %{issue_id: issue_id, ticket: ticket} do
    interrupted_run!(issue_id, %{session_id: "sess-gone"})

    sink = %{repo_key: @repo_key, issue_id: issue_id, run_id: "run-gone"}
    [artifact_id] = LocalSink.keep_artifact(sink, "1 test failed\n", %{kind: "step_output", label: "Tests output", extension: ".log"})
    payload = %{step_id: "tests", title: "Tests", mode: "machine", outcome: "failed", returns_to: "code"}
    record!(issue_id, "step.completed", payload, run_id: "run-gone", artifacts: [artifact_id])

    context = round_trip(TicketContext.gather(ticket, :implementation, run_id: "run-new", phase: "In Progress"))

    assert context.interrupted_run == %{run_id: "run-gone", session_id: "sess-gone", state: "In Progress"}
    assert context.artifacts == %{artifact_id => "1 test failed\n"}

    # So does the note that the run merged the base branch in after that failure, and no other note.
    merge = %{"step_id" => "tests", "branch" => "main", "files" => ["a.txt"], "file_count" => 1, "head_before" => "abc123"}
    record!(issue_id, "note", %{text: "Merged.", signal: PhaseSteps.base_merged_signal(), signal_details: merge}, run_id: "run-gone")
    record!(issue_id, "note", %{text: "Another.", signal: "ci_flake"}, run_id: "run-gone")
    # And the one that names what the Format and lint step's fixes wrote, which the next run commits.
    written = %{"step_id" => "fast_checks", "written" => [%{"path" => "lib/ação.ex", "digest" => "abc"}]}
    record!(issue_id, "note", %{text: "Fixed.", signal: PhaseSteps.fixes_written_signal(), signal_details: written}, run_id: "run-gone")
    context = round_trip(TicketContext.gather(ticket, :implementation, run_id: "run-new", phase: "In Progress"))
    assert [%{payload: %{signal_details: %{step_id: "tests", files: ["a.txt"]}}}, %{payload: %{signal_details: fixed}}] = Enum.filter(context.events, &(&1.type == "note"))
    assert %{step_id: "fast_checks", written: [%{path: "lib/ação.ex", digest: "abc"}]} = fixed
    assert context.artifacts == %{artifact_id => "1 test failed\n"}

    other_phase = TicketContext.gather(ticket, :implementation, run_id: "run-new", phase: "Rework")
    assert other_phase.interrupted_run == nil and other_phase.artifacts == %{}
  end

  test "a run its host's restart cut off rides along to a run on the same host, with the session it reported last", %{issue_id: issue_id, ticket: ticket} do
    run = %{run_id: "run-cut", repo_key: @repo_key, issue_id: issue_id, issue_identifier: "SY-9", state: "In Progress", status: "failure", error: "Hst restarted under the run."}
    :ok = RunStore.put_run(run)
    record!(issue_id, "run.dispatched", %{run_id: "run-cut", host_id: "hst_pc", kind: "implementation"}, run_id: "run-cut")
    record!(issue_id, "step.started", %{step_id: "code", title: "Write", mode: "delegated"}, run_id: "run-cut")
    for session <- ["sess-1", "sess-2"], do: record!(issue_id, "agent.event", %{run_id: "run-cut", kind: "session", data: %{"session_id" => session}}, run_id: "run-cut")
    gather = fn host_id -> TicketContext.gather(ticket, :implementation, run_id: "run-new", phase: "In Progress", host_id: host_id).interrupted_run end

    # Ended for any other reason, it is a run that failed: the next one starts from the top.
    assert gather.("hst_pc") == nil

    record!(issue_id, "run.finished", %{run_id: "run-cut", outcome: "lost", ended_because: "host_restarted"}, run_id: "run-cut")
    assert gather.("hst_pc") == %{run_id: "run-cut", session_id: "sess-2", state: "In Progress"}

    # So does one its runner interrupted as Symphony stayed out of reach.
    record!(issue_id, "run.finished", %{run_id: "run-cut", outcome: "stopped", ended_because: "symphony_unreachable"}, run_id: "run-cut")
    assert %{run_id: "run-cut", session_id: "sess-2"} = gather.("hst_pc")

    # Its sandbox and its session are on that host alone.
    assert gather.("hst_other") == nil
    assert gather.(nil) == nil
  end

  test "an interrupted run whose last step kept nothing carries no artifact, and one whose artifact is gone neither", %{issue_id: issue_id, ticket: ticket} do
    interrupted_run!(issue_id, %{})
    record!(issue_id, "step.started", %{step_id: "tests", title: "Tests", mode: "machine", command: "mix test"}, run_id: "run-gone")

    assert %{interrupted_run: %{run_id: "run-gone", session_id: nil}, artifacts: %{}} = TicketContext.gather(ticket, :implementation, run_id: "run-new", phase: "In Progress")

    record!(issue_id, "step.completed", %{step_id: "tests", title: "Tests", mode: "machine", outcome: "failed", returns_to: "code"}, run_id: "run-gone", artifacts: ["gone-artifact"])
    assert %{artifacts: %{}} = TicketContext.gather(ticket, :implementation, run_id: "run-new", phase: "In Progress")
  end

  test "the output of a step that paused on a question rides along, for the answer that sends it back", %{issue_id: issue_id, ticket: ticket} do
    sink = %{repo_key: @repo_key, issue_id: issue_id, run_id: "run-gone"}
    [artifact_id] = LocalSink.keep_artifact(sink, "still running\n", %{kind: "step_output", label: "Tests output", extension: ".log"})
    payload = %{step_id: "tests", title: "Tests", mode: "machine", outcome: "paused", question_id: "q-1"}
    record!(issue_id, "step.completed", payload, run_id: "run-gone", artifacts: [artifact_id])

    assert %{interrupted_run: nil, artifacts: %{^artifact_id => "still running\n"}} =
             round_trip(TicketContext.gather(ticket, :implementation, run_id: "run-new", phase: "In Progress"))
  end

  test "the open checks and the answer a refusal of this run would get ride along", %{issue_id: issue_id, ticket: ticket} do
    plan = %{shape: "single", layers: ["engine"], summary: "s", text: "t", size: %{tokens: 1, runs: 1}, reason: "Grooming", by: "grooming"}
    {:ok, _plan} = TicketPlan.write(@repo_key, issue_id, Map.put(plan, :checks, [%{id: "c1", kind: "outcome", statement: "It works.", proof: "test"}]))

    assert %{unproved_checks: [%{id: "c1", proof: "test", state: :open}], refused_checks_answer: :retry} =
             round_trip(TicketContext.gather(ticket, :implementation, run_id: "run-2", phase: "In Progress"))

    record!(issue_id, "run.started", %{run_id: "run-1", run_kind: "implementation"}, run_id: "run-1")
    SymphonyElixir.ChecksHold.refused(@repo_key, issue_id, SymphonyElixir.TicketChecks.open(issue_id), %{run_id: "run-1"})

    assert %{refused_checks_answer: :ask} = round_trip(TicketContext.gather(ticket, :rework, run_id: "run-2", phase: "In Progress"))
  end

  test "a context over the spec's cap drops the kept output first, then its oldest events" do
    title = String.duplicate("t", 200)
    events = for n <- 1..8, do: Event.normalize(%{id: "evt-#{n}", type: "step.started", payload: %{step_id: "step-#{n}", title: title}})
    context = %{TicketContext.empty() | events: events, artifacts: %{"art-1" => String.duplicate("a", 4_000)}}

    size = &(&1 |> TicketContext.encode() |> Jason.encode!() |> byte_size())
    events_only = size.(%{context | artifacts: %{}})

    assert TicketContext.cap(context, size.(context)) == context

    without_output = TicketContext.cap(context, events_only)
    assert without_output.artifacts == %{}
    assert without_output.events == events

    cut = TicketContext.cap(context, div(events_only, 2))
    assert cut.artifacts == %{}
    assert cut.events == Enum.take(events, -length(cut.events))
    assert length(cut.events) < length(events)
    assert size.(cut) <= div(events_only, 2)

    assert TicketContext.cap(TicketContext.empty(), 1) == TicketContext.empty()
  end

  test "keys a JSON map names become atoms the code knows, and other keys stay strings" do
    assert TicketContext.with_atom_keys(%{"step_id" => "x", "never-an-atom-#{System.unique_integer()}" => [%{"title" => 1}]}) |> Map.has_key?(:step_id)
    assert [%{title: 1}] = TicketContext.with_atom_keys([%{"title" => 1}])
  end
end
