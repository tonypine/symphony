defmodule SymphonyElixir.WorkflowPreview do
  @moduledoc """
  Renders the assembled base-issue prompt for a `WORKFLOW.md` using deterministic
  synthetic sample data, so authors can preview exactly what the agent would
  receive without Linear access, network, or a running orchestrator.

  Reuses `SymphonyElixir.PromptBuilder.build_prompt/2` (the single source of prompt
  assembly) via its `:workflow` seam, so the preview never drifts from runtime.

  With `ledger.prompt_brief_enabled` on, the sample ticket carries a sample record and ledger,
  whose summary `SymphonyElixir.TicketEvents.Brief.build/3` renders, so the preview shows the
  ticket history summary agents get; no store is read.

  With `:run_kind`, the preview opens with the step list a run of that kind follows
  (`symphony.yml`'s `phases.<kind>.steps`, else the kind's default list, `Config.Schema.Phases`;
  for a coding kind Symphony's central list, `SymphonyElixir.StepList`, with the repository's
  manifest next to the workflow file): each step's id, title and mode, its commands, prompt or
  manifest box, and the step a failure returns to. The
  prompt below it is that kind's: its managed context says what the run records with the ticket
  tools, and a kind whose list runs the checks gets the instructions that leave them to it
  (`PromptBuilder.prompt_run/1`).

  `render_faults/2` is the same sample as a check: `SymphonyElixir.WorkflowSource` asks it whether a
  `WORKFLOW.md` renders before runs take it.
  """

  alias SymphonyElixir.{Config, Linear.Issue, PromptBuilder, RepoManifest, StepList, Workflow}
  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.StepList.Step, as: ListStep
  alias SymphonyElixir.TicketEvents.{Brief, Event}

  @default_file "WORKFLOW.md"
  @default_agent_kind "codex"
  @manifest_path ".symphony/manifest.yml"

  @type render_opts :: [file: String.t(), agent_kind: String.t(), repo_key: String.t(), run_kind: String.t()]

  @doc """
  Renders the base-issue prompt for the workflow at `:file` (default `WORKFLOW.md`).

  Pass `[]` to render the default file. `:repo_key` names the configured repo the preview is for,
  so the prompt renders with that repo's settings. `:run_kind` (`implementation`, `rework`...) puts
  the step list a run of that kind follows above the prompt. Returns `{:ok, prompt}` or
  `{:error, human_readable_message}`.
  """
  @spec render(render_opts()) :: {:ok, String.t()} | {:error, String.t()}
  def render(opts) when is_list(opts) do
    file = Keyword.get(opts, :file, @default_file)
    agent_kind = Keyword.get(opts, :agent_kind, @default_agent_kind)
    repo_key = Keyword.get(opts, :repo_key)
    run_kind = Keyword.get(opts, :run_kind)

    with {:ok, steps} <- render_steps(run_kind, Path.dirname(Path.expand(file))),
         {:ok, workflow} <- load_workflow(file),
         {:ok, prompt} <- render_workflow(workflow, agent_kind, repo_key, run_kind) do
      {:ok, steps <> prompt}
    end
  end

  defp load_workflow(file) do
    case Workflow.load(file) do
      {:ok, workflow} -> {:ok, workflow}
      {:error, reason} -> {:error, load_error_message(file, reason)}
    end
  end

  @doc """
  The step list a run of `run_kind` follows, as the preview prints it above the prompt: `symphony.yml`'s
  `phases.<kind>.steps`, the kind's default list when the file doesn't set it or doesn't exist, and an
  error naming what the file gets wrong when it is refused. A coding kind's is the central list,
  with the repository manifest under `repo_dir` (`.symphony/manifest.yml`), or none when there is
  no manifest Symphony can read there. Nil renders nothing.
  """
  @spec render_steps(String.t() | nil, Path.t()) :: {:ok, String.t()} | {:error, String.t()}
  def render_steps(nil, _repo_dir), do: {:ok, ""}

  def render_steps(run_kind, repo_dir) when is_binary(run_kind) do
    with {:ok, kind} <- run_kind(run_kind),
         {:ok, steps, source} <- kind_steps(kind, repo_dir) do
      {:ok, steps_text(run_kind, steps, source) <> "\n---\n\n"}
    end
  end

  defp run_kind(name) do
    case Phases.kind(name) || Enum.find(StepList.kinds(), &(Atom.to_string(&1) == name)) do
      nil -> {:error, "Unknown run kind `#{name}`; one of: #{Enum.join(Enum.map(StepList.kinds(), &Atom.to_string/1) ++ Phases.kinds(), ", ")}"}
      kind -> {:ok, kind}
    end
  end

  defp kind_steps(kind, repo_dir) do
    if StepList.coding_kind?(kind), do: central_steps(kind, repo_dir), else: phase_steps(kind)
  end

  defp central_steps(kind, repo_dir) do
    with {:ok, yaml} <- File.read(Path.join(repo_dir, @manifest_path)),
         {:ok, manifest} <- RepoManifest.parse(yaml) do
      {:ok, StepList.steps(kind, manifest), {"Symphony's central list", "the commands of `#{@manifest_path}`"}}
    else
      _none -> {:ok, [], "no repository manifest Symphony can read at `#{@manifest_path}`"}
    end
  end

  # The list the next run reads: the file's as Symphony loads it, so a list the file gets wrong is
  # reported here as it is at load, naming the step.
  defp phase_steps(kind) do
    case Config.system() do
      {:ok, system} ->
        source = if Map.fetch!(system.phases, kind), do: "symphony.yml", else: "the default list"
        {:ok, Phases.steps(system.phases, kind), source}

      {:error, {:missing_symphony_file, _path, _reason}} ->
        {:ok, Phases.default_steps(kind), "the default list"}

      {:error, reason} ->
        {:error, Config.format_error(reason)}
    end
  end

  defp steps_text(run_kind, [], source) do
    "## Steps\n\n#{article(run_kind)} #{run_kind} run follows no step list (#{source}): it is one agent session.\n"
  end

  defp steps_text(run_kind, steps, source) do
    lines =
      steps
      |> Enum.with_index(1)
      |> Enum.map_join(fn {step, n} -> step_text(step, n) end)

    "## Steps\n\n#{article(run_kind)} #{run_kind} run follows these steps (#{list_source(run_kind, source)}):\n\n" <> lines <> "\n"
  end

  defp list_source(_run_kind, {list, commands}), do: "#{list}, with #{commands}"
  defp list_source(run_kind, source), do: "#{source}, `phases.#{run_kind}.steps`"

  defp article(<<vowel, _rest::binary>>) when vowel in ~c"aeiou", do: "An"
  defp article(_kind), do: "A"

  defp step_text(step, n) do
    facts = [step.mode, timeout(step), on_fail(step)] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
    "#{n}. `#{step.id}` #{step.title} · #{facts}\n" <> step_body(step)
  end

  defp step_body(%Step{mode: "machine", command: commands}) do
    Enum.map_join(commands, &"   - `#{&1.run}`\n") <> ci_only_lines(commands)
  end

  defp step_body(%Step{mode: "orchestrated", prompt: prompt}) do
    "   - prompt:\n" <> (prompt |> String.split("\n") |> Enum.map_join(&"     > #{&1}\n"))
  end

  defp step_body(%Step{}), do: ""
  defp step_body(%ListStep{skip_reason: reason}) when reason != nil, do: "   - skipped: #{reason}\n"
  defp step_body(%ListStep{id: "prepare"}), do: "   - the manifest's `install` and `prepare` commands\n"
  defp step_body(%ListStep{box: box, tier: tier}) when box in [:tests, :wider], do: "   - the manifest's test runners, #{tier} tier, for the changed files\n"

  defp step_body(%ListStep{box: box} = step) when box != nil,
    do: "   - the manifest's #{Enum.map_join(StepList.checks(step), " and ", &check_words/1)} checks that apply to the changed files\n"

  defp step_body(%ListStep{id: "failed_check"}),
    do:
      "   - the failed test files, or all the tests, of the test runners the manifest names for the failed check (`ci[].test_runners`), else what the check's result names\n" <>
        ci_only_lines([%{run: Phases.failed_check_command()}])

  defp step_body(%ListStep{}), do: ""

  defp check_words({box, nil}), do: "`#{box}`"
  defp check_words({box, cost}), do: "#{cost} `#{box}`"

  # The failed-check step lists the checks it leaves to CI (`Phases.ci_only_checks/0`), as the
  # Director's Settings › Phases shows them.
  defp ci_only_lines(commands) do
    if Enum.any?(commands, &(&1.run == Phases.failed_check_command())) do
      Enum.map_join(Phases.ci_only_checks(), fn check ->
        "   - can only be proved by CI: #{Enum.join(Enum.reject([check.check, check.step], &is_nil/1), " › ")} (#{check.why})\n"
      end)
    else
      ""
    end
  end

  defp timeout(%_{timeout_ms: nil}), do: nil
  defp timeout(%_{timeout_ms: ms}) when rem(ms, 60_000) == 0, do: "times out after #{div(ms, 60_000)} min"
  defp timeout(%_{timeout_ms: ms}), do: "times out after #{ms} ms"

  defp on_fail(%_{on_fail: id}) when is_binary(id), do: "on failure returns to `#{id}`"
  defp on_fail(%_{mode: "delegated"}), do: nil
  defp on_fail(%_{}), do: "on failure ends the run"

  # `Workflow.load/1` reports a few distinct shapes; translate each into a
  # human-readable line since this is surfaced directly by the preview command.
  # `:file.format_error/1` turns the POSIX reason (`:enoent`, `:eacces`, ...) into
  # a readable string, so a missing file and a permission error read differently.
  defp load_error_message(file, {:missing_workflow_file, _path, posix}) do
    "Could not read workflow file `#{file}`: #{:file.format_error(posix)}"
  end

  defp load_error_message(file, {:workflow_parse_error, reason}) do
    "Could not parse front matter in `#{file}`: #{inspect(reason)}"
  end

  defp load_error_message(file, reason) do
    "Could not load workflow file `#{file}`: #{inspect(reason)}"
  end

  @doc """
  What the prompts of `workflow` name that Symphony does not know, one line each
  (`PromptBuilder.template_faults/3`), none when every one renders. The ticket prompt is rendered for
  the sample ticket as an implementation's first run, with nothing pending, and as each other coding
  kind's, with everything a run can have pending (review comments, red CI, a merge conflict), each
  with the step list on and off; a pull request prompt of the workflow's own (`prompts.pr`), for a
  sample pull request. The agent is the one `repo_key`'s runs of that kind start.

  The sample ticket has every field a ticket can have, and only a run that never has a value goes
  without it, so a template that renders for some real run has no fault here for lack of data.
  """
  @spec render_faults(Workflow.loaded_workflow(), String.t()) :: [String.t()]
  def render_faults(workflow, repo_key) when is_binary(repo_key) do
    issue = %{full_sample_issue() | repo_key: repo_key}

    repo_key
    |> sample_runs()
    |> Enum.flat_map(&PromptBuilder.template_faults(workflow, issue, [repo_key: repo_key] ++ &1))
    |> Enum.uniq()
  end

  defp sample_runs(repo_key) do
    settings = repo_settings(repo_key)

    ticket_runs =
      for kind <- StepList.kinds(), step_runner <- [true, false] do
        [run_kind: kind, step_runner: step_runner, agent_kind: harness(settings, kind)] ++ sample_pending(kind)
      end

    pull_request_agent = harness(settings, :implementation)
    pull_request_run = [prompt_mode: :pr, run_kind: :implementation, agent_kind: pull_request_agent]

    [pull_request_run ++ [pr_context: sample_pull_request()] | ticket_runs]
  end

  defp repo_settings(repo_key) do
    case Config.settings_for_repo(repo_key) do
      {:ok, settings} -> settings
      {:error, _reason} -> nil
    end
  end

  defp harness(nil, _kind), do: nil
  defp harness(settings, kind), do: Config.run(settings, kind).harness

  # An implementation's first run starts with nothing pending.
  defp sample_pending(:implementation), do: []

  defp sample_pending(_kind) do
    [
      attempt: 2,
      reviewer_comments: [
        %{
          id: "1",
          kind: "review_comment",
          author: "sam",
          body: "Batch the rows.",
          url: "https://github.com/your-org/your-repo/pull/1#discussion_r1",
          path: "lib/export.ex",
          line: 12,
          created_at: ~U[2026-01-05 09:00:00Z],
          updated_at: ~U[2026-01-05 09:00:00Z]
        }
      ],
      ci_failure: %{
        failed_checks: [%{name: "test", conclusion: "failure", run_id: "1"}],
        commit_sha: "4f1c2a9e7b3d5f60a1c8e2d4b6f8a0c3e5d7f9b1",
        log_excerpt: "1 test failed",
        known_tests: ["test/export_test.ts > export > batches the rows: ABC-130 was filed for this test."],
        earlier_failures: [%{check: "test", error: "1 test failed", head_sha: "a0c3e5d7f9b14f1c2a9e7b3d5f60a1c8e2d4b6f8"}]
      },
      pr_conflict: %{
        pr_url: "https://github.com/your-org/your-repo/pull/1",
        pr_title: "Sample: improve the export pipeline",
        pr_number: 1,
        head_ref: "abc-123-improve-export-pipeline",
        head_sha: "4f1c2a9e7b3d5f60a1c8e2d4b6f8a0c3e5d7f9b1",
        base_ref: "main",
        base_sha: "e5d7f9b14f1c2a9e7b3d5f60a1c8e2d4b6f8a0c3",
        mergeable: "CONFLICTING",
        merge_state_status: "DIRTY",
        conflict_key: "4f1c2a9e:e5d7f9b1",
        observed_at: ~U[2026-01-05 09:00:00Z]
      }
    ]
  end

  # The fields a pull request run's context holds (`SymphonyElixir.PrRun`).
  defp sample_pull_request do
    %{
      number: 1,
      url: "https://github.com/your-org/your-repo/pull/1",
      title: "Sample: improve the export pipeline",
      body: "Exports run faster.",
      state: "OPEN",
      head_ref: "abc-123-improve-export-pipeline",
      head_sha: "4f1c2a9e7b3d5f60a1c8e2d4b6f8a0c3e5d7f9b1",
      base_ref: "main",
      intent: "Review it"
    }
  end

  # The sample ticket with every field a ticket may lack, and no other: a template that names one real tickets
  # do not have fails here as it would in a run.
  @spec full_sample_issue() :: Issue.t()
  defp full_sample_issue do
    linked = %{identifier: "ABC-100", title: "Exports", state: "Done"}

    %{
      sample_issue()
      | team: %{key: "ABC", name: "Your team"},
        project: %{id: "project_sample", name: "Exports", slug_id: "exports", url: "https://linear.app/your-org/project/exports"},
        assignee_id: "user_sample",
        parent: %{identifier: "ABC-100", title: "Exports", done: 1, total: 2, children: ["completed", "started"]},
        sub_issues: [%{id: "issue_sample_0002", identifier: "ABC-101", state: "Done"}],
        linked_issues: [Map.put(linked, :relation, "related")],
        created_at: ~U[2026-01-05 09:00:00Z],
        updated_at: ~U[2026-01-05 09:00:00Z]
    }
  end

  @doc "Deterministic synthetic issue used for previews."
  @spec sample_issue() :: Issue.t()
  def sample_issue do
    %Issue{
      id: "issue_sample_0001",
      identifier: "ABC-123",
      title: "Sample: improve the export pipeline",
      description: "As a user I want faster exports.\n\nAcceptance criteria:\n- Export under 2s.",
      priority: 2,
      state: "In Progress",
      branch_name: "abc-123-improve-export-pipeline",
      url: "https://linear.app/your-org/issue/ABC-123",
      repo_key: "your-repo",
      labels: ["enhancement"]
    }
  end

  @doc "The sample ticket's record, as the store would hold it."
  @spec sample_ticket_state() :: map()
  def sample_ticket_state do
    %{repo_key: "your-repo", issue_id: "issue_sample_0001", issue_identifier: "ABC-123", phase: "Rework"}
  end

  @doc """
  The sample ticket's ledger: three runs (implementation, a failed QA pass, the rework under way),
  twelve open findings across three classes, two decisions (one answered, one open) and three notes.
  Its ids and times are fixed, so it renders the same bytes every time.
  """
  @spec sample_ticket_events() :: [Event.t()]
  def sample_ticket_events do
    head = "4f1c2a9e7b3d5f60a1c8e2d4b6f8a0c3e5d7f9b1"
    implementation = {:agent, "run_sample_1", "implementation"}
    qa = {:agent, "run_sample_2", "qa"}
    rework = {:agent, "run_sample_3", "rework"}
    director = {:person, "Sam"}

    [
      {0, "phase.entered", %{to: "In Progress", from: "Todo"}, :machine},
      {1, "run.started", %{run_id: "run_sample_1", run_kind: "implementation", run_number: 1, state: "In Progress"}, :machine, "run_sample_1"},
      {20, "step.completed", %{step_id: "profile", title: "Profile the export query", mode: "delegated", outcome: "passed"}, implementation},
      {25, "note", %{text: "The export spends most of its time writing rows one by one; batching them is the plan."}, implementation},
      {90, "run.ended", %{run_id: "run_sample_1", run_kind: "implementation", run_number: 1, exit: "success", head: head}, :machine, "run_sample_1"},
      {91, "attempt.pushed", %{head: head, attempt: 1, intent: "handoff"}, :machine},
      {120, "verdict.recorded", %{kind: "code_review", outcome: "approve", head: head}, :machine},
      {125, "run.started", %{run_id: "run_sample_2", run_kind: "qa", run_number: 1, state: "QA", head: head}, :machine, "run_sample_2"}
    ]
    |> Kernel.++(sample_findings(qa))
    |> Kernel.++([
      {170, "decision.requested",
       %{
         title: "Large exports",
         question: "Should an export over 10,000 rows run in the background?",
         options: [%{label: "In the background", effect: "The export runs on its own and notifies the user."}, %{label: "Wait", effect: "The user waits."}]
       }, qa},
      {180, "run.ended", %{run_id: "run_sample_2", run_kind: "qa", run_number: 1, exit: "failed", head: head}, :machine, "run_sample_2"},
      {181, "verdict.recorded", %{kind: "qa", outcome: "fail", head: head}, :machine},
      {182, "phase.entered", %{to: "Rework", from: "QA"}, :machine},
      {240, "decision.recorded", %{answer: "In the background, with a notification when it is done.", request: "evt_sample_170"}, director},
      {245, "decision.requested", %{title: "CSV header", question: "Should the export keep its CSV header row?"}, :machine},
      {250, "message.sent", %{text: "The export button stays where it is: users know it there."}, director},
      {255, "run.started", %{run_id: "run_sample_3", run_kind: "rework", run_number: 1, state: "Rework", head: head}, :machine, "run_sample_3"},
      {256, "message.read", %{message_id: "evt_sample_250", run_id: "run_sample_3"}, :machine, "run_sample_3"},
      {260, "step.started", %{step_id: "code", title: "Fix the clipped export dialog at the laptop viewport", mode: "delegated"}, rework},
      {280, "evidence", %{caption: "The export dialog at 1440×900 after the fix"}, rework, nil, ["art_sample_1"]},
      {285, "step.completed", %{step_id: "code", title: "Fix the clipped export dialog at the laptop viewport", mode: "delegated", outcome: "passed"}, rework},
      {290, "note", %{text: "The truncated labels come from a fixed column width; the next step makes it flexible."}, rework}
    ])
    |> Enum.with_index(1)
    |> Enum.map(&sample_event/1)
  end

  # Five clipped, four truncated and three missing-state findings from the QA run.
  defp sample_findings(qa) do
    [
      {"clipped", "laptop 1440×900", "Open the export dialog", "The Export button is cut off at the dialog's bottom edge; no scroll reaches it."},
      {"clipped", "laptop 1440×900", "Pick the columns", "The column list's last three rows are hidden behind the footer."},
      {"clipped", "desktop 2560×1440", "Open the export dialog", "The dialog's right edge is cut off when the sidebar is open."},
      {"clipped", "laptop 1440×900", "Choose the format", "The format menu opens past the window's bottom edge."},
      {"clipped", "laptop 1440×900", "Review the summary", "The summary's totals row is hidden under the toolbar."},
      {"truncated", "laptop 1440×900", "Pick the columns", "Long column names end in an ellipsis with no way to read them."},
      {"truncated", "desktop 2560×1440", "Pick the columns", "The column type labels are cut to three letters."},
      {"truncated", "laptop 1440×900", "Review the summary", "The file name is truncated in the middle."},
      {"truncated", "laptop 1440×900", "Choose the format", "The format descriptions are cut to one line."},
      {"state missing", "laptop 1440×900", "Start the export", "No progress shows while the export runs."},
      {"state missing", "laptop 1440×900", "Start the export", "A failed export shows no error."},
      {"state missing", "desktop 2560×1440", "Open the export dialog", "The dialog shows no empty state when there are no rows."}
    ]
    |> Enum.with_index()
    |> Enum.map(fn {{class, viewport, step, description}, n} ->
      {130 + 3 * n, "finding.recorded", %{class: class, severity: "major", viewport: viewport, step: step, description: description}, qa}
    end)
  end

  defp sample_event({{minute, type, payload, actor}, seq}), do: sample_event({{minute, type, payload, actor, nil}, seq})
  defp sample_event({{minute, type, payload, actor, run_id}, seq}), do: sample_event({{minute, type, payload, actor, run_id, []}, seq})

  defp sample_event({{minute, type, payload, actor, run_id, artifacts}, seq}) do
    actor = Event.normalize_actor(actor)

    %Event{
      id: "evt_sample_#{minute}",
      seq: seq,
      repo_key: "your-repo",
      issue_id: "issue_sample_0001",
      at: DateTime.add(~U[2026-01-05 09:00:00Z], minute * 60),
      type: type,
      actor: actor,
      run_id: run_id || Map.get(actor, :run_id),
      payload: payload,
      artifacts: artifacts
    }
  end

  defp render_workflow(workflow, agent_kind, repo_key, run_kind) do
    prompt =
      PromptBuilder.build_prompt(
        sample_issue(),
        [
          workflow: workflow,
          prompt_mode: :issue,
          agent_kind: agent_kind,
          repo_key: repo_key,
          run_kind: run_kind
        ] ++ sample_ledger_opts(agent_kind)
      )

    {:ok, prompt}
  rescue
    # PromptBuilder raises RuntimeError for template/partial failures; convert all
    # exceptions to {:error, message} so the preview can report them cleanly and
    # double as an author lint.
    error -> {:error, Exception.message(error)}
  end

  defp sample_ledger_opts(agent_kind) do
    if Config.prompt_brief_enabled?() do
      state = sample_ticket_state()
      [ticket_state: state, ticket_ledger: Brief.build(state, sample_ticket_events(), harness: agent_kind)]
    else
      []
    end
  end
end
