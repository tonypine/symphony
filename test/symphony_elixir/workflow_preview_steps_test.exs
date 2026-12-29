defmodule SymphonyElixir.WorkflowPreviewStepsTest do
  # `symphony workflow preview` for a run kind: the step list the run follows, above the prompt,
  # read from `symphony.yml`'s `phases.<kind>.steps` as Symphony loads it, or for a coding kind
  # Symphony's central list with the repository manifest next to the workflow file.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.TestSupport.Snapshot
  alias SymphonyElixir.WorkflowPreview

  @manifest Path.expand("../../.symphony/manifest.yml", __DIR__)

  setup do
    path = Workflow.workflow_file_path()
    write_workflow_file!(path)
    %{workflow: path}
  end

  defp put_manifest!(workflow) do
    dir = Path.join(Path.dirname(workflow), ".symphony")
    File.mkdir_p!(dir)
    File.cp!(@manifest, Path.join(dir, "manifest.yml"))
  end

  defp append_symphony_yml!(yaml) do
    path = Workflow.symphony_file_path()
    File.write!(path, File.read!(path) <> yaml)
    Cache.clear()
  end

  defp preview_cli(args) do
    ExUnit.CaptureIO.capture_io(fn -> assert {:halt, 0} = CLI.evaluate(["workflow", "preview" | args], %{}) end)
  end

  defp preview!(workflow, kind) do
    assert {:ok, preview} = WorkflowPreview.render(file: workflow, run_kind: kind)
    preview
  end

  test "an implementation run lists the central list, each step with the manifest's box it runs and what it returns to", %{workflow: workflow} do
    put_manifest!(workflow)
    preview = preview!(workflow, "implementation")
    [steps, prompt] = String.split(preview, "\n---\n\n", parts: 2)

    assert steps =~ "An implementation run follows these steps (Symphony's central list, with the commands of `.symphony/manifest.yml`):"
    assert steps =~ "1. `prepare` Prepare the workspace · machine · times out after 30 min · on failure ends the run\n   - the manifest's `install` and `prepare` commands\n"
    assert steps =~ "2. `code` Write the code · delegated\n"

    assert steps =~
             "3. `fast_checks` Format and lint · machine · times out after 10 min · on failure returns to `code`\n" <>
               "   - the manifest's fast `format` and fast `lint` checks that apply to the changed files\n"

    assert steps =~
             "5. `types` Types and slow checks · machine · times out after 30 min · on failure returns to `code`\n" <>
               "   - the manifest's `types` and slow `format` and slow `lint` checks that apply to the changed files\n"

    assert steps =~ "6. `build` Build · machine · times out after 15 min · on failure returns to `code`\n   - the manifest's `generated` checks"
    assert steps =~ "7. `tests_last_failures` Tests that failed last · machine · times out after 30 min · on failure returns to `code`\n   - the manifest's test runners, last_failures tier"
    assert steps =~ "10. `tests_wider` Wider tests · machine · times out after 60 min · on failure returns to `code`\n   - the manifest's test runners, wider tier"
    assert steps =~ "11. `e2e_tests` End-to-end tests · machine · times out after 120 min · on failure returns to `code`\n"
    assert steps =~ "4. `plan_checks` The plan's checks are proved · machine · times out after 1 min · on failure returns to `code`\n"
    assert steps =~ "12. `handoff` Hand off: push and open the pull request · delegated · on failure returns to `code`\n"
    assert prompt =~ "Symphony runtime context:"
  end

  test "a coding run with no manifest next to the workflow follows no step list", %{workflow: workflow} do
    assert preview!(workflow, "implementation") =~
             "## Steps\n\nAn implementation run follows no step list (no repository manifest Symphony can read at `.symphony/manifest.yml`): it is one agent session.\n"
  end

  test "every run kind's preview names both ticket tools and what that kind records; only the step list's run is told to run no checks",
       %{workflow: workflow} do
    sections =
      Enum.map_join(SymphonyElixir.RunKind.names() -- ["conductor"], "\n", fn kind ->
        [_steps, prompt] = workflow |> preview!(kind) |> String.split("\n---\n\n", parts: 2)
        [_before, section] = String.split(prompt, "\n\nTicket tools:\n\n", parts: 2)
        [section | _rest] = String.split(section, "\n\n", parts: 2)
        assert section =~ "`ticket_events` reads this ticket's history", kind
        assert section =~ "`ticket_record` adds an event to it", kind
        "## #{kind}\n\n#{section}\n"
      end)

    Snapshot.assert_snapshot!(Path.join("workflow_preview", "ticket_tools.md"), sections)
    assert sections =~ "## implementation\n\n" <> "- `ticket_events`"
    assert [_implementation, _rework, _ci_fix, _review_feedback] = Regex.scan(~r/This run follows a step list: Symphony runs its build, checks and tests itself/, sections)
  end

  test "a coding run of this repository is told how a test check is proved, and an implementation run once to do it before its code step ends" do
    for kind <- ~w(implementation rework ci_fix review_feedback) do
      prompt = preview!(Path.expand("WORKFLOW.md"), kind)
      how = "a `test` check's proof is recorded once its test is written: call `linear_record_walkthrough_proofs` with the check's id as `step`"
      assert prompt =~ how, kind
      told = Regex.scan(~r/record the proof of every open `test` check/i, prompt)
      assert length(told) == if(kind == "implementation", do: 1, else: 0), kind
    end

    assert preview!(Path.expand("WORKFLOW.md"), "implementation") =~
             "which `linear_record_walkthrough_proofs` records. Record the proof of every open `test` check of the plan with the same tool, " <>
               "the check's id as `step`, before you end the code step; a `note` keeps a choice worth knowing later."
  end

  test "removing a step from symphony.yml changes the next preview", %{workflow: workflow} do
    append_symphony_yml!("""
    phases:
      code_review:
        steps:
          - {id: code, title: Write the code, mode: delegated}
          - {id: build, mode: machine, command: mix compile, on_fail: code, timeout_ms: 1500}
          - {id: checks, mode: machine, command: mix credo, on_fail: code}
          - {id: handoff, mode: delegated}
    """)

    assert preview!(workflow, "code_review") =~ "`checks`"

    append_symphony_yml!("""
          - id: review
            mode: orchestrated
            prompt: |
              Review the diff.
              Say what is missing.
    """)

    preview = preview!(workflow, "code_review")

    assert preview =~ "follows these steps (symphony.yml, `phases.code_review.steps`)"
    assert preview =~ "2. `build` build · machine · times out after 1500 ms · on failure returns to `code`\n   - `mix compile`\n"
    assert preview =~ "5. `review` review · orchestrated · on failure ends the run\n   - prompt:\n     > Review the diff.\n     > Say what is missing.\n"
    assert preview =~ "4. `handoff` handoff · delegated\n"
  end

  test "an invalid list is refused, naming the step", %{workflow: workflow} do
    append_symphony_yml!("""
    phases:
      code_review:
        steps:
          - {id: code, mode: delegated}
          - {id: build, mode: machine, command: mix compile, on_fail: cod}
    """)

    assert {:error, message} = WorkflowPreview.render(file: workflow, run_kind: "code_review")
    assert message =~ "Invalid symphony.yml config: phases.code_review.steps has no step `cod`, which step `build` returns to on failure"
  end

  test "a kind with no step list says its run is one agent session", %{workflow: workflow} do
    assert preview!(workflow, "qa") =~ "## Steps\n\nA qa run follows no step list (the default list): it is one agent session.\n"
  end

  test "an unknown run kind is refused with the kinds there are", %{workflow: workflow} do
    assert {:error, message} = WorkflowPreview.render(file: workflow, run_kind: "deploy")
    assert message =~ "Unknown run kind `deploy`; one of: implementation, rework, ci_fix, "
  end

  test "with no symphony.yml the preview shows the default list", %{workflow: workflow} do
    previous = Application.get_env(:symphony_elixir, :symphony_file_path)
    Workflow.set_symphony_file_path(Path.join(System.tmp_dir!(), "no_such_#{System.unique_integer([:positive])}/symphony.yml"))
    on_exit(fn -> Workflow.set_symphony_file_path(previous) end)
    Cache.clear()

    assert {:ok, steps} = WorkflowPreview.render_steps("code_review", ".")
    assert steps =~ "A code_review run follows no step list (the default list)"
    assert {:ok, steps} = WorkflowPreview.render_steps("rework", Path.expand("../..", __DIR__))
    assert steps =~ "1. `findings` Read the open findings · machine · times out after 1 min · on failure returns to `code`\n"
    assert {:ok, ""} = WorkflowPreview.render_steps(nil, ".")
    assert {:error, _message} = WorkflowPreview.render(file: workflow, run_kind: "deploy")
  end

  test "a CI Fix run's failed check lists the checks only CI can prove", %{workflow: workflow} do
    put_manifest!(workflow)
    [steps, _prompt] = String.split(preview!(workflow, "ci_fix"), "\n---\n\n", parts: 2)

    assert steps =~ "1. `fix` Fix the failed check · delegated\n"
    assert steps =~ "`failed_check` The failed check · machine · times out after 60 min · on failure returns to `fix`\n"
    assert steps =~ "   - the failed test files, or all the tests, of the test runners the manifest names for the failed check (`ci[].test_runners`), else what the check's result names\n"
    assert steps =~ "   - can only be proved by CI: dialyzer ("
    assert steps =~ ~r/`tests_related` Related tests .*\n   - skipped: a CI Fix run tests only what failed on GitHub/
    assert steps =~ "`handoff` Hand off: push the fix · delegated · on failure returns to `fix`\n"
  end

  # The Director's Settings › Phases writes this file (PhaseSettingsTests checks that it writes
  # `reordered.yml` and draws its preview); Symphony must load it and preview the same list.
  @phase_fixtures "macos/Tests/SymphonyBarCoreTests/Fixtures/phases"

  test "a list the Director saved, tests moved above checks, previews in the new order as the Director draws it", %{workflow: workflow} do
    append_symphony_yml!(File.read!(Path.join(@phase_fixtures, "reordered.yml")))

    [steps, _prompt] = String.split(preview!(workflow, "code_review"), "\n---\n\n", parts: 2)
    assert steps == File.read!(Path.join(@phase_fixtures, "reordered.preview.txt"))
    assert steps =~ ~r/3\. `tests`.*\n(.*\n)*4\. `checks`/
  end

  test "the CLI previews an implementation run unless --kind names another", %{workflow: workflow} do
    put_manifest!(workflow)
    output = preview_cli(["--file", workflow])
    assert output =~ "An implementation run follows these steps"

    output = preview_cli(["--file", workflow, "--kind", "landing"])
    assert output =~ "A landing run follows no step list"

    output = preview_cli(["--file", workflow, "--kind", "rework"])
    assert output =~ "A rework run follows these steps (Symphony's central list, with the commands of `.symphony/manifest.yml`):"
    assert output =~ "1. `findings` Read the open findings · machine · times out after 1 min · on failure returns to `code`\n"
    assert output =~ "2. `code` Write the code · delegated\n"

    assert {:error, message} = CLI.evaluate(["workflow", "preview", "--file", workflow, "--kind", "deploy"], %{})
    assert message =~ "Unknown run kind `deploy`"
  end
end
