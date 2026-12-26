defmodule SymphonyElixir.PlaybookTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Conductor
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.Playbook
  alias SymphonyElixir.Playbook.FileSystem
  alias SymphonyElixir.PromptBuilder
  alias SymphonyElixir.Workflow
  alias SymphonyElixir.WorkflowPreview

  @workflow_path Path.expand(Path.join([__DIR__, "..", "..", "WORKFLOW.md"]))
  @ticket_types_tag ~s({%- render "ticket_types", issue: issue %})
  @ticket_types_anchor "6. Add a short comment if state and issue content are inconsistent, then proceed with the safest flow."
  @render_opts [strict_variables: true, file_system: {FileSystem, nil}]

  @expected_names ~w(
    ci_conventions
    ci_triage
    completion_bar
    continuation_context
    default_posture
    dependency_guardrail
    escape_hatches
    guardrails
    issue_context
    out_of_scope_backlog
    pr_feedback_sweep
    reproduce_and_blast_radius
    review_brief
    scoped_tools
    status_map
    ticket_types
  )

  # A partial's text with each tool it names by its source name, as a Codex run reads it: these
  # tests read the instructions' wording, and `SymphonyElixir.ToolNamesTest` the spelling.
  defp fetch(name) do
    with {:ok, body} <- Playbook.fetch(name), do: {:ok, source_named(body)}
  end

  defp source_named(text) do
    text
    |> String.replace(~r/\{\{ "([a-z_0-9]+)" \| tool_name \}\}/, "\\1")
    |> String.replace(~r/\{\{ "([a-z_]+)" \| tool_family \}\}/, "\\1*")
  end

  test "names/0 lists the embedded playbook partials, sorted" do
    assert Playbook.names() == @expected_names
  end

  test "every partial is non-empty, parses as Solid, and declares a matching name header" do
    for name <- Playbook.names() do
      assert {:ok, body} = fetch(name)
      assert byte_size(body) > 0
      assert {:ok, _template} = Solid.parse(body)
      assert body =~ "name: #{name}\n"
    end
  end

  test "every prompt that plans, writes or reviews tests holds the list of what gets one exactly once" do
    junctions = ~w(grooming message child_message sub_ticket_ended final_check during_run before_park) ++ ~w(after_coding after_qa_fail after_qa_blocked after_rework after_run_failed before_merge)
    conductor = for junction <- junctions, do: {junction, Conductor.prompt(junction, %{}, nil, nil)}

    runs =
      for kind <- ["implementation", "rework", "review_feedback", "ci_fix"] do
        assert {:ok, prompt} = WorkflowPreview.render(file: @workflow_path, agent_kind: "codex", run_kind: kind)
        {kind, prompt}
      end

    # Symphony puts it there itself, so a repo that renders none of the playbook has it too.
    compact = PromptBuilder.build_compact_prompt(%Issue{identifier: "TP-1", title: "A ticket", state: "Todo"})

    for {name, prompt} <- [{"compact", compact} | conductor ++ runs] do
      assert length(String.split(prompt, Playbook.what_gets_tested())) == 2, name
      refute prompt =~ "{{what_gets_tested}}", name
    end
  end

  describe "the one machine's partials" do
    test "status_map names the phases and holds, and none of the retired states" do
      assert {:ok, body} = fetch("status_map")

      assert body =~ "`Code Review`"
      refute body =~ "Plan Review"
      assert body =~ "`Blocked` and `Needs Decision` are labels, not states"
      refute body =~ "`Auto Review`"
      refute body =~ "In Review"
      refute body =~ "Human Review"
    end

    test "escape_hatches holds the ticket instead of moving it, and hands a person no check" do
      assert {:ok, body} = fetch("escape_hatches")

      assert body =~ "The tool sets the `Needs Decision` hold and the `Needs Decision` label\n  and leaves the ticket exactly where it is"
      assert body =~ "Do not move the ticket"

      # No `## Supervisor check` for a person to run: a check an agent can't run is a coverage gap
      # (CI or a QA playbook), and the block that keeps it from running goes to the self-heal lane.
      assert body =~ "A check is never handed to a\n  person and never moves a ticket."
      refute body =~ "Supervisor check"
      assert body =~ "the self-heal lane"
    end

    test "the partials that write walkthroughs write plain steps: the implementer names the test, CI gates the merge" do
      assert {:ok, backlog} = fetch("out_of_scope_backlog")
      backlog = String.replace(backlog, ~r/\s+/, " ")

      assert backlog =~ "Write the walkthrough end to end, in plain words from the user's seat, and name no test and no check in it."
      assert backlog =~ "The implementer, who writes the tests, records which test proves each step it covers (`Proved by: <test>`)"
      assert backlog =~ "A recorded test proof is complete: CI runs the test on the pull request and gates the merge"
      refute backlog =~ "proof_check"
      assert backlog =~ "Unit-level facts (keys, counters, error tuples) are acceptance criteria, not walkthrough steps."
      assert backlog =~ "A step that gets a test (`What gets an automated test, and how`) and needs an environment QA lacks (a signed build, a device, real credentials) needs an automated harness"
      assert backlog =~ "A judgment by sight of what the user sees ends with `Proved by: QA`"
      assert backlog =~ "One journey sits in one walkthrough."

      for partial <- ["out_of_scope_backlog", "ticket_types"] do
        assert {:ok, body} = fetch(partial)
        refute body =~ "<check> › <test>", "#{partial} still asks for a check name"
      end

      assert {:ok, types} = fetch("ticket_types")
      assert String.replace(types, ~r/\s+/, " ") =~ "record it on the step with `linear_record_walkthrough_proofs` (`Proved by: <test>`, never a check name)"
    end

    # The partials that once handed off to `In Review`: each names none of the retired states,
    # checks or tickets.
    for {name, says} <- [
          {"pr_feedback_sweep", "before the push that hands it off to\n`Code Review`"},
          {"ci_triage", "moves it to `CI Fix`"},
          {"review_brief", "a PR handed off to `Code Review`"},
          {"completion_bar", "## Completion bar before the handoff"},
          {"guardrails", "while a `Blocked` or `Needs Decision` hold is set, do not make changes"}
        ] do
      test "#{name} hands off to the machine" do
        assert {:ok, body} = fetch(unquote(name))
        assert body =~ unquote(says)

        for word <- ["Auto Review", "In Review", "Human Review", "Supervisor check", "Final verification"] do
          refute body =~ word
        end
      end
    end

    test "the file system serves the partial whatever its options say" do
      assert FileSystem.read_template_file("status_map", "legacy") == Playbook.fetch("status_map")
      assert FileSystem.read_template_file("status_map", nil) == Playbook.fetch("status_map")
      assert {:error, %Solid.FileSystem.Error{}} = FileSystem.read_template_file("not_a_partial", nil)
    end
  end

  test "escape_hatches checks a CI job's UTC age before asking a human, and withdraws a request not needed" do
    assert {:ok, body} = fetch("escape_hatches")
    flat = String.replace(body, ~r/\s+/, " ")

    assert flat =~ "Before requesting a human action for slow or stuck CI, compute the job's age from the API's UTC timestamps"
    assert flat =~ "against the current UTC time (`date -u`), never against local time"
    assert flat =~ "When the job is under 30 minutes old, wait for the CI poller's flaky re-run instead of asking a human."
    assert flat =~ "withdraw it with `linear_withdraw_human_action`"

    assert flat =~
             "the run ends shortly after: first push your committed work (open or update the PR if the rest of the ticket is done; in a run that follows a step list, commit it instead: its `handoff` step pushes) and record the blocker in a `note` with `ticket_record`, then call it, so the person finds the work waiting with the ticket."

    assert flat =~ "Never add a label to say a person must act: `Needs Decision` is set by the tool, not by you."
  end

  test "ci_triage fixes every red check at its cause and ends a CI-fix run in one of three ways" do
    assert {:ok, body} = fetch("ci_triage")
    flat = String.replace(body, ~r/\s+/, " ")

    assert flat =~ "Every red check is a defect to fix, never a check to rerun."
    assert flat =~ "A test that fails only some of the time is a defect like any other."
    assert flat =~ "fix it at that cause"
    assert flat =~ "Prove the fix with `run_tests`: give it that test and `repeat: 50`."
    assert flat =~ "the failing test files with `run_tests` (again after each change;"
    assert flat =~ "Fix a failure in code the ticket didn't touch the same way, on the same branch"
    assert flat =~ "make the failing step robust where you can, for example a bounded retry inside the step. When you cannot, ask with `linear_request_human_action`."
    assert flat =~ "A CI-fix run ends in one of three ways only:"
    assert flat =~ "**A new head.**"
    assert flat =~ "**A move to `Rework`.**"
    assert flat =~ "**A request for a person.**"
    assert flat =~ "A failed check is yours to repair while other checks of the head still run"
    assert flat =~ "Symphony reruns the check once if it was not rerun yet"
    assert flat =~ "Once it was rerun and failed again, deciding that a failure is flaky, or that it is not this ticket's, is not an ending"

    refute flat =~ "flaky/retryable"
    refute flat =~ "rerun of a flaky check"

    assert {:ok, status_map} = fetch("status_map")
    assert status_map =~ "every red check is fixed, never rerun"
    refute status_map =~ "rerun of a flaky check"
  end

  test "review_brief keeps one brief per ticket, edited in place, with the fixed format and the moves for each kind" do
    assert {:ok, body} = fetch("review_brief")
    flat = String.replace(body, ~r/\s+/, " ")

    assert flat =~ "At every handoff, leave one comment written for whoever judges the work next"

    assert flat =~
             "Write it with `linear_write_review_brief(body)`, at every handoff. A ticket has one brief: " <>
               "Symphony creates the comment the first time and edits that same comment after that, whichever run calls it."

    assert flat =~ "Write it before the state move that hands the ticket over."

    for section <- [
          "## Review brief",
          "**What to review:**",
          "**What changed since the last brief:**",
          "**Decisions needed:**",
          "1. <the request's title>: <link to the request comment>",
          "**How to approve / change / reject:**"
        ] do
      assert body =~ section
    end

    refute body =~ "- Options: <A>; <B>"

    assert flat =~ "A PR's brief links the PR and says what to check"

    refute body =~ "**Plan review**"
    refute body =~ "Plan Review"

    for kind <- ["**PR review**", "**Decision**"] do
      assert body =~ kind
    end

    refute body =~ "**Human Review**"
    refute body =~ "**Final verification**"
    assert flat =~ "Approve: nothing to do, or confirm the merge decision when manual review is on."
    assert flat =~ "Approve: reply under the `## Decision needed:` comment with the option you pick; the hold clears and the ticket continues where it stopped."
    refute flat =~ "do the steps"
    assert flat =~ "Reject: `Restart` from the Director app closes the PR and starts over."
  end

  test "the playbook aggregate renders review_brief between the repo's Step 4 and the completion bar" do
    assert {"review_brief", 95} in Playbook.aggregate()

    slots = Map.new(Playbook.aggregate())
    assert slots["escape_hatches"] < slots["review_brief"] and slots["review_brief"] < slots["completion_bar"]
  end

  test "the repo WORKFLOW.md renders the review brief and asks for it at every handoff" do
    assert {:ok, prompt} = WorkflowPreview.render(file: @workflow_path, agent_kind: "codex")
    flat = String.replace(prompt, ~r/\s+/, " ")

    # The brief's own section; no plan is handed over for review any more.
    assert prompt =~ "\n## Review brief\n\nAt every handoff, leave one comment"
    refute flat =~ "Plan Review"
    refute flat =~ "Approve Plan"

    assert flat =~
             "Write it with `linear_write_review_brief(body)`, at every handoff. A ticket has one brief: " <>
               "Symphony creates the comment the first time and edits that same comment after that, whichever run calls it."

    # PR to Code Review.
    assert flat =~
             "The review brief is left before the push (see `Review brief`; in a run that follows a step list, in its `handoff` step, once the PR is open): " <>
               "it links the PR and says what to check. " <>
               "On a later handoff (review comments addressed, a rework verdict answered), write the whole brief again with `linear_write_review_brief`"

    # Human-action handoffs.
    assert flat =~ "After a `linear_request_human_action` request, write the review brief (see `Review brief`) so it points to the request."

    assert flat =~ "The one comment written for the person is the review brief, edited in place at each handoff."
  end

  test "the repo WORKFLOW.md hands a person only decisions, and routes checks an agent can't run to CI or QA" do
    assert {:ok, prompt} = WorkflowPreview.render(file: @workflow_path, agent_kind: "codex")
    flat = String.replace(prompt, ~r/\s+/, " ")

    assert prompt =~ "\n## Decisions for a person, checks for the machine (required behavior)\n"
    assert flat =~ "A person only ever makes decisions. Never hand them a check to run or a runbook of steps."
    assert flat =~ "When `What gets an automated test, and how` gives a manual check a test, write that test instead of asking anyone to check by hand."

    # TP-612: work already on main becomes a decision, never steps.
    assert flat =~ "hand over the call to close it as a decision; never as steps."

    # A request for a person is a decision with options.
    assert flat =~ "one question in `decision`, 2 to 4 options, each with what it does, one of them recommended. A request without options is refused."
    assert flat =~ "A check on a device is not a blocker for a person: it belongs to CI or a QA playbook"

    for word <- ["Supervisor check", "Auto Review", "In Review", "Human Review", "exact steps"] do
      refute flat =~ word
    end
  end

  test "no instruction names a Linear read of the ticket or a comment on a plan as a way to change it" do
    root = Path.expand("../..", __DIR__)
    instructions = for path <- Path.wildcard(Path.join(root, ".symphony/instructions/*.md")), do: {Path.relative_to(path, root), File.read!(path)}
    skill = {"priv/skills/linear/SKILL.md", File.read!(Path.join(root, "priv/skills/linear/SKILL.md"))}
    texts = Enum.to_list(Playbook.partials()) ++ instructions ++ [skill]
    assert instructions != []

    for {name, text} <- texts do
      flat = String.replace(text, ~r/\s+/, " ")

      for tool <- ~w(linear_get_current_issue linear_get_subissues linear_get_parent_issue linear_get_comments linear_get_related_issues) do
        refute text =~ tool, "#{name} names #{tool}"
      end

      for claim <- ["or a comment on the plan", "or a comment on any part", "or a comment)", "A comment on any part brings"] do
        refute flat =~ claim, "#{name} names a comment as a way to change a plan: #{claim}"
      end
    end

    assert {:ok, review_brief} = fetch("review_brief")
    assert String.replace(review_brief, ~r/\s+/, " ") =~ "Write it with `linear_write_review_brief(body)`, at every handoff."
  end

  test "scoped_tools says how the base branch comes in, in a run with the tools for it and in one without" do
    assert {:ok, body} = fetch("scoped_tools")
    flat = String.replace(body, ~r/\s+/, " ")

    assert flat =~ "To merge the base branch into your branch, use `github_sync_base()`"

    assert flat =~
             "A run without these two tools (a run on a host) fetches nothing itself: Symphony fetched `origin` when the run started, and merged the base branch in where it merges cleanly. " <>
               "Where it does not, merge the fetched copy in your shell (`git merge origin/<base branch>`), resolve the conflicts and commit the merge."
  end

  test "scoped_tools lists the document tools for a ticket's long-lived artifacts" do
    assert {:ok, body} = fetch("scoped_tools")
    flat = String.replace(body, ~r/\s+/, " ")

    assert flat =~ "`linear_create_document(title, content)` creates one in the issue's project, titled `<identifier> · <title>`, and attaches it to the issue"
    assert flat =~ "`linear_update_document(document_id, content, title?)` replaces its content"
    assert flat =~ "`linear_get_document(document_id?)` lists the issue's documents"
  end

  describe "ticket_types" do
    test "the playbook aggregate renders ticket_types with the ticket's sections, right after its context, left-trimmed" do
      assert {"ticket_types", 52} in Playbook.aggregate()

      {:ok, %{prompt_template: body}} = Workflow.load(@workflow_path)
      [static, ticket] = String.split(body, "{{ ticket_marker }}")

      # What every ticket shares goes from Step 0 straight to Step 1.
      assert static =~ @ticket_types_anchor <> "\n\n## Step 1: "
      assert ticket =~ ~s({% render "issue_context", issue: issue %}\n\n) <> @ticket_types_tag
    end

    # Blank lines included: the left-trimmed tag takes the blank line before it, and the
    # partial renders nothing at all for an untyped ticket.
    test "an untyped ticket renders the same WORKFLOW.md prompt as without the partial" do
      {without_tag, with_tag} = workflow_bodies()

      for labels <- [[], ["bug", "feature", "type:other", "needs-human"]] do
        prompt = render(with_tag, labels)
        assert prompt == render(without_tag, labels)
        refute prompt =~ "## Ticket type:"
      end
    end

    test "a typed ticket gets its section after its context, and the text every ticket shares stays the same" do
      {:ok, workflow} = Workflow.load(@workflow_path)
      issue = %{WorkflowPreview.sample_issue() | labels: ["type:bug"]}
      opts = [workflow: workflow, prompt_mode: :issue, agent_kind: "codex"]
      prompt = PromptBuilder.build_prompt(issue, opts)

      {static, ticket} = PromptBuilder.split(prompt)
      assert ticket =~ ~r/Issue context:.*<\/linear_issue_body>\n\n## Ticket type: bug\n/s
      assert ticket =~ ~r/next to\n   the fix\.\n4\. Name the root cause[^\n]*\n\nViewports/
      refute static =~ "## Ticket type:"

      untyped = PromptBuilder.build_prompt(WorkflowPreview.sample_issue(), opts)
      assert {^static, _ticket} = PromptBuilder.split(untyped)
    end

    test "a bug checks Observed, Expected and Steps to reproduce, then starts with a failing test" do
      prompt = render_ticket_types(["type:bug"])

      assert prompt =~ "## Ticket type: bug"
      assert prompt =~ "### Readiness check"
      assert prompt =~ "each required section with text of the operator's own: `Observed`, `Expected` and `Steps to reproduce`"
      assert prompt =~ "A section is missing when its heading is absent, or when it is empty or holds only the template's italic hint."
      assert prompt =~ "`Where` and `Evidence` help but are not required."
      assert_sends_back(prompt)
      assert prompt =~ "First, reproduce the bug. When `What gets an automated test, and how` gives it a test, write that test"
      assert prompt =~ "fails on the current code the way `Observed` describes"
      assert prompt =~ "record the failing command and its output in a `note` with `ticket_record` as the reproduction signal, before changing the code under test"
      assert prompt =~ "A test you wrote now passes and stays in the PR"
      refute prompt =~ "## Ticket type: feature"
      refute prompt =~ "## Ticket type: plan"
    end

    test "a feature checks Goal and Acceptance criteria, then delivers one PR that meets every criterion" do
      prompt = render_ticket_types(["type:feature"])

      assert prompt =~ "## Ticket type: feature"
      assert prompt =~ "each required section with text of the operator's own: `Goal` and `Acceptance criteria` (at least one criterion)"
      assert prompt =~ "`Context`, `User walkthrough` and `Out of scope` help but are not required."
      assert_sends_back(prompt)
      assert prompt =~ "One PR that meets every item under `Acceptance criteria`."
      assert prompt =~ "every step works end to end as written"
      flat = String.replace(prompt, ~r/\s+/, " ")
      assert flat =~ "When a test in this PR covers a step, record it on the step with `linear_record_walkthrough_proofs`"
      assert flat =~ "QA walks a `Proved by: QA` step and a step no test covers."
      assert prompt =~ "Nothing listed under `Out of scope`."
      refute prompt =~ "## Ticket type: bug"
    end

    test "bug wins over feature when a ticket has both type labels, and a plan label types nothing" do
      for label <- ["plan", "breakdown"], do: assert(render_ticket_types([label]) =~ ~r/\A\s*\z/)

      bug = render_ticket_types(["type:feature", "type:bug"])
      assert bug =~ "## Ticket type: bug"
      refute bug =~ "## Ticket type: feature"
    end
  end

  test "the ticket templates name their label and sections" do
    templates = Path.expand(Path.join([__DIR__, "..", "..", "docs", "ticket-templates"]))

    for {file, label, sections} <- [
          {"bug.md", "type:bug", ["Observed", "Expected", "Steps to reproduce", "Where", "Evidence"]},
          {"feature.md", "type:feature", ["Goal", "Context", "Acceptance criteria", "User walkthrough", "Out of scope"]}
        ] do
      body = File.read!(Path.join(templates, file))
      assert body =~ "- **Label:** `#{label}`"
      for section <- sections, do: assert(body =~ "\n## #{section}\n")
    end

    refute File.exists?(Path.join(templates, "plan.md"))

    assert File.read!(Path.join(templates, "README.md")) =~ "**Settings → Teams → _team_ → Templates**"
  end

  defp assert_sends_back(prompt) do
    assert prompt =~
             "When a required section is missing, do not guess: use the in-execution clarification escape hatch with one comment that names every missing section"

    assert prompt =~ "Move the ticket to `Backlog` and stop, without a branch, a commit or a PR."
    assert prompt =~ "Skip the check when a PR is already attached to the ticket."
  end

  defp render_ticket_types(labels) do
    ~s({% render "ticket_types", issue: issue %})
    |> render(labels)
    |> String.replace(~r/\s+/, " ")
  end

  # WORKFLOW.md's prompt body, its instruction files expanded, without and with the ticket_types
  # render the playbook puts right after Step 0.
  defp workflow_bodies do
    {:ok, %{prompt_template: body}} = Workflow.load(@workflow_path)
    without_tag = String.replace(body, "\n\n" <> @ticket_types_tag, "")
    refute without_tag =~ "ticket_types"

    {without_tag, body}
  end

  defp render(source, labels, description \\ "Description") do
    issue = %{
      "identifier" => "TP-1",
      "title" => "Title",
      "state" => "Todo",
      "labels" => labels,
      "url" => "https://linear.app/x/issue/TP-1",
      "description" => description,
      "comments" => [],
      "linked_issues" => [],
      "sub_issues" => []
    }

    # `state_machine` (always `designed`) and `run` are always assigned at runtime (`PromptBuilder`),
    # so an instruction file that branches on them renders.
    assigns = %{
      "issue" => issue,
      "attempt" => nil,
      "agent" => %{"kind" => "claude"},
      "run" => %{"kind" => nil, "step_runner" => false},
      "state_machine" => "designed",
      "ticket_marker" => "<!-- symphony:ticket -->"
    }

    assert {:ok, rendered, []} = Solid.render(Solid.parse!(source), assigns, @render_opts)
    IO.iodata_to_binary(rendered)
  end

  test "the description is edited only through linear_update_issue_summary, updated at each handoff" do
    flat = fn name ->
      assert {:ok, body} = fetch(name)
      String.replace(body, ~r/\s+/, " ")
    end

    assert flat.("guardrails") =~ "Do not edit the issue body/description except through `linear_update_issue_summary`"
    assert flat.("review_brief") =~ "Next to the brief, update the summary block at the end of the issue description with `linear_update_issue_summary`"
    assert flat.("scoped_tools") =~ "The review brief itself is written with `linear_write_review_brief(body)`, which takes no comment id."
    assert flat.("scoped_tools") =~ "`linear_update_issue_summary(status, links, changelog_entry)`"
  end

  test "fetch/1 returns :error for an unknown partial" do
    assert Playbook.fetch("does_not_exist") == :error
  end

  test "FileSystem serves known partials and errors on unknown names" do
    assert {:ok, body} = FileSystem.read_template_file("pr_feedback_sweep", nil)
    assert body =~ "PR feedback sweep protocol"

    assert {:error, %Solid.FileSystem.Error{reason: reason}} =
             FileSystem.read_template_file("nope", nil)

    assert reason =~ "unknown playbook partial `nope`"
  end
end
