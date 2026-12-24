defmodule SymphonyElixir.WorkflowPreviewTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{Workflow, WorkflowPreview}

  defp write!(contents) do
    path = Path.join(System.tmp_dir!(), "workflow_preview_#{System.unique_integer([:positive])}.md")
    File.write!(path, contents)
    on_exit(fn -> File.rm_rf(path) end)
    path
  end

  test "renders the base-issue prompt with managed context, expanded partials, and sample data" do
    path =
      write!("""
      ---
      prompts: {}
      ---
      You are working on `{{ issue.identifier }}`

      {% render "default_posture" %}
      """)

    assert {:ok, prompt} = WorkflowPreview.render(file: path, agent_kind: "codex")
    assert prompt =~ "Symphony runtime context:"
    assert prompt =~ "You are working on `ABC-123`"
    refute prompt =~ "{% render"
  end

  test "uses the repo key it is given" do
    path =
      write!("""
      ---
      prompts: {}
      ---
      repo={{ repo_key }}
      """)

    assert {:ok, prompt} = WorkflowPreview.render(file: path, repo_key: "api")
    assert prompt =~ "repo=api"
  end

  test "returns a friendly error for an unknown render partial" do
    path =
      write!("""
      ---
      prompts: {}
      ---
      {% render "not_a_real_partial" %}
      """)

    assert {:error, message} = WorkflowPreview.render(file: path)
    assert message =~ "not_a_real_partial"
  end

  describe "render_faults/2" do
    test "finds none in this repository's WORKFLOW.md, the default playbook, or a prompt that names all a run can have" do
      {:ok, ours} = Workflow.load(Path.expand("../../WORKFLOW.md", __DIR__))
      assert WorkflowPreview.render_faults(ours, "symphony") == []

      for prompt <- [
            ~s({% render "playbook" %}),
            "",
            "{{ attempt }} {{ agent.kind }} {{ run.kind }} {{ issue.parent.title }} {{ issue.linked_issues[0].relation }}",
            # Data only some runs have, named where the prompt has checked for it.
            "{% if pr_conflict %}{{ pr_conflict.head_ref }}{% endif %}{% if ci_failure %}{{ ci_failure.log_excerpt }}{% endif %}",
            "{% for comment in reviewer_comments %}{{ comment.author }} {{ comment.path }}{% endfor %}",
            ~s(---\nprompts:\n  pr: "{{ pr.title }} {{ pr.head_ref }}"\n---\nWork)
          ] do
        assert faults(prompt) == [], prompt
      end
    end

    test "names each unknown variable, filter and partial, once" do
      assert faults("{{ run.phase }} {{ issue.foo }} {{ run.phase }}") == ["unknown variable `run.phase`", "unknown variable `issue.foo`"]
      assert faults("{{ 'x' | nofilter }}") == ["unknown filter `nofilter`"]
      assert faults(~s({% render "nope" %})) == ["unknown playbook partial `nope`"]
      assert faults(~s({{ old }}{% render "nope" %})) == ["unknown variable `old`", "unknown playbook partial `nope`"]
      # A filter given too many arguments renders, so it is told only beside what does not.
      assert faults("{{ 'x' | upcase: 1, 2 }}") == []
      assert ["unknown variable `old`", arity] = faults("{{ old }}{{ 'x' | upcase: 1, 2 }}")
      assert arity =~ "wrong number of arguments"
      assert faults("One\n{% foo %}\n") == ["Unexpected tag 'foo', line 2: {% foo %}"]
    end

    test "finds a name only one kind of run, with or without the step list, or a pull request's prompt reads" do
      assert faults(~s({% if run.kind == "rework" %}{{ old }}{% endif %})) == ["unknown variable `old`"]
      assert faults("{% if ci_failure %}{{ ci_failure.old }}{% endif %}") == ["unknown variable `ci_failure.old`"]
      assert faults("{% if run.step_runner %}{{ on }}{% else %}{{ off }}{% endif %}") == ["unknown variable `on`", "unknown variable `off`"]
      assert faults(~s(---\nprompts:\n  pr: "{{ pr.old }}"\n---\nWork)) == ["unknown variable `pr.old`"]
    end

    defp faults(content) do
      {:ok, workflow} = Workflow.parse_repo_workflow(content)
      WorkflowPreview.render_faults(workflow, "web")
    end
  end

  test "returns a friendly error when the file is missing" do
    assert {:error, message} = WorkflowPreview.render(file: "/no/such/WORKFLOW.md")
    assert message =~ "/no/such/WORKFLOW.md"
    # `:file.format_error(:enoent)` renders the POSIX reason in plain English.
    assert message =~ "no such file or directory"
    # The message must be human-readable, not a raw error tuple dump.
    refute message =~ "missing_workflow_file"
  end

  test "returns a friendly error when the front matter is malformed YAML" do
    path = write!("---\nkey: [unclosed\n---\nbody\n")

    assert {:error, message} = WorkflowPreview.render(file: path)
    assert message =~ "Could not parse front matter"
    assert message =~ path
  end

  test "returns a friendly error when the front matter is not a map" do
    path = write!("---\njust a scalar string\n---\nbody\n")

    assert {:error, message} = WorkflowPreview.render(file: path)
    assert message =~ "Could not load workflow file"
    assert message =~ path
  end
end

defmodule SymphonyElixir.WorkflowPreviewLedgerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.TicketEvents.Brief
  alias SymphonyElixir.WorkflowPreview

  setup do
    :ok = RunStore.clear()
    write_workflow_file!(Workflow.workflow_file_path(), prompt: "You are working on `{{ issue.identifier }}`")
    %{workflow: Workflow.workflow_file_path()}
  end

  test "carries the sample ticket's history summary, with every decision, open finding and note in full", %{workflow: file} do
    assert {:ok, prompt} = WorkflowPreview.render(file: file)
    brief = Brief.build(WorkflowPreview.sample_ticket_state(), WorkflowPreview.sample_ticket_events(), harness: nil)

    assert %{runs: 3, open_findings: 12, decisions: 2, notes: 2} = brief
    assert prompt =~ "Ticket state:\n\n- Phase: Rework"
    refute prompt =~ "Recent signals:"
    assert prompt =~ "<ticket_ledger>\n" <> String.replace(brief.text, "&", "&amp;") <> "\n</ticket_ledger>"
    assert prompt =~ "Open findings (12):\n- clipped (5):"
    assert prompt =~ "- truncated (4):"
    assert prompt =~ "- state missing (3):"
    assert prompt =~ "- 2026-01-05T13:10:00Z, Sam wrote (given to Rework #1 at 2026-01-05T13:16:00Z): The export button stays where it is: users know it there."
    assert prompt =~ "- Rework run 1 (latest): running in Rework"
    assert RunStore.list_ticket_events("issue_sample_0001", []) == []
  end

  test "with the default settings, the ledger brief is on and the prompt carries it", %{workflow: file} do
    refute File.read!(Workflow.symphony_file_path()) =~ "ledger:"
    assert Config.prompt_brief_enabled?() == true

    assert {:ok, prompt} = WorkflowPreview.render(file: file)
    assert prompt =~ "Ticket history (every decision, open finding and note in full"
    assert prompt =~ "<ticket_ledger>\n"
  end

  test "turned off, the prompt is the one rendered without a ticket state", %{workflow: file} do
    path = Workflow.symphony_file_path()
    File.write!(path, File.read!(path) <> "ledger:\n  prompt_brief_enabled: false\n")
    Cache.clear()

    assert {:ok, prompt} = WorkflowPreview.render(file: file)
    {:ok, workflow} = Workflow.load(file)

    opts = [workflow: workflow, prompt_mode: :issue, agent_kind: "codex", repo_key: nil]

    assert prompt == PromptBuilder.build_prompt(WorkflowPreview.sample_issue(), opts)
    refute prompt =~ "Ticket history"
    refute prompt =~ "Ticket state:"
  end
end
