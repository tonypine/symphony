defmodule SymphonyElixir.RemoteRuns.SteppedQaTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.QaAgent
  alias SymphonyElixir.QaAgent.{PlanCheck, StepPrompts, Verdict}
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

  test "the pass travels to the runner with its steps' prompts and the text only Symphony's record holds" do
    own = %Step{id: "walk", title: "Walk", mode: "orchestrated", prompt: "The repository's own walk."}
    steps = Phases.default_qa_steps("macos_app") ++ [own]

    parent = %{identifier: "TP-8", title: "The epic", asks: ["Build it."], plan: nil, checks: []}

    assert {:ok, %{job: job, steps: carried, parent: ^parent}} =
             "macos_app"
             |> job()
             |> Map.merge(%{pr_url: "https://github.com/acme/repo/pull/9", pull_request: %{title: "TP-9: A page", body: "Adds a filter too."}})
             |> SteppedQa.pass(steps, parent)
             |> SteppedQa.read_pass()

    assert job.prompt_parts.intro =~ "The PR is https://github.com/acme/repo/pull/9."
    assert job.prompt_parts.intro =~ "`{{tool:github_get_pull_request}}` reads them"
    # The plan and the review read what the pull request says; a walk's parts leave it out.
    assert job.prompt_parts.issue =~ "Title: <github_pr_title>\nTP-9: A page\n</github_pr_title>\nDescription:\n<github_pr_body>\nAdds a filter too.\n</github_pr_body>"
    for {part, text} <- job.prompt_parts, part != :issue, do: refute(text =~ "Adds a filter too.", inspect(part))
    assert job.on_host
    assert job.prompt_parts.issue =~ "TP-9"
    assert job.prompt_parts.issue =~ "TP-8"
    assert job.design_checks == []
    review = Enum.find(carried, &(&1.id == "review"))
    assert review.prompt == StepPrompts.prompt("macos_app", "review")
    refute review.prompt =~ ~r/\bqa_(?!verdict)[a-z_]+/
    assert List.last(carried).prompt == "The repository's own walk."

    # Every kind keeps its steps as they are.
    assert {:ok, %{steps: ^steps}} = "web" |> job() |> SteppedQa.pass(steps, nil) |> SteppedQa.read_pass()
    assert {:ok, %{steps: ^steps}} = "cli" |> job() |> SteppedQa.pass(steps, nil) |> SteppedQa.read_pass()
    shell_only = %{job("cli") | playbooks: [%{kind: "cli", prompt: "Shell."}]}
    assert {:ok, %{steps: ^steps}} = shell_only |> SteppedQa.pass(steps, nil) |> SteppedQa.read_pass()
  end

  test "a pass that cannot be read is said" do
    assert SteppedQa.read_pass(%{"pass" => "not base64!"}) == {:error, "The spec's stepped QA pass could not be read."}
    assert SteppedQa.read_pass(%{"pass" => Base.encode64("not a term")}) == {:error, "The spec's stepped QA pass could not be read."}
    assert SteppedQa.read_pass(%{"pass" => Base.encode64(:erlang.term_to_binary(%{job: %{}, steps: []}))}) == {:error, "The spec's stepped QA pass could not be read."}
    assert SteppedQa.read_pass(nil) == {:error, "The spec carries no stepped QA pass."}
  end

  test "the pass's end goes back as JSON and comes back with every field a pass on the Mac has" do
    {:ok, verdict} =
      Verdict.from_map(%{
        "verdict" => "fail",
        "summary" => "It broke.",
        "steps" => [
          %{
            "name" => "Open it",
            "status" => "fail",
            "details" => "blank",
            "evidence" => ["qa-evidence/a.png"],
            "environment" => "host",
            "check" => "c1",
            "gap" => "blank page",
            "blocked_by" => ["TP-3"],
            "defect" => "empty view"
          },
          %{"name" => "Close it", "status" => "pass"}
        ],
        "findings" => [
          %{"summary" => "The page is blank", "step" => "Open it", "viewport" => "1400x900", "expected" => "the list", "actual" => "nothing", "evidence" => ["qa-evidence/a.png"]},
          %{"actual" => "no title"},
          "A loose line"
        ],
        "reason" => "the page is blank",
        "covered_by" => "tp-12",
        "scope" => "none",
        "needs_person" => true,
        "needs_dev_server" => "true"
      })

    marked = PlanCheck.verdict_step(%{target: %{number: 2, check_id: "c2"}, needs: ["the tool qa_drag"]})
    result = verdict |> Map.update!(:steps, &(&1 ++ [marked])) |> Map.put(:design, %{status: "fail", checks: ["d1"], details: "off grid"})
    # What the build and launch steps proved is Symphony's own, so it travels beside the agent's verdict.
    result = Map.put(result, :app_check, %{built: true, launched: true, checked: false})

    tokens = Map.put(QaAgent.empty_tokens(), :total_tokens, 12)
    reported = {:ok, %{result: result, tokens: tokens, session_id: "s-1"}} |> SteppedQa.result() |> Jason.encode!() |> Jason.decode!()

    refute Map.has_key?(reported["result"], "app_check")
    assert SteppedQa.read_result(reported) == {:ok, %{result: result, tokens: tokens, session_id: "s-1"}}
  end

  test "a pass that ended inconclusive, blocked or with a design check that gave no details comes back as it was" do
    inconclusive = %{verdict: :inconclusive, summary: "", steps: [], findings: [], finding_details: [], reason: "no verdict after the rechecks"}
    design = %{status: "pass", checks: [], details: nil}
    ended = %{verdict: :blocked, summary: "", steps: [], findings: [], finding_details: [], reason: "the session ended"}
    blocked = Map.put(ended, :design, design)

    for result <- [inconclusive, blocked] do
      reported = {:ok, %{result: result, tokens: QaAgent.empty_tokens()}} |> SteppedQa.result() |> Jason.encode!() |> Jason.decode!()
      assert {:ok, %{result: ^result, session_id: nil}} = SteppedQa.read_result(reported)
    end

    # Tokens that are not counts read as none.
    reported = %{"result" => SteppedQa.result({:ok, %{result: inconclusive, tokens: %{}}})["result"], "tokens" => %{"total_tokens" => -1}}
    assert {:ok, %{tokens: tokens}} = SteppedQa.read_result(reported)
    assert tokens == QaAgent.empty_tokens()

    # A design check whose details were not text keeps its judgment, without the details.
    odd = Map.put(blocked, :design, %{status: "fail", checks: ["d1"], details: %{"not" => "text"}})
    reported = {:ok, %{result: odd, tokens: QaAgent.empty_tokens()}} |> SteppedQa.result() |> Jason.encode!() |> Jason.decode!()
    assert {:ok, %{result: %{design: %{status: "fail", checks: ["d1"], details: nil}}}} = SteppedQa.read_result(reported)
  end

  test "a pass that could not end, or a report Symphony cannot read, is an error" do
    reported = {:error, {:qa_agent_failed, :port_exit}, QaAgent.empty_tokens()} |> SteppedQa.result() |> Jason.encode!() |> Jason.decode!()
    assert {:error, {:host_qa_steps, error}, %{total_tokens: 0}} = SteppedQa.read_result(reported)
    assert error == "qa agent failed: port exit"

    assert {:error, {:host_qa_steps, "the pass's verdict could not be read: `verdict` must be one of pass, fail or blocked."}, tokens} =
             SteppedQa.read_result(%{"result" => %{"verdict" => "maybe"}, "tokens" => nil})

    assert tokens == QaAgent.empty_tokens()
    assert {:error, {:host_qa_steps, "the run reported no stepped pass"}, _tokens} = SteppedQa.read_result(nil)
  end
end
