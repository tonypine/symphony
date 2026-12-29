defmodule SymphonyElixir.QaVerificationSupport do
  @moduledoc """
  What the QA verification tests share: the stand-ins a pass is given (QA agents, policies, a
  fixer, trackers), the ticket `issue-qa-verification` and its settings, and `run/3`, which runs
  that ticket's QA pass through `SymphonyElixir.QaVerification.run_on_host/2` with them and applies
  the end its QA agent stand-in gives as a host's runner reports it (`QaPass.apply_end/4`).
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.{Handoff, HostDispatchDouble, Pauses, QaVerification, UsageLimit}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.QaAgent.Verdict
  alias SymphonyElixir.RemoteRuns.{QaPass, SteppedQa}

  @repo_key "repo-qa-verification"
  @issue_id "issue-qa-verification"
  @symphony_repo_key "repo-symphony"
  @base_head "abcdefabcdefabcdefabcdefabcdefabcdefabcd"
  @profile %{kind: :qa, harness: "claude", model: "claude-test", effort: nil}

  @execution %{"harnesses" => %{"claude" => %{"command" => "claude", "small_model" => %{"anthropic" => "small-test"}}}}
  @runs %{"default" => %{"harness" => "claude", "provider" => "anthropic", "model" => "claude-test"}}

  defmodule FakeQaAgent do
    def run(job, settings, _opts) do
      send(self(), {:qa_agent_run, job, settings})
      Process.get(:qa_agent_result, pass_result())
    end

    defp pass_result do
      {:ok, %{result: %{verdict: :pass, summary: "Every journey worked.", steps: [], findings: []}, tokens: %{input: 10, output: 5}}}
    end
  end

  # The fix-ticket filer, standing in for the Linear-backed one so no test reaches the network.
  defmodule FakeFixer do
    def create(attrs, _opts) do
      send(self(), {:fixer_create, attrs})
      Process.get(:fix_ticket_create, {:ok, %{identifier: Process.get(:fix_ticket, "TP-900"), url: "https://linear.app/acme/issue/TP-900"}})
    end

    def attach(identifier, body, _opts) do
      send(self(), {:fixer_attach, identifier, body})
      :ok
    end

    def block(_issue, ticket, _opts) do
      send(self(), {:fixer_block, ticket.identifier})
      :ok
    end
  end

  # The skip rule, driven from the test rather than from git: what the verdict says is the
  # behaviour under test here (`QaPolicy` itself is tested directly).
  defmodule RunPolicy do
    def decide(_issue, _settings, _opts) do
      {:run, [%{kind: "cli", paths: ["lib/symphony_elixir/cli.ex"], prompt: "Follow the CLI playbook."}], "the change delivers or updates a user journey"}
    end
  end

  # A UI change on the hub: the diff selects the enabled `macos_app` playbook, whose pass runs the
  # project's own server beside the app on the QA host.
  # A live `macos_app` pass whose app the repository's manifest gives a server (`app.needs`).
  defmodule AppPolicy do
    def decide(_issue, settings, _opts) do
      playbooks = settings |> SymphonyElixir.QaPolicy.enabled_playbooks(live_server?: true) |> Enum.filter(&(&1.kind == "macos_app"))
      {:run, Enum.map(playbooks, &Map.put(&1, :live, true)), "the change delivers or updates a user journey"}
    end
  end

  # A `macos_app` pass whose live-server choice `QaPolicy` already made: the playbook the test puts.
  defmodule LivePolicy do
    def decide(_issue, _settings, _opts), do: {:run, [Process.get(:qa_live_playbook)], "the change delivers or updates a user journey"}
  end

  # The real selection over the reach of a command line change on the test map (`QaMap`), whose
  # server's clients are connected to it.
  defmodule ReachPolicy do
    alias SymphonyElixir.QaPolicy
    alias SymphonyElixir.TestSupport.QaMap

    def decide(issue, settings, _opts), do: QaPolicy.decision(issue, settings, ["lib/symphony_elixir/cli.ex"], manifest: QaMap.connected())
  end

  # The real selection over a change reaching two clients of the test map (`QaMap`): its command
  # line, and its macOS app with the gallery showing it, the `macos_app` playbook set up.
  defmodule TwoClientPolicy do
    alias SymphonyElixir.QaPolicy
    alias SymphonyElixir.TestSupport.QaMap

    def decide(issue, settings, _opts) do
      app = %{"build" => "make app", "app" => "build/App.app"}
      # A playbook of the repository's own, which no pass names: it runs in a pass of its own.
      api = %{"paths" => ["lib/symphony_elixir/cli.ex"], "prompt" => "### Playbook: api"}
      settings = update_in(settings.auto_review.playbooks, &Map.merge(&1 || %{}, %{"macos_app" => app, "api" => api}))
      QaPolicy.decision(issue, settings, ["lib/symphony_elixir/cli.ex", "macos/App.swift"], manifest: QaMap.manifest())
    end
  end

  # The real selection over a change the two-client map does not place (a file no part owns).
  defmodule UnplacedPolicy do
    alias SymphonyElixir.QaPolicy
    alias SymphonyElixir.TestSupport.QaMap

    def decide(issue, settings, _opts), do: QaPolicy.decision(issue, settings, ["Makefile"], manifest: QaMap.manifest())
  end

  # The real selection over a change reaching both clients of the two-client map and a file no part
  # owns, its two playbooks picked by labels: two passes for a change the map did not place.
  defmodule LabelledUnplacedPolicy do
    alias SymphonyElixir.QaPolicy
    alias SymphonyElixir.TestSupport.QaMap

    def decide(issue, settings, _opts) do
      settings = update_in(settings.auto_review.playbooks, &Map.merge(&1 || %{}, %{"macos_app" => %{"build" => "make app", "app" => "build/App.app"}}))
      issue = %{issue | labels: ["qa:cli", "qa:macos_app"]}
      QaPolicy.decision(issue, settings, ["Makefile", "lib/symphony_elixir/cli.ex", "macos/App.swift"], manifest: QaMap.manifest())
    end
  end

  # The real selection (`QaPolicy.decision/3`) over the changed paths the test puts.
  defmodule ChangedPathsPolicy do
    def decide(issue, settings, _opts), do: SymphonyElixir.QaPolicy.decision(issue, settings, Process.get(:qa_changed_paths))
  end

  defmodule FailingTracker do
    def update_issue_state(_issue_id, _state), do: {:error, Process.get(:failing_tracker_reason, :state_not_found)}
  end

  defmodule SkipPolicy do
    def decide(_issue, _settings, _opts), do: {:skip, "the PR only changes docs, tests or `auto_review.skip_globs` paths"}
  end

  defmodule NothingToVerifyPolicy do
    def decide(_issue, _settings, _opts), do: {:nothing_to_verify, "the head changes no files against its base branch"}
  end

  # A workspace out of sync with its PR finds nothing to verify once; after the re-sync it runs.
  defmodule OnceEmptyPolicy do
    alias SymphonyElixir.QaVerificationSupport.RunPolicy

    def decide(issue, settings, opts) do
      if Process.put(:once_empty_decided, true),
        do: RunPolicy.decide(issue, settings, opts),
        else: {:nothing_to_verify, "the head changes no files against its base branch"}
    end
  end

  defmodule NoPlaybookPolicy do
    def decide(_issue, _settings, _opts), do: {:run, [], "the change delivers or updates a user journey"}
  end

  def settings!(extra \\ %{}) do
    assert {:ok, settings} =
             Schema.parse(Map.merge(%{"tracker" => %{"kind" => "memory"}, "execution" => @execution, "runs" => @runs}, extra))

    settings
  end

  def issue(state \\ "QA", attrs \\ %{}) do
    struct!(
      %Issue{
        id: @issue_id,
        identifier: "TP-816",
        title: "Land the QA state",
        description: "## User walkthrough\n\n1. Run `symphony check`.\n",
        state: state,
        repo_key: @repo_key
      },
      attrs
    )
  end

  @doc "QA's report published where the test runs (`opts[:start_task]`), not in a task beside it."
  def publish_at_once(publish), do: {:ok, publish.()}

  @doc """
  One QA pass of the ticket in `state`, with Symphony's clone at the pull request's head in
  `workspace`: the guards (`QaVerification.run_on_host/2`), and when they dispatch it, the end the
  QA agent stand-in (`opts[:qa_agent]`, `FakeQaAgent` by default) gives, reported as a host's runner
  reports it and applied as `FinishedRun` applies it. The stand-in gets the pass's job (its issue,
  head, pull request, playbooks and what it cannot prove, with the prompt as `host_prompt`).
  `opts[:issue]` changes the ticket's fields; with `stepped: true` the pass is one the runner walked
  in steps, whose end carries the result as `SteppedQa.result/1` reports it (the shape a verdict
  with step `needs`, a `design` judgment or the `inconclusive` verdict comes back in).
  Answers what the run's task ends with.
  """
  def run(workspace, opts, state \\ "QA") do
    {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: workspace)
    HostDispatchDouble.install()
    HostDispatchDouble.qa_head_at({:ok, %{clone: workspace, head: String.trim(head)}})
    {attrs, opts} = Keyword.pop(opts, :issue, %{})
    {stepped?, opts} = Keyword.pop(opts, :stepped, false)
    issue = issue(state, attrs)
    {agent, opts} = Keyword.pop(opts, :qa_agent, FakeQaAgent)
    settings = Keyword.get(opts, :settings, settings!())
    shared = [settings: settings, fixer: Keyword.get(opts, :fixer, FakeFixer), symphony_repo_key: @symphony_repo_key]
    defaults = [repo_key: @repo_key, qa_policy: RunPolicy, run_profile: @profile, qa_steps: []]
    guard_opts = opts ++ shared ++ defaults ++ [start_task: &publish_at_once/1]
    dictionary = for {key, value} <- Process.get(), not String.starts_with?(to_string(key), "$"), do: {key, value}

    %Task{ref: ref} =
      task =
      Task.async(fn ->
        Enum.each(dictionary, fn {key, value} -> Process.put(key, value) end)
        QaVerification.run_on_host(issue, guard_opts)
      end)

    receive do
      {:host_dispatched, run_id, ticket, :qa, dispatched} ->
        qa = if stepped?, do: Map.put(dispatched[:qa], :stepped, %{"pass" => "walked"}), else: dispatched[:qa]
        job = %{issue: issue, sha: qa.head, pr_url: qa.pr_url, playbooks: qa.playbooks, unprovable: qa.unprovable, host_prompt: dispatched[:prompt]}
        spec = %{kind: "qa", ticket: ticket, qa: qa, agent: %{model: @profile.model}}
        QaPass.apply_end(run_id, spec, run_end(agent.run(job, settings, []), stepped?), [fetch_issue: fn _id -> {:ok, issue} end] ++ guard_opts)
        Task.await(task)

      {^ref, result} ->
        Process.demonitor(ref, [:flush])
        result
    after
      10_000 -> flunk("the QA run neither dispatched nor ended")
    end
  end

  # What a host's runner reports for the stand-in's answer: the verdict its agent recorded (string
  # keys, as the tool took it), the usage limit it stopped on, or an end without a verdict. A pass
  # walked in steps reports its result as the runner does.
  defp run_end({:ok, %{result: verdict} = answer}, true) do
    stepped = SteppedQa.result({:ok, Map.put_new(answer, :tokens, %{})})
    qa = %{"stepped" => stepped |> Jason.encode!() |> Jason.decode!(), "gaps" => [], "app_started" => true}
    %{"outcome" => if(verdict[:verdict] == :pass, do: "passed", else: "failed"), "qa" => qa}
  end

  defp run_end({:ok, %{result: verdict}}, false) do
    recorded = verdict |> Jason.encode!() |> Jason.decode!() |> Map.take(Verdict.tool_arguments())
    qa = %{"verdict" => recorded, "gaps" => [], "app_started" => true}
    %{"outcome" => if(verdict[:verdict] == :pass, do: "passed", else: "failed"), "qa" => qa}
  end

  defp run_end({:error, reason, _tokens}, _stepped?) do
    case SymphonyElixir.QaAgent.usage_limit(reason) do
      nil -> %{"outcome" => "failed", "error" => inspect(reason), "qa" => %{"verdict" => nil, "app_started" => false}}
      info -> %{"outcome" => "failed", "usage_limit" => info |> UsageLimit.to_report() |> Jason.encode!() |> Jason.decode!()}
    end
  end

  # The hub's setup (TP-1279): its server is configured but switched off on the Symphony host, so
  # a server-only diff, which selects only `cli`, has neither the app nor the server.
  def hub_settings do
    settings!(%{
      "verification" => %{
        "enabled" => false,
        "dev_server" => %{"start_cmd" => "bin/hub", "health_check_url" => "http://localhost:4000/healthz"}
      },
      "auto_review" => %{"playbooks" => %{"macos_app" => %{"build" => "make app", "app" => "build/Hub.app"}}}
    })
  end

  def needs_dev_server(steps) do
    %{verdict: :blocked, summary: "The server steps passed.", steps: steps, findings: [], reason: "no Postgres or hub dev server was running", needs_dev_server: true}
  end

  # A repo that also has the Mac app's playbook, which a server-only diff does not select, and no
  # server it rules out: a pass on such a diff offers `unprovable` for the app's steps only.
  def app_repo_settings(extra \\ %{}) do
    settings!(Map.merge(%{"auto_review" => %{"playbooks" => %{"macos_app" => %{"build" => "make app", "app" => "build/Hub.app"}}}}, extra))
  end

  def blocked_result(blocked_steps, reason) do
    steps = for name <- blocked_steps, do: %{name: name, status: "blocked", details: reason, evidence: []}
    {:ok, %{result: %{verdict: :blocked, summary: "Blocked.", steps: steps, findings: [], reason: reason}, tokens: %{}}}
  end

  # Paused on anything but a question: a fix ticket, the environment.
  def blocked?(issue_id) do
    case Pauses.get({:ticket, @repo_key, issue_id}) do
      {:ok, %{reasons: reasons}} -> Enum.any?(reasons, &(&1.kind != :question))
      _none -> false
    end
  end

  # The ticket's open decision request, as the Director's Decide answers it.
  def deciding(issue_id \\ @issue_id), do: SymphonyElixir.Questions.deciding({:ticket, @repo_key, issue_id})

  # The fix tickets the ticket's pause waits on.
  def fix_waits(issue_id) do
    case Pauses.get({:ticket, @repo_key, issue_id}) do
      {:ok, %{reasons: reasons}} ->
        for %{waits_on: %{identifier: identifier}} = reason <- reasons,
            Pauses.ticket_source(reason) == :fix_ticket,
            do: identifier

      _none ->
        []
    end
  end

  # A real checkout, so the verdict really binds to the head the run judged.
  def git_workspace! do
    dir = Path.join(System.tmp_dir!(), "qa-verification-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    {_out, 0} = System.cmd("git", ["init", "-q"], cd: dir)
    {_out, 0} = System.cmd("git", ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "first"], cd: dir)
    {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: dir)
    on_exit(fn -> File.rm_rf(dir) end)
    {dir, String.trim(head)}
  end

  # Answers GitHub's diff of the PR (`SymphonyElixir.GitHub.PullRequest.fetch_diff/2`): its head
  # `pr_head`, compared with main at `@base_head`, changes `changed_files` files.
  def github_diff(pr_head, changed_files) do
    fn
      ["api", "repos/acme/repo/pulls/816", "--jq", _jq], _opts -> {Jason.encode!(%{head: pr_head, base_ref: "main"}), 0}
      ["api", "repos/acme/repo/compare/main..." <> _head, "--jq", _jq], _opts -> {Jason.encode!(%{base: @base_head, changed_files: changed_files}), 0}
    end
  end

  def nothing_opts(gh_runner), do: [qa_policy: NothingToVerifyPolicy, gh_runner: gh_runner]

  # The implementer's proof of walkthrough step `step`, as `linear_record_walkthrough_proofs` records it.
  def record_proof!(step, test) do
    payload = %{caption: "step #{step}", proof: %{step: step, test: test}}
    {:ok, _event} = SymphonyElixir.TicketEvents.record(@repo_key, @issue_id, "evidence", payload, actor: {:agent, "run-1", "implementation"})
  end

  def verdicts, do: Handoff.verdicts(@repo_key, @issue_id, "qa")
end
