defmodule SymphonyElixir.RemoteRuns.DispatcherTest do
  # A ticket's run sent to a host (SymphonyElixir.RemoteRuns.Dispatcher), against a real managed clone
  # of a repository with or without a manifest, real hosts in the infrastructure store and the
  # command stream the host's agent would read.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{BuildInfo, Infrastructure, ManagedClone, Orchestrator, Pauses, Questions, Situation}
  alias SymphonyElixir.ClaudeCode.Release
  alias SymphonyElixir.Dispatch.HostHold
  alias SymphonyElixir.Infrastructure.{CommandStream, Host, HostVmReplace, RunnerBuild, RunnerTarball, Secret, Store}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.PathUnlock
  alias SymphonyElixir.PrWatch.Ingest
  alias SymphonyElixir.RemoteRuns.{BasePush, Control, Dispatcher, GitEndpoint, Placement, Places, Report}
  alias SymphonyElixir.RemoteRuns.{RunSpec, RunToken, SavedWork}
  alias SymphonyElixir.{RepoManifest, TicketEvents, WorkflowRenderHold, WorkflowSource, WorkflowStore}

  @issue_id "issue-1"
  @ticket %{repo_key: "web", issue_id: @issue_id, identifier: "SY-1"}
  @empty_tree "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
  # A host VM's report of what is on it: no site, nothing else.
  @nothing_but_sandboxes %{"projects" => [], "age_seconds" => 0}
  @manifests Path.expand("../../fixtures/manifests", __DIR__)
  @git_env [
    {"GIT_AUTHOR_NAME", "Symphony Test"},
    {"GIT_AUTHOR_EMAIL", "symphony@example.com"},
    {"GIT_COMMITTER_NAME", "Symphony Test"},
    {"GIT_COMMITTER_EMAIL", "symphony@example.com"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_CONFIG_SYSTEM", "/dev/null"}
  ]

  # A Linux repository (`cal_com`: installs at the root, two secrets) unless a test names another
  # manifest, or none.
  @moduletag manifest: "cal_com"

  setup context do
    # The real dispatcher, which the dispatch gate reads (`HostRun.dispatcher/0`).
    Application.delete_env(:symphony_elixir, :host_dispatcher)
    :ok = RunStore.clear()
    root = Path.join(System.tmp_dir!(), "symphony-dispatcher-#{System.unique_integer([:positive])}")
    previous = Application.get_env(:symphony_elixir, :managed_clone_url_base)
    previous_host_agent = Application.get_env(:symphony_elixir, :host_agent)
    Application.put_env(:symphony_elixir, :managed_clone_url_base, Path.join(root, "remotes") <> "/")
    # The runner tarballs of this build's tree, for every platform: a host fetches its own.
    runners = Path.join(root, "runners")
    File.mkdir_p!(runners)
    for platform <- RunnerTarball.platforms(), do: File.write!(Path.join(runners, RunnerTarball.file_name(BuildInfo.runner_tree(), platform)), "runner #{platform}")
    Application.put_env(:symphony_elixir, :host_agent, Keyword.put(previous_host_agent || [], :runner_dir, runners))

    # Claude is connected for Symphony's runs on hosts, unless a test disconnects it.
    {:ok, %{connected: true}} = Infrastructure.put_claude_token("sk-ant-oat01-fake")
    # And the image pull credential is set: every Linux run needs one, unless a test drops it.
    :ok = Infrastructure.put_image_pull_credential("puller", "fake-pull-token")

    on_exit(fn ->
      restore_app_env(:managed_clone_url_base, previous)
      restore_app_env(:host_agent, previous_host_agent)
      RunStore.clear()
      File.rm_rf(root)
    end)

    base_commit = origin!(root, context.manifest)
    write_symphony!(root)
    clone = Path.join([root, "clones", "acme/web"])
    :ok = ManagedClone.sync("web", "acme/web", clone)
    {:ok, system_config} = Config.system()
    :ok = WorkflowSource.refresh_all(system_config)
    :ok = put_ticket_record(@issue_id, "web")

    %{root: root, clone: clone, base_commit: base_commit, runners: runners}
  end

  describe "dispatch/3" do
    test "a run that took its place before it started is sent to it, and holds one place" do
      host_id = host!("linux", 1, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)

      assert Dispatcher.hold(@ticket, reserve_for: "run-1") == nil
      assert Places.reserved_on(host_id) == ["run-1"]
      assert Dispatcher.hold(%{@ticket | issue_id: "issue-other"}, reserve_for: "run-2") == :no_free_slot

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert_receive {CommandStream, :command, %{type: "run.start", run_id: "run-1"}}
      assert Places.reserved_on(host_id) == []
    end

    test "places the run, keeps its spec, mints its token, records the host and sends run.start", %{base_commit: base_commit, clone: clone} do
      host_id = host!("linux", 2, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)

      assert Dispatcher.dispatch(@ticket, :implementation,
               run_id: "run-1",
               prompt: "Fix it.",
               credentials: ["CLAUDE_CODE_OAUTH_TOKEN"],
               agent: %{harness: "claude", model: "claude-test-model", effort: "low"}
             ) ==
               {:ok, "run-1"}

      assert_receive {CommandStream, :command, %{type: "run.start", run_id: "run-1"} = start}
      %{spec: spec, run_token: token, runner: runner, claude_code: claude_code} = start
      assert RunToken.verify("run-1", token) == :ok
      assert runner == %{tree: BuildInfo.runner_tree(), platform: "linux-arm64", sha256: sha256("runner linux-arm64")}
      assert {:ok, ^claude_code} = Release.for_platform("linux-arm64")
      assert %{version: version, sha256: <<_::binary-size(64)>>} = claude_code

      assert RunStore.get_run_spec("run-1") == spec
      assert {:ok, ^spec} = RunSpec.stored("run-1")
      assert %{host_id: ^host_id, kind: "implementation", credentials: ["CLAUDE_CODE_OAUTH_TOKEN"], prompt: "Fix it.\n\n## What this sandbox reaches" <> _hosts} = spec
      assert String.ends_with?(spec.prompt, "\n\n" <> PathUnlock.protected_section("claude"))
      assert spec.repo == %{git_url: "https://symphony.test/run-api/run-1/git", base_commit: base_commit, branch: "auto/SY-1", base_branch: "main", merge_base: true}
      assert spec.api_url == "https://symphony.test/run-api/run-1"
      assert spec.commit_identity == RunSpec.commit_identity(clone)
      assert spec.agent == %{harness: "claude", model: "claude-test-model", effort: "low", base_url: nil}
      assert spec.limits == %{cpus: 2, memory_mb: 4096}
      assert spec.runner_tree == BuildInfo.runner_tree()
      assert spec.claude_code_version == version
      assert spec.image == BuildInfo.run_image()
      assert spec.internet_access == "strict"
      refute spec |> Jason.encode!() |> String.contains?(token)

      assert [%{payload: %{run_id: "run-1", host_id: ^host_id, kind: "implementation"}}] = TicketEvents.query(@issue_id, types: ["run.dispatched"])
    end

    @tag manifest:
           {:yaml,
            "version: 7\nstatus: empty\ntoolchain:\n  runtimes: {go: \"1.26\", xcodegen: {version: \"2.49.0\", platforms: [macos]}}\n  install: [{run: go mod download, source: go.mod}]\n  prepare: [{run: xcodegen generate, source: project.yml, platforms: [macos]}]\n"}
    test "a run on a Linux host is given no tool and no setup command that exists only on macOS" do
      host!("linux", 2, 0)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      toolchain = RunStore.get_run_spec("run-1").manifest["toolchain"]
      assert toolchain["runtimes"] == %{"go" => "1.26"}
      assert toolchain["prepare"] == []
    end

    test "a repository with open internet access sends its runs' sandboxes to any host" do
      host!("linux", 2, 0)
      path = Workflow.symphony_file_path()
      File.write!(path, String.replace(File.read!(path), "    workspace:\n      source:", "    internet_access: open\n    workspace:\n      source:"))
      Cache.clear()

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", prompt: "Fix it.") == {:ok, "run-1"}
      # No public host is refused, so the run is told of none.
      assert %{internet_access: "open", prompt: "Fix it.\n\n## Protected paths" <> _paths} = RunStore.get_run_spec("run-1")
    end

    @tag manifest: {:yaml, "version: 7\nstatus: empty\ntoolchain:\n  network: [data.example.gov]\n"}
    test "a run is told the hosts its repository names, in the settings and in the manifest" do
      host!("linux", 2, 0)
      network!("allowlist")

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", prompt: "Fix it.") == {:ok, "run-1"}
      prompt = RunStore.get_run_spec("run-1").prompt
      assert prompt =~ "the ones this repository names: `api.example.com`, `*.cdn.example.com`, `data.example.gov`."
      assert prompt =~ "ask for it with `mcp__symphony__linear_request_human_action`"
    end

    test "a repository's allowed domains, less its denied ones, are the run's egress" do
      host!("linux", 2, 0)
      network!("allowlist")

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert RunStore.get_run_spec("run-1").egress == ["api.example.com", "*.cdn.example.com"]
      refute "hex.pm" in RunStore.get_run_spec("run-1").egress

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-2", egress: ["only.example.com"]) == {:ok, "run-2"}
      assert RunStore.get_run_spec("run-2").egress == ["only.example.com"]
    end

    test "the model's endpoint, when the run's agent has one of its own, is in the run's egress" do
      host!("linux", 4, 0)
      model = %{harness: "claude", base_url: "https://model.example:8443"}

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", egress: ["only.example.com"], agent: model) == {:ok, "run-1"}
      assert RunStore.get_run_spec("run-1").egress == ["only.example.com", "model.example:8443"]

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-2", egress: [], agent: %{base_url: "https://model.example"}) == {:ok, "run-2"}
      assert RunStore.get_run_spec("run-2").egress == ["model.example:443"]

      not_an_address = %{base_url: "not an address"}
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-3", egress: ["a.example"], agent: not_an_address) == {:ok, "run-3"}
      assert RunStore.get_run_spec("run-3").egress == ["a.example"]
    end

    test "a repository that sets no allowed domains, blocks the network or cannot be read sends none" do
      host!("linux", 2, 0)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert RunStore.get_run_spec("run-1").egress == []

      network!("block")
      assert Config.host_run_allowed_domains("web") == []
      assert Config.host_run_allowed_domains("nowhere") == []
    end

    test "a ticket whose run that asked a question is gone enters at the question's step with its answer, in that run's session" do
      host!("linux", 2, 0)
      ticket = {:ticket, "web", @issue_id}

      request = %{
        title: "Pick the wording",
        question: "Which wording?",
        why: "Two fit.",
        if_unanswered: "The step waits.",
        recommendation_reason: "A reads better.",
        options: [%{label: "A", effect: "Uses A", recommended: true}, %{label: "B", effect: "Uses B"}]
      }

      {:ok, question} = Questions.ask(ticket, request, asked_by: %{kind: :run, name: "The run", run_id: "run-0"}, step: "code")
      session = %{run_id: "run-0", kind: "session", data: %{"session_id" => "session-0"}}
      {:ok, _event} = TicketEvents.record("web", @issue_id, "agent.event", session, run_id: "run-0")
      paused = %{step_id: "code", mode: "delegated", title: "Code", outcome: "paused", question_id: question.id}
      {:ok, _event} = TicketEvents.record("web", @issue_id, "step.completed", paused, run_id: "run-0")

      # Open: the run walks as it would.
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert RunStore.get_run_spec("run-1").resume == nil

      {:ok, _answered} = Questions.answer(ticket, question.id, "1")
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-2") == {:ok, "run-2"}

      assert %{entry_step: "code", answer: %{text: _text, option: 1, label: "A"}, session_id: "session-0"} =
               RunStore.get_run_spec("run-2").resume
    end

    test "a ticket whose last run predates saved work goes on with its session once its VM is replaced", %{root: root} do
      saved_root = Path.join(root, "saved-work")
      Application.put_env(:symphony_elixir, :saved_work_root, saved_root)
      on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_work_root) end)

      # The ticket's last run, by a runner older than saved work, left its sandbox on a VM and saved nothing.
      {machine, host_id} = host_vm!(["web-#{@issue_id}"])
      :ok = RunStore.update_ticket_state(@issue_id, %{issue_identifier: "SY-1"})
      {:ok, _event} = TicketEvents.record("web", @issue_id, "run.dispatched", %{run_id: "run-0", host_id: host_id, kind: "implementation"}, run_id: "run-0")
      session_event = %{run_id: "run-0", kind: "session", data: %{"session_id" => "session-0"}}
      {:ok, _event} = TicketEvents.record("web", @issue_id, "agent.event", session_event, run_id: "run-0")
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      {:ok, _pending} = CommandStream.connect(machine.id, nil)

      # Replace: no run is left on the VM, and its save asks the host to save the ticket's sandbox now.
      offer = Infrastructure.replace_offer(Store.read(fn -> Store.get(Host, host_id) end))
      {:ok, replacing} = Infrastructure.replace_host_vm(host_id, "Tony", [], offer.digest)
      assert %{"stage" => "save", "waiting" => "saving 1 ticket's work"} = replacing.vm_replace
      assert_receive {CommandStream, :command, %{type: "run.start", run_id: save_run, spec: %{kind: "save_work"} = spec}}
      assert %{ticket: %{issue_id: @issue_id}, session: %{resume_id: "session-0"}, host_id: ^host_id, repo: %{branch: "auto/SY-1"}} = spec
      assert %{"unsent_sessions" => []} = spec.context
      assert [%{payload: %{run_id: ^save_run, host_id: ^host_id}}] = TicketEvents.query(@issue_id, types: ["work.save_asked"])
      # Asked once, however often the replace goes on meanwhile.
      {:ok, _host} = HostVmReplace.advance(host_id, DateTime.utc_now())
      refute_receive {CommandStream, :command, %{type: "run.start"}}, 50

      # Its runner sends the session file and says what it saved; its end is no end of the ticket's runs.
      session = Path.join(root, "session.jsonl")
      File.write!(session, "{}\n")
      sha256 = :sha256 |> :crypto.hash(File.read!(session)) |> Base.encode16(case: :lower)
      :ok = SavedWork.put_piece(save_run, "session.jsonl", session, sha256)
      saved = %{"head" => "abc", "session_id" => "session-0", "pieces" => [%{"name" => "session.jsonl", "sha256" => sha256, "bytes" => 3}]}
      reports = [%{"seq" => 1, "type" => "work.saved", "payload" => saved}, %{"seq" => 2, "type" => "run.finished", "payload" => %{"outcome" => "passed"}}]
      assert Report.apply(save_run, reports) == {:ok, 2}
      assert TicketEvents.query(@issue_id, types: ["run.finished"]) == []

      # The VM is deleted and made again from its copy; its agent enrols and its checks pass: the replace is done.
      assert %{"stage" => "copy", "recreate_id" => step_id} = Store.read(fn -> Store.get(Host, host_id) end).vm_replace
      assert_receive {CommandStream, :command, %{type: "vm.recreate", step_id: ^step_id}}
      {:ok, _} = Infrastructure.enrol_host_vm(machine.id, making: "recreate", step_id: step_id)
      host_vm = %{"state" => "Running", "last_command" => %{"type" => "vm.recreate", "ok" => true, "step_id" => step_id}}
      {:ok, _machine} = Infrastructure.report_host(machine.id, %{"status" => "live", "services" => %{}, "machine" => %{}, "agent_version" => "0.3.0", "host_vm" => host_vm})
      vm_enrolled!(host_id)
      report_facts!(host_id, sandboxes: [], contents: @nothing_but_sandboxes)
      assert Store.read(fn -> Store.get(Host, host_id) end).vm_replace == nil

      # The ticket's next run puts its work back on the new VM and goes on in the session it had.
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert %{saved_work: %{"run_id" => ^save_run}, session: %{resume_id: "session-0"}, host_id: ^host_id} = RunStore.get_run_spec("run-1")

      assert [%{payload: %{continuation: "resume", saved_by: ^save_run, why: "Its agent goes on in the session it had" <> _rest}}] =
               TicketEvents.query(@issue_id, types: ["work.restored"])

      saved = Path.join([saved_root, "web", @issue_id, save_run])

      # No session file saved: a new session, from the saved work and the ticket's record.
      File.write!(Path.join(saved, "saved.json"), Jason.encode!(%{run_id: save_run, host_kind: "linux", session_id: "session-0", pieces: []}))
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-2") == {:ok, "run-2"}
      assert %{saved_work: %{"run_id" => ^save_run}, session: %{resume_id: nil}} = RunStore.get_run_spec("run-2")
      assert %{payload: %{continuation: "new_session"}} = @issue_id |> TicketEvents.query(types: ["work.restored"]) |> List.last()
    end

    test "a ticket that went from A to B and comes back to A continues from B's save, over A's older sandbox", %{root: root} do
      Application.put_env(:symphony_elixir, :saved_work_root, Path.join(root, "saved-work"))
      on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_work_root) end)

      # Both VMs hold a sandbox of the ticket: A's from before it went to B, B's with its last run's work.
      # B is full now.
      host_a = host!("linux", 2, 0, %{}, sandboxes: ["web-#{@issue_id}"])
      host_b = host!("linux", 2, 2, %{}, sandboxes: ["web-#{@issue_id}"])
      {:ok, _pending} = CommandStream.connect(host_a, nil)
      :ok = RunStore.put_run_spec("run-b", %{run_id: "run-b", host_id: host_b, ticket: @ticket})
      session = Path.join(root, "session.jsonl")
      File.write!(session, "{}\n")
      sha256 = :sha256 |> :crypto.hash("{}\n") |> Base.encode16(case: :lower)
      :ok = SavedWork.put_piece("run-b", "session.jsonl", session, sha256)
      :ok = SavedWork.keep("run-b", %{"head" => "b", "session_id" => "session-b", "pieces" => [%{"name" => "session.jsonl", "sha256" => sha256}]})

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-a") == {:ok, "run-a"}
      assert %{host_id: ^host_a, saved_work: %{"run_id" => "run-b"}, session: %{resume_id: "session-b"}} = RunStore.get_run_spec("run-a")
      assert [%{payload: %{saved_by: "run-b", continuation: "resume"}}] = TicketEvents.query(@issue_id, types: ["work.restored"])
    end

    test "a save of a ticket that never ran names no session; one its host can't start is held, one it can't keep is taken back" do
      host_id = host!("linux", 2, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      ticket = %{@ticket | issue_id: "issue-2", identifier: "SY-2"}

      assert Dispatcher.save_work(ticket, host_id, run_id: "save-1") == {:ok, "save-1"}
      assert %{kind: "save_work", session: %{resume_id: nil}, steps: [], repo: %{base_branch: "main"}} = RunStore.get_run_spec("save-1")
      assert_receive {CommandStream, :command, %{type: "run.start", run_id: "save-1", run_token: "" <> _token}}

      assert Dispatcher.save_work(ticket, host!("linux", 2, 0, %{}, platform: nil), run_id: "save-2") == {:held, :no_platform}
      assert {:error, _invalid} = Dispatcher.save_work(ticket, host_id, run_id: "")
      assert RunStore.get_run_spec("") == nil
    end

    test "a run that saves a sandbox's work takes a place like any run: with none free it is held, and nothing is sent or recorded" do
      # Three idle sandboxes on a VM that takes two runs at once, and counts its places by the runs that are going.
      host_id = host!("linux", 2, 0, %{}, sandboxes: ["web-issue-2", "web-issue-3", "web-issue-4"], places_by_runs: true)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      ticket = fn n -> %{@ticket | issue_id: "issue-#{n}", identifier: "SY-#{n}"} end

      # The host takes two at once: the first two saves go, each in its ticket's own sandbox.
      assert Dispatcher.save_work(ticket.(2), host_id, run_id: "issue-2-save-1") == {:ok, "issue-2-save-1"}
      assert Dispatcher.save_work(ticket.(3), host_id, run_id: "issue-3-save-1") == {:ok, "issue-3-save-1"}
      assert_receive {CommandStream, :command, %{type: "run.start", run_id: "issue-2-save-1"}}
      assert_receive {CommandStream, :command, %{type: "run.start", run_id: "issue-3-save-1"}}

      assert Dispatcher.save_work(ticket.(4), host_id, run_id: "issue-4-save-1") == {:held, :no_free_slot}
      assert RunStore.get_run_spec("issue-4-save-1") == nil
      assert TicketEvents.query("issue-4", types: ["work.save_asked"]) == []
      refute_received {CommandStream, :command, _command}

      # One of them ended: its place is free for the third.
      :ok = Dispatcher.finish("issue-2-save-1")
      assert Dispatcher.save_work(ticket.(4), host_id, run_id: "issue-4-save-1") == {:ok, "issue-4-save-1"}

      # A host Symphony can't read, or does not have, has no place to give.
      unread = fn -> Dispatcher.save_work(ticket.(2), host_id, run_id: "issue-2-save-2") end
      assert run_store_table_unreadable(:symphony_infrastructure_hosts, unread) == {:held, :no_free_slot}
      assert Dispatcher.save_work(ticket.(2), "hst_gone", run_id: "issue-2-save-2") == {:held, :no_free_slot}

      # What else leaves a host no place holds it too, by the host's name: places kept for GitHub jobs, and low memory.
      kept = host!("linux", 2, 0, %{}, sandboxes: ["web-issue-2", "web-issue-3"], places_by_runs: true)
      {:ok, %{name: name}} = Infrastructure.change_host_limits(kept, %{"places" => 2, "tickets" => 2, "github_jobs" => 1, "kept_for_github" => 1})
      assert Dispatcher.save_work(ticket.(2), kept, run_id: "issue-2-save-3") == {:ok, "issue-2-save-3"}
      assert Dispatcher.save_work(ticket.(3), kept, run_id: "issue-3-save-3") == {:held, {:kept_for_github, name}}

      low = host!("linux", 2, 0, %{}, sandboxes: ["web-issue-2"], places_by_runs: true, memory_available_mb: 1000)
      {:ok, %{name: name}} = Infrastructure.change_host_limits(low, %{"places" => 2, "tickets" => 2, "heavy_steps" => 1, "place_reserve_mb" => 2048, "free_memory_floor_mb" => 0})
      assert Dispatcher.save_work(ticket.(2), low, run_id: "issue-2-save-4") == {:held, {:low_memory, name, 1000, 2048}}
    end

    test "starts the run from its base branch as origin has it now: the dispatch fetches it first", %{root: root, clone: clone} do
      seed = Path.join(root, "seed")
      File.write!(Path.join(seed, "README.md"), "moved\n")
      git!(seed, ["commit", "-q", "-am", "moved"])
      git!(seed, ["push", "-q", Path.join([root, "remotes", "acme/web.git"]), "main"])
      moved = rev_parse!(seed, "HEAD")
      refute rev_parse!(clone, "refs/remotes/origin/main") == moved

      host_id = host!("linux", 2, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      assert {:ok, "run-moved"} = Dispatcher.dispatch(@ticket, :implementation, run_id: "run-moved", prompt: "Fix it.")

      assert rev_parse!(clone, "refs/remotes/origin/main") == moved
      assert %{repo: %{base_commit: ^moved}} = RunStore.get_run_spec("run-moved")
    end

    test "names the image, the limits, the branch and the address it is given" do
      host_id = host!("linux", 2, 0, %{}, run_images: ["ghcr.io/symphony/sandbox:abc"])

      opts = [run_id: "run-1", image: "ghcr.io/symphony/sandbox:abc", limits: %{cpus: 4, memory_mb: 8192}, branch: "sy-1", symphony_url: "https://mac.tailnet:4000/"]
      assert Dispatcher.dispatch(@ticket, :rework, opts) == {:ok, "run-1"}

      spec = RunStore.get_run_spec("run-1")
      assert %{image: "ghcr.io/symphony/sandbox:abc", limits: %{cpus: 4, memory_mb: 8192}, host_id: ^host_id, kind: "rework"} = spec
      assert %{branch: "sy-1", git_url: "https://mac.tailnet:4000/run-api/run-1/git"} = spec.repo
    end

    test "an address of Symphony that is not HTTPS holds the run with why before it touches a clone, and nothing is kept or sent; HTTPS goes" do
      host_id = host!("linux", 2, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      host_agent = Application.get_env(:symphony_elixir, :host_agent)
      Application.put_env(:symphony_elixir, :host_agent, Keyword.put(host_agent, :url, "http://mac.example:4000/agent"))
      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}
      held = {:symphony_not_https, "http://mac.example:4000"}

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, held}
      # Checked first: a repository whose settings name no clone is held for the address, and no clone is made.
      assert Dispatcher.dispatch(%{@ticket | repo_key: "nope"}, :implementation, run_id: "run-1") == {:held, held}

      # The gate reads only the address its caller read for the poll, and never asks for one itself.
      assert Dispatcher.hold(@ticket) == nil
      assert Dispatcher.hold(@ticket, symphony_url: "http://mac.example:4000/agent") == held
      assert Dispatcher.hold(@ticket, symphony_url: nil) == nil
      # A repository it cannot read is no hold, whatever the address: its dispatch reports it.
      assert Dispatcher.hold(@ticket, base_commit: nil, symphony_url: "http://mac.example:4000/agent") == nil

      assert HostHold.reason(issue, "web", host_kinds: [:implementation], symphony_url: "http://mac.example:4000/agent") ==
               {"Symphony's configured address for hosts, http://mac.example:4000, is not https; a sandbox reaches Symphony only over HTTPS", :symphony_not_https}

      assert RunStore.get_run_spec("run-1") == nil
      assert RunStore.get_run_token_digest("run-1") == nil
      refute_received {CommandStream, :command, %{type: "run.start"}}

      Application.put_env(:symphony_elixir, :host_agent, Keyword.put(host_agent, :url, "https://mac.example/agent"))

      assert Dispatcher.hold(@ticket, symphony_url: "https://mac.example/agent") == nil
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert RunStore.get_run_spec("run-1").repo.git_url == "https://mac.example/run-api/run-1/git"
    end

    test "a run that names the Claude token is held while Claude is not connected or expired, before it touches a clone, and goes once connected" do
      host!("linux", 2, 0)
      :ok = Infrastructure.disconnect_claude()
      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}
      credentials = ["CLAUDE_CODE_OAUTH_TOKEN"]

      log =
        capture_log(fn ->
          options = [run_id: "run-1", credentials: credentials]
          assert Dispatcher.dispatch(@ticket, :implementation, options) == {:held, :claude_not_connected}
          held = Dispatcher.dispatch(%{@ticket | repo_key: "nope"}, :implementation, options)
          assert held == {:held, :claude_not_connected}
        end)

      assert Dispatcher.hold(@ticket) == :claude_not_connected
      assert Dispatcher.hold(@ticket, base_commit: nil) == nil

      assert HostHold.reason(issue, "web", host_kinds: [:implementation]) ==
               {"Claude is not connected, so Symphony has no token to hand to runs on hosts", :claude_not_connected}

      assert HostHold.describe(:claude_not_connected) =~ "Claude is not connected"
      assert RunStore.get_run_spec("run-1") == nil
      refute log =~ "sk-ant"

      # A token past its year holds them too.
      {:ok, %{connected: true}} = Infrastructure.put_claude_token("sk-ant-oat01-fake")
      expire_claude_token!()
      assert Dispatcher.hold(@ticket) == :claude_connection_expired
      held = Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", credentials: credentials)
      assert held == {:held, :claude_connection_expired}
      assert HostHold.describe(:claude_connection_expired) =~ "expired"

      {:ok, %{connected: true, expired: false}} = Infrastructure.put_claude_token("sk-ant-oat01-fake")
      assert Dispatcher.hold(@ticket) == nil
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", credentials: credentials) == {:ok, "run-1"}
      assert %{credentials: ^credentials} = RunStore.get_run_spec("run-1")
      refute RunStore.get_run_spec("run-1") |> Jason.encode!() |> String.contains?("sk-ant")
    end

    test "Symphony's address is read in a task of its own for a bounded time" do
      assert Dispatcher.read_symphony_url() == "https://symphony.test/agent"
      assert Dispatcher.read_symphony_url(resolve: fn -> "https://mac.example/agent" end) == "https://mac.example/agent"
      assert Dispatcher.read_symphony_url(resolve: fn -> nil end) == nil

      stuck = fn -> Process.sleep(:infinity) end
      {micros, read} = :timer.tc(fn -> Dispatcher.read_symphony_url(resolve: stuck, wait_ms: 50) end)
      assert read == nil
      assert micros < 1_000_000
    end

    @tag manifest: nil
    test "a repository without a manifest is held, and nothing is kept or sent" do
      _host_id = host!("linux", 2, 0)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, :no_manifest}
      assert Dispatcher.hold(@ticket) == :no_manifest
      assert RunStore.get_run_spec("run-1") == nil
      assert RunStore.get_run_token_digest("run-1") == nil
      assert TicketEvents.query(@issue_id, types: ["run.dispatched"]) == []
    end

    @tag manifest: {:yaml, "version: 6\nstatus: mapped\nservices: {}\napps: {}\n"}
    test "a repository whose manifest Symphony refuses is held with the loader's problems until the base moves", %{clone: clone, base_commit: base_commit} do
      _host_id = host!("linux", 2, 0)
      on_exit(fn -> :persistent_term.erase({Dispatcher, :manifest, clone}) end)

      assert {:held, {:invalid_manifest, problems}} = Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1")
      assert "#/services: Type mismatch. Expected Array but got Object." in problems
      assert "#/apps: Schema does not allow additional properties." in problems
      assert Dispatcher.hold(@ticket) == {:invalid_manifest, problems}
      assert RunStore.get_run_spec("run-1") == nil
      assert TicketEvents.query(@issue_id, types: ["run.dispatched"]) == []

      assert {reason, :invalid_manifest} = HostHold.reason(%Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}, "web")
      assert reason == "Symphony does not take the .symphony/manifest.yml on its repository's base branch: " <> Enum.join(problems, "; ")
      assert HostHold.describe({:invalid_manifest, problems}) == reason

      # A push to the base branch brings a manifest Symphony takes: the hold is gone.
      tree = manifest_tree!(clone, "version: 6\nstatus: empty\n")
      {moved, 0} = System.cmd("git", ["-C", clone, "commit-tree", tree, "-p", base_commit, "-m", "a manifest Symphony takes"], env: @git_env)
      git!(clone, ["update-ref", "refs/remotes/origin/main", String.trim(moved)])

      assert Dispatcher.hold(@ticket) == nil
    end

    test "the gate reads a base commit's manifest once, and reads again when the base moves", %{clone: clone, base_commit: base_commit} do
      _host_id = host!("linux", 2, 0)
      key = {Dispatcher, :manifest, clone}
      on_exit(fn -> :persistent_term.erase(key) end)

      assert Dispatcher.hold(@ticket) == nil
      assert {^base_commit, {:ok, %RepoManifest{}}} = :persistent_term.get(key)

      # The same commit is answered from memory, not read again.
      :persistent_term.put(key, {base_commit, {:held, :no_manifest}})
      assert Dispatcher.hold(@ticket) == :no_manifest

      # The base moves to a commit of an empty tree, which has no manifest.
      {moved, 0} = System.cmd("git", ["-C", clone, "commit-tree", @empty_tree, "-p", base_commit, "-m", "no manifest"], env: @git_env)
      moved = String.trim(moved)
      git!(clone, ["update-ref", "refs/remotes/origin/main", moved])
      :persistent_term.put(key, {base_commit, {:ok, :stale}})

      assert Dispatcher.hold(@ticket) == :no_manifest
      assert :persistent_term.get(key) == {moved, {:held, :no_manifest}}
    end

    @tag manifest: "symphony"
    test "a kind no host takes is held for a host of that kind" do
      _linux = host!("linux", 2, 0)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, :no_host}
      assert HostHold.describe(:no_host) == "no enrolled host takes its runs"
      assert Dispatcher.hold(@ticket) == {:no_host, :macos}
    end

    @tag manifest: "symphony"
    test "a macOS run names the runner tree and no image: the host VM's image plays its part" do
      host_id = host!("macos", 2, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert %{host_id: ^host_id, image: nil, runner_tree: runner_tree} = RunStore.get_run_spec("run-1")
      assert runner_tree == BuildInfo.runner_tree()
      assert_receive {CommandStream, :command, %{type: "run.start", runner: %{tree: ^runner_tree, platform: "darwin-arm64", sha256: digest}}}
      assert digest == sha256("runner darwin-arm64")
    end

    test "a run waits while Symphony does not hold the runner tarball of its host's platform, and needs no other", %{runners: runners} do
      host_id = host!("linux", 2, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      File.rm!(Path.join(runners, RunnerTarball.file_name(BuildInfo.runner_tree(), "linux-arm64")))

      # The runner folder is configured, as a release's is: Symphony builds none into it.
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, {:no_runner, "linux-arm64", :not_buildable}}
      assert Dispatcher.hold(@ticket) == {:no_runner, "linux-arm64", :not_buildable}
      assert RunStore.get_run_spec("run-1") == nil
      refute_received {CommandStream, :command, %{type: "run.start"}}

      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}
      assert HostHold.reason(issue, "web", host_kinds: [:implementation]) == {"This Symphony build has no runner for Linux (ARM). Update Symphony", :no_runner}

      # A linux-amd64 host's run needs only its own tarball.
      File.rm!(Path.join(runners, RunnerTarball.file_name(BuildInfo.runner_tree(), "linux-amd64")))
      File.write!(Path.join(runners, RunnerTarball.file_name(BuildInfo.runner_tree(), "linux-arm64")), "runner linux-arm64")
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-2") == {:ok, "run-2"}
      assert_receive {CommandStream, :command, %{type: "run.start", runner: %{platform: "linux-arm64"}}}
    end

    test "from a source checkout, a run waits while Symphony builds the runner of its host's platform", %{root: root} do
      host_id = host!("linux", 2, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      # A checkout whose build script holds until the test lets it fail; no runner folder configured.
      checkout = Path.join(root, "checkout")
      script = Path.join(checkout, "scripts/build-runner.sh")
      File.mkdir_p!(Path.dirname(script))
      File.write!(script, "#!/bin/sh\nwhile [ ! -f \"$(dirname \"$0\")/go\" ]; do sleep 0.02; done\necho 'docker: Cannot connect to the Docker daemon'\nexit 1\n")
      File.chmod!(script, 0o755)
      Application.put_env(:symphony_elixir, :host_agent, Keyword.delete(Application.get_env(:symphony_elixir, :host_agent), :runner_dir))
      test = self()
      start_supervised!({RunnerBuild, checkout: checkout, notify: fn -> send(test, :dispatch_cycle) end})
      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}

      assert {:held, {:no_runner, "linux-arm64", {:building, since}}} = Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1")
      assert Dispatcher.hold(@ticket) == {:no_runner, "linux-arm64", {:building, since}}

      assert HostHold.reason(issue, "web", host_kinds: [:implementation]) ==
               {"Symphony is building the Linux (ARM) runner for this version · since #{Situation.clock(since)}", :runner_building}

      File.write!(Path.join(checkout, "scripts/go"), "")
      assert_receive :dispatch_cycle
      assert {:no_runner, "linux-arm64", {:failed, "Docker isn't running on this Mac", retry_at}} = Dispatcher.hold(@ticket)

      assert HostHold.reason(issue, "web", host_kinds: [:implementation]) ==
               {"Symphony couldn't build the Linux (ARM) runner: Docker isn't running on this Mac. It tries again at #{Situation.clock(retry_at)}", :runner_build_failed}

      refute_received {CommandStream, :command, %{type: "run.start"}}

      # A builder that did not answer in time, and a build the checkout's uncommitted changes failed.
      assert HostHold.describe({:no_runner, "linux-amd64", {:building, nil}}) == "Symphony is building the Linux runner for this version"

      assert HostHold.describe({:no_runner, "darwin-arm64", {:failed, "the source checkout has uncommitted changes", nil}}) ==
               "Symphony couldn't build the macOS runner: the source checkout has uncommitted changes. It tries again once they're committed"
    end

    test "a run waits while its host reports no platform" do
      _host_id = host!("linux", 2, 0, %{}, platform: nil)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, :no_platform}
      assert Dispatcher.hold(@ticket) == :no_platform
      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}
      assert HostHold.reason(issue, "web", host_kinds: [:implementation]) == {"its host reports no platform to fetch the runner for", :no_platform}
    end

    test "a run waits until its host reports the pinned Claude Code ready, with what the host said as the reason" do
      version = Release.version()
      host_id = host!("linux", 2, 0, %{}, claude_code: nil)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}
      reason = fn -> HostHold.reason(issue, "web", host_kinds: [:implementation]) end

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, {:no_claude_code, nil}}
      assert Dispatcher.hold(@ticket) == {:no_claude_code, nil}
      assert reason.() == {"its host has not fetched Claude Code #{version} yet", :no_claude_code}

      # Another version, ready or not, is not the pinned one.
      report_facts!(host_id, claude_code: %{version: "1.0.0", state: "ready"})
      assert reason.() == {"its host has not fetched Claude Code #{version} yet", :no_claude_code}

      report_facts!(host_id, claude_code: %{version: version, state: "fetching"})
      assert Dispatcher.hold(@ticket) == {:no_claude_code, %{"version" => version, "state" => "fetching"}}
      assert reason.() == {"its host is fetching Claude Code #{version}", :no_claude_code}

      retrying = %{version: version, state: "retrying", error: "GET claude: 503 Service Unavailable", next_attempt_at: "2026-12-08T10:00:30Z"}
      report_facts!(host_id, claude_code: retrying)
      at = SymphonyElixir.Situation.clock(~U[2026-12-08 10:00:30Z])
      assert reason.() == {"its host could not fetch Claude Code #{version} (GET claude: 503 Service Unavailable) and tries again at #{at}", :no_claude_code}

      report_facts!(host_id, claude_code: %{version: version, state: "retrying", next_attempt_at: "soon"})
      assert reason.() == {"its host could not fetch Claude Code #{version} and tries again", :no_claude_code}

      report_facts!(host_id, claude_code: %{version: version, state: "mismatch", error: "the download's SHA-256 is not the one given"})
      assert reason.() == {"Claude Code #{version} from Anthropic does not match the checksum Symphony pins", :claude_code_mismatch}
      refute_received {CommandStream, :command, %{type: "run.start"}}

      # The hold lifts at the report that says it is ready.
      report_facts!(host_id, claude_code: %{version: version, state: "ready"})
      assert Dispatcher.hold(@ticket) == nil
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert_receive {CommandStream, :command, %{type: "run.start", claude_code: %{platform: "linux-arm64"}}}
    end

    test "a Linux run waits for an image pull credential, even on a host that reported holding the image" do
      # The host's report lists the run image, but it prunes images: its report may be stale.
      host_id = host!("linux", 2, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      drop_pull_credential!()

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, :no_pull_credential}
      assert Dispatcher.hold(@ticket) == :no_pull_credential
      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}

      assert HostHold.reason(issue, "web", host_kinds: [:implementation]) ==
               {"Symphony can't pull the run image", :no_pull_credential}

      refute_received {CommandStream, :command, %{type: "run.start"}}

      assert :ok = Infrastructure.put_image_pull_credential("puller", "fake-pull-token")
      assert Dispatcher.hold(@ticket) == nil
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert_receive {CommandStream, :command, %{type: "run.start"} = start}
      refute start |> inspect(limit: :infinity, printable_limit: :infinity) |> String.contains?("fake-pull-token")
    end

    test "a pull credential whose value the secret store no longer holds holds the run, never sends it" do
      host_id = host!("linux", 2, 0, %{}, run_images: [])
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      [secret] = pull_credential_records()
      :ok = SymphonyElixir.Infrastructure.Secrets.Store.delete(secret.id)

      assert Dispatcher.hold(@ticket) == :no_pull_credential
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, :no_pull_credential}
      refute_received {CommandStream, :command, %{type: "run.start"}}
    end

    test "a secret store that can't be read holds the run and says so" do
      host_id = host!("linux", 2, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      SymphonyElixir.TestSupport.unreadable_secrets!()

      assert Dispatcher.hold(@ticket) == {:pull_credential_unreadable, "Symphony can't read its saved secrets."}
      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}

      assert HostHold.reason(issue, "web", host_kinds: [:implementation]) ==
               {"Symphony can't pull the run image: Symphony can't read its saved secrets.", :pull_credential_unreadable}
    end

    @tag manifest: "symphony"
    test "a macOS run needs no image pull credential" do
      host_id = host!("macos", 2, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      drop_pull_credential!()

      assert Dispatcher.hold(@ticket) == nil
    end

    test "a run that needs a pull waits while ghcr refused the credential, and goes once a person replaces it" do
      host_id = host!("linux", 2, 0, %{}, run_images: [])
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      ticket = %{repo_key: "web", issue_id: @issue_id}
      placed = %{run_id: "run-0", host_id: host_id, ticket: ticket, image: BuildInfo.run_image()}
      :ok = RunStore.put_run_spec("run-0", placed)
      assert :ok = Infrastructure.put_image_pull_credential("puller", "fake-pull-token")
      {:ok, %{"set_at" => set_at}} = Infrastructure.image_pull_credential(host_id, "run-0")
      assert :ok = Infrastructure.refuse_image_pull_credential(host_id, "run-0", set_at)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, :pull_credential_refused}
      assert Dispatcher.hold(@ticket) == :pull_credential_refused
      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}

      assert HostHold.reason(issue, "web", host_kinds: [:implementation]) ==
               {"ghcr.io refused the image pull credential; replace it in Settings › Infrastructure › Run image", :pull_credential_refused}

      refute_received {CommandStream, :command, %{type: "run.start"}}

      assert :ok = Infrastructure.put_image_pull_credential("puller", "fake-new-token")
      assert Dispatcher.hold(@ticket) == nil
    end

    test "a kind whose hosts are all full is held for a slot" do
      _full = host!("linux", 1, 1)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, :no_free_slot}
      assert Dispatcher.hold(@ticket) == :no_free_slot
    end

    test "a run on a host whose places a person set may use every core and the memory the host has for sandboxes, its reserve kept" do
      host_id = host!("linux", 2, 0, %{}, machine: %{vcpu: 6, ram_gb: 10})
      limits = %{"places" => 3, "tickets" => 2, "github_jobs" => 2, "kept_for_github" => 1, "place_reserve_mb" => 2048, "place_max_mb" => 4096, "free_memory_floor_mb" => 1024}
      {:ok, _host} = Infrastructure.change_host_limits(host_id, limits)
      {:ok, _pending} = CommandStream.connect(host_id, nil)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert_receive {CommandStream, :command, %{type: "run.start", spec: spec, vm_limits: %{"tickets" => 2, "work_room_mb" => work_room_mb}}}
      # 10 GB, less 1 GB for the system and the 1 GB kept free: what the runs and GitHub jobs share.
      assert work_room_mb == 10_240 - 1024 - 1024
      # For an agent whose jobs do not share it: less the reserve of the place kept for GitHub too.
      assert spec.limits == %{cpus: 6, memory_mb: 10_240 - 1024 - 1024 - 2048, memory_reservation_mb: 2048}
    end

    test "a run on a host too small for more than its reserve gets its reserve, and one whose host said no size the most a place may use" do
      small = host!("linux", 2, 0, %{}, machine: %{vcpu: 2, ram_gb: 4})
      limits = %{"places" => 2, "tickets" => 1, "github_jobs" => 1, "kept_for_github" => 1, "place_reserve_mb" => 2048, "place_max_mb" => 3000}
      {:ok, _host} = Infrastructure.change_host_limits(small, limits)
      {:ok, _pending} = CommandStream.connect(small, nil)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert_receive {CommandStream, :command, %{type: "run.start", spec: %{limits: limits}}}
      assert limits == %{cpus: 2, memory_mb: 2048, memory_reservation_mb: 2048}
    end

    test "a run on a host that said nothing of its size gets the most a place may use, on the agent's CPUs" do
      host_id = host!("linux", 2, 0)
      {:ok, _host} = Infrastructure.change_host_limits(host_id, %{"place_max_mb" => 5000, "place_reserve_mb" => 1500})
      {:ok, _pending} = CommandStream.connect(host_id, nil)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert_receive {CommandStream, :command, %{type: "run.start", spec: %{limits: limits}}}
      assert limits == %{cpus: 2, memory_mb: 5000, memory_reservation_mb: 1500}
    end

    test "a host whose free places are kept for GitHub holds the run, saying so" do
      host_id = host!("linux", 1, 0)
      {:ok, _host} = Infrastructure.change_host_limits(host_id, %{"github_jobs" => 1, "kept_for_github" => 1})

      assert {:held, {:kept_for_github, _host_name}} = Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1")
      assert {:kept_for_github, _host_name} = Dispatcher.hold(@ticket)
    end

    test "a ticket that can go is not held; one whose repository names no clone is held, never dispatched", %{root: root} do
      _host_id = host!("linux", 2, 0)

      assert Dispatcher.hold(@ticket) == nil
      assert Dispatcher.hold(%{@ticket | repo_key: "nope"}) == :no_clone
      assert Dispatcher.dispatch(%{@ticket | repo_key: "nope"}, :implementation, run_id: "run-1") == {:held, :no_clone}

      # A repository whose workspaces its hooks make names no clone of Symphony's.
      write_symphony!(root, "  - key: hooks\n    route: {projects: [hooks]}\n")
      hooks = %{@ticket | repo_key: "hooks"}
      assert Dispatcher.hold(hooks) == :no_clone

      assert HostHold.reason(%Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}, "hooks") ==
               {"its repository names no clone on this Mac for runs on hosts (workspace.source or workspace.repo)", :no_clone}

      assert RunStore.get_run_spec("run-1") == nil
    end

    test "a checkout workspace.repo names that is not on this Mac holds the run, naming it, and loses none", %{root: root} do
      _host_id = host!("linux", 2, 0)
      absent = Path.join(root, "absent")
      write_symphony!(root, "  - key: absent\n    route: {projects: [absent]}\n    workspace: {repo: #{absent}}\n")
      :ok = put_ticket_record("issue-absent", "absent")
      ticket = %{repo_key: "absent", issue_id: "issue-absent", identifier: "SY-3"}
      missing = {:clone_missing, absent, "it is not a git checkout"}

      assert Dispatcher.hold(ticket) == missing
      assert Dispatcher.dispatch(ticket, :implementation, run_id: "run-absent") == {:held, missing}
      assert Dispatcher.base_commit("absent") == {:error, missing}
      assert RunStore.get_run_spec("run-absent") == nil

      assert HostHold.reason(%Issue{id: "issue-absent", identifier: "SY-3", title: "Fix it", state: "Todo"}, "absent") ==
               {"its repository's clone #{absent} is not on this Mac: it is not a git checkout", :clone_missing}

      # The checkout is made: the run goes.
      git!(root, ["clone", "-q", Path.join([root, "remotes", "acme/web.git"]), absent])
      assert Dispatcher.hold(ticket) == nil
    end

    test "the gate never makes Symphony's own clone: it holds the run while the poll's read or the dispatch makes it", %{clone: clone, base_commit: base_commit} do
      host_id = host!("linux", 2, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      File.rm_rf!(clone)
      cloning = {:clone_missing, clone, "Symphony is cloning it"}

      # The gate, as the orchestrator reads it, runs no git: the clone stays missing.
      assert Dispatcher.hold(@ticket) == cloning
      assert Dispatcher.hold(@ticket, kind: :qa) == cloning
      refute File.exists?(clone)

      assert HostHold.reason(%Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}, "web") ==
               {"its repository's clone #{clone} is not on this Mac: Symphony is cloning it", :clone_missing}

      # The poll task's read of the base commit makes it.
      assert Dispatcher.base_commit("web") == {:ok, base_commit}
      assert Dispatcher.hold(@ticket) == nil

      # So does a dispatch, which runs in the run's own task.
      File.rm_rf!(clone)
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert File.dir?(Path.join(clone, ".git"))
    end

    test "the poll reads every repository's base commit at once, and a clone stuck on its lock delays none of the others",
         %{root: root, base_commit: base_commit} do
      remotes = Path.join(root, "remotes")
      git!(root, ["clone", "-q", "--bare", Path.join(remotes, "acme/web.git"), Path.join(remotes, "acme/api.git")])
      write_symphony!(root, "  - key: api\n    route: {projects: [api]}\n    workspace: {source: git@github.com:acme/api.git}\n")
      api_clone = Path.join([root, "clones", "acme/api"])

      # Another clone of api holds its lock.
      {resource, _requester} = ManagedClone.lock_id(api_clone)
      parent = self()

      holder =
        spawn(fn ->
          true = :global.set_lock({resource, self()}, [node()])
          send(parent, :locked)
          receive do: (:release -> :ok)
        end)

      assert_receive :locked
      on_exit(fn -> send(holder, :release) end)

      {micros, base_commits} = :timer.tc(fn -> Dispatcher.read_base_commits(["web", "api", "nope"], wait_ms: 500) end)

      assert base_commits == %{"web" => base_commit, "api" => nil, "nope" => nil}
      assert micros < 2_000_000
      assert Dispatcher.hold(%{@ticket | repo_key: "api"}) == {:clone_missing, api_clone, "Symphony is cloning it"}

      # The clone goes on in its own task once the lock is free.
      send(holder, :release)
      assert SymphonyElixir.TestSupport.eventually(fn -> File.dir?(Path.join(api_clone, ".git")) end, 15_000)
    end

    test "a repository named by its own checkout (workspace.repo) is dispatched from it", %{root: root, base_commit: base_commit} do
      host_id = host!("linux", 2, 0)
      own = Path.join(root, "own")
      git!(root, ["clone", "-q", Path.join([root, "remotes", "acme/web.git"]), own])
      write_symphony!(root, "  - key: own\n    route: {projects: [own]}\n    workspace: {repo: #{own}}\n")
      :ok = put_ticket_record("issue-own", "own")
      ticket = %{repo_key: "own", issue_id: "issue-own", identifier: "SY-2"}

      assert Dispatcher.hold(ticket) == nil
      assert Dispatcher.base_commit("own") == {:ok, base_commit}
      assert Dispatcher.dispatch(ticket, :implementation, run_id: "run-own") == {:ok, "run-own"}
      assert %{host_id: ^host_id, repo: %{base_commit: ^base_commit}} = RunStore.get_run_spec("run-own")
    end

    test "a host whose agent declined a start permanently takes no run: the ticket is held naming it, until its agent restarts" do
      host_id = host!("linux", 2, 0)
      [%{name: name}] = Infrastructure.list_hosts()
      :ok = Infrastructure.refuse_run_starts(host_id, "run-0", nil, "this host has no runner cache")

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, {:start_refused, name, "this host has no runner cache"}}
      assert Dispatcher.hold(@ticket) == {:start_refused, name, "this host has no runner cache"}

      assert HostHold.reason(%Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}, "web") ==
               {"host #{name} refuses its runs: this host has no runner cache", :start_refused}

      report_facts!(host_id, agent_started_at: "2026-12-08T10:00:00Z")
      assert Dispatcher.hold(@ticket) == nil
    end

    test "a host VM a person stopped takes no run: the ticket is held naming who stopped it" do
      host_id = host!("linux", 2, 0)
      [%{name: name}] = Infrastructure.list_hosts()
      stop = fn -> with {:ok, host} <- Store.update(Host, host_id, %{stopped_by: %{"by" => "Tony"}}, DateTime.utc_now()), do: {:ok, host, []} end
      {:ok, _host, []} = Store.write(stop)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, {:host_stopped, name, "Tony"}}

      assert HostHold.reason(%Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}, "web") ==
               {"host #{name} is stopped, by Tony", :host_stopped}
    end

    test "a host VM that takes a new size takes no run until it has it: the ticket is held naming the host" do
      host_id = host!("linux", 2, 0)
      [%{name: name}] = Infrastructure.list_hosts()
      resize = fn change -> with {:ok, host} <- Store.update(Host, host_id, %{vm_size_change: change}, DateTime.utc_now()), do: {:ok, host, []} end
      {:ok, _host, []} = Store.write(fn -> resize.(%{"wanted" => %{"memory_gb" => 13}}) end)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, {:host_resizing, name}}

      assert HostHold.reason(%Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}, "web") ==
               {"host #{name} takes no new run until it has its new size, once the runs on it end", :host_resizing}

      {:ok, _host, []} = Store.write(fn -> resize.(nil) end)
      assert Dispatcher.hold(@ticket) == nil
    end

    test "the gate reads the manifest at the base commit its caller read for the poll, and none read is no hold", %{clone: clone, base_commit: base_commit} do
      _host_id = host!("linux", 2, 0)
      on_exit(fn -> :persistent_term.erase({Dispatcher, :manifest, clone}) end)
      assert Dispatcher.base_commit("web") == {:ok, base_commit}
      assert Dispatcher.base_commit("nope") == {:error, :no_clone}

      # A commit of an empty tree has no manifest: the gate reads the commit it is given, not the clone's base.
      {bare, 0} = System.cmd("git", ["-C", clone, "commit-tree", @empty_tree, "-p", base_commit, "-m", "no manifest"], env: @git_env)
      assert Dispatcher.hold(@ticket, base_commit: String.trim(bare)) == :no_manifest
      assert Dispatcher.hold(@ticket, base_commit: base_commit) == nil
      assert Dispatcher.hold(@ticket, base_commit: nil) == nil

      assert HostHold.reason(%Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}, "web", base_commit: String.trim(bare)) ==
               {"its repository has no .symphony/manifest.yml", :no_manifest}
    end

    test "the base branch the clone fetched comes first, then its local branch, and none is an error", %{clone: clone, base_commit: base_commit} do
      git!(clone, ["update-ref", "-d", "refs/remotes/origin/main"])
      assert Dispatcher.base_commit("web") == {:ok, base_commit}

      git!(clone, ["update-ref", "-d", "refs/heads/main"])
      assert Dispatcher.base_commit("web") == {:error, {:no_base_commit, "main"}}
    end

    test "a run the ledger cannot record is taken back: no spec, no token, no slot held" do
      host_id = host!("linux", 1, 0)
      table = :symphony_run_store_ticket_events
      on_exit(fn -> :mnesia.change_table_access_mode(table, :read_write) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_only)

      assert {:error, _reason} = Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1")

      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_write)
      assert RunStore.get_run_spec("run-1") == nil
      assert RunStore.get_run_token_digest("run-1") == nil
      assert Placement.pick(%{@ticket | issue_id: "issue-2"}, :linux) == {:ok, host_id}
    end

    test "a pull request's run goes on its head branch to the roomiest host, never back to its last, and its sandbox is removed once it ended",
         %{root: root, clone: clone} do
      full = host!("linux", 1, 0)
      roomy = host!("linux", 3, 0)
      ledger = %{repo_key: "web", issue_id: "pr:web:7", identifier: "PR-7"}
      head_sha = pull_request_head!(root, "fix-it")
      subject = {:pull_request, %{repository: "acme/web", number: 7, head_sha: head_sha}}
      {:ok, _pending} = CommandStream.connect(roomy, nil)
      # A run.dispatched on its ledger names the full host: a ticket would go back there, a pull request's run does not.
      {:ok, _event} = TicketEvents.record("web", "pr:web:7", "run.dispatched", %{run_id: "pr-web-7-0", host_id: full, kind: "implementation"}, run_id: "pr-web-7-0")

      assert Dispatcher.hold(ledger, subject: subject) == nil
      assert Dispatcher.dispatch(ledger, :implementation, run_id: "pr-web-7-1", subject: subject, branch: "fix-it") == {:ok, "pr-web-7-1"}

      assert_receive {CommandStream, :command, %{type: "run.start", run_id: "pr-web-7-1", spec: spec}}
      assert %{host_id: ^roomy, subject: %{type: "pull_request", repository: "acme/web", number: 7}, repo: %{branch: "fix-it"}} = spec
      assert RunSpec.subject(spec) == subject

      # The runner clones Symphony's clone and checks out the head branch as `origin` has it: the
      # pull request's head, never the base.
      work = Path.join(root, "runner-clone")
      git!(root, ["clone", "-q", clone, work])
      assert rev_parse!(work, "refs/remotes/origin/fix-it") == head_sha
      refute head_sha == spec.repo.base_commit

      assert Dispatcher.remove_pull_request_sandbox(spec) == :ok
      assert_receive {CommandStream, :command, %{type: "run.stop", run_id: "pr-web-7-1"}}
      assert_receive {CommandStream, :command, %{type: "run.remove", run_id: "pr-web-7-1"}}
      assert [%{payload: %{run_id: "pr-web-7-1", host_id: ^roomy}}] = TicketEvents.query("pr:web:7", types: ["run.removed"])
      assert RunStore.get_run_spec("pr-web-7-1") == nil
      assert Dispatcher.remove_pull_request_sandbox(%{spec | host_id: nil}) == :ok
    end

    test "a pull request's run whose head the clone cannot get, or whose head moved, or that names no head branch, is not dispatched",
         %{root: root} do
      host_id = host!("linux", 3, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      ledger = %{repo_key: "web", issue_id: "pr:web:8", identifier: "PR-8"}
      head_sha = pull_request_head!(root, "moved")
      subject = fn sha -> {:pull_request, %{repository: "acme/web", number: 8, head_sha: sha}} end
      stale = String.duplicate("a", 40)

      assert {:error, {:pull_request_head_unreachable, "gone", output}} =
               Dispatcher.dispatch(ledger, :implementation, run_id: "pr-web-8-1", subject: subject.(stale), branch: "gone")

      assert output =~ "gone"

      assert Dispatcher.dispatch(ledger, :implementation, run_id: "pr-web-8-2", subject: subject.(stale), branch: "moved") ==
               {:error, {:pull_request_head_moved, "moved", stale, head_sha}}

      unnamed = Dispatcher.dispatch(ledger, :implementation, run_id: "pr-web-8-3", subject: subject.(head_sha))
      assert unnamed == {:error, :pull_request_head_unnamed}
      refute_received {CommandStream, :command, %{type: "run.start"}}
      assert RunStore.get_run_spec("pr-web-8-2") == nil
    end

    test "a pull request's head reaches a person's checkout through Symphony's own ref, never past their worktree or their commits",
         %{root: root} do
      host_id = host!("linux", 3, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      own = Path.join(root, "own")
      git!(root, ["clone", "-q", Path.join([root, "remotes", "acme/web.git"]), own])
      write_symphony!(root, "  - key: own\n    route: {projects: [own]}\n    workspace: {repo: #{own}}\n")
      ledger = %{repo_key: "own", issue_id: "pr:own:7", identifier: "PR-7"}
      head_sha = pull_request_head!(root, "fix-it")
      subject = {:pull_request, %{repository: "acme/web", number: 7, head_sha: head_sha}}

      # The person has the branch checked out in a worktree of their own: nothing is written into it.
      git!(own, ["branch", "fix-it", "main"])
      persons = Path.join(root, "persons-fix-it")
      git!(own, ["worktree", "add", "-q", persons, "fix-it"])
      base = rev_parse!(own, "refs/heads/fix-it")

      assert {:error, {:pull_request_branch_checked_out, "fix-it", [_worktree]}} =
               Dispatcher.dispatch(ledger, :implementation, run_id: "pr-1", subject: subject, branch: "fix-it")

      assert rev_parse!(own, "refs/heads/fix-it") == base
      assert rev_parse!(own, "refs/symphony/pull-heads/fix-it") == head_sha
      assert git_output!(persons, ["branch", "--show-current"]) == "fix-it"

      # Not checked out, and behind the head: it moves to it, and the run goes.
      git!(own, ["worktree", "remove", "--force", persons])
      assert Dispatcher.dispatch(ledger, :implementation, run_id: "pr-2", subject: subject, branch: "fix-it") == {:ok, "pr-2"}
      assert rev_parse!(own, "refs/heads/fix-it") == head_sha

      # A commit of the person's that GitHub's head does not hold is never dropped.
      git!(own, ["update-ref", "refs/heads/fix-it", base])
      seed = Path.join(root, "seed")
      git!(seed, ["checkout", "-q", "-B", "mine", "main"])
      File.write!(Path.join(seed, "mine.txt"), "mine\n")
      git!(seed, ["add", "."])
      git!(seed, ["commit", "-q", "-m", "mine"])
      git!(seed, ["push", "-q", own, "HEAD:refs/heads/fix-it", "-f"])
      git!(seed, ["checkout", "-q", "main"])
      mine = rev_parse!(seed, "mine")

      assert Dispatcher.dispatch(ledger, :implementation, run_id: "pr-3", subject: subject, branch: "fix-it") ==
               {:error, {:pull_request_branch_apart, "fix-it", mine, head_sha}}

      assert rev_parse!(own, "refs/heads/fix-it") == mine
    end

    test "a force-pushed pull request's head replaces its branch in Symphony's own clone", %{root: root, clone: clone} do
      host_id = host!("linux", 3, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      ledger = %{repo_key: "web", issue_id: "pr:web:9", identifier: "PR-9"}
      old = ticket_branch!(root, clone, "force", &File.write!(Path.join(&1, "old.txt"), "old\n"))
      head_sha = pull_request_head!(root, "force")
      subject = {:pull_request, %{repository: "acme/web", number: 9, head_sha: head_sha}}

      assert Dispatcher.dispatch(ledger, :implementation, run_id: "pr-9", subject: subject, branch: "force") == {:ok, "pr-9"}
      assert rev_parse!(clone, "refs/heads/force") == head_sha
      refute old == head_sha

      # A pull request whose head the caller did not read runs on the head GitHub has.
      unread = {:pull_request, %{repository: "acme/web", number: 9, head_sha: nil}}
      assert Dispatcher.dispatch(ledger, :implementation, run_id: "pr-10", subject: unread, branch: "force") == {:ok, "pr-10"}
    end

    test "a ticket's run starts from its branch as GitHub moved it past the clone, detaching the Mac's workspace of it",
         %{root: root, clone: clone} do
      host_id = host!("linux", 3, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      origin = Path.join([root, "remotes", "acme/web.git"])
      # An earlier run pushed the ticket's branch through the clone to GitHub.
      pushed = ticket_branch!(root, clone, "auto/SY-1", &File.write!(Path.join(&1, "work.txt"), "work\n"))
      git!(clone, ["push", "-q", origin, "auto/SY-1"])
      # The Mac's Code Review workspace of the ticket has the branch checked out.
      review = Path.join([root, "workspaces", "web", "issue-1"])
      git!(clone, ["worktree", "add", "-q", review, "auto/SY-1"])
      # Another ticket's workspace, whose branch starts with this one's name, keeps its branch.
      other = Path.join([root, "workspaces", "web", "issue-11"])
      git!(clone, ["worktree", "add", "-q", "-b", "auto/SY-11", other, "main"])
      # GitHub's Update branch merged the base in, on GitHub only.
      updated = origin_commit!(root, "auto/SY-1", "update.txt")
      assert rev_parse!(clone, "refs/heads/auto/SY-1") == pushed

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert_receive {CommandStream, :command, %{type: "run.start", run_id: "run-1", spec: spec}}
      assert rev_parse!(clone, "refs/heads/auto/SY-1") == updated
      refute updated == pushed
      assert spec.repo.branch == "auto/SY-1"
      assert git_output!(review, ["branch", "--show-current"]) == ""
      assert rev_parse!(review, "HEAD") == pushed
      assert git_output!(other, ["branch", "--show-current"]) == "auto/SY-11"

      # The next run finds the clone level with GitHub; a clone that lost the branch gets GitHub's.
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-2") == {:ok, "run-2"}
      assert rev_parse!(clone, "refs/heads/auto/SY-1") == updated
      git!(clone, ["update-ref", "-d", "refs/heads/auto/SY-1"])
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-3") == {:ok, "run-3"}
      assert rev_parse!(clone, "refs/heads/auto/SY-1") == updated
    end

    test "a ticket's branch Symphony's own clone holds apart from GitHub's moves to GitHub's; one a person's worktree has checked out stays, recorded",
         %{root: root, clone: clone} do
      host_id = host!("linux", 3, 0)
      {:ok, _pending} = CommandStream.connect(host_id, nil)
      origin = Path.join([root, "remotes", "acme/web.git"])
      on_github = ticket_branch!(root, clone, "auto/SY-1", &File.write!(Path.join(&1, "work.txt"), "work\n"))
      git!(clone, ["push", "-q", origin, "auto/SY-1"])
      git!(clone, ["update-ref", "-d", "refs/heads/auto/SY-1"])
      apart = ticket_branch!(root, clone, "auto/SY-1", &File.write!(Path.join(&1, "more.txt"), "more\n"))

      refute apart == on_github
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert rev_parse!(clone, "refs/heads/auto/SY-1") == on_github
      assert [%{run_id: "run-1", payload: %{text: moved}}] = TicketEvents.query(@issue_id, types: ["note"], limit: :all)
      assert moved =~ "from #{apart} to GitHub's head #{on_github}"

      # A person's worktree outside the workspace root has the branch, which GitHub moved on.
      git!(clone, ["update-ref", "refs/heads/auto/SY-1", on_github])
      persons = Path.join(root, "persons-worktree")
      git!(clone, ["worktree", "add", "-q", persons, "auto/SY-1"])
      _updated = origin_commit!(root, "auto/SY-1", "update.txt")

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-2") == {:ok, "run-2"}
      assert rev_parse!(clone, "refs/heads/auto/SY-1") == on_github
      assert git_output!(persons, ["branch", "--show-current"]) == "auto/SY-1"
      assert [_moved, %{run_id: "run-2", payload: %{text: kept}}] = TicketEvents.query(@issue_id, types: ["note"], limit: :all)
      # Git names the folder by its real path (macOS's temp folder is a link).
      assert kept =~ "a person's worktree has it checked out (#{git_output!(persons, ["rev-parse", "--show-toplevel"])})"
    end

    test "no address a host can reach Symphony at is an error" do
      _host_id = host!("linux", 2, 0)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", symphony_url: "") == {:error, :no_agent_url}
    end
  end

  describe "stop, removal and finish" do
    setup do
      host_id = host!("linux", 1, 0)
      {:ok, "run-1"} = Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1")
      assert {:ok, [%{type: "run.start", run_id: "run-1"}]} = CommandStream.connect(host_id, nil)
      %{host_id: host_id}
    end

    test "stop sends run.stop and keeps the sandbox, the token and the spec" do
      assert Dispatcher.stop("run-1") == :ok

      assert_receive {CommandStream, :command, %{type: "run.stop", run_id: "run-1"}}
      refute_receive {CommandStream, :command, %{type: "run.remove"}}
      assert is_binary(RunStore.get_run_token_digest("run-1"))
    end

    test "a run's sandbox removal sends stop then remove, revokes the token, frees the slot and serves no more secrets", %{host_id: host_id} do
      other = %{@ticket | issue_id: "issue-2", identifier: "SY-2"}
      {:ok, _secret_id} = Infrastructure.put_secret("application_secret", "web/DATABASE_URL", "test-database-url")
      :ok = RunStore.put_run_reports("run-1", %{applied_through: 1, repo_key: "web", issue_id: @issue_id})
      assert Placement.pick(other, :linux) == {:error, :no_free_slot}
      assert {:ok, "test-database-url"} = Infrastructure.run_secret(host_id, "run-1", "DATABASE_URL")

      run = %{run_id: "run-1", host_id: host_id}
      assert Dispatcher.remove_run_sandbox(%{repo_key: "web", issue_id: @issue_id}, run, reason: :start_over) == :ok

      assert_receive {CommandStream, :command, %{type: "run.stop", run_id: "run-1", id: stop_id}}
      assert_receive {CommandStream, :command, %{type: "run.remove", run_id: "run-1", id: remove_id}}
      assert stop_id < remove_id
      assert RunStore.get_run_token_digest("run-1") == nil
      assert RunStore.get_run_spec("run-1") == nil
      assert RunStore.get_run_reports("run-1") == nil
      assert Placement.pick(other, :linux) == {:ok, host_id}
      assert Infrastructure.run_secret(host_id, "run-1", "DATABASE_URL") == {:error, :not_found}
      assert [%{payload: %{run_id: "run-1", host_id: ^host_id, reason: "start_over"}}] = TicketEvents.query(@issue_id, types: ["run.removed"])
      assert Placement.sandbox(@issue_id) == nil
    end

    test "a ticket's stop sends run.stop to its runs on hosts only, and none is :ok", %{host_id: host_id} do
      :ok = RunStore.put_run_spec("run-other", %{run_id: "run-other", host_id: host_id, ticket: %{repo_key: "web", issue_id: "issue-2"}})

      assert Dispatcher.stop_ticket(%{issue_id: @issue_id, identifier: "SY-1"}) == :ok
      assert_receive {CommandStream, :command, %{type: "run.stop", run_id: "run-1"}}
      refute_receive {CommandStream, :command, %{type: "run.stop", run_id: "run-other"}}
      assert is_binary(RunStore.get_run_token_digest("run-1"))

      assert Dispatcher.stop_ticket(%{issue_id: "issue-none", identifier: "SY-9"}) == :ok
      refute_receive {CommandStream, :command, _command}
    end

    test "a ticket's stop that cannot read the runs on hosts logs it and is :ok, sending nothing" do
      stop = fn -> Dispatcher.stop_ticket(%{issue_id: @issue_id, identifier: "SY-1"}) end
      log = capture_log(fn -> assert run_specs_unreadable(stop) == :ok end)

      assert log =~ "Remote run stop failed issue_id=#{@issue_id} issue_identifier=SY-1 reason="
      refute_receive {CommandStream, :command, %{type: "run.stop"}}
    end

    test "removing a ticket's sandbox stops and removes its last run on its host, records it, frees the slot and forgets its saved work",
         %{host_id: host_id, root: root} do
      Application.put_env(:symphony_elixir, :saved_work_root, Path.join(root, "saved-work"))
      on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_work_root) end)
      saved = Path.join([root, "saved-work", "web", @issue_id, "run-1"])
      File.mkdir_p!(saved)
      File.write!(Path.join(saved, "saved.json"), Jason.encode!(%{run_id: "run-1", host_kind: "linux", pieces: []}))

      other = %{@ticket | issue_id: "issue-2", identifier: "SY-2"}
      assert Placement.pick(other, :linux) == {:error, :no_free_slot}

      assert Dispatcher.remove_sandbox(@ticket) == :ok

      assert_receive {CommandStream, :command, %{type: "run.stop", run_id: "run-1"}}
      assert_receive {CommandStream, :command, %{type: "run.remove", run_id: "run-1"}}
      assert [%{payload: %{run_id: "run-1", host_id: ^host_id}}] = TicketEvents.query(@issue_id, types: ["run.removed"])
      assert RunStore.get_run_spec("run-1") == nil
      assert RunStore.get_run_token_digest("run-1") == nil
      assert Placement.pick(other, :linux) == {:ok, host_id}
      assert SavedWork.latest("web", @issue_id) == nil

      assert Dispatcher.remove_sandbox(@ticket) == :ok
      refute_receive {CommandStream, :command, _command}
    end

    test "a removal that failed keeps the ticket's saved work, which a removal that succeeds then forgets", %{root: root} do
      Application.put_env(:symphony_elixir, :saved_work_root, Path.join(root, "saved-work"))
      on_exit(fn -> Application.delete_env(:symphony_elixir, :saved_work_root) end)
      saved = Path.join([root, "saved-work", "web", @issue_id, "run-1"])
      File.mkdir_p!(saved)
      File.write!(Path.join(saved, "saved.json"), Jason.encode!(%{run_id: "run-1", host_kind: "linux", pieces: []}))
      table = :symphony_run_store_ticket_events
      on_exit(fn -> :mnesia.change_table_access_mode(table, :read_write) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_only)

      assert {:error, _reason} = Dispatcher.remove_sandbox(@ticket)
      assert %{"run_id" => "run-1"} = SavedWork.latest("web", @issue_id)

      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_write)
      assert Dispatcher.remove_sandbox(@ticket) == :ok
      assert SavedWork.latest("web", @issue_id) == nil
    end

    test "a removal the ledger cannot record still cleans up the run: no token, no spec, no slot held", %{host_id: host_id} do
      other = %{@ticket | issue_id: "issue-2", identifier: "SY-2"}
      table = :symphony_run_store_ticket_events
      on_exit(fn -> :mnesia.change_table_access_mode(table, :read_write) end)
      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_only)

      run = %{run_id: "run-1", host_id: host_id}
      assert {:error, _reason} = Dispatcher.remove_run_sandbox(%{repo_key: "web", issue_id: @issue_id}, run)

      {:atomic, :ok} = :mnesia.change_table_access_mode(table, :read_write)
      assert_receive {CommandStream, :command, %{type: "run.remove", run_id: "run-1"}}
      assert RunStore.get_run_token_digest("run-1") == nil
      assert RunStore.get_run_spec("run-1") == nil
      assert Placement.pick(other, :linux) == {:ok, host_id}
    end

    test "a sandbox whose run already finished is still removed from its host", %{host_id: host_id} do
      :ok = Dispatcher.finish("run-1")

      assert Dispatcher.remove_sandbox(@ticket) == :ok
      assert_receive {CommandStream, :command, %{type: "run.remove", run_id: "run-1"}}
      assert [%{payload: %{host_id: ^host_id}}] = TicketEvents.query(@issue_id, types: ["run.removed"])
    end

    test "finish revokes the token and forgets the spec and how far the reports were applied" do
      :ok = RunStore.put_run_reports("run-1", %{applied_through: 3, repo_key: "web", issue_id: @issue_id})

      assert Dispatcher.finish("run-1") == :ok
      assert RunStore.get_run_token_digest("run-1") == nil
      assert RunStore.get_run_spec("run-1") == nil
      assert RunStore.get_run_reports("run-1") == nil
    end

    test "a run Symphony keeps no spec for is unknown" do
      :ok = Dispatcher.finish("run-1")

      assert Dispatcher.stop("run-1") == {:error, :unknown_run}
    end
  end

  describe "the dispatch gate (HostHold)" do
    @host_kinds [host_kinds: [:implementation]]

    defp issue(state \\ "Todo"), do: %Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: state}

    @tag manifest: nil
    test "a run that goes to a host waits for its repository's manifest; any other run is not held" do
      assert HostHold.reason(issue(), "web", @host_kinds) == {"its repository has no .symphony/manifest.yml", :no_manifest}

      # The coding kinds go to a host: a Todo ticket's implementation run, a Rework ticket's rework run.
      assert HostHold.reason(issue(), "web") == {"its repository has no .symphony/manifest.yml", :no_manifest}
      assert HostHold.reason(issue("Rework"), "web") == {"its repository has no .symphony/manifest.yml", :no_manifest}
      assert HostHold.reason(issue("Merging"), "web") == nil
      assert HostHold.reason(issue(), "web", host_kinds: []) == nil
      assert HostHold.reason(issue("Rework"), "web", @host_kinds) == nil
      assert HostHold.reason(issue(), nil, @host_kinds) == nil
    end

    @tag manifest: "symphony"
    test "a run waits for a host of its manifest's kind" do
      assert HostHold.reason(issue(), "web", @host_kinds) == {"no enrolled host takes macos runs", :no_macos_host}
    end

    test "the orchestrator's poll reads each repository's base commit once, and its gate reads the manifest there", %{clone: clone, base_commit: base_commit} do
      _host_id = host!("linux", 2, 0)
      on_exit(fn -> :persistent_term.erase({Dispatcher, :manifest, clone}) end)

      repos = [%{name: "web"}, %{name: "nope"}]
      {result, _state} = Orchestrator.run_repo_poll_task_for_test(%Orchestrator.State{}, repos, 0, fn -> [] end)
      assert result.base_commits == %{"web" => base_commit, "nope" => nil}
      assert result.symphony_url == "https://symphony.test/agent"

      {bare, 0} = System.cmd("git", ["-C", clone, "commit-tree", @empty_tree, "-p", base_commit, "-m", "no manifest"], env: @git_env)
      issue = %Issue{issue() | repo_key: "web"}
      refute Orchestrator.should_dispatch_issue_for_test(issue, %Orchestrator.State{base_commits: %{"web" => String.trim(bare)}})
      assert Orchestrator.should_dispatch_issue_for_test(issue, %Orchestrator.State{base_commits: %{"web" => base_commit}})

      # The gate holds for the address the poll read, and asks for none itself.
      not_https = %Orchestrator.State{base_commits: %{"web" => base_commit}, symphony_url: "http://mac.example:4000/agent"}
      refute Orchestrator.should_dispatch_issue_for_test(issue, not_https)
      assert Orchestrator.should_dispatch_issue_for_test(issue, %{not_https | symphony_url: result.symphony_url})
    end

    test "a run waits for a host of its kind with a free slot, and goes when one has" do
      assert HostHold.reason(issue(), "web", @host_kinds) == {"no enrolled host takes linux runs", :no_linux_host}

      _full = host!("linux", 1, 1)
      assert HostHold.reason(issue(), "web", @host_kinds) == {"every host that takes its runs is full", :no_free_slot}

      _free = host!("linux", 1, 0)
      assert HostHold.reason(issue(), "web", @host_kinds) == nil
    end
  end

  describe "a push to the base branch (BasePush)" do
    @tag manifest: nil
    test "fetches the clone, and a ticket held for its manifest goes at once", %{root: root, clone: clone} do
      _host_id = host!("linux", 2, 0)
      on_exit(fn -> :persistent_term.erase({Dispatcher, :manifest, clone}) end)
      issue = %Issue{issue() | repo_key: "web"}
      {held, _state} = Orchestrator.run_repo_poll_task_for_test(%Orchestrator.State{}, [%{name: "web"}], 0, fn -> [] end)
      refute Orchestrator.should_dispatch_issue_for_test(issue, Map.merge(%Orchestrator.State{}, Map.take(held, [:base_commits, :symphony_url])))

      # The manifest lands on origin's main; Symphony's clone has not fetched it.
      pushed = push_manifest!(root)
      assert HostHold.reason(issue(), "web", @host_kinds) == {"its repository has no .symphony/manifest.yml", :no_manifest}

      test_pid = self()
      push = %{repo_url: "https://github.com/acme/web", ref: "main", head_sha: pushed}
      assert BasePush.delivered(push, refresh: &send(test_pid, {:refresh, &1})) == ["web"]
      assert_receive {:refresh, "web"}, 5_000
      assert git_output!(clone, ["rev-parse", "refs/remotes/origin/main"]) == pushed

      # The cycle it asks for reads the new base, whose manifest lets the ticket go.
      {moved, _state} = Orchestrator.run_repo_poll_task_for_test(%Orchestrator.State{}, [%{name: "web"}], 0, fn -> [] end)
      assert moved.base_commits == %{"web" => pushed}
      assert Orchestrator.should_dispatch_issue_for_test(issue, Map.merge(%Orchestrator.State{}, Map.take(moved, [:base_commits, :symphony_url])))
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
    end

    test "reads the WORKFLOW.md pushed to the base into the snapshot and the store before the cycle", %{root: root} do
      {:ok, repo} = Config.repo("web")
      store = start_supervised!({WorkflowStore, name: nil, path_resolver: fn -> WorkflowSource.read_path(repo) end})
      assert {:ok, %{prompt: "Work the ticket."}} = WorkflowStore.current(store)

      pushed = push_workflow!(root, "Work the ticket, now fixed.\n")
      test_pid = self()
      push = %{repo_url: "https://github.com/acme/web", ref: "main", head_sha: pushed}

      assert BasePush.delivered(push, refresh: &send(test_pid, {:refresh, &1, File.read!(WorkflowSource.read_path(repo))})) == ["web"]
      assert_receive {:refresh, "web", "Work the ticket, now fixed.\n"}, 5_000
      assert {:ok, %{prompt: "Work the ticket, now fixed."}} = WorkflowStore.current(store)
      assert {:ok, %{prompt: "Work the ticket, now fixed."}} = Config.workflow_for_repo("web")
    end

    test "a WORKFLOW.md pushed to the base that does not load keeps the last good one and its error", %{root: root} do
      {:ok, repo} = Config.repo("web")
      pushed = push_workflow!(root, "---\nfoo: [\n---\nBroken\n")
      test_pid = self()
      push = %{repo_url: "https://github.com/acme/web", ref: "main", head_sha: pushed}

      log =
        capture_log(fn ->
          assert BasePush.delivered(push, refresh: &send(test_pid, {:refresh, &1})) == ["web"]
          assert_receive {:refresh, "web"}, 5_000
        end)

      assert log =~ "keeping last known good workflow"
      assert File.read!(WorkflowSource.read_path(repo)) == "Work the ticket.\n"
      assert {:workflow_parse_error, _reason} = WorkflowSource.ref_error(repo)
      assert {:ok, %{prompt: "Work the ticket."}} = Config.workflow_for_repo("web")
    end

    test "a WORKFLOW.md pushed to the base whose prompt does not render leaves dispatch on the last good one", %{root: root} do
      _host_id = host!("linux", 2, 0)
      {:ok, repo} = Config.repo("web")

      log = capture_log(fn -> deliver_workflow!(root, "Work the ticket in {{ run.phase }}.\n") end)

      assert log =~ "keeping last known good workflow"
      assert WorkflowSource.ref_error(repo) == {:workflow_unrenderable, "unknown variable `run.phase`"}

      prompt = FirstTurnPrompt.build(%Issue{issue() | repo_key: "web"}, repo_key: "web")
      assert prompt =~ "Work the ticket."
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", prompt: prompt) == {:ok, "run-1"}
      assert String.starts_with?(RunStore.get_run_spec("run-1").prompt, String.trim_trailing(prompt) <> "\n\n## What this sandbox reaches")
    end

    test "a ticket held for a WORKFLOW.md that does not render is dispatched once the fix is pushed", %{root: root} do
      _host_id = host!("linux", 2, 0)
      {:ok, repo} = Config.repo("web")
      issue = %Issue{issue() | repo_key: "web"}
      # The last good workflow, taken by an earlier Symphony that still knew the name.
      File.write!(WorkflowSource.read_path(repo), "Work the ticket in {{ run.phase }}.\n")
      Cache.clear()

      # The run ends as it renders its prompt, and the orchestrator holds the ticket.
      capture_log(fn ->
        reason = catch_exit(FirstTurnPrompt.build(issue, repo_key: "web"))
        assert {:workflow_unrenderable, %{error: "unknown variable `run.phase`"}} = reason
        state = end_run!(issue, reason)
        refute Map.has_key?(state.retry_attempts, @issue_id)
        refute MapSet.member?(state.claimed, @issue_id)
      end)

      assert {:ok, %{reasons: [%{text: "The WORKFLOW.md of web can't be rendered: unknown variable `run.phase`"}]}} = Pauses.get({:ticket, "web", @issue_id})
      refute Orchestrator.should_dispatch_issue_for_test(issue, polled_state())
      # A cycle on the same workflow and build keeps the hold.
      assert WorkflowRenderHold.resolve([issue], "web") == :ok
      refute Orchestrator.should_dispatch_issue_for_test(issue, polled_state())

      capture_log(fn -> deliver_workflow!(root, "Work the ticket as {{ run.kind }}.\n") end)

      assert Pauses.get({:ticket, "web", @issue_id}) == {:ok, nil}
      assert Orchestrator.should_dispatch_issue_for_test(issue, polled_state())
      prompt = FirstTurnPrompt.build(issue, repo_key: "web")
      assert prompt =~ "Work the ticket as "
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-2", prompt: prompt) == {:ok, "run-2"}
    end

    # Pushes `content` as the base's WORKFLOW.md and delivers the push: Symphony has read it.
    defp deliver_workflow!(root, content) do
      test_pid = self()
      push = %{repo_url: "https://github.com/acme/web", ref: "main", head_sha: push_workflow!(root, content)}
      assert BasePush.delivered(push, refresh: &send(test_pid, {:refresh, &1})) == ["web"]
      assert_receive {:refresh, "web"}, 5_000
    end

    # An orchestrator whose run on `issue` ends for `reason`: its state after that.
    defp end_run!(issue, reason) do
      Application.put_env(:symphony_elixir, :memory_tracker_issues, [])
      pid = start_supervised!({Orchestrator, name: __MODULE__.Orchestrator})
      ref = make_ref()
      running = %{pid: self(), ref: ref, repo_key: "web", identifier: issue.identifier, issue: issue}
      running = Map.put(running, :started_at, DateTime.utc_now())
      :sys.replace_state(pid, &%{&1 | running: %{issue.id => running}, claimed: MapSet.new([issue.id]), retry_attempts: %{}})
      send(pid, {:DOWN, ref, :process, self(), reason})
      :sys.get_state(pid)
    end

    # What a cycle's poll of the repository gives the dispatch gate.
    defp polled_state do
      {result, _state} = Orchestrator.run_repo_poll_task_for_test(%Orchestrator.State{}, [%{name: "web"}], 0, fn -> [] end)
      Map.merge(%Orchestrator.State{}, Map.take(result, [:base_commits, :symphony_url]))
    end

    @tag manifest: nil
    test "a push to another branch, or of a repository no configuration names, fetches nothing", %{root: root, clone: clone, base_commit: base_commit} do
      _pushed = push_manifest!(root)
      test_pid = self()
      refresh = [refresh: &send(test_pid, {:refresh, &1})]

      assert BasePush.delivered(%{repo_url: "https://github.com/acme/web", ref: "feature", head_sha: nil}, refresh) == []
      assert BasePush.delivered(%{repo_url: "https://github.com/acme/other", ref: "main", head_sha: nil}, refresh) == []
      assert BasePush.delivered(%{repo_url: "not a url", ref: "main", head_sha: nil}, refresh) == []
      assert BasePush.delivered(nil, refresh) == []
      unreadable = [repos: {:error, :unreadable}] ++ refresh
      assert BasePush.delivered(%{repo_url: "https://github.com/acme/web", ref: "main", head_sha: nil}, unreadable) == []
      refute_received {:refresh, _repo_key}
      assert git_output!(clone, ["rev-parse", "refs/remotes/origin/main"]) == base_commit
    end

    @tag manifest: nil
    test "a repository whose clone is not on this Mac is left to the poll that makes it", %{root: root, clone: clone} do
      _pushed = push_manifest!(root)
      File.rm_rf!(clone)
      test_pid = self()
      {:ok, supervisor} = Task.Supervisor.start_link()
      push = %{repo_url: "https://github.com/acme/web", ref: "main", head_sha: nil}

      assert BasePush.delivered(push, supervisor: supervisor, refresh: &send(test_pid, {:refresh, &1})) == ["web"]
      eventually(fn -> Task.Supervisor.children(supervisor) == [] end)
      refute_received {:refresh, _repo_key}
      refute File.exists?(clone)

      # Its workflow is read from that clone, so it keeps the last snapshot, with no error.
      {:ok, repo} = Config.repo("web")
      assert File.read!(WorkflowSource.read_path(repo)) == "Work the ticket.\n"
      assert WorkflowSource.ref_error(repo) == nil
    end

    @tag manifest: nil
    test "the webhook's push delivery fetches the base whether or not a PR watcher runs", %{root: root, clone: clone} do
      pushed = push_manifest!(root)
      test_pid = self()
      opts = [watchers: [], refresh: &send(test_pid, {:refresh, &1})]

      assert Ingest.deliver({:push, %{repo_url: "https://github.com/acme/web", ref: "main", head_sha: pushed}}, "https://github.com/acme/web", opts) == :ok
      assert_receive {:refresh, "web"}, 5_000
      assert git_output!(clone, ["rev-parse", "refs/remotes/origin/main"]) == pushed

      assert Ingest.deliver({:push, %{repo_url: "https://github.com/acme/web", ref: "feature", head_sha: nil}}, "https://github.com/acme/web", opts) == :unavailable
    end
  end

  # An Android product with an app environment, which a QA pass drives on an emulator, beside an iOS
  # product (no default adapter) and a backend (no platform) with app environments of their own.
  @android_app {:yaml,
                """
                version: 6
                status: empty
                products:
                  - {name: Droid, kind: frontend, platform: android, path: android, source: build.gradle, app: {foreground: true}}
                  - {name: Phone, kind: frontend, platform: ios, path: ios, source: Package.swift, app: {foreground: true}}
                  - {name: Api, kind: backend, roles: [api], path: api, source: package.json, app: {foreground: true}}
                """}

  # The software the branch's manifest declares, on the rules of the base's: the test's own reading of
  # the branch's parts, so an app only the branch has is in the run.
  defp branch_software_on_base_rules(clone, base_commit, branch_head) do
    {:ok, rules} = RepoManifest.read(clone, base_commit)
    {:ok, branch} = RepoManifest.read(clone, branch_head)
    assert branch.raw["parts"] != rules.raw["parts"]
    {:ok, manifest} = RepoManifest.with_software_of(rules, branch)
    assert Enum.map(manifest.raw["parts"], & &1["id"]) == Enum.map(branch.raw["parts"], & &1["id"])
    assert manifest.raw["toolchain"] == rules.raw["toolchain"]
    manifest.raw
  end

  describe "the tree a run works on" do
    test "a ticket branch behind the base gets the base merged in: its software is the merged tree's, its checks the base's",
         %{root: root, clone: clone} do
      host!("linux", 2, 0)
      branch_head = ticket_branch!(root, clone, "auto/SY-1", fn seed -> put_manifest!(seed, "formbricks", %{}) end)
      base_commit = push_file!(root, "later.txt", "the base moved on\n")

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", prompt: "Fix it.") == {:ok, "run-1"}

      spec = RunStore.get_run_spec("run-1")
      assert %{base_commit: ^base_commit, merge_base: true} = spec.repo
      assert spec.manifest == branch_software_on_base_rules(clone, base_commit, branch_head)
      # The web app is the branch's own: the base has none, and its agent is given the tools to look at it.
      assert "Fix it.\n\n## Look at what you changed\n" <> _web_tools = spec.prompt
    end

    test "a ticket with no branch on GitHub has the runner take the base in: its sandbox or its save may hold commits never pushed",
         %{base_commit: base_commit} do
      host!("linux", 2, 0)
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", prompt: "Fix it.") == {:ok, "run-1"}
      spec = RunStore.get_run_spec("run-1")
      assert %{base_commit: ^base_commit, merge_base: true} = spec.repo
      assert "Fix it.\n\n## What this sandbox reaches" <> _hosts = spec.prompt
      refute spec.prompt =~ "The branch is behind"
    end

    test "a ticket branch up to date with the base runs its own software on the base's checks, with nothing to merge",
         %{root: root, clone: clone, base_commit: base_commit} do
      host!("linux", 2, 0)
      branch_head = ticket_branch!(root, clone, "auto/SY-1", fn seed -> put_manifest!(seed, "formbricks", %{}) end)
      {:ok, %{raw: manifest}} = RepoManifest.read(clone, base_commit)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert %{repo: %{merge_base: false}, manifest: branch_manifest} = RunStore.get_run_spec("run-1")
      assert branch_manifest == branch_software_on_base_rules(clone, base_commit, branch_head)

      # A branch at the base commit itself, and one that shares no history with the base.
      git!(clone, ["branch", "auto/SY-2", base_commit])
      assert Dispatcher.dispatch(%{@ticket | identifier: "SY-2"}, :implementation, run_id: "run-2") == {:ok, "run-2"}
      assert %{repo: %{merge_base: false}, manifest: ^manifest} = RunStore.get_run_spec("run-2")

      orphan = git_output!(clone, ["commit-tree", @empty_tree, "-m", "unrelated"])
      git!(clone, ["branch", "auto/SY-3", orphan])
      assert Dispatcher.dispatch(%{@ticket | identifier: "SY-3"}, :implementation, run_id: "run-3") == {:ok, "run-3"}
      assert %{manifest: ^manifest} = RunStore.get_run_spec("run-3")
    end

    test "a ticket branch whose merge with the base conflicts runs as it is, on the checks of the base commit it holds, and its agent is told to merge",
         %{root: root, clone: clone, base_commit: old_base} do
      host!("linux", 2, 0)
      branch_head = ticket_branch!(root, clone, "auto/SY-1", fn seed -> put_manifest!(seed, "formbricks", %{}) end)
      base_commit = push_manifest_change!(root, "# the base moved on\n")

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", prompt: "Fix it.\n") == {:ok, "run-1"}
      spec = RunStore.get_run_spec("run-1")
      assert %{merge_base: false} = spec.repo
      assert spec.manifest == branch_software_on_base_rules(clone, old_base, branch_head)
      assert "Fix it.\n\n" <> added = spec.prompt
      assert [_web_tools, note] = String.split(added, "## The branch is behind main\n\n")
      assert note =~ "`git merge #{base_commit}`"

      # A run with no prompt of its own carries the note alone.
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-2") == {:ok, "run-2"}
      assert RunStore.get_run_spec("run-2").prompt == "## The branch is behind main\n\n" <> note
    end

    test "a branch held at a base commit with no manifest the loader takes runs the base commit's", %{root: root, clone: clone} do
      host!("linux", 2, 0)
      seed = Path.join(root, "seed")
      File.write!(Path.join(seed, ".symphony/manifest.yml"), "version: 6\nproducts: nope\n")
      git!(seed, ["commit", "-q", "-am", "refused manifest"])
      git!(seed, ["push", "-q", Path.join([root, "remotes", "acme/web.git"]), "main"])
      _branch_head = ticket_branch!(root, clone, "auto/SY-1", fn seed -> File.write!(Path.join(seed, "README.md"), "branch\n") end)
      git!(seed, ["checkout", "-q", "main"])
      File.cp!(Path.join(@manifests, "cal_com.yml"), Path.join(seed, ".symphony/manifest.yml"))
      File.write!(Path.join(seed, "README.md"), "base\n")
      git!(seed, ["commit", "-q", "-am", "fixed manifest, conflicting readme"])
      git!(seed, ["push", "-q", Path.join([root, "remotes", "acme/web.git"]), "main"])
      base_commit = git_output!(seed, ["rev-parse", "HEAD"])

      dispatch = fn -> assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"} end
      log = ExUnit.CaptureLog.capture_log(dispatch)
      {:ok, base_manifest} = RepoManifest.read(clone, base_commit)
      assert RunStore.get_run_spec("run-1").manifest == base_manifest.raw
      assert log =~ "so the base commit's stands in"
    end

    @tag manifest: "symphony"
    test "the host is picked among the places the base's manifest gives as of the commit the run's tree holds",
         %{root: root, clone: clone} do
      host_id = host!("linux", 2, 0)
      # The base moves to Linux; a branch cut before it, which conflicts with it and changes the Mac
      # app, still runs on the macOS places its tree's manifest gives.
      _branch_head =
        ticket_branch!(root, clone, "auto/SY-1", fn seed ->
          File.write!(Path.join(seed, ".symphony/manifest.yml"), "# mine\n", [:append])
          File.mkdir_p!(Path.join(seed, "macos/Sources/SymphonyBar"))
          File.write!(Path.join(seed, "macos/Sources/SymphonyBar/App.swift"), "// mine\n")
        end)

      _base_commit = push_cal_com_manifest!(root)

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, :no_host}
      # The gate reads no branch: the base's own manifest places it.
      assert Dispatcher.hold(@ticket) == nil
      assert Dispatcher.dispatch(%{@ticket | identifier: "SY-9"}, :implementation, run_id: "run-2") == {:ok, "run-2"}
      assert %{host_id: ^host_id} = RunStore.get_run_spec("run-2")
    end

    @tag manifest: "symphony"
    test "a coding run goes where the parts its change reaches run, not where the whole repository's checks do", %{root: root, clone: clone} do
      host_id = host!("linux", 2, 0)

      # A backend-only change reaches no macOS part, so a Linux host takes it though the repository has macOS checks.
      _backend = ticket_branch!(root, clone, "auto/SY-1", &File.write!(Path.join(&1, "server.ex"), "backend\n"))
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      assert %{host_id: ^host_id} = RunStore.get_run_spec("run-1")

      # The app's change needs a Mac, which no host here is.
      _app = ticket_branch!(root, clone, "auto/SY-2", fn seed -> File.mkdir_p!(Path.join(seed, "macos")) && File.write!(Path.join(seed, "macos/App.swift"), "app\n") end)
      assert Dispatcher.dispatch(%{@ticket | identifier: "SY-2"}, :implementation, run_id: "run-2") == {:held, :no_host}

      # A QA run goes where its passes' clients run: the command line's on Linux, the app's on a Mac.
      qa = fn passes -> [qa: %{head: rev_parse!(clone, "main"), passes: passes}, branch: "qa/SY-3"] end
      mac_pass = %{part: "symphony-app", platform: "macos", catalogs: []}
      assert Dispatcher.dispatch(%{@ticket | identifier: "SY-3"}, :qa, [run_id: "run-qa-2"] ++ qa.([mac_pass])) == {:held, :no_host}
      cli_pass = %{part: "symphony-cli", platform: nil}
      assert Dispatcher.dispatch(%{@ticket | identifier: "SY-3"}, :qa, [run_id: "run-qa"] ++ qa.([cli_pass])) == {:ok, "run-qa"}
    end

    test "a pull request's head and a QA run's head merge nothing and run their own software on the checks of the base commit they hold",
         %{root: root, clone: clone, base_commit: old_base} do
      host!("linux", 2, 0)
      head = ticket_branch!(root, clone, "fix-it", fn seed -> put_manifest!(seed, "formbricks", %{}) end)
      git!(Path.join(root, "seed"), ["push", "-q", Path.join([root, "remotes", "acme/web.git"]), "#{head}:refs/heads/fix-it"])
      _base_commit = push_file!(root, "later.txt", "later\n")
      subject = {:pull_request, %{repository: "acme/web", number: 7, head_sha: head}}

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "pr-1", subject: subject, branch: "fix-it") == {:ok, "pr-1"}
      assert %{repo: %{merge_base: false}, manifest: manifest} = RunStore.get_run_spec("pr-1")
      assert manifest == branch_software_on_base_rules(clone, old_base, head)

      # Parts of a push an earlier run on the branch left are gone when this one starts.
      {_output, 0} = System.cmd("git", ["-C", clone, "update-ref", GitEndpoint.part_ref("qa/SY-1", head), head])
      assert Dispatcher.dispatch(@ticket, :qa, run_id: "run-qa", qa: %{head: head}, branch: "qa/SY-1") == {:ok, "run-qa"}
      assert {"", 0} = System.cmd("git", ["-C", clone, "for-each-ref", "refs/symphony/parts/"])
      assert %{repo: %{merge_base: false}, manifest: ^manifest} = RunStore.get_run_spec("run-qa")
    end
  end

  describe "a QA run" do
    @tag manifest: "formbricks"
    test "goes to a host when a product has an app environment: its spec carries the adapters, the pass and its steps, and the clone keeps its head",
         %{clone: clone, base_commit: base_commit} do
      host_id = host!("linux", 2, 0)

      unprovable = %{unselected: [], dev_server_ruled_out: nil}
      qa = %{head: base_commit, pr_url: "https://github.com/acme/web/pull/1", playbooks: ["web"], environments: nil, checks: [], unprovable: unprovable}
      prompt = "Verify it with `{{tool:ui_look}}`, keeping {{evidence_folder}}.\n"
      assert Dispatcher.dispatch(@ticket, :qa, run_id: "run-qa", qa: qa, branch: "qa/SY-1", prompt: prompt) == {:ok, "run-qa"}

      spec = RunStore.get_run_spec("run-qa")
      assert %{host_id: ^host_id, kind: "qa", qa: ^qa, image: "ghcr.io/tonypine/symphony-run:" <> _tree} = spec
      assert [%{name: "web-playwright"}] = spec.adapters
      # A pass drives its app through its adapters: it names no browser for its commands.
      assert spec.browser_adapter == nil
      # The pass's prompt leaves with each tool named as the run's agent calls it (the runner's harness,
      # when the run names none); only the evidence folder stays a marker, which the runner fills.
      assert "Verify it with `mcp__symphony__ui_look`, keeping {{evidence_folder}}.\n\n## The products this pass drives" <> products = spec.prompt
      assert products =~ "driven by `web-playwright`"
      refute spec.prompt =~ "{{tool"

      for_codex = [run_id: "run-qa-codex", qa: qa, branch: "qa/SY-1", prompt: prompt, agent: %{harness: "codex"}]
      assert Dispatcher.dispatch(@ticket, :qa, for_codex) == {:ok, "run-qa-codex"}
      assert "Verify it with `ui_look`, keeping {{evidence_folder}}." <> _products = RunStore.get_run_spec("run-qa-codex").prompt
      assert [%{id: "qa_pass", mode: "delegated"}] = spec.steps
      assert rev_parse!(clone, "refs/heads/qa/SY-1") == base_commit
    end

    @tag manifest: "formbricks"
    test "fetches a head the clone does not hold from the pull request's branch, and is not sent when no branch holds it", %{root: root, clone: clone} do
      _host_id = host!("linux", 2, 0)
      head = pull_request_head!(root, "feature")
      qa = %{head: head, pr_branch: "feature"}

      assert Dispatcher.dispatch(@ticket, :qa, run_id: "run-qa", qa: qa, branch: "qa/SY-1") == {:ok, "run-qa"}
      assert rev_parse!(clone, "refs/heads/qa/SY-1") == head

      missing = String.duplicate("a", 40)
      unreachable = {:error, {:qa_head_unreachable, missing, "origin's feature does not hold it"}}
      assert Dispatcher.dispatch(@ticket, :qa, run_id: "run-2", qa: %{qa | head: missing}, branch: "qa/SY-1") == unreachable

      assert Dispatcher.dispatch(@ticket, :qa, run_id: "run-3", qa: %{head: missing}, branch: "qa/SY-1") ==
               {:error, {:qa_head_unreachable, missing, "the clone does not hold it and the pull request's branch is unknown"}}

      # A branch git cannot keep the head on.
      kept_on_bad_branch = Dispatcher.dispatch(@ticket, :qa, run_id: "run-4", qa: %{head: head}, branch: "bad..branch")
      assert {:error, {:qa_head_unreachable, ^head, _output}} = kept_on_bad_branch
      assert RunStore.get_run_spec("run-2") == nil

      # The run's end takes its branch out of the clone, which may be a person's own checkout, and the
      # parts of a push it left.
      {_output, 0} = System.cmd("git", ["-C", clone, "update-ref", GitEndpoint.part_ref("qa/SY-1", head), head])
      assert Dispatcher.finish("run-qa") == :ok
      assert {_missing, 128} = System.cmd("git", ["-C", clone, "rev-parse", "--verify", "refs/heads/qa/SY-1"], stderr_to_stdout: true)
      assert {"", 0} = System.cmd("git", ["-C", clone, "for-each-ref", "refs/symphony/parts/"])
    end

    test "reads its pull request's head into the clone, where the guards before it run, and names a branch it cannot read",
         %{root: root, clone: clone} do
      head = pull_request_head!(root, "feature")

      assert Dispatcher.qa_head(@ticket, "feature") == {:ok, %{clone: clone, head: head}}
      assert rev_parse!(clone, "refs/remotes/origin/feature") == head

      # A pull request whose branch is not known is read on its own head.
      git!(Path.join(root, "seed"), ["push", "-q", Path.join([root, "remotes", "acme/web.git"]), "#{head}:refs/pull/7/head"])
      assert Dispatcher.qa_head(@ticket, {:pull, 7}) == {:ok, %{clone: clone, head: head}}
      assert {:error, {:qa_head_unreachable, {:pull, 8}, _output}} = Dispatcher.qa_head(@ticket, {:pull, 8})

      assert Dispatcher.qa_head(@ticket, nil) == {:error, {:qa_head_unreachable, nil, "the pull request's branch is unknown"}}
      assert {:error, {:qa_head_unreachable, "gone", _output}} = Dispatcher.qa_head(@ticket, "gone")
      assert Dispatcher.qa_head(%{@ticket | repo_key: "nope"}, "feature") == {:error, {:host_held, :no_clone}}
    end

    test "is held, naming why, when the clone its guards read cannot be made, as a run's dispatch is: it never runs anywhere else",
         %{root: root, clone: clone} do
      File.rm_rf!(clone)
      Application.put_env(:symphony_elixir, :managed_clone_url_base, Path.join(root, "missing") <> "/")

      {result, _log} = with_log(fn -> Dispatcher.qa_head(@ticket, "feature") end)

      assert {:error, {:host_held, {:clone_missing, ^clone, why}}} = result
      assert why =~ "git exited with status"
      refute File.exists?(clone)

      # The gate says the same, so the ticket waits on it.
      assert Dispatcher.hold(@ticket, kind: :qa) == {:clone_missing, clone, why}
      assert HostHold.describe({:clone_missing, clone, why}) == "its repository's clone #{clone} is not on this Mac: #{why}"
    end

    @tag manifest: {:yaml, "version: 6\nstatus: empty\nproducts:\n  - {name: Web, kind: frontend, platform: web, path: web, source: package.json}\n"}
    test "goes to a host when no product has an app environment, with no UI adapter",
         %{base_commit: base_commit} do
      assert Dispatcher.hold(@ticket, kind: :qa) == {:no_host, :linux}

      _host_id = host!("linux", 2, 0)
      qa = %{head: base_commit}
      assert Dispatcher.dispatch(@ticket, :qa, run_id: "run-qa", qa: qa, branch: "qa/SY-1", prompt: "Verify it.\n") == {:ok, "run-qa"}
      assert %{kind: "qa", adapters: []} = RunStore.get_run_spec("run-qa")
    end

    @tag manifest: @android_app
    test "of an Android product waits for a host with an emulator, and goes to the macOS host that has one" do
      assert Dispatcher.hold(@ticket, kind: :qa) == {:no_host, :linux}
      _linux = host!("linux", 2, 0)

      assert Dispatcher.dispatch(@ticket, :qa, run_id: "run-qa") == {:held, {:missing, ["android-emulator"]}}
      assert Dispatcher.hold(@ticket, kind: :qa) == {:missing, ["android-emulator"]}
      assert HostHold.reason(issue("QA"), "web", host_kinds: [:qa]) == {"No host with android-emulator", :no_capable_host}

      mac = host!("macos", 2, 0, %{"android-emulator" => "hvf"})
      assert Dispatcher.dispatch(@ticket, :qa, run_id: "run-qa") == {:ok, "run-qa"}
      assert %{host_id: ^mac, image: nil, adapters: [%{name: "android-appium"}]} = RunStore.get_run_spec("run-qa")
    end
  end

  @web_and_mac_apps {:yaml,
                     """
                     version: 6
                     status: empty
                     products:
                       - {name: Web, kind: frontend, platform: web, path: web, source: package.json, app: {foreground: true}}
                       - {name: Mac, kind: frontend, platform: macos, path: macos, source: Package.swift, app: {foreground: true}}
                     """}

  describe "a coding run's UI adapter" do
    @tag manifest: "formbricks"
    test "an implementation or rework run of a web product on a Linux host carries the web adapter alone, and its prompt says to look before the handoff" do
      _host_id = host!("linux", 2, 0)

      for {kind, run_id} <- [implementation: "run-impl", rework: "run-rework"] do
        assert Dispatcher.dispatch(@ticket, kind, run_id: run_id, prompt: "Fix it.\n") == {:ok, run_id}
        spec = RunStore.get_run_spec(run_id)
        assert [%{name: "web-playwright"}] = spec.adapters
        assert "Fix it.\n\n## Look at what you changed" <> section = spec.prompt
        assert section =~ "mcp__symphony__ui_start_app"
        assert section =~ "mcp__symphony__ui_look"
        assert section =~ "not a QA result"
        # What the first start takes is read before it is made.
        assert section =~ "What `mcp__symphony__ui_start_app` takes for each product (`mcp__symphony__ui_places` says it too"
        assert section =~ ~r/  - `window`, the size it opens at, always named: .+\n  - Launch settings.+\n(.+\n)*  - For example `mcp__symphony__ui_start_app` `{"product":/
        refute spec.prompt =~ "{{tool"
        assert Dispatcher.finish(run_id) == :ok
      end

      codex = [run_id: "run-codex", prompt: "Fix it.\n", agent: %{harness: "codex"}]
      assert Dispatcher.dispatch(@ticket, :implementation, codex) == {:ok, "run-codex"}
      assert RunStore.get_run_spec("run-codex").prompt =~ "with ui_start_app"
    end

    @tag manifest: "formbricks"
    test "CI Fix and review-feedback runs carry no adapter and no look section" do
      _host_id = host!("linux", 2, 0)

      for {kind, run_id} <- [ci_fix: "run-ci", review_feedback: "run-feedback"] do
        assert Dispatcher.dispatch(@ticket, kind, run_id: run_id, prompt: "Fix it.\n") == {:ok, run_id}
        assert %{adapters: [], prompt: "Fix it.\n\n## What this sandbox reaches" <> _hosts} = RunStore.get_run_spec(run_id)
        assert Dispatcher.finish(run_id) == :ok
      end
    end

    @tag manifest: "formbricks"
    test "a CI Fix run's spec carries the merge conflict it was sent for" do
      _host_id = host!("linux", 2, 0)
      conflict = %{head_sha: "abc1234", base_ref: "main"}
      assert Dispatcher.dispatch(@ticket, :ci_fix, run_id: "run-conflict", prompt: "Fix it.\n", pr_conflict: conflict) == {:ok, "run-conflict"}
      assert %{pr_conflict: ^conflict, ci_failure: nil, steps: steps} = RunStore.get_run_spec("run-conflict")
      assert for(%{skip_reason: reason, id: id} <- steps, reason, do: id) == ["tests_wider"]
    end

    @tag manifest: @android_app
    test "a repository with no web product gives a coding run no adapter, never the emulator's" do
      _host_id = host!("linux", 2, 0)
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", prompt: "Fix it.\n") == {:ok, "run-1"}
      assert %{adapters: [], prompt: "Fix it.\n\n## What this sandbox reaches" <> _hosts} = RunStore.get_run_spec("run-1")
    end

    @tag manifest: @web_and_mac_apps
    test "a repository with a web and a macOS product gives a coding run on Linux the web adapter alone, and one on a Mac none",
         %{root: root, clone: clone} do
      _web = ticket_branch!(root, clone, "auto/SY-1", fn seed -> File.mkdir_p!(Path.join(seed, "web")) && File.write!(Path.join(seed, "web/page.js"), "page\n") end)
      linux = host!("linux", 2, 0)
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", prompt: "Fix it.\n") == {:ok, "run-1"}
      assert %{host_id: ^linux, adapters: [%{name: "web-playwright"}]} = RunStore.get_run_spec("run-1")

      # The Mac app's change goes to the Mac, where the run gets no adapter and no look section.
      _mac = ticket_branch!(root, clone, "auto/SY-2", fn seed -> File.mkdir_p!(Path.join(seed, "macos")) && File.write!(Path.join(seed, "macos/App.swift"), "app\n") end)
      mac = host!("macos", 2, 0)
      assert Dispatcher.dispatch(%{@ticket | identifier: "SY-2"}, :implementation, run_id: "run-2", prompt: "Fix it.\n") == {:ok, "run-2"}
      assert %{host_id: ^mac, adapters: [], prompt: "Fix it.\n\n## What this sandbox reaches" <> _hosts} = RunStore.get_run_spec("run-2")
    end

    @tag manifest: @web_and_mac_apps
    test "a coding run of a web product names the web adapter's browser for its host to fetch on Linux and on a Mac, where it opens no ui_* tool",
         %{root: root, clone: clone} do
      _web = ticket_branch!(root, clone, "auto/SY-1", fn seed -> File.mkdir_p!(Path.join(seed, "web")) && File.write!(Path.join(seed, "web/page.js"), "page\n") end)
      linux = host!("linux", 2, 0)
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", prompt: "Fix it.\n") == {:ok, "run-1"}
      linux_spec = RunStore.get_run_spec("run-1")
      assert %{host_id: ^linux, adapters: [%{name: "web-playwright"} = adapter], browser_adapter: adapter} = linux_spec
      assert %{tree: tree, artifact: artifact} = adapter
      assert tree == BuildInfo.adapter_tree("web-playwright") and artifact == BuildInfo.adapter_artifact("web-playwright")
      # The browsers of the repository's own Playwright versions are downloaded, unless the repository turned that off.
      assert linux_spec.egress == ["cdn.playwright.dev"]

      # On a Mac the host fetches the browser, and the run's adapters, which open the ui_* tools, stay empty.
      _mac = ticket_branch!(root, clone, "auto/SY-2", fn seed -> File.mkdir_p!(Path.join(seed, "macos")) && File.write!(Path.join(seed, "macos/App.swift"), "app\n") end)
      mac = host!("macos", 2, 0)
      assert Dispatcher.dispatch(%{@ticket | identifier: "SY-2"}, :rework, run_id: "run-2", prompt: "Fix it.\n") == {:ok, "run-2"}
      mac_spec = RunStore.get_run_spec("run-2")
      assert %{host_id: ^mac, adapters: [], prompt: "Fix it.\n\n## What this sandbox reaches" <> _hosts} = mac_spec
      assert %{name: "web-playwright", tree: ^tree} = mac_spec.browser_adapter

      path = Workflow.symphony_file_path()
      File.write!(path, String.replace(File.read!(path), "    workspace:\n      source:", "    browser_downloads: off\n    workspace:\n      source:"))
      Cache.clear()
      assert Dispatcher.dispatch(@ticket, :rework, run_id: "run-3", prompt: "Fix it.\n") == {:ok, "run-3"}
      assert %{egress: [], browser_adapter: %{name: "web-playwright"}} = RunStore.get_run_spec("run-3")
    end

    @tag manifest: "formbricks"
    test "a CI Fix or Review Feedback run of a web product names the web adapter's browser, since its steps run the repository's Playwright tests, and opens no ui_* tool" do
      _host_id = host!("linux", 2, 0)

      for kind <- [:ci_fix, :review_feedback] do
        run_id = "run-#{kind}"
        assert Dispatcher.dispatch(@ticket, kind, run_id: run_id, prompt: "Fix it.\n") == {:ok, run_id}
        assert %{browser_adapter: %{name: "web-playwright", tree: tree}, adapters: [], egress: ["cdn.playwright.dev"]} = RunStore.get_run_spec(run_id)
        assert tree == BuildInfo.adapter_tree("web-playwright")
      end
    end

    @tag manifest: @android_app
    test "a coding run of a repository with no web product names no browser adapter" do
      _host_id = host!("linux", 2, 0)
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1", prompt: "Fix it.\n") == {:ok, "run-1"}
      assert %{browser_adapter: nil} = RunStore.get_run_spec("run-1")
    end
  end

  defp restore_app_env(key, nil), do: Application.delete_env(:symphony_elixir, key)
  defp restore_app_env(key, value), do: Application.put_env(:symphony_elixir, key, value)

  # A host that reports its kind's usual platform and, on Linux, holds this build's run image, unless
  # `facts` names another `platform` (nil: none) or other `run_images`.
  defp pull_credential_records, do: Enum.filter(Store.read(fn -> Store.all(Secret) end), &(&1.name == "@symphony/image-pull:ghcr.io"))

  defp drop_pull_credential! do
    for secret <- pull_credential_records(), do: :ok = :mnesia.dirty_delete({Secret.table(), secret.id})
    :ok
  end

  # A Linux host VM of a machine, enrolled and reporting `sandboxes`: the machine and the VM's id.
  defp host_vm!(sandboxes) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: machine}} = Infrastructure.enrol_host(token, %{name: "machine-#{System.unique_integer([:positive])}", agent_version: "0.3.0", kind: "machine"})
    {:ok, %{host: host}} = Infrastructure.enrol_host_vm(machine.id, making: "create")
    vm_enrolled!(host.id)
    report_facts!(host.id, sandboxes: sandboxes, contents: @nothing_but_sandboxes)
    {machine, host.id}
  end

  # The VM's agent used its enrolment token.
  defp vm_enrolled!(host_id) do
    %{vm_made: %{"token_id" => token_id}} = Store.read(fn -> Store.get(Host, host_id) end)
    at = DateTime.to_iso8601(DateTime.utc_now())
    {:ok, _, []} = Store.write(fn -> with {:ok, secret} <- Store.update(Secret, token_id, %{used_at: at}, DateTime.utc_now()), do: {:ok, secret, []} end)
    {:ok, _, []} = Store.write(fn -> with {:ok, host} <- Store.update(Host, host_id, %{enrolled_at: at}, DateTime.utc_now()), do: {:ok, host, []} end)
    :ok
  end

  describe "a host whose agent is behind the build Symphony serves" do
    # An app update brings a new agent build, which Symphony serves at once: the run its ticket held waits for the
    # idle host that still runs the old one to take it, and never starts there on the old one.
    setup do
      binaries = Path.join(System.tmp_dir!(), "symphony-agent-builds-#{System.unique_integer([:positive])}")
      File.mkdir_p!(binaries)
      on_exit(fn -> File.rm_rf(binaries) end)
      Application.put_env(:symphony_elixir, :host_agent, Keyword.put(Application.get_env(:symphony_elixir, :host_agent), :binary_dir, binaries))
      File.write!(Path.join(binaries, "symphony-agent-linux-amd64"), "the old build")
      old = Base.encode16(:crypto.hash(:sha256, "the old build"), case: :lower)

      # Both hosts run the build served before the update; the full one has taken the new one already.
      full = host!("linux", 2, 2)
      idle = host!("linux", 2, 0)
      {:ok, []} = CommandStream.connect(idle, nil)
      report_facts!(idle, agent_digest: old, agent_arch: "amd64")
      refute_received {CommandStream, :command, %{type: "agent.update"}}

      # The app updates: it serves the new build.
      File.write!(Path.join(binaries, "symphony-agent-linux-amd64"), "the new build, a later one")
      new = Base.encode16(:crypto.hash(:sha256, "the new build, a later one"), case: :lower)
      report_facts!(full, slots_used: 2, agent_digest: new, agent_arch: "amd64")
      name = Enum.find(Infrastructure.list_hosts(), &(&1.id == idle)).name
      %{idle: idle, name: name, old: old, new: new}
    end

    test "the run waits, \"Host updating\", until the idle host reports the served build, then goes to it", ctx do
      issue = %Issue{id: @issue_id, identifier: "SY-1", title: "Fix it", state: "Todo"}

      # The hold lifted and the ticket goes at once: the idle host takes no run on its old build.
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, {:host_updating, ctx.name}}
      assert Dispatcher.hold(@ticket) == {:host_updating, ctx.name}
      assert HostHold.reason(issue, "web") == {"host #{ctx.name} is updating its agent to the build Symphony serves", :host_updating}
      assert RunStore.get_run_spec("run-1") == nil
      assert TicketEvents.query(@issue_id, types: ["run.dispatched", "run.finished"]) == []

      # Its next report, on the old build, sends it the update; the run still waits.
      report_facts!(ctx.idle, agent_digest: ctx.old, agent_arch: "amd64")
      new = ctx.new
      assert_receive {CommandStream, :command, %{type: "agent.update", sha256: ^new}}
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:held, {:host_updating, ctx.name}}

      # Back on the new build, the next dispatch places the run there.
      report_facts!(ctx.idle, agent_digest: ctx.new, agent_arch: "amd64", agent_started_at: DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 5)))
      assert Dispatcher.hold(@ticket) == nil
      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      idle = ctx.idle
      assert %{host_id: ^idle} = RunStore.get_run_spec("run-1")
      assert TicketEvents.query(@issue_id, types: ["run.placed_on_old_agent"]) == []
    end

    test "an update the agent declines leaves the run to its old build, which the host and the ticket say", ctx do
      report_facts!(ctx.idle, agent_digest: ctx.old, agent_arch: "amd64")
      assert_receive {CommandStream, :command, %{type: "agent.update", id: id}}
      {:ok, _command} = Control.decline(ctx.idle, id, "a runner is running in sandbox sy-9")

      assert Dispatcher.dispatch(@ticket, :implementation, run_id: "run-1") == {:ok, "run-1"}
      idle = ctx.idle
      name = ctx.name
      assert %{host_id: ^idle} = RunStore.get_run_spec("run-1")

      assert [%{payload: %{run_id: "run-1", host_id: ^idle, host_name: ^name, error: "a runner is running in sandbox sy-9", retry_at: retry_at}}] =
               TicketEvents.query(@issue_id, types: ["run.placed_on_old_agent"])

      assert is_binary(retry_at)
      host = Enum.find(Infrastructure.list_hosts(), &(&1.id == idle))
      assert Infrastructure.host_status(host) =~ "Agent update failed: a runner is running in sandbox sy-9. Takes runs on its old build until the next try at "
    end
  end

  defp host!(host_kind, slots_total, slots_used, capabilities \\ %{}, facts \\ []) do
    {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
    {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "host-#{System.unique_integer([:positive])}", agent_version: "0.1.4"})
    report_facts!(host.id, [host_kind: host_kind, slots_total: slots_total, slots_used: slots_used, capabilities: capabilities] ++ facts)
    host.id
  end

  # Reports host `host_id` with its kind's usual facts, overridden by `facts`.
  defp report_facts!(host_id, facts) do
    host_kind = Keyword.get(facts, :host_kind, "linux")
    {platform, images} = if host_kind == "linux", do: {"linux-arm64", [BuildInfo.run_image()]}, else: {"darwin-arm64", []}

    capacity = %{
      host_kind: host_kind,
      slots_total: Keyword.get(facts, :slots_total, 2),
      slots_used: Keyword.get(facts, :slots_used, 0),
      capabilities: Keyword.get(facts, :capabilities, %{}),
      platform: Keyword.get(facts, :platform, platform),
      run_images: Keyword.get(facts, :run_images, images),
      claude_code: Keyword.get(facts, :claude_code, %{version: Release.version(), state: "ready"})
    }

    capacity = if sandboxes = Keyword.get(facts, :sandboxes), do: Map.put(capacity, :sandboxes, sandboxes), else: capacity
    capacity = if Keyword.get(facts, :places_by_runs), do: Map.put(capacity, :places_by_runs, true), else: capacity
    capacity = if available = Keyword.get(facts, :memory_available_mb), do: Map.put(capacity, :memory_available_mb, available), else: capacity

    report = %{status: "live", services: %{}, machine: Keyword.get(facts, :machine, %{}), capacity: capacity, agent_started_at: Keyword.get(facts, :agent_started_at)}
    report = Map.merge(report, facts |> Keyword.take([:agent_digest, :agent_arch]) |> Map.new())
    # What is on the VM besides sandboxes, which its replace reads.
    report = if contents = Keyword.get(facts, :contents), do: Map.put(report, :contents, contents), else: report
    {:ok, _host} = Infrastructure.report_host(host_id, report)
  end

  # The repository on its origin: a README and, unless `manifest` is nil, the fixture
  # manifest of that name (or the YAML of `{:yaml, yaml}`) as `.symphony/manifest.yml`. Answers the
  # commit.
  # The tree of a repository that holds only `yaml` as its manifest, written into `clone`.
  defp manifest_tree!(clone, yaml) do
    path = Path.join(System.tmp_dir!(), "manifest-#{System.unique_integer([:positive])}.yml")
    File.write!(path, yaml)
    {blob, 0} = git!(clone, ["hash-object", "-w", path])
    File.rm!(path)
    env = [{"GIT_INDEX_FILE", path <> ".index"} | @git_env]
    {_output, 0} = System.cmd("git", ["-C", clone, "update-index", "--add", "--cacheinfo", "100644,#{String.trim(blob)},.symphony/manifest.yml"], env: env)
    {tree, 0} = System.cmd("git", ["-C", clone, "write-tree"], env: env)
    File.rm!(path <> ".index")
    String.trim(tree)
  end

  defp origin!(root, manifest) do
    origin = Path.join([root, "remotes", "acme/web.git"])
    seed = Path.join(root, "seed")
    File.mkdir_p!(Path.dirname(origin))
    git!(root, ["init", "-q", "--bare", "-b", "main", origin])
    git!(root, ["init", "-q", "-b", "main", seed])
    File.write!(Path.join(seed, "README.md"), "hello\n")
    File.write!(Path.join(seed, "WORKFLOW.md"), "Work the ticket.\n")

    case manifest do
      nil ->
        :ok

      {:yaml, yaml} ->
        File.mkdir_p!(Path.join(seed, ".symphony"))
        File.write!(Path.join(seed, ".symphony/manifest.yml"), yaml)

      name ->
        File.mkdir_p!(Path.join(seed, ".symphony"))
        File.cp!(Path.join(@manifests, name <> ".yml"), Path.join(seed, ".symphony/manifest.yml"))
    end

    git!(seed, ["add", "."])
    git!(seed, ["commit", "-q", "-m", "seed"])
    git!(seed, ["push", "-q", origin, "main"])
    {commit, 0} = System.cmd("git", ["-C", seed, "rev-parse", "HEAD"], env: @git_env)
    String.trim(commit)
  end

  # The repository `web`, Symphony's managed clone of `acme/web`, and the `more` repositories' YAML.
  # The repository's network setting: two allowed domains, one of them written loosely, and one denied.
  defp network!(mode) do
    path = Workflow.symphony_file_path()

    File.write!(
      path,
      String.replace(
        File.read!(path),
        "execution:\n",
        "execution:\n  permissions:\n    network:\n      mode: #{mode}\n" <>
          "      allowed_domains: [API.example.com, '*.cdn.example.com', denied.example.com]\n" <>
          "      denied_domains: [denied.example.com]\n"
      )
    )

    Cache.clear()
  end

  defp write_symphony!(root, more \\ "") do
    File.write!(Workflow.symphony_file_path(), """
    issues:
      provider: memory
    repositories:
      - key: web
        route:
          projects: [web]
        workspace:
          source: git@github.com:acme/web.git
    #{more}workspaces:
      root: #{Path.join(root, "workspaces")}
      clones_root: #{Path.join(root, "clones")}
    execution:
      harnesses:
        codex:
          command: codex app-server
    runs:
      default: {harness: codex, provider: openai, model: gpt-test}
    """)

    Cache.clear()
  end

  # A pull request's head branch on `origin`, one commit past its base: its head commit.
  defp pull_request_head!(root, branch) do
    seed = Path.join(root, "seed")
    git!(seed, ["checkout", "-q", "-B", branch, "main"])
    File.write!(Path.join(seed, "#{branch}.txt"), "work\n")
    git!(seed, ["add", "."])
    git!(seed, ["commit", "-q", "-m", branch])
    git!(seed, ["push", "-q", Path.join([root, "remotes", "acme/web.git"]), branch])
    git!(seed, ["checkout", "-q", "main"])
    rev_parse!(seed, branch)
  end

  # A ticket's branch as an earlier run left it in Symphony's clone: one commit off origin's main as
  # it stands now, made by `change` in the seed. Its head commit.
  defp ticket_branch!(root, clone, branch, change) do
    seed = Path.join(root, "seed")
    git!(seed, ["checkout", "-q", "-B", "work-#{System.unique_integer([:positive])}", "main"])
    change.(seed)
    git!(seed, ["add", "-A"])
    git!(seed, ["commit", "-q", "-m", branch])
    head = rev_parse!(seed, "HEAD")
    git!(seed, ["push", "-q", clone, "HEAD:refs/heads/#{branch}"])
    git!(seed, ["checkout", "-q", "main"])
    head
  end

  # A commit that writes `file` on `branch` as origin has it, pushed to origin alone: its head.
  defp origin_commit!(root, branch, file) do
    seed = Path.join(root, "seed")
    origin = Path.join([root, "remotes", "acme/web.git"])
    work = "update-#{System.unique_integer([:positive])}"
    git!(seed, ["fetch", "-q", origin, "+refs/heads/#{branch}:refs/heads/#{work}"])
    git!(seed, ["checkout", "-q", work])
    File.write!(Path.join(seed, file), "update\n")
    git!(seed, ["add", "-A"])
    git!(seed, ["commit", "-q", "-m", file])
    git!(seed, ["push", "-q", origin, "HEAD:refs/heads/#{branch}"])
    git!(seed, ["checkout", "-q", "main"])
    rev_parse!(seed, work)
  end

  # The fixture manifest `name` as the seed's manifest, with `files` beside it.
  defp put_manifest!(seed, name, files) do
    File.cp!(Path.join(@manifests, name <> ".yml"), Path.join(seed, ".symphony/manifest.yml"))
    for {path, contents} <- files, do: File.write!(Path.join(seed, path), contents)
  end

  # The cal_com manifest committed on origin's main over the one there: the new base commit.
  defp push_cal_com_manifest!(root) do
    seed = Path.join(root, "seed")
    File.cp!(Path.join(@manifests, "cal_com.yml"), Path.join(seed, ".symphony/manifest.yml"))
    git!(seed, ["commit", "-q", "-am", "linux"])
    git!(seed, ["push", "-q", Path.join([root, "remotes", "acme/web.git"]), "main"])
    git_output!(seed, ["rev-parse", "HEAD"])
  end

  # A commit on origin's main that writes `path`: the new base commit.
  defp push_file!(root, path, contents) do
    seed = Path.join(root, "seed")
    File.write!(Path.join(seed, path), contents)
    git!(seed, ["add", path])
    git!(seed, ["commit", "-q", "-m", path])
    git!(seed, ["push", "-q", Path.join([root, "remotes", "acme/web.git"]), "main"])
    git_output!(seed, ["rev-parse", "HEAD"])
  end

  # A commit on origin's main that adds `comment` to its manifest: the new base commit.
  defp push_manifest_change!(root, comment) do
    seed = Path.join(root, "seed")
    File.write!(Path.join(seed, ".symphony/manifest.yml"), comment, [:append])
    git!(seed, ["commit", "-q", "-am", "base"])
    git!(seed, ["push", "-q", Path.join([root, "remotes", "acme/web.git"]), "main"])
    git_output!(seed, ["rev-parse", "HEAD"])
  end

  defp rev_parse!(dir, ref) do
    {sha, 0} = System.cmd("git", ["-C", dir, "rev-parse", ref], env: @git_env)
    String.trim(sha)
  end

  defp sha256(contents), do: :sha256 |> :crypto.hash(contents) |> Base.encode16(case: :lower)

  # The repository's manifest committed on origin's main: the commit it is on.
  defp push_manifest!(root) do
    seed = Path.join(root, "seed")
    File.mkdir_p!(Path.join(seed, ".symphony"))
    File.cp!(Path.join(@manifests, "cal_com.yml"), Path.join(seed, ".symphony/manifest.yml"))
    git!(seed, ["add", "."])
    git!(seed, ["commit", "-q", "-m", "manifest"])
    git!(seed, ["push", "-q", Path.join([root, "remotes", "acme/web.git"]), "main"])
    git_output!(seed, ["rev-parse", "HEAD"])
  end

  defp push_workflow!(root, content) do
    seed = Path.join(root, "seed")
    File.write!(Path.join(seed, "WORKFLOW.md"), content)
    git!(seed, ["commit", "-q", "-am", "workflow"])
    git!(seed, ["push", "-q", Path.join([root, "remotes", "acme/web.git"]), "main"])
    git_output!(seed, ["rev-parse", "HEAD"])
  end

  defp git_output!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], env: @git_env)
    String.trim(output)
  end

  defp git!(dir, args) do
    {_output, 0} = System.cmd("git", ["-C", dir | args], env: @git_env, stderr_to_stdout: true)
  end

  defp expire_claude_token! do
    past = DateTime.utc_now() |> DateTime.add(-1, :day) |> DateTime.to_iso8601()
    secret = Store.read(fn -> Enum.find(Store.all(Secret), &(&1.name == "@symphony/CLAUDE_CODE_OAUTH_TOKEN")) end)
    {:ok, _updated, []} = Store.write(fn -> with {:ok, updated} <- Store.update(Secret, secret.id, %{expires_at: past}, DateTime.utc_now()), do: {:ok, updated, []} end)
  end
end
