defmodule SymphonyElixir.RemoteRuns.RunSpecTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.{BuildInfo, Questions, RunStore, TicketEvents}
  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.RemoteRuns.RunSpec
  alias SymphonyElixir.RepoManifest

  @fake_token "sk-ant-oat-test-0123456789abcdef-not-a-real-token"
  @ticket %{repo_key: "symphony", issue_id: "issue-1", identifier: "SY-9"}

  setup do
    previous = System.get_env("CLAUDE_CODE_OAUTH_TOKEN")
    System.put_env("CLAUDE_CODE_OAUTH_TOKEN", @fake_token)

    on_exit(fn ->
      if previous, do: System.put_env("CLAUDE_CODE_OAUTH_TOKEN", previous), else: System.delete_env("CLAUDE_CODE_OAUTH_TOKEN")
    end)

    {:ok, %RepoManifest{} = manifest} = ".symphony/manifest.yml" |> Path.expand(File.cwd!()) |> File.read!() |> RepoManifest.parse()
    %{manifest: manifest}
  end

  defp options(extra \\ []) do
    [
      run_id: "run-1",
      git_url: "https://symphony.test/git/symphony.git",
      base_commit: String.duplicate("a", 40),
      branch: "auto/SY-9",
      base_branch: "dev",
      prompt: "Fix the parser.",
      plan: %{"version" => 1, "checks" => []},
      limits: %{cpus: 4, memory_mb: 8192},
      egress: ["hex.pm"],
      image: "ghcr.io/symphony/sandbox:abc",
      runner_tree: "tree-123",
      credentials: ["claude_token"],
      caches: [%{path: "mix.lock", sha256: String.duplicate("c", 64)}],
      host_id: "host-1",
      api_url: "https://symphony.test/run-api/run-1",
      phase: "In Progress",
      agent: %{harness: "claude", model: "claude-test-model", effort: "high", provider: "anthropic"}
    ] ++ extra
  end

  test "the agent carries the endpoint Claude Code reaches Anthropic at", %{manifest: manifest} do
    agent = %{harness: "claude", model: nil, effort: nil, base_url: "http://127.0.0.1:8099"}
    spec = RunSpec.build(@ticket, :implementation, manifest, Keyword.put(options(), :agent, agent))

    assert spec |> RunSpec.encode() |> Jason.encode!() |> Jason.decode!() |> Map.fetch!("agent") |> Map.fetch!("base_url") == "http://127.0.0.1:8099"
  end

  # The contract the Go host agent decodes (`test/support/fixtures/host_agent/run_spec_browser_adapter.json`,
  # host_agent/internal/sandbox's spec tests): the browser adapter's fields, as an encoded spec carries them.
  test "a coding run's browser adapter is encoded as the host agent decodes it, and a spec without one carries null", %{manifest: manifest} do
    contract = "../../support/fixtures/host_agent/run_spec_browser_adapter.json" |> Path.expand(__DIR__) |> File.read!() |> Jason.decode!()
    encoded = @ticket |> RunSpec.build(:implementation, manifest, options(browser_adapter: "web-playwright")) |> RunSpec.encode() |> Jason.encode!() |> Jason.decode!()

    assert %{"name" => "web-playwright", "tree" => tree, "artifact" => artifact} = encoded["browser_adapter"]
    assert tree == BuildInfo.adapter_tree("web-playwright") and artifact == BuildInfo.adapter_artifact("web-playwright")
    assert encoded["browser_adapter"] |> Map.keys() |> Enum.sort() == contract["browser_adapter"] |> Map.keys() |> Enum.sort()
    assert encoded["adapters"] == contract["adapters"]
    assert contract |> Map.keys() |> Enum.all?(&Map.has_key?(encoded, &1))

    assert %{"browser_adapter" => nil} = @ticket |> RunSpec.build(:implementation, manifest, options()) |> RunSpec.encode() |> Jason.encode!() |> Jason.decode!()
  end

  test "an encoded spec round-trips through JSON, carries protocol 1 and no credential value", %{manifest: manifest} do
    spec = RunSpec.build(@ticket, :implementation, manifest, options())
    json = spec |> RunSpec.encode() |> Jason.encode!()
    decoded = Jason.decode!(json)

    assert decoded["protocol"] == 1
    assert decoded["credentials"] == ["claude_token"]
    assert decoded["caches"] == [%{"path" => "mix.lock", "sha256" => String.duplicate("c", 64)}]
    assert decoded["ticket"] == %{"repo_key" => "symphony", "issue_id" => "issue-1", "identifier" => "SY-9"}
    assert decoded["subject"] == %{"type" => "ticket", "issue_id" => "issue-1"}
    assert decoded["repo"]["branch"] == "auto/SY-9"
    assert decoded["repo"]["base_branch"] == "dev"
    assert decoded["kind"] == "implementation"
    assert decoded["limits"] == %{"cpus" => 4, "memory_mb" => 8192}
    assert decoded["session"] == %{"resume_id" => nil}
    assert decoded["host_id"] == "host-1"
    assert decoded["manifest"]["version"] == 7
    assert decoded["api_url"] == "https://symphony.test/run-api/run-1"
    assert decoded["agent"] == %{"harness" => "claude", "model" => "claude-test-model", "effort" => "high", "base_url" => nil}
    assert %{"events" => events, "unproved_checks" => _checks, "interrupted_run" => _run, "artifacts" => %{}, "refused_checks_answer" => answer} = decoded["context"]
    assert is_list(events) and answer in ["retry", "ask"]
    refute json =~ @fake_token
  end

  test "a spec names the images of the app services its manifest's products start, as the host's agent compares them", %{manifest: manifest} do
    app = %RepoManifest.Product.App{services: ["postgres", "redis"]}
    api = %RepoManifest.Product{name: "Api", kind: :backend, platform: :web, app: app}
    with_services = %{manifest | products: [api], raw: Map.put(manifest.raw, "services", [%{"name" => "postgres", "version" => "16"}])}

    decoded = @ticket |> RunSpec.build(:qa, with_services, options()) |> RunSpec.encode() |> Jason.encode!() |> Jason.decode!()
    assert decoded["app_service_images"] == ["postgres:16", "redis:latest"]

    # A service the manifest declares that no product names is one the run's agent may start.
    declared = %{with_services | raw: Map.put(manifest.raw, "services", [%{"name" => "postgres", "version" => "16"}, %{"name" => "ghcr.io/acme/queue", "version" => "2"}])}
    assert RunSpec.build(@ticket, :implementation, declared, options()).app_service_images == ["postgres:16", "redis:latest", "ghcr.io/acme/queue:2"]

    none = RunSpec.build(@ticket, :implementation, %{manifest | products: []}, options())
    assert none.app_service_images == []
    assert none.services == []
  end

  test "a ticket's run starts with the services attached to the ticket's runs, their images named; a pull request's run with none", %{manifest: manifest} do
    ticket = %{@ticket | issue_id: "issue-with-services-#{System.unique_integer([:positive])}"}
    {:ok, _attached} = SymphonyElixir.TicketServices.attach(ticket.repo_key, ticket.issue_id, ["redis", "nats:2"])
    declaring = %{manifest | raw: Map.put(manifest.raw, "services", [%{"name" => "redis", "version" => "7"}])}

    spec = RunSpec.build(ticket, :implementation, declaring, options())
    assert spec.services == [%{name: "redis", image: "redis:7", env: %{}, port: 6379}, %{name: "nats", image: "nats:2", env: %{}, port: 4222}]
    assert spec.app_service_images == ["redis:7", "nats:2"]
    assert %{"services" => [%{"name" => "redis", "image" => "redis:7", "port" => 6379}, _nats]} = spec |> RunSpec.encode() |> Jason.encode!() |> Jason.decode!()

    pull_request = {:pull_request, %{repository: "acme/app", number: 7, head_sha: nil}}
    assert RunSpec.build(ticket, :implementation, declaring, Keyword.put(options(), :subject, pull_request)).services == []
  end

  test "a run sent to the host whose restart cut off the ticket's last run carries that run to go on from", %{manifest: manifest} do
    ticket = %{@ticket | issue_id: "issue-cut-off-#{System.unique_integer([:positive])}"}
    record = fn type, payload -> {:ok, _event} = TicketEvents.record(ticket.repo_key, ticket.issue_id, type, payload, run_id: "run-cut") end
    run = %{run_id: "run-cut", issue_identifier: "SY-9", state: "In Progress", status: "failure"}
    :ok = RunStore.put_run(Map.merge(run, Map.take(ticket, [:repo_key, :issue_id])))
    record.("run.dispatched", %{run_id: "run-cut", host_id: "host-1", kind: "implementation"})
    record.("step.started", %{step_id: "code", title: "Write", mode: "delegated"})
    record.("run.finished", %{run_id: "run-cut", outcome: "lost", ended_because: "host_restarted"})

    context = fn options -> RunSpec.encode(RunSpec.build(ticket, :implementation, manifest, options)).context end
    assert %{"interrupted_run" => %{"run_id" => "run-cut"}} = context.(options())
    assert %{"interrupted_run" => nil} = context.(Keyword.put(options(), :host_id, "host-2"))
  end

  test "a pull request's run names the pull request as its subject and carries no ticket past", %{manifest: manifest} do
    head = String.duplicate("b", 40)
    subject = {:pull_request, %{repository: "acme/symphony", number: 7, head_sha: head}}
    ledger = %{repo_key: "symphony", issue_id: "pr:symphony:7", identifier: "PR-7"}

    encoded = ledger |> RunSpec.build(:implementation, manifest, Keyword.merge(options(), subject: subject, branch: "fix-it")) |> RunSpec.encode()
    decoded = encoded |> Jason.encode!() |> Jason.decode!()

    assert decoded["subject"] == %{"type" => "pull_request", "repository" => "acme/symphony", "number" => 7, "head_sha" => head}
    assert decoded["repo"]["branch"] == "fix-it"
    assert %{"events" => [], "unproved_checks" => [], "interrupted_run" => nil, "answered_questions" => [], "handoff_state" => nil, "pull_request" => nil} = decoded["context"]
    assert RunSpec.subject(encoded) == subject

    assert RunSpec.subject(@ticket |> RunSpec.build(:implementation, manifest, options()) |> RunSpec.encode()) == {:ticket, "issue-1"}
    # A spec kept before runs had a subject is its ticket's.
    assert RunSpec.subject(%{ticket: @ticket}) == {:ticket, "issue-1"}
  end

  test "the steps are the central list for the kind, each a JSON-safe map", %{manifest: manifest} do
    steps = fn kind ->
      @ticket |> RunSpec.build(kind, manifest, options()) |> RunSpec.encode() |> Jason.encode!() |> Jason.decode!() |> Map.fetch!("steps")
    end

    assert [%{"id" => "prepare", "mode" => "machine", "box" => nil} | _rest] = steps.(:implementation)
    assert [%{"id" => "findings"} | _rest] = steps.(:rework)
    assert [%{"id" => "fix"} | _rest] = steps.(:ci_fix)
    assert %{"box" => "tests", "tier" => "changed"} = Enum.find(steps.(:implementation), &(&1["id"] == "tests_changed"))
  end

  test "a spec resumes a session and defaults the optional fields", %{manifest: manifest} do
    spec = RunSpec.build(@ticket, :rework, manifest, Keyword.drop(options(resume_id: "sess-1"), [:egress, :credentials, :caches, :prompt, :plan, :host_id, :api_url, :phase, :agent]))

    assert spec.session == %{resume_id: "sess-1"}
    assert spec.egress == [] and spec.credentials == [] and spec.caches == [] and spec.prompt == nil and spec.plan == nil and spec.host_id == nil and spec.api_url == nil
    assert spec.agent == %{harness: nil, model: nil, effort: nil, base_url: nil}
    assert spec.internet_access == "strict"
  end

  test "a spec carries the repository's internet access to the runner", %{manifest: manifest} do
    decoded = @ticket |> RunSpec.build(:implementation, manifest, options(internet_access: "open")) |> RunSpec.encode() |> Jason.encode!() |> Jason.decode!()

    assert decoded["internet_access"] == "open"
  end

  test "a spec resumes a question Symphony asked with no session, and a pull request's run resumes nothing", %{manifest: manifest} do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    ticket = {:ticket, @ticket.repo_key, @ticket.issue_id}

    request = %{
      title: "Pick",
      question: "Which?",
      why: "Two fit.",
      if_unanswered: "The step waits.",
      recommendation_reason: "A.",
      options: [%{label: "A", effect: "A", recommended: true}, %{label: "B", effect: "B"}]
    }

    {:ok, question} = Questions.ask(ticket, request, step: "fast_checks")
    {:ok, _answered} = Questions.answer(ticket, question.id, "2")
    paused = %{step_id: "fast_checks", mode: "machine", title: "Fast checks", outcome: "paused", question_id: question.id}
    {:ok, _event} = TicketEvents.record(@ticket.repo_key, @ticket.issue_id, "step.completed", paused, run_id: "run-0")

    assert %{entry_step: "fast_checks", answer: %{option: 2, label: "B"}, session_id: nil} = RunSpec.build(@ticket, :implementation, manifest, options()).resume
    pull_request = {:pull_request, %{repository: "acme/web", number: 7, head_sha: nil}}
    assert RunSpec.build(@ticket, :implementation, manifest, options(subject: pull_request)).resume == nil
  end

  # SY-31: a run on a host never had the ticket's grants, so its agent could not edit a path a person allowed.
  test "a ticket's run carries the ticket's grants of protected paths; a pull request's run has none", %{manifest: manifest} do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    :ok = SymphonyElixir.TestSupport.put_ticket_record(@ticket.issue_id, @ticket.repo_key)
    ticket = {:ticket, @ticket.repo_key, @ticket.issue_id}

    request = %{
      title: "Change the checks",
      question: "May the run change the backend checks file?",
      why: "The fix needs it.",
      if_unanswered: "The step waits.",
      recommendation_reason: "It is the fix.",
      options: [%{label: "Allow", effect: "It changes it.", recommended: true, unlocks: [".github/workflows/backend-ci.yml"]}, %{label: "Leave it", effect: "It does not."}]
    }

    assert RunSpec.build(@ticket, :ci_fix, manifest, options()).path_unlocks == []

    {:ok, question} = Questions.ask(ticket, request, asked_by: %{kind: :run, name: "The run", run_id: "run-0"}, step: "fix")
    {:ok, _answered} = Questions.answer(ticket, question.id, "1")

    decoded = @ticket |> RunSpec.build(:ci_fix, manifest, options()) |> RunSpec.encode() |> Jason.encode!() |> Jason.decode!()
    assert [%{"path" => ".github/workflows/backend-ci.yml", "answer" => "1"}] = decoded["path_unlocks"]
  end

  test "a spec resumes every question the lost run asked at the step, the answered ones with their answers and the open ones to wait for", %{manifest: manifest} do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    ticket = {:ticket, @ticket.repo_key, @ticket.issue_id}
    asker = %{kind: :run, name: "The run", run_id: "run-0"}

    request = fn title ->
      %{
        title: title,
        question: "#{title}?",
        why: "Two fit.",
        if_unanswered: "The step waits.",
        recommendation_reason: "A.",
        options: [%{label: "A", effect: "A", recommended: true}, %{label: "B", effect: "B"}]
      }
    end

    {:ok, layout} = Questions.ask(ticket, request.("Pick the layout"), asked_by: asker, step: "code")
    {:ok, colour} = Questions.ask(ticket, request.("Pick the colour"), asked_by: asker, step: "code")
    # Another run's question at the same step is not this step's.
    {:ok, _other} = Questions.ask(ticket, request.("Pick the font"), asked_by: %{asker | run_id: "run-9"}, step: "code")
    {:ok, _answered} = Questions.answer(ticket, colour.id, "2")
    paused = %{step_id: "code", mode: "delegated", title: "Write the code", outcome: "paused", question_id: colour.id}
    {:ok, _event} = TicketEvents.record(@ticket.repo_key, @ticket.issue_id, "step.completed", paused, run_id: "run-0")

    colour_id = colour.id
    layout_id = layout.id

    resume = RunSpec.build(@ticket, :implementation, manifest, options()).resume
    assert %{entry_step: "code", answer: %{question_id: ^colour_id, label: "B"}} = resume
    assert [%{question_id: ^colour_id}] = resume.answers
    assert resume.awaiting == [layout_id]

    {:ok, _answered} = Questions.answer(ticket, layout.id, "1")
    assert %{answers: [%{question_id: ^layout_id}, %{question_id: ^colour_id}], awaiting: []} = RunSpec.build(@ticket, :implementation, manifest, options()).resume
  end

  test "a ticket's run carries the changed answers its runs before never took; a pull request's run none", %{manifest: manifest} do
    :ok = RunStore.clear()
    on_exit(fn -> RunStore.clear() end)
    ticket = {:ticket, @ticket.repo_key, @ticket.issue_id}

    request = %{
      title: "Pick",
      question: "Which?",
      why: "Two fit.",
      if_unanswered: "The step waits.",
      recommendation_reason: "A.",
      options: [%{label: "A", effect: "A", recommended: true}, %{label: "B", effect: "B"}]
    }

    {:ok, question} = Questions.ask(ticket, request, asked_by: %{kind: :run, name: "The run", run_id: "run-0"}, step: "code")
    {:ok, _answered} = Questions.answer(ticket, question.id, "1")
    {:ok, _event} = TicketEvents.record(@ticket.repo_key, @ticket.issue_id, "question.answer_delivered", %{question_id: question.id, run_id: "run-0"}, run_id: "run-0")
    {:ok, _reopened} = Questions.reopen(ticket, question.id)
    {:ok, _answered} = Questions.answer(ticket, question.id, "2")

    question_id = question.id
    assert [%{question_id: ^question_id, label: "B", was: "1"}] = RunSpec.build(@ticket, :implementation, manifest, options()).corrections
    pull_request = {:pull_request, %{repository: "acme/web", number: 7, head_sha: nil}}
    assert RunSpec.build(@ticket, :implementation, manifest, options(subject: pull_request)).corrections == []

    # A QA run never takes a coding run's changed answer, and a run that resumes on it takes it as
    # its answer, not as a correction.
    assert RunSpec.build(@ticket, :qa, manifest, options()).corrections == []
    resume = %{entry_step: "code", answer: nil, answers: [%{question_id: question_id}], awaiting: [], session_id: nil}
    assert RunSpec.build(@ticket, :implementation, manifest, options(resume: resume)).corrections == []
  end

  test "a spec runs the runner tree of this build, in this build's run image", %{manifest: manifest} do
    spec = RunSpec.build(@ticket, :implementation, manifest, Keyword.drop(options(), [:image, :runner_tree]))

    assert spec.runner_tree == BuildInfo.runner_tree()
    assert spec.image == BuildInfo.run_image()
    assert spec.image == "ghcr.io/tonypine/symphony-run:" <> BuildInfo.run_image_tree()

    pinned = RunSpec.build(@ticket, :implementation, manifest, Keyword.drop(options(), [:image]))
    assert pinned.runner_tree == "tree-123" and pinned.image == BuildInfo.run_image()

    macos = RunSpec.build(@ticket, :implementation, manifest, Keyword.put(options(), :image, nil))
    assert macos.image == nil and macos.runner_tree == "tree-123"
  end

  test "a spec carries the UI adapters its QA tools drive, each with its tree and artifact in this build", %{manifest: manifest} do
    spec = RunSpec.build(@ticket, :implementation, manifest, Keyword.put(options(), :adapters, ["web-playwright"]))

    assert spec.adapters == [%{name: "web-playwright", tree: BuildInfo.adapter_tree("web-playwright"), artifact: BuildInfo.adapter_artifact("web-playwright")}]
    assert RunSpec.build(@ticket, :implementation, manifest, options()).adapters == []
    assert %{"adapters" => [%{"name" => "web-playwright"}]} = spec |> RunSpec.encode() |> Jason.encode!() |> Jason.decode!()
  end

  test "a QA run walks the agent steps of phases.qa, or one qa_pass step, and carries its pass", %{manifest: manifest} do
    unprovable = %{unselected: [], dev_server_ruled_out: nil}
    head = String.duplicate("b", 40)
    qa = %{head: head, pr_url: nil, pr_branch: "auto/SY-9", playbooks: ["web"], environments: nil, checks: []}
    qa = Map.put(qa, :unprovable, unprovable)

    qa_steps = [
      %Step{id: "build", title: "Build", mode: "machine"},
      %Step{id: "explore", title: "Explore", mode: "delegated", prompt: "Look around.", on_fail: "build"},
      %Step{id: "verify", title: "Verify", mode: "delegated", prompt: "Walk it.", on_fail: "explore", model: "claude-test-model"}
    ]

    spec = RunSpec.build(@ticket, :qa, manifest, options(qa: qa, qa_steps: qa_steps))
    assert spec.qa == qa
    assert [%{id: "explore", on_fail: nil, prompt: "Look around."}, %{id: "verify", on_fail: "explore", model: "claude-test-model"}] = spec.steps

    assert [%{id: "qa_pass", mode: "delegated", title: "QA pass"}] = RunSpec.build(@ticket, :qa, manifest, options(qa: qa, qa_steps: [hd(qa_steps)])).steps
    assert [%{id: "qa_pass"}] = RunSpec.build(@ticket, :qa, manifest, options()).steps
  end

  test "a spec carries the identity the run commits with, Symphony AI's when none is given", %{manifest: manifest} do
    identity = %{name: "Pat Example", email: "pat@example.com"}
    assert RunSpec.build(@ticket, :implementation, manifest, options(commit_identity: identity)).commit_identity == identity
    assert RunSpec.build(@ticket, :implementation, manifest, options()).commit_identity == %{name: "Symphony AI", email: "symphony-ai@users.noreply.github.com"}
  end

  test "the commit identity is the one git reads in Symphony's clone, Symphony AI's for what git has none of" do
    clone = Path.join(System.tmp_dir!(), "run-spec-identity-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(clone) end)
    {_output, 0} = System.cmd("git", ["init", "-q", clone])
    no_user_config = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]

    assert RunSpec.commit_identity(clone, no_user_config) == %{name: "Symphony AI", email: "symphony-ai@users.noreply.github.com"}

    {_output, 0} = System.cmd("git", ["-C", clone, "config", "user.name", "Pat Example"])
    assert RunSpec.commit_identity(clone, no_user_config) == %{name: "Pat Example", email: "symphony-ai@users.noreply.github.com"}

    {_output, 0} = System.cmd("git", ["-C", clone, "config", "user.email", "pat@example.com"])
    assert RunSpec.commit_identity(clone) == %{name: "Pat Example", email: "pat@example.com"}
  end

  test "this engine speaks protocol 1 and accepts the one before it" do
    assert RunSpec.protocol() == 1
    assert RunSpec.accepted_protocols() == [1, 0]
  end
end
