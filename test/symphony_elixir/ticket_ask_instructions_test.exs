defmodule SymphonyElixir.TicketAskInstructionsTest do
  # TP-1701: once a ticket is filed, its ask and plan are Symphony's record, read with the
  # `ticket_plan` tool. No agent instruction sends a run to the Linear description or title of a
  # filed ticket for them, and none tells a run to ignore Linear either: the tools simply return
  # neither field.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.WorkflowPreview

  @root Path.expand("../..", __DIR__)
  @repo_workflow Path.join(@root, "WORKFLOW.md")

  # Every source of an agent's instructions: the playbook partials, the repo's instruction files, the
  # Conductor's and QA's prompts, and the shared skills Symphony provisions into a session. The linear
  # guide stays in the repository but reaches no session (D1), so it is not one of them.
  @sources ["priv/playbook/*.liquid", ".symphony/instructions/*.md", "priv/conductor/**/*.md", "priv/qa_playbooks/*.md"] ++
             Enum.map(SymphonyElixir.SharedSkills.names(), &"priv/skills/#{&1}/SKILL.md")

  # Wording that sends a run to the Linear description or title of a filed ticket for what it asks.
  @sends_to_linear [
    ~r/read (the|its) (ticket's |issue's |issue |ticket )?(description|title)/i,
    ~r/(issue|ticket) description(\/comment| plus comments| and comments)/i,
    ~r/linear_get_(current|parent|related)_issues?`[^.\n]*(description|title)/i,
    ~r/Description reads/,
    ~r/(update|replace|edit) (the|its) (description|title)(, title| and title|\/description)?/i,
    ~r/(from|in) the description\b/i,
    ~r/check that the description/i
  ]

  # A rule that tells a run to ignore Linear: the tools return nothing to ignore.
  @ignore_linear [~r/ignore (the )?linear/i, ~r/not from the linear/i, ~r/never read (the )?linear/i, ~r/do not read (the )?linear/i]

  setup do
    path = Workflow.workflow_file_path()
    write_workflow_file!(path, repos: [%{"name" => "app", "path" => Path.dirname(path), "workflow" => Path.basename(path), "team" => "Test"}])
    :ok
  end

  defp sources do
    files = @sources |> Enum.flat_map(&Path.wildcard(Path.join(@root, &1), match_dot: true)) |> Enum.sort()
    assert files != []
    Enum.map(files, &{Path.relative_to(&1, @root), File.read!(&1)})
  end

  defp prompts do
    for run_kind <- ["implementation", "rework"] do
      assert {:ok, prompt} = WorkflowPreview.render(file: @repo_workflow, agent_kind: "claude", repo_key: "app", run_kind: run_kind)
      {"the #{run_kind} prompt", prompt}
    end
  end

  test "no instruction sends a run to a filed ticket's Linear description or title, and none says to ignore Linear" do
    for {name, text} <- sources() ++ prompts(), pattern <- @sends_to_linear ++ @ignore_linear do
      flat = String.replace(text, ~r/\s+/, " ")
      refute flat =~ pattern, "#{name} matches #{inspect(pattern)}: #{inspect(Regex.run(pattern, flat))}"
    end
  end

  test "the prompt points a run at Symphony's record for its ask" do
    for {name, prompt} <- prompts() do
      flat = String.replace(prompt, ~r/\s+/, " ")
      assert flat =~ "The ticket's ask and plan are Symphony's record, read with `ticket_plan()`.", name
      assert flat =~ "the ticket's ask and plan (the `ticket_plan` tool) plus its comments give no unambiguous acceptance criteria", name
      assert flat =~ "If the ticket's ask or plan (the `ticket_plan` tool) or its comments include `Validation`", name
    end
  end
end
