defmodule SymphonyElixir.GroomingEndToEndTest do
  # A new ticket from its dispatch to its first coding run: the orchestrator's own dispatch pass
  # starts the run's task, one step of the plan's trace loop runs in it before the agent (a draft, a
  # fresh reviewer's trace of it, again until no major gap is open), and the run that follows works
  # from the plan. The stand-ins are the `claude` command, a script that answers Grooming with a
  # canned plan and its reviewer with canned gaps, and keeps each prompt it was given, and the host the coding run is
  # sent to (`SymphonyElixir.HostDispatchDouble`), which keeps the run's spec.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.Conductor.Facts
  alias SymphonyElixir.Config.Cache
  alias SymphonyElixir.{HostDispatchDouble, Pauses, Questions, SubIssueWait}
  alias SymphonyElixir.RemoteRuns.HostRun
  alias SymphonyElixir.{TicketChecks, TicketPlan, TicketRecord, TicketState}

  @repo "default"
  @waiting "Waiting on sub-tickets"
  @description "The ticket list forgets my filter when I reload. Keep it.\n\n## Acceptance criteria\n\n- The description's own criterion.\n"

  setup do
    n = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "symphony-grooming-e2e-#{n}")
    prompts = Path.join(root, "prompts")
    File.mkdir_p!(prompts)
    claude = Path.join(root, "fake-claude")

    # The prompt comes in two parts: what every turn of its kind shares in the system prompt file,
    # and the turn's own on stdin. Grooming's opens with its own words, so the script tells it apart.
    File.write!(claude, """
    #!/bin/sh
    prompt="#{prompts}/$(date +%s)-$$.txt"
    : > "$prompt"
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "--append-system-prompt-file" ]; then cat "$2" >> "$prompt"; fi
      if [ "$1" = "--resume" ]; then resumed="$2"; fi
      shift
    done
    cat >> "$prompt"
    if grep -q "this turn is Grooming" "$prompt"; then pwd > "#{root}/grooming.cwd"; fi
    if [ -n "$resumed" ]; then echo "$resumed" >> "#{root}/resumed.session"; answer="resumed-$resumed"
    elif grep -q "You check whether a plan closes gaps" "$prompt"; then answer=earlier
    elif grep -q "You review a plan before anyone builds from it" "$prompt"; then answer=trace
    elif grep -q "this turn is Grooming" "$prompt"; then answer=grooming
    else answer=run; fi
    if [ -f "#{root}/first-$answer.jsonl" ]; then mv "#{root}/first-$answer.jsonl" "#{root}/said.jsonl"; cat "#{root}/said.jsonl"
    else cat "#{root}/$answer.jsonl"; fi
    exit 0
    """)

    File.chmod!(claude, 0o755)
    File.write!(Path.join(root, "run.jsonl"), stream("sess-run", "Done."))
    trace_answers!(root, "trace", [])

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_terminal_states: ["Done", "Canceled"],
      workspace_root: Path.join(root, "workspaces"),
      agent_kind: "claude",
      agent_command: claude,
      max_turns: 1,
      quality_gate: %{enabled: false},
      prompt: "Issue {{ issue.identifier }}\n{{ issue.description }}"
    )

    append_symphony_yml!("conductor:\n  enabled: true\n")
    SubIssueWait.reset_for_test(@waiting)
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())

    issue_id = "issue-e2e-#{n}"
    identifier = "E2E-#{n}"

    issue = %Issue{
      id: issue_id,
      identifier: identifier,
      title: "Keep the list's filter",
      description: @description,
      state: "Todo",
      repo_key: @repo,
      labels: [],
      team: %{key: "MT"},
      assignee_id: "user-1",
      url: "https://example.org/issues/#{identifier}"
    }

    :ok = RunStore.put_ticket_state(%{repo_key: @repo, issue_id: issue_id, issue_identifier: identifier, phase: "Todo", title: issue.title, description: @description})
    Application.put_env(:symphony_elixir, :memory_tracker_issues, [issue])

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_issues)
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
      File.rm_rf(root)
    end)

    HostDispatchDouble.install()
    %{root: root, prompts: prompts, issue: issue, issue_id: issue_id}
  end

  defp append_symphony_yml!(yaml) do
    path = Workflow.symphony_file_path()
    File.write!(path, File.read!(path) <> yaml)
    Cache.clear()
  end

  # What the `claude` command prints for a turn whose answer the model's output limit cut.
  defp cut_stream(session) do
    [init, said, result] = session |> stream("The answer ran over.") |> String.split("\n", trim: true)
    said = said |> Jason.decode!() |> Map.put("error", "max_output_tokens") |> Jason.encode!()
    Enum.map_join([init, said, String.replace(result, ~s("is_error":false), ~s("is_error":true))], &(&1 <> "\n"))
  end

  # What the `claude` command prints for one turn that ends with `text`.
  defp stream(session, text) do
    init = %{
      type: "system",
      subtype: "init",
      session_id: session,
      cwd: "/tmp",
      tools: [],
      mcp_servers: [%{name: "symphony", status: "connected"}],
      model: "claude-opus-5-5",
      permissionMode: "default",
      apiKeySource: "env"
    }

    usage = %{input_tokens: 1, output_tokens: 1, cache_creation_input_tokens: 0, cache_read_input_tokens: 0}
    said = %{type: "assistant", message: %{content: [%{type: "text", text: text}]}, session_id: session}
    timing = %{duration_ms: 5, duration_api_ms: 4, num_turns: 1, total_cost_usd: 0.0, usage: usage}
    result = Map.merge(timing, %{type: "result", subtype: "success", is_error: false, result: text, session_id: session})
    Enum.map_join([init, said, result], &(Jason.encode!(&1) <> "\n"))
  end

  defp grooming_answers!(root, plan) do
    answer = Jason.encode!(%{"plan" => plan, "update" => "I read this as one small change.\n\nNext: one coding run."})
    File.write!(Path.join(root, "grooming.jsonl"), stream("sess-grooming", answer))
  end

  # What the reviewer answers a draft with; "first-trace" answers the first one alone.
  defp trace_answers!(root, name, gaps) do
    segment = %{"id" => "p1", "name" => "The view state", "where" => "macos/Sources", "exists" => "no", "evidence" => "No file holds it.", "owner" => "c1", "tested_by" => "the reload test"}
    File.write!(Path.join(root, name <> ".jsonl"), stream("sess-trace", Jason.encode!(%{"segments" => [segment], "gaps" => gaps})))
  end

  # The plan's QA check, driving the macOS app on macOS.
  defp qa_on_mac_app(checks), do: Enum.map(checks, &if(&1["type"] == "qa_step", do: Map.merge(&1, %{"part" => "mac-app", "platform" => "macos"}), else: &1))

  defp plan(attrs \\ %{}) do
    Map.merge(
      %{
        "shape" => "single",
        "layers" => ["screen"],
        "summary" => "The ticket list remembers its filter.",
        "text" => "Approach: store the filter with the view state.",
        "checks" => [
          %{"kind" => "outcome", "statement" => "The filter is applied after a reload.", "type" => "test"},
          %{
            "kind" => "evidence",
            "statement" => "The list is still filtered.",
            "type" => "qa_step",
            "state" => "2 states",
            "action" => "Reload",
            "expect" => "Filtered",
            "setting" => %{
              "source" => "fixture",
              "fixture" => "macos/Tests/Fixtures/director-app",
              "place" => %{"name" => "tickets"},
              "window" => %{"width" => 2560, "height" => 1440},
              "appearance" => "dark"
            },
            "walked_on" => [%{"path" => "macos/Tests/Fixtures/director-app", "holds" => "present"}]
          }
        ],
        "size" => %{"tokens" => 3_000_000, "runs" => 3}
      },
      attrs
    )
  end

  # The repository's clone, its base holding Symphony's own architecture map, set as the ticket's
  # repository: Grooming, the plan's check and its trace read the map from its base branch.
  defp mapped_repository!(ctx), do: repository!(ctx, %{".symphony/manifest.yml" => File.read!(".symphony/manifest.yml")})

  # The clone of the ticket's repository, its base holding `files`.
  defp repository!(ctx, files) do
    clone = Path.join(ctx.root, "clone")
    File.mkdir_p!(clone)
    git!(clone, ~w(init -q -b main))
    git!(clone, ~w(-c user.name=t -c user.email=t@e commit -q --allow-empty -m init))
    merged!(clone, files)

    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_terminal_states: ["Done", "Canceled"],
      workspace_root: Path.join(ctx.root, "workspaces"),
      workspace_strategy: "worktree",
      workspace_repo: clone,
      workspace_fetch_before_dispatch: false,
      agent_kind: "claude",
      agent_command: Path.join(ctx.root, "fake-claude"),
      max_turns: 1,
      quality_gate: %{enabled: false},
      prompt: "Issue {{ issue.identifier }}\n{{ issue.description }}"
    )

    append_symphony_yml!("conductor:\n  enabled: true\n")
  end

  # The base with `files` merged into it: its new head.
  defp merged!(clone, files) do
    for {path, text} <- files do
      File.mkdir_p!(clone |> Path.join(path) |> Path.dirname())
      File.write!(Path.join(clone, path), text)
    end

    git!(clone, ~w(add .))
    git!(clone, ~w(-c user.name=t -c user.email=t@e commit -q -m merged))
    git!(clone, ~w(update-ref refs/remotes/origin/main HEAD))
    clone |> git!(~w(rev-parse HEAD)) |> String.trim()
  end

  defp git!(clone, args) do
    {out, 0} = System.cmd("git", ["-C", clone | args])
    out
  end

  # The sub-ticket `identifier` as a dispatch reads it, past the few seconds a new ticket is held for its relations.
  defp filed(identifier) do
    {:ok, issue} = TicketRecord.fetch(identifier)
    %{issue | created_at: DateTime.add(issue.created_at, -60)}
  end

  # The facts (JSON) a prompt closes with.
  defp facts(prompt), do: prompt |> String.split(~r/The facts \(JSON[^\n]*\):/) |> List.last() |> String.trim() |> Jason.decode!()

  # The plan as the ledger takes it.
  defp plan_fields, do: %{reason: "Grooming", by: "grooming", shape: "single", layers: [], summary: "One.", text: "Do it.", checks: [], size: %{tokens: 1, runs: 1}}

  defp orchestrator_state do
    %Orchestrator.State{
      repo_key: @repo,
      max_concurrent_agents: 2,
      running: %{},
      claimed: MapSet.new(),
      codex_totals: %{input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
      retry_attempts: %{}
    }
  end

  # The dispatch pass, then the end of the task it started for the ticket: how that task exited.
  defp dispatch_and_wait(issue) do
    [issue] |> Orchestrator.dispatch_chosen_issues_for_test(orchestrator_state()) |> wait(issue)
  end

  # The ids of the ticket's runs in the run history, the Conductor's turns left out.
  defp started_runs(issue_id), do: for(%{run_kind: kind, run_id: run_id} <- RunStore.list_issue_runs(@repo, issue_id), to_string(kind) != "conductor", do: run_id)

  # One dispatch for each step of the plan's loop: each ends before a run starts, and leaves no run.
  defp step_through(issue, steps) do
    for _step <- 1..steps do
      assert {_run_id, {:shutdown, :groom_again}} = dispatch_and_wait(issue)
      assert run_kinds(issue.id) |> Enum.uniq() == ["conductor"]
      assert started_runs(issue.id) == []
    end
  end

  # The coding run the task sent to a host, as the host was given it, ended as decided; then how the
  # task exited.
  defp dispatched_and_decided(state, issue) do
    assert_receive {:host_dispatched, run_id, %{issue_id: issue_id}, :implementation, spec}, 30_000
    assert issue_id == issue.id
    :ok = HostRun.notify_end(run_id, :decided)
    {spec, wait(state, issue)}
  end

  defp wait(state, issue) do
    # The dispatch's own monitor, made in this process: one made here could come after the run's end.
    assert %{pid: pid, ref: ref, run_id: run_id} = state.running[issue.id]
    assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 30_000
    {run_id, reason}
  end

  defp events(issue_id), do: Facts.events(issue_id)
  defp events(issue_id, type), do: issue_id |> events() |> Enum.filter(&(&1.type == type))
  defp run_kinds(issue_id), do: for(%{type: "run.started", payload: payload} <- events(issue_id), do: payload.run_kind)

  defp prompts(dir), do: dir |> Path.join("*.txt") |> Path.wildcard() |> Enum.map(&File.read!/1)
  defp prompts(dir, opening), do: dir |> prompts() |> Enum.filter(&(&1 =~ opening))

  test "a new ticket's plan is drafted and traced until no major gap is open, and the run that follows works from it", ctx do
    %{issue: issue, issue_id: issue_id} = ctx
    mapped_repository!(ctx)
    # The plan names the parts of the map it touches, the QA check the client it drives, and what
    # only the release proves.
    limit = %{"statement" => "The filter kept on a person's installed app", "because" => "server ships with mac-app, delivered by release"}
    mapped = fn plan -> plan |> Map.merge(%{"parts" => ["server"], "limits" => [limit]}) |> Map.update!("checks", &qa_on_mac_app/1) end
    missing = "No part of the plan says where the filter is stored."
    gap = %{"id" => "x1", "segment" => "p1", "missing" => missing, "would_cause" => "The filter is lost.", "suggested_fix" => "Name the store.", "severity" => "major", "needs_director" => false}
    first = "Approach: keep the filter somewhere."

    draft = fn text -> stream("sess-grooming", Jason.encode!(%{"plan" => mapped.(plan(%{"text" => text})), "update" => "A first draft."})) end
    # Its first plan is too long: the session that wrote it is resumed and shortens it.
    File.write!(Path.join(ctx.root, "first-grooming.jsonl"), draft.(String.duplicate("a", 20_206)))
    File.write!(Path.join(ctx.root, "resumed-sess-grooming.jsonl"), draft.(first))

    trace_answers!(ctx.root, "first-trace", [gap])
    closed = %{"earlier" => [%{"id" => "g1", "state" => "closed", "proof" => "The plan names the view state."}]}
    # The reviewer is asked of the gap in the session that traced the second draft.
    File.write!(Path.join(ctx.root, "resumed-sess-trace.jsonl"), stream("sess-trace", Jason.encode!(closed)))
    # The second draft is given as a change of the first: the rest of the plan stands, its checks under their ids.
    change = %{"text_edits" => [%{"find" => "keep the filter somewhere", "replace" => "store the filter with the view state"}]}
    redraft = %{"plan_change" => change, "update" => "I read this as one small change.\n\nNext: one coding run.", "answers" => [%{"gap" => "g1", "answer" => "The view state."}]}
    File.write!(Path.join(ctx.root, "grooming.jsonl"), stream("sess-grooming", Jason.encode!(redraft)))
    # Before Grooming, a run of this ticket would read its description.
    assert PromptBuilder.build_prompt(issue) =~ "<linear_issue_body>\nThe ticket list forgets my filter"

    # The draft, and its trace: a major gap. Nothing is planned, and the person is told nothing yet.
    step_through(issue, 2)
    assert [%{payload: %{text: ^first}}] = events(issue_id, "plan.drafted")
    assert File.read!(Path.join(ctx.root, "resumed.session")) == "sess-grooming\n"
    assert [shorten] = prompts(ctx.prompts) |> Enum.filter(&(&1 =~ "(206 too many)"))
    refute shorten =~ "this turn is Grooming"
    assert [%{payload: %{gaps: [%{id: "g1", severity: "major", missing: ^missing}], earlier: []}}] = events(issue_id, "plan.traced")
    refute TicketPlan.groomed?(issue_id)
    assert TicketChecks.list(issue_id) == []
    assert events(issue_id, "conductor.update") == []

    # The draft again, and a trace that finds the gap closed.
    step_through(issue, 2)
    assert [_first, %{payload: %{text: "Approach: store the filter with the view state."}}] = events(issue_id, "plan.drafted")
    assert [_first, %{payload: %{gaps: [], earlier: [%{id: "g1", state: "closed"}]}}] = events(issue_id, "plan.traced")
    refute TicketPlan.groomed?(issue_id)

    # The next dispatch publishes it, asking no model, and starts the run.
    state = Orchestrator.dispatch_chosen_issues_for_test([issue], orchestrator_state())
    {spec, {run_id, reason}} = dispatched_and_decided(state, issue)
    assert reason == :normal

    # The ask, the plan and the Conductor's update are on the ledger, in that order.
    assert [%{payload: %{text: asked, source: "linear"}} = ask] = events(issue_id, "ask.recorded")
    assert asked =~ "The ticket list forgets my filter when I reload."
    assert [%{payload: %{version: 1, by: "grooming", shape: "single", summary: "The ticket list remembers its filter."}} = written] = events(issue_id, "plan.written")
    assert [%{payload: %{junction: "grooming", text: "I read this as one small change." <> _rest}} = update] = events(issue_id, "conductor.update")
    assert ask.seq < written.seq and written.seq < update.seq
    assert TicketPlan.groomed?(issue_id)
    assert [%{id: "c1", kind: "outcome", state: :open}, %{id: "c2", kind: "evidence", type: "qa_step", state: :open}] = TicketChecks.list(issue_id)

    # The implementation run started in the same dispatch, after the Conductor's turns, and is the
    # ticket's one run.
    assert run_kinds(issue_id) == List.duplicate("conductor", 4) ++ ["implementation"]
    assert started_runs(issue_id) == [run_id]
    assert [%{run_id: ^run_id, seq: started}] = Enum.filter(events(issue_id, "run.started"), &(&1.payload.run_kind == "implementation"))
    assert started > update.seq

    # Its prompt carries the ask, the plan and the checks, and not the description (the ask is
    # the description's words, so what is gone is the description's own block).
    prompt = PromptBuilder.build_prompt(issue)
    assert prompt =~ "## Ask\n"
    assert prompt =~ "The ticket list forgets my filter when I reload."
    assert prompt =~ "## Plan\n"
    assert prompt =~ "Approach: store the filter with the view state."
    assert prompt =~ "## Checks\n"
    assert prompt =~ "The filter is applied after a reload."
    refute prompt =~ "<linear_issue_body>"

    # And that is the prompt the run went to its host with, beside the plan; the command on this Mac
    # saw the plan's alone.
    assert spec[:prompt] =~ "## Ask"
    assert spec[:prompt] =~ "## Plan"
    assert spec[:prompt] =~ "## Checks"
    assert spec[:prompt] =~ "Approach: store the filter with the view state."
    refute spec[:prompt] =~ "<linear_issue_body>"
    assert %{summary: "The ticket list remembers its filter.", text: "Approach: store the filter with the view state."} = spec[:plan]

    # The plan holds its parts and its stated limit, shown with it to the run; nothing waits on it.
    assert %{parts: ["server"], limits: [%{statement: "The filter kept on a person's installed app"}]} = TicketPlan.current(issue_id)
    assert [_outcome, %{part: "mac-app", platform: "macos"}] = TicketPlan.current(issue_id).checks
    assert spec[:prompt] =~ "## Limits\n\n- The filter kept on a person's installed app, because server ships with mac-app"
    assert [_draft, _redraft] = groomings = prompts(ctx.prompts, "this turn is Grooming")
    assert [_first, _second] = reviews = prompts(ctx.prompts, "You review a plan before anyone builds from it")
    assert [earlier] = prompts(ctx.prompts, "You check whether a plan closes gaps")
    assert length(prompts(ctx.prompts)) == 6

    # Only the second draft is given the gap, and the reviewer of the plan is never told of it.
    assert [_redraft] = Enum.filter(groomings, &(&1 =~ missing))
    refute Enum.any?(reviews, &(&1 =~ missing))
    assert earlier =~ missing
    assert File.read!(Path.join(ctx.root, "resumed.session")) == "sess-grooming\nsess-trace\n"

    # Grooming reads the map, and its redraft the slice its first draft's parts cut. Each trace walks
    # that slice; the second is handed the first's segments, the flagged one marked, and what changed.
    assert Enum.all?(groomings, &(&1 =~ ~s("map": {)))
    assert [_draft_with_slice] = Enum.filter(groomings, &(&1 =~ ~s("slice": {)))
    assert Enum.all?(reviews, &(&1 =~ ~s("id": "mac-app>server")))
    [first_review, second_review] = Enum.sort_by(reviews, &(&1 =~ ~s("earlier_round")))
    refute first_review =~ ~s("earlier_round")
    assert second_review =~ ~s("flagged": true)
    assert second_review =~ ~s("fields": [\n        "text"\n      ])
  end

  # The Conductor on a provider of its own, which takes no run; the runs' provider is free.
  defp conductor_held!(ctx) do
    write_workflow_file!(Workflow.workflow_file_path(),
      tracker_terminal_states: ["Done", "Canceled"],
      workspace_root: Path.join(ctx.root, "workspaces"),
      agent_kind: "claude",
      agent_command: Path.join(ctx.root, "fake-claude"),
      max_turns: 1,
      quality_gate: %{enabled: false},
      agent_run_profiles: %{"conductor" => %{"provider" => "opencode-go", "model" => "deepseek-v4.1-flash"}}
    )

    append_symphony_yml!("conductor:\n  enabled: true\n")
    %{orchestrator_state() | paused_providers: MapSet.new(["opencode-go"])}
  end

  test "a traced draft is published, and its run starts, while the Conductor's provider is held", ctx do
    %{issue: issue, issue_id: issue_id} = ctx
    grooming_answers!(ctx.root, plan())
    step_through(issue, 1)
    held = conductor_held!(ctx)
    # The draft still needs its reviewer's turn.
    assert Orchestrator.dispatch_chosen_issues_for_test([issue], held).running == %{}

    {:ok, _traced} = SymphonyElixir.TicketEvents.record(@repo, issue_id, "plan.traced", %{draft_id: hd(events(issue_id, "plan.drafted")).id, segments: [], gaps: [], earlier: []})
    state = Orchestrator.dispatch_chosen_issues_for_test([issue], held)
    assert %{pid: _pid} = state.running[issue_id]
    assert {_spec, {run_id, :normal}} = dispatched_and_decided(state, issue)
    assert TicketPlan.groomed?(issue_id)
    assert started_runs(issue_id) == [run_id]
  end

  test "a ticket whose plan the Conductor's provider can't write now waits at its gate, with no try counted, though the run's provider is free", ctx do
    %{issue: issue, issue_id: issue_id} = ctx
    held = conductor_held!(ctx)
    state = Orchestrator.dispatch_chosen_issues_for_test([issue], held)
    assert state.running == %{} and state.retry_attempts == %{}
    assert %{rule: :usage_limit, reason: reason} = state.dispatch_skipped[issue_id]
    assert reason =~ "OpenCode Go"
    assert events(issue_id, "note") == [] and prompts(ctx.prompts) == []

    # A ticket that is planned is not held by it.
    {:ok, _plan} = TicketPlan.write(@repo, issue_id, %{plan_fields() | checks: [%{kind: "outcome", statement: "It works.", proof: "test"}]})
    state = Orchestrator.dispatch_chosen_issues_for_test([issue], held)
    assert %{pid: _pid} = state.running[issue_id]
    assert {_spec, {_run_id, :normal}} = dispatched_and_decided(state, issue)
  end

  test "a step that keeps failing asks the Director in its dispatch, which holds the ticket until the answer", ctx do
    %{issue: issue, issue_id: issue_id} = ctx
    File.write!(Path.join(ctx.root, "grooming.jsonl"), stream("sess-grooming", "I have no plan."))
    step_through(issue, 2)

    assert {_run_id, :normal} = dispatch_and_wait(issue)
    assert [question] = Questions.open({:ticket, @repo, issue_id})
    assert started_runs(issue_id) == []
    assert Pauses.paused?({:ticket, @repo, issue_id})
    assert Orchestrator.dispatch_chosen_issues_for_test([issue], orchestrator_state()).running == %{}

    {:ok, _answered} = Questions.answer({:ticket, @repo, issue_id}, question.id, "1")
    grooming_answers!(ctx.root, plan())
    step_through(issue, 2)
    state = Orchestrator.dispatch_chosen_issues_for_test([issue], orchestrator_state())
    assert {_spec, {run_id, :normal}} = dispatched_and_decided(state, issue)
    assert started_runs(issue_id) == [run_id]
  end

  test "a plan that splits the ticket creates its sub-tickets and parks it, and no run starts on it", ctx do
    %{issue: issue, issue_id: issue_id} = ctx
    subs = [%{"title" => "The API", "ask" => "Add the filter."}, %{"title" => "The list", "ask" => "Read it.", "after" => ["s1"]}]
    grooming_answers!(ctx.root, plan(%{"shape" => "split", "sub_tickets" => subs}))

    # The draft and its trace create nothing.
    step_through(issue, 2)
    assert SymphonyElixir.TicketState.sub_tickets(RunStore.list_all_ticket_states(), issue.identifier) == []
    refute_received {:memory_tracker_issue_created, _linear_id, _attrs}

    # The one that publishes the plan splits the ticket.
    step_through(issue, 1)

    # Both sub-tickets exist under the ticket in Symphony's record, in Todo, with Symphony's
    # identifiers; the second waits on the first by the dependency stored when it was created.
    assert %{shape: "split", sub_tickets: [%{identifier: first_identifier}, planned]} = TicketPlan.current(issue_id)
    second_identifier = planned.identifier
    parent_identifier = RunStore.get_ticket_state(issue_id).issue_identifier
    records = RunStore.list_all_ticket_states()
    assert [%{id: first_id}, %{id: second_id}] = SymphonyElixir.TicketState.sub_tickets(records, parent_identifier)
    first = first_id |> RunStore.get_ticket_state() |> TicketState.normalize()
    second = second_id |> RunStore.get_ticket_state() |> TicketState.normalize()
    assert %{phase: "Todo", title: "The API", issue_identifier: ^first_identifier, parent: parent} = first
    assert %{phase: "Todo", title: "The list", issue_identifier: ^second_identifier, parent: ^parent} = second
    assert parent.identifier == parent_identifier
    assert [%{issue_id: ^first_id, kind: :done}] = second.depends_on

    # Their Linear issues are created from the record afterwards, under the parent's, in Todo.
    first_title = "#{first_identifier} The API"
    second_title = "#{second_identifier} The list"

    for title <- [first_title, second_title] do
      assert_receive {:memory_tracker_issue_created, _linear_id, %{title: ^title} = attrs}, 2_000
      assert %{parent_id: ^issue_id, state: "Todo"} = attrs
    end

    # Each sub-ticket's ask is on its own ledger, from the parent.
    assert [%{payload: %{text: "Add the filter.", source: "parent", from: ^parent_identifier}}] = events(first_id, "ask.recorded")
    assert [%{payload: %{text: "Read it.", source: "parent"}}] = events(second_id, "ask.recorded")

    # The parent waits on them, in the tracker and on Symphony's record, with its plan naming them.
    assert_received {:memory_tracker_state_update, ^issue_id, @waiting}
    assert %{phase: @waiting} = RunStore.get_ticket_state(issue_id)
    assert %{shape: "split", sub_tickets: [planned_first, planned_second]} = TicketPlan.current(issue_id)
    assert %{key: "s1", identifier: ^first_identifier} = planned_first
    assert %{key: "s2", identifier: ^second_identifier, after: ["s1"]} = planned_second
    assert [%{payload: %{junction: "grooming"}}] = events(issue_id, "conductor.update")

    # No implementation run started on it: the only runs are the Conductor's, and the command was
    # given the plan's two prompts alone.
    assert run_kinds(issue_id) == ["conductor", "conductor"]
    assert [_draft, _trace] = prompts(ctx.prompts)

    # A dispatch that finds it again holds it: a groomed ticket in the waiting state gets no run.
    waiting = %{
      issue
      | state: @waiting,
        sub_issues: Enum.map(SymphonyElixir.TicketState.sub_tickets(RunStore.list_all_ticket_states(), RunStore.get_ticket_state(issue_id).issue_identifier), &Map.put(&1, :state, "Todo"))
    }

    assert SubIssueWait.held?(waiting, ["Done", "Canceled"], Config.settings!())
    state = Orchestrator.dispatch_chosen_issues_for_test([waiting], orchestrator_state())
    assert state.running == %{}
    assert run_kinds(issue_id) == ["conductor", "conductor"]
  end

  test "a split writes each sub-ticket's plan, and each is traced when it starts, taking as read what its parent's trace read and no merge changed", ctx do
    %{issue: issue, issue_id: issue_id} = ctx
    repository!(ctx, %{"lib/api.ex" => "api", "lib/store.ex" => "store", "ui/list.swift" => "list"})
    clone = Path.join(ctx.root, "clone")
    [check | _rest] = plan()["checks"]

    planned = fn text, statement ->
      plan(%{"text" => text, "checks" => [%{check | "statement" => statement}], "services" => ["redis"]})
    end

    subs = [
      %{"title" => "The API", "ask" => "Add the filter.", "plan" => planned.("Add the parameter.", "The API filters.")},
      %{"title" => "The list", "ask" => "Read it.", "after" => ["s1"], "plan" => planned.("Read the filter somewhere.", "The list reads the filter.")}
    ]

    grooming_answers!(ctx.root, plan(%{"shape" => "split", "sub_tickets" => subs}))

    # What the parent's trace reads: a part of the first sub-ticket's, and two of the second's.
    segment = fn id, owner, files ->
      %{"id" => id, "name" => "Part #{id}", "where" => "here", "exists" => "partly", "evidence" => "Read #{id}.", "owner" => owner, "tested_by" => nil, "files" => files}
    end

    traced = fn name, segments, gaps -> File.write!(Path.join(ctx.root, name <> ".jsonl"), stream("sess-trace", Jason.encode!(%{"segments" => segments, "gaps" => gaps}))) end
    traced.("trace", [segment.("p1", "s1", ["lib/api.ex"]), segment.("p2", "s2", ["lib/api.ex"]), segment.("p3", "s2", ["ui"])], [])
    step_through(issue, 3)

    # The parent's reviewer judges the asks: the sub-tickets' plans are theirs, and are in no plan of the parent's.
    [reviewed] = prompts(ctx.prompts, "You review a plan before anyone builds from it")
    refute reviewed =~ "Read the filter somewhere."
    base = String.trim(git!(clone, ~w(rev-parse HEAD)))
    assert [%{payload: %{commit: ^base}}] = events(issue_id, "plan.traced")
    assert [%{identifier: first_identifier} = planned_first, planned_second] = TicketPlan.current(issue_id).sub_tickets
    second_identifier = planned_second.identifier
    refute Map.has_key?(planned_first, :plan)

    # Each is born with the draft the split turn wrote, by that turn's run, and nothing has traced it yet.
    first = filed(first_identifier)
    second = filed(second_identifier)
    [%{run_id: split_run}] = events(issue_id, "plan.drafted")
    assert [%{run_id: ^split_run, payload: %{text: "Add the parameter.", services: ["redis"], checks: [%{id: "c1"}]}}] = events(first.id, "plan.drafted")
    assert [%{run_id: ^split_run}] = events(second.id, "plan.drafted")
    assert events(second.id, "run.started") == []

    # What the split turn used, by kind, on the parent's record.
    assert [ended] = Enum.filter(events(issue_id, "run.ended"), &(&1.payload.run_id == split_run))
    assert %{tokens: 2, duration_ms: _ms, signal_details: %{usage: usage}} = ended.payload
    assert %{new_input_tokens: 1, cached_input_tokens: 0, output_tokens: 1} == usage

    # The first starts on the code its parent's trace read: its first turn is its trace, which takes that part as read.
    File.rm_rf!(ctx.prompts)
    File.mkdir_p!(ctx.prompts)
    traced.("trace", [%{"id" => "p1", "stands" => true, "owner" => "c1"}], [])
    step_through(first, 1)
    assert [prompt] = prompts(ctx.prompts)
    assert [%{"id" => "p1", "evidence" => "Read p1.", "read_again" => false} = inherited] = facts(prompt)["parent_segments"]
    refute Map.has_key?(inherited, "owner")
    assert [%{payload: %{segments: [%{id: "p1", evidence: "Read p1.", exists: "partly", owner: "c1"}]}}] = events(first.id, "plan.traced")

    # The second waits for it: no turn runs on it.
    state = Orchestrator.dispatch_chosen_issues_for_test([second], orchestrator_state())
    assert state.running == %{}
    assert state.dispatch_skipped[second.id].gate == :depends_on
    assert events(second.id, "run.started") == []

    # The first merges a change to a file that one of the second's segments rests on.
    head = merged!(clone, %{"lib/api.ex" => "api with a filter"})
    :ok = RunStore.put_ticket_state(Map.put(RunStore.get_ticket_state(first.id), :phase, "Done"))
    second = filed(second_identifier)

    # Its first turn is its trace too, and only that segment is to be read again. It finds a gap.
    File.rm_rf!(ctx.prompts)
    File.mkdir_p!(ctx.prompts)
    missing = "The plan does not say where the filter is read."
    gap = %{"id" => "x", "segment" => "p2", "missing" => missing, "would_cause" => "It guesses.", "suggested_fix" => "Name it.", "severity" => "major", "needs_director" => false}
    traced.("trace", [segment.("p2", "c1", ["lib/api.ex"]), %{"id" => "p3", "stands" => true, "owner" => "c1"}], [gap])
    step_through(second, 1)
    assert [prompt] = prompts(ctx.prompts)
    assert [%{"id" => "p2", "read_again" => true}, %{"id" => "p3", "read_again" => false}] = facts(prompt)["parent_segments"]
    assert [%{payload: %{commit: ^head, gaps: [%{severity: "major"}], segments: [_read, %{evidence: "Read p3."}]}}] = events(second.id, "plan.traced")

    # Its own Conductor changes the draft it was given, and the plan is written once a trace finds nothing.
    change = %{"text_edits" => [%{"find" => "somewhere", "replace" => "from the API"}]}
    answers = [%{"gap" => "g1", "answer" => "From the API."}]
    File.write!(Path.join(ctx.root, "grooming.jsonl"), stream("sess-grooming", Jason.encode!(%{"plan_change" => change, "update" => "One change.\n\nNext: one run.", "answers" => answers})))
    traced.("trace", [segment.("p2", "c1", ["lib/api.ex"]), segment.("p3", "c1", ["ui"])], [])
    closed = %{"earlier" => [%{"id" => "g1", "state" => "closed", "proof" => "It names the API."}]}
    File.write!(Path.join(ctx.root, "resumed-sess-trace.jsonl"), stream("sess-trace", Jason.encode!(closed)))
    step_through(second, 2)

    state = Orchestrator.dispatch_chosen_issues_for_test([second], orchestrator_state())
    assert {_spec, {_run_id, :normal}} = dispatched_and_decided(state, second)
    assert %{version: 1, text: "Read the filter from the API.", checks: [%{id: "c1", statement: "The list reads the filter."}]} = TicketPlan.current(second.id)
  end

  test "a split whose answer the model's length limit cut is written again without its sub-tickets' plans, and a sub-ticket is groomed at its slot", ctx do
    %{issue: issue, issue_id: issue_id} = ctx
    File.write!(Path.join(ctx.root, "first-grooming.jsonl"), cut_stream("sess-cut"))
    grooming_answers!(ctx.root, plan(%{"shape" => "split", "sub_tickets" => [%{"title" => "The API", "ask" => "Add the filter."}]}))
    step_through(issue, 1)
    assert events(issue_id, "plan.drafted") == []
    assert [%{payload: %{tokens: 2, signal_details: %{cut_by: "answer_length"}}}] = events(issue_id, "run.ended")

    File.rm_rf!(ctx.prompts)
    File.mkdir_p!(ctx.prompts)
    step_through(issue, 3)
    [again] = prompts(ctx.prompts, "this turn is Grooming")
    assert %{"leave_sub_ticket_plans_out" => true, "earlier_tries" => [%{"reason" => reason}]} = facts(again)
    assert reason =~ "its answer ran past the model's length limit. The next try leaves the plan of each sub-ticket"

    # The sub-ticket has no draft yet: its own Grooming writes it at its slot.
    assert [%{identifier: identifier}] = TicketPlan.current(issue_id).sub_tickets
    sub_ticket = filed(identifier)
    assert events(sub_ticket.id, "plan.drafted") == []
    grooming_answers!(ctx.root, plan())
    step_through(sub_ticket, 1)
    assert [_own_draft] = events(sub_ticket.id, "plan.drafted")
  end

  # TP-1566: Start reads the ticket by identifier, with no repo key, and runs it in its record's
  # repository. A ticket with no plan is still groomed first, in that repository's workspace.
  test "Start from the Director on a ticket with no plan grooms it first, in its record's repository", ctx do
    %{issue: issue, issue_id: issue_id} = ctx
    grooming_answers!(ctx.root, plan())
    read_by_identifier = %{issue | repo_key: nil}

    {:reply, {:ok, %{started: true, repo_key: @repo}}, state} =
      Orchestrator.handle_call({:start_issue, read_by_identifier, "start it"}, {self(), make_ref()}, orchestrator_state())

    assert {_run_id, {:shutdown, :groom_again}} = wait(state, issue)
    step_through(issue, 1)
    state = Orchestrator.dispatch_chosen_issues_for_test([issue], orchestrator_state())
    assert {spec, {_run_id, :normal}} = dispatched_and_decided(state, issue)
    assert run_kinds(issue_id) == ["conductor", "conductor", "implementation"]
    assert [%{repo_key: @repo, payload: %{by: "grooming"}}] = events(issue_id, "plan.written")
    assert spec[:prompt] =~ "## Plan"

    # Grooming read the code in the ticket's workspace under its repository.
    workspace = Path.join([ctx.root, "workspaces", @repo, issue.identifier])
    assert ctx.root |> Path.join("grooming.cwd") |> File.read!() |> String.trim() |> String.ends_with?(Path.join(@repo, issue.identifier))
    assert File.dir?(workspace)
  end
end
