defmodule SymphonyElixir.RemoteRuns.SteppedQaTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.QaAgent
  alias SymphonyElixir.QaAgent.StepPrompts
  alias SymphonyElixir.RemoteRuns.SteppedQa

  defp job(kind) do
    %{
      issue: %Issue{id: "issue-stepped", identifier: "TP-9", title: "A page", description: "1. Open it.", state: "QA"},
      sha: "abc123",
      repo_key: "default",
      run_id: "run-stepped",
      playbooks: [%{kind: kind, prompt: "Intro."}, %{kind: "cli", prompt: "Shell."}],
      journey: %{source: "the ticket", text: "1. Open it.", steps: []},
      proofs: [],
      token_limit: nil,
      run_profile: nil
    }
  end

  test "the pass travels to the runner with its host prompts and the text only Symphony's record holds" do
    own = %Step{id: "walk", title: "Walk", mode: "orchestrated", prompt: "The repository's own walk."}
    steps = Phases.default_qa_steps("macos_app") ++ [own]

    parent = %{identifier: "TP-8", title: "The epic", asks: ["Build it."], plan: nil, checks: []}

    assert {:ok, %{job: job, steps: carried, parent: ^parent}} =
             "macos_app" |> job() |> SteppedQa.pass(steps, parent) |> SteppedQa.read_pass()

    assert job.on_host
    assert job.prompt_parts.issue =~ "TP-9"
    assert job.prompt_parts.issue =~ "TP-8"
    assert job.design_checks == []
    review = Enum.find(carried, &(&1.id == "review"))
    assert review.prompt == StepPrompts.prompt("macos_app_host", "review")
    refute review.prompt =~ ~r/\bqa_(?!verdict|helper_unavailable|permission_missing|worker_)[a-z_]+/
    assert List.last(carried).prompt == "The repository's own walk."

    # A kind with no host prompts, or no kind at all, keeps its steps as they are.
    assert {:ok, %{steps: ^steps}} = "web" |> job() |> SteppedQa.pass(steps, nil) |> SteppedQa.read_pass()
    assert {:ok, %{steps: ^steps}} = "cli" |> job() |> SteppedQa.pass(steps, nil) |> SteppedQa.read_pass()
  end

  test "a pass that cannot be read is said" do
    assert SteppedQa.read_pass(%{"pass" => "not base64!"}) == {:error, "The spec's stepped QA pass could not be read."}
    assert SteppedQa.read_pass(%{"pass" => Base.encode64("not a term")}) == {:error, "The spec's stepped QA pass could not be read."}
    assert SteppedQa.read_pass(%{"pass" => Base.encode64(:erlang.term_to_binary(%{job: %{}, steps: []}))}) == {:error, "The spec's stepped QA pass could not be read."}
    assert SteppedQa.read_pass(nil) == {:error, "The spec carries no stepped QA pass."}
  end

  test "the pass's end goes back as JSON, and Symphony reads only the fields it knows" do
    result = %{
      verdict: :fail,
      summary: "It broke.",
      steps: [%{name: "Open it", status: "fail", details: "blank", evidence: ["qa-evidence/a.png"], needs: :person, check: %{bad: true}}, %{status: "pass"}],
      findings: ["Blank page", 7],
      finding_details: [%{line: "Blank page", step: "Open it", at: ~U[2026-12-09 10:00:00Z]}, %{step: "no line"}, "loose"],
      reason: "the page is blank",
      covered_by: "a test",
      scope: :none,
      needs_person: true,
      needs_dev_server: false,
      design: %{status: "fail", checks: ["c1", 2], details: "off grid"},
      at: ~U[2026-12-09 10:00:00Z],
      pair: {:a, 1},
      keyed: %{1 => "one"},
      step: %Step{id: "x"}
    }

    tokens = Map.put(QaAgent.empty_tokens(), :total_tokens, 12)
    reported = {:ok, %{result: result, tokens: tokens, session_id: "s-1"}} |> SteppedQa.result() |> Jason.encode!() |> Jason.decode!()

    assert {:ok, %{result: read, tokens: %{total_tokens: 12}, session_id: "s-1"}} = SteppedQa.read_result(reported)
    assert read.verdict == :fail
    assert [%{name: "Open it", status: "fail", details: "blank", evidence: ["qa-evidence/a.png"], needs: "person"}] = read.steps
    assert read.findings == ["Blank page"]
    assert [%{line: "Blank page", step: "Open it"}] = read.finding_details
    assert %{reason: "the page is blank", covered_by: "a test", scope: :none, needs_person: true} = read
    assert read.design == %{status: "fail", checks: ["c1"], details: "off grid"}
    refute Map.has_key?(read, :needs_dev_server)

    assert {:ok, %{result: %{summary: "", steps: [], findings: [], finding_details: []} = bare, tokens: empty}} =
             SteppedQa.read_result(%{"result" => %{"verdict" => "inconclusive", "steps" => "x", "design" => %{}}, "tokens" => %{"total_tokens" => -1}})

    assert bare.verdict == :inconclusive
    refute Map.has_key?(bare, :design)
    assert empty == QaAgent.empty_tokens()
  end

  test "a pass that could not end, or a report Symphony cannot read, is an error" do
    reported = {:error, {:qa_agent_failed, :port_exit}, QaAgent.empty_tokens()} |> SteppedQa.result() |> Jason.encode!() |> Jason.decode!()
    assert {:error, {:host_qa_steps, error}, %{total_tokens: 0}} = SteppedQa.read_result(reported)
    assert error =~ "port_exit"

    assert {:error, {:host_qa_steps, "the pass's verdict \"maybe\" is not one Symphony knows"}, _tokens} = SteppedQa.read_result(%{"result" => %{"verdict" => "maybe"}, "tokens" => nil})
    assert {:error, {:host_qa_steps, "the run reported no stepped pass"}, _tokens} = SteppedQa.read_result(nil)
  end
end
