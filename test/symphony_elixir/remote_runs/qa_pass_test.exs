defmodule SymphonyElixir.RemoteRuns.QaPassTest do
  # A QA pass that goes to a host (SymphonyElixir.RemoteRuns.QaPass): dispatched once the guards,
  # run on Symphony's clone at the pull request's head, let it go (SymphonyElixir.QaVerification),
  # and its verdict applied from the run's end as a pass on this Mac is applied. The Mac verdict
  # suite's twins on this path are in qa_pass_verdicts_test.exs.
  use SymphonyElixir.TestSupport
  import SymphonyElixir.QaVerificationSupport

  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.{HostDispatchDouble, Infrastructure, QaVerification, TicketEvents, TicketPullRequest, UsageLimit}
  alias SymphonyElixir.Infrastructure.CommandStream
  alias SymphonyElixir.QaAgent.Selection
  alias SymphonyElixir.QaVerificationSupport.{FakeFixer, NothingToVerifyPolicy, OnceEmptyPolicy, RunPolicy, SkipPolicy}
  alias SymphonyElixir.QaVerificationSupport.{LabelledUnplacedPolicy, ReachPolicy, TwoClientPolicy, UnplacedPolicy}
  alias SymphonyElixir.RemoteRuns.{Control, FinishedRun, HostRun, QaPass, SteppedQa}
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.TestSupport.QaMap

  @repo_key "repo-qa-verification"
  @issue_id "issue-qa-verification"
  @pr_url "https://github.com/acme/repo/pull/816"
  @profile %{kind: :qa, harness: "claude", model: "claude-test", effort: nil}

  setup do
    :ok = RunStore.clear()
    write_workflow_file!(Workflow.workflow_file_path())
    Application.put_env(:symphony_elixir, :memory_tracker_recipient, self())
    HostDispatchDouble.install()
    :ok = put_ticket_record(@issue_id, @repo_key)
    :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: @pr_url, branch: "auto/TP-816"})

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
      RunStore.clear()
    end)

    :ok
  end

  defp pass(head), do: %{head: head, pr_url: @pr_url, playbooks: ["cli"], environments: nil, checks: [], unprovable: %{unselected: [], dev_server_ruled_out: nil}}

  defp pass_end(verdict, extra \\ %{}), do: Map.merge(%{verdict: verdict, gaps: [], app_started: true, error: nil, files: %{}}, extra)

  defp apply_pass(pass_end, head \\ String.duplicate("c", 40), run_id \\ "run-qa") do
    opts = [settings: settings!(), repo_key: @repo_key, run_id: run_id] ++ stand_ins()
    QaVerification.apply_host_pass(issue(), pass(head), pass_end, opts)
  end

  @passed %{"verdict" => "pass", "summary" => "Every journey worked.", "steps" => [%{"name" => "Open the page", "status" => "pass"}]}

  defp stand_ins, do: [fixer: FakeFixer, symphony_repo_key: "repo-symphony", start_task: &publish_at_once/1]

  # The guards of a pass on a host, run on Symphony's clone at the pull request's head.
  defp run_on_host(opts) do
    guards = [settings: settings!(), repo_key: @repo_key, qa_policy: RunPolicy] ++ stand_ins()
    QaVerification.run_on_host(issue(), Keyword.merge(guards, opts))
  end

  defp clone_at_head! do
    {clone, head} = git_workspace!()
    HostDispatchDouble.qa_head_at({:ok, %{clone: clone, head: head}})
    {clone, head}
  end

  describe "the guards before dispatch" do
    test "let a pass go to a host: they read its head in Symphony's clone, and it carries the job's prompt, the pass and its head's branch, and waits for its end" do
      {clone, head} = clone_at_head!()
      test_pid = self()

      gh_runner = fn args, _opts ->
        send(test_pid, {:gh, args})
        {:ok, Jason.encode!(%{"number" => 816, "url" => @pr_url, "title" => "TP-816: A flag", "body" => " "})}
      end

      task = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_policy: ReachPolicy, gh_runner: gh_runner) end)

      assert_receive {:qa_head, "auto/TP-816"}, 10_000
      assert_receive {:host_dispatched, run_id, ticket, :qa, opts}, 10_000
      assert ticket == %{repo_key: @repo_key, issue_id: @issue_id, identifier: "TP-816"}
      assert %{head: ^head, pr_branch: "auto/TP-816", playbooks: ["cli"], checks: []} = opts[:qa]

      # The pass carries the clients the change reaches, and the host is picked by their platforms.
      assert opts[:qa].passes == [%{part: "cli", platform: nil, catalogs: []}]
      assert RepoManifest.placement(QaMap.connected(), :qa, qa_passes: opts[:qa].passes) == [{:linux, %{}}]
      assert opts[:branch] == "qa/TP-816"
      assert opts[:qa_steps] == []
      assert opts[:prompt] =~ "## This pass runs on a host"
      assert opts[:prompt] =~ "The PR is #{@pr_url}."
      assert_received {:gh, ["pr", "view", @pr_url | _fields]}
      assert opts[:prompt] =~ "Title: <github_pr_title>\nTP-816: A flag\n</github_pr_title>\nDescription:\n(empty)"
      # Each tool by its marker, which the runner's harness spells when the pass's session starts.
      assert opts[:prompt] =~ "Drive the products through the `{{tool_family:ui_}}` tools\n(`{{tool:ui_start_app}}` starts a product's app environment"
      assert opts[:prompt] =~ "End the pass with one `{{tool:qa_verdict}}` call."
      assert SymphonyElixir.ToolNames.fill_markers!(opts[:prompt], "claude") =~ "End the pass with one `mcp__symphony__qa_verdict` call."
      # Which word a step's `environment` takes is its product's, which the dispatcher adds from the manifest.
      refute opts[:prompt] =~ ~r/`(fixture|live)`|live server/
      refute opts[:workspace]
      assert File.ls!(clone) == [".git"]

      :ok = HostRun.notify_end(run_id, :decided)
      assert Task.await(task) == :ok
    end

    test "a pass whose host refuses runs, or that the dispatch holds, is held as a coding run is, never failed" do
      clone_at_head!()
      {:ok, %{token: token}} = Infrastructure.mint_enrolment_token("pac_owned")
      {:ok, %{host: host}} = Infrastructure.enrol_host(token, %{name: "mac-vm", agent_version: "0.3.0"})
      HostDispatchDouble.place_on(host.id)
      why = "this host has no runner cache"

      task = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: []) end)
      assert_receive {:host_dispatched, run_id, _ticket, :qa, _opts}, 10_000
      {:ok, command_id} = CommandStream.send(host.id, %{type: "run.start", run_id: run_id})

      capture_log(fn ->
        assert {:ok, _command} = Control.decline(host.id, command_id, why, {:permanent, "2026-12-08T10:00:00Z"})
        assert Task.await(task, 10_000) == {:error, {:host_held, {:start_refused, "mac-vm", why}}}
      end)

      # GitHub is offline here: the pass is sent all the same, and the log says what it goes without.
      HostDispatchDouble.answer({:held, :no_free_slot})
      held = {:error, {:host_held, :no_free_slot}}
      log = capture_log(fn -> assert run_on_host(run_profile: @profile, qa_steps: []) == held end)
      assert log =~ "issue_identifier=TP-816 starts without its pull request's description"
    end

    test "send the steps of phases.qa, and no branch when the pull request names none: its head is read on the pull request's own" do
      clone_at_head!()
      :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: @pr_url})
      task = Task.async(fn -> run_on_host(run_profile: @profile) end)

      assert_receive {:qa_head, {:pull, 816}}, 10_000
      assert_receive {:host_dispatched, run_id, _ticket, :qa, opts}, 10_000
      assert %{pr_branch: nil} = opts[:qa]
      assert opts[:qa_steps] == SymphonyElixir.PhaseSteps.steps(:qa)

      :ok = HostRun.notify_end(run_id, :decided)
      assert Task.await(task) == :ok

      # A pull request URL that names no number names no head.
      :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: "https://github.com/acme/repo"})
      QaPass.head(issue(), @repo_key)
      assert_received {:qa_head, nil}
    end

    test "that end the pass record their outcome and dispatch nothing" do
      {_clone, head} = clone_at_head!()

      assert :ok = run_on_host(run_profile: @profile, qa_policy: SkipPolicy)
      refute_received {:host_dispatched, _run_id, _ticket, _kind, _opts}
      assert [%{outcome: "skip", head_sha: ^head}] = verdicts()
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
    end

    test "on a ticket with no open pull request pause it, reading no head" do
      :ok = RunStore.clear()
      :ok = put_ticket_record(@issue_id, @repo_key)

      capture_log(fn -> assert :ok = run_on_host(run_profile: @profile) end)
      refute_received {:qa_head, _branch}
      refute_received {:host_dispatched, _run_id, _ticket, _kind, _opts}
      assert verdicts() == []
      assert %{question: question} = deciding()
      assert question =~ "has no open pull request"
    end

    test "on a head the clone cannot read end the run in its error, recording nothing" do
      HostDispatchDouble.qa_head_at({:error, {:qa_head_unreachable, "auto/TP-816", "fatal: couldn't find remote ref"}})

      assert run_on_host(run_profile: @profile) == {:error, {:qa_head_unreachable, "auto/TP-816", "fatal: couldn't find remote ref"}}
      refute_received {:host_dispatched, _run_id, _ticket, _kind, _opts}
      assert verdicts() == []
    end

    test "on a clone that cannot be made now are held as a run's dispatch is, naming why, and send nothing anywhere" do
      held = {:host_held, {:clone_missing, "/clones/acme/repo", "another clone or fetch of it is still under way"}}
      HostDispatchDouble.qa_head_at({:error, held})

      assert run_on_host(run_profile: @profile) == {:error, held}
      refute_received {:host_dispatched, _run_id, _ticket, _kind, _opts}
      assert verdicts() == []
    end

    test "on a local nothing to verify GitHub disagrees with fetch the clone's origin once, read the head again and decide again" do
      {clone, head} = clone_at_head!()
      test = self()

      fetch_origin = fn path ->
        send(test, {:fetched, path})
        {"", 0}
      end

      opts = [run_profile: @profile, qa_steps: [], qa_policy: OnceEmptyPolicy, gh_runner: github_diff(head, 3)]
      task = Task.async(fn -> run_on_host([fetch_origin: fetch_origin] ++ opts) end)

      assert_receive {:host_dispatched, run_id, _ticket, :qa, _opts}, 10_000
      assert_received {:qa_head, "auto/TP-816"}
      assert_received {:fetched, ^clone}
      assert_received {:qa_head, "auto/TP-816"}

      :ok = HostRun.notify_end(run_id, :decided)
      assert Task.await(task) == :ok
    end

    test "pause the ticket when the clone still finds nothing, or cannot fetch its origin, and end in the error of a head it cannot read again" do
      {clone, head} = clone_at_head!()
      test = self()
      paused? = fn -> match?({:ok, %{reasons: [_ | _]}}, SymphonyElixir.Pauses.get({:ticket, @repo_key, @issue_id})) end
      nothing = [run_profile: @profile, qa_policy: NothingToVerifyPolicy, gh_runner: github_diff(head, 3)]

      capture_log(fn -> assert :ok = run_on_host([fetch_origin: fn _clone -> {"", 0} end] ++ nothing) end)
      assert paused?.()
      refute_received {:host_dispatched, _run_id, _ticket, _kind, _opts}

      :ok = RunStore.clear()
      :ok = put_ticket_record(@issue_id, @repo_key)
      :ok = TicketPullRequest.put(@repo_key, @issue_id, %{pr_url: @pr_url, branch: "auto/TP-816"})

      refused = fn path ->
        send(test, {:fetched, path})
        {"fatal: no origin", 128}
      end

      log = capture_log(fn -> assert :ok = run_on_host([fetch_origin: refused] ++ nothing) end)
      assert log =~ "clone could not fetch its origin again (status 128): fatal: no origin"
      assert_received {:fetched, ^clone}
      assert paused?.()

      unreachable = {:error, {:qa_head_unreachable, "auto/TP-816", "fatal: couldn't find remote ref"}}

      fetch_origin = fn _clone ->
        HostDispatchDouble.qa_head_at(unreachable)
        {"", 0}
      end

      assert run_on_host([fetch_origin: fetch_origin] ++ nothing) == unreachable
    end
  end

  describe "a change reaching two clients" do
    # Each pass's run ends as the runner reports it, handed back to the QA run that waits on it.
    defp end_pass(run_id, opts, verdict) do
      spec = %{kind: "qa", ticket: %{repo_key: @repo_key, issue_id: @issue_id}, qa: opts[:qa]}
      payload = %{"outcome" => "passed", "qa" => %{"verdict" => verdict, "app_started" => true}}
      assert QaPass.apply_end(run_id, spec, payload, start_task: &publish_at_once/1) == :decided
    end

    test "gets one pass per client and platform, each placed by its platform and judged apart; the worst verdict is the ticket's, naming its pass" do
      {_clone, head} = clone_at_head!()
      task = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_policy: TwoClientPolicy) end)

      # The command line's pass first, on Linux; it passes.
      assert_receive {:host_dispatched, cli_run, _ticket, :qa, cli_opts}, 10_000
      assert %{playbooks: ["cli"], passes: [%{part: "cli", platform: nil}], combined: true, head: ^head} = cli_opts[:qa]
      assert RepoManifest.placement(QaMap.manifest(), :qa, qa_passes: cli_opts[:qa].passes) == [{:linux, %{}}]
      end_pass(cli_run, cli_opts, @passed)

      # Then the app's, on a Mac with a desktop, where its build starts, with the gallery as
      # its instrument; it fails.
      assert_receive {:host_dispatched, mac_run, _ticket, :qa, mac_opts}, 10_000
      assert mac_run != cli_run
      assert %{playbooks: ["macos_app"], passes: [%{part: "mac", platform: :macos, catalogs: ["gallery"]}]} = mac_opts[:qa]
      assert RepoManifest.placement(QaMap.manifest(), :qa, qa_passes: mac_opts[:qa].passes) == [{:macos, %{"desktop" => true}}]
      failed = %{"verdict" => "fail", "summary" => "The row is gone.", "steps" => [%{"name" => "Save", "status" => "fail", "details" => "no row"}], "findings" => ["Saving shows no row."]}
      end_pass(mac_run, mac_opts, failed)

      # The repository's own playbook, which no pass names, runs last in a pass of its own.
      assert_receive {:host_dispatched, rest_run, _ticket, :qa, rest_opts}, 10_000
      assert %{playbooks: ["api"], passes: []} = rest_opts[:qa]
      end_pass(rest_run, rest_opts, @passed)

      assert Task.await(task) == :ok

      # Each pass's verdict is on the ticket; the ticket's is the fail, naming the app's pass.
      judged = for %{payload: payload} <- TicketEvents.query(@issue_id, types: ["qa_pass.judged"]), do: {payload.part, payload[:platform], payload.verdict}
      assert Enum.sort(judged) == [{"cli", nil, "pass"}, {"mac", "macos", "fail"}, {"other", nil, "pass"}]
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "cli: pass; mac on macos: fail; the other playbooks: pass. mac on macos: The row is gone."
      assert report =~ "mac on macos: Save"

      # The next QA run gives each pass what the earlier one judged of its own steps, never another pass's.
      again = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_policy: TwoClientPolicy) end)
      assert_receive {:host_dispatched, cli_again, _ticket, :qa, cli_opts}, 10_000
      assert cli_opts[:prompt] =~ "- Open the page: pass"
      refute cli_opts[:prompt] =~ "- Save: fail"
      end_pass(cli_again, cli_opts, @passed)
      assert_receive {:host_dispatched, mac_again, _ticket, :qa, mac_opts}, 10_000
      assert mac_opts[:prompt] =~ "- Save: fail: no row"
      refute mac_opts[:prompt] =~ "- Open the page: pass"
      end_pass(mac_again, mac_opts, @passed)
      assert_receive {:host_dispatched, rest_again, _ticket, :qa, rest_opts}, 10_000
      end_pass(rest_again, rest_opts, @passed)
      assert Task.await(again) == :ok
    end

    defp journey(opts), do: opts[:prompt] |> String.split("Journeys to verify") |> Enum.at(1) |> String.split("This ticket has a plan") |> hd()

    test "routes each QA check of the plan to the pass of the client and platform it names; one no pass drives is not covered and stays open" do
      qa = fn fields -> Map.merge(%{kind: "evidence", statement: "Walked.", proof: "qa", type: "qa_step", expect: "It works"}, fields) end

      checks = [
        %{kind: "outcome", statement: "Rows save.", proof: "test"},
        qa.(%{action: "Run the save command", part: "cli"}),
        qa.(%{action: "Save a row in the window", part: "mac", platform: "macos"}),
        qa.(%{action: "Save a row on the phone", part: "mac", platform: "ios"}),
        qa.(%{action: "Read the saved rows"})
      ]

      plan = %{reason: "Grooming", by: "grooming", shape: "single", layers: ["screen"], summary: "Rows save.", text: "Save rows."}
      plan = Map.merge(plan, %{checks: checks, size: %{tokens: 1, runs: 1}})
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, plan)
      clone_at_head!()
      merge_conductor = fn _issue, _repo_key -> {:none, nil} end
      task = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_policy: TwoClientPolicy, merge_conductor: merge_conductor) end)
      not_covered = [%{check_id: "c4", part: "mac", platform: "ios"}]

      # The command line's pass walks its own check and the one that names no client.
      assert_receive {:host_dispatched, cli_run, _ticket, :qa, cli_opts}, 10_000
      # The prompt holds the whole plan; the steps to walk are the pass's own.
      assert journey(cli_opts) =~ "Run the save command"
      assert journey(cli_opts) =~ "Read the saved rows"
      refute journey(cli_opts) =~ "Save a row"
      assert cli_opts[:qa].not_covered == not_covered
      end_pass(cli_run, cli_opts, @passed)

      # The app's pass on macOS walks the macOS check, never the iOS one: no pass drives the app on iOS.
      assert_receive {:host_dispatched, mac_run, _ticket, :qa, mac_opts}, 10_000
      assert journey(mac_opts) =~ "Save a row in the window"
      assert journey(mac_opts) =~ "Read the saved rows"
      refute journey(mac_opts) =~ "Run the save command"
      refute journey(mac_opts) =~ "Save a row on the phone"
      end_pass(mac_run, mac_opts, @passed)

      # The playbooks no pass names walk only the check that names no client.
      assert_receive {:host_dispatched, rest_run, _ticket, :qa, rest_opts}, 10_000
      assert journey(rest_opts) =~ "Read the saved rows"
      refute journey(rest_opts) =~ "Save a row"
      refute journey(rest_opts) =~ "Run the save command"
      end_pass(rest_run, rest_opts, @passed)

      assert Task.await(task) == :ok

      # Every pass passed, and the report lists the check no pass covered; it stays open, so the
      # ticket goes back to Rework instead of merging.
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "### Not covered"
      assert report =~ "- c4: mac on ios"
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert "c4" in Enum.map(SymphonyElixir.TicketChecks.open(@issue_id), & &1.id)
    end

    test "a change the map does not place walks every QA check of the plan in one pass, and none is held as not covered" do
      qa = fn fields -> Map.merge(%{kind: "evidence", statement: "Walked.", proof: "qa", type: "qa_step", expect: "It works"}, fields) end

      checks = [
        qa.(%{action: "Run the save command", part: "cli"}),
        qa.(%{action: "Save a row on the phone", part: "mac", platform: "ios"}),
        qa.(%{action: "Read the saved rows"})
      ]

      plan = %{reason: "Grooming", by: "grooming", shape: "single", layers: ["screen"], summary: "Rows save.", text: "Save rows."}
      plan = Map.merge(plan, %{checks: checks, size: %{tokens: 1, runs: 1}})
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, plan)
      clone_at_head!()
      merge_conductor = fn _issue, _repo_key -> {:none, nil} end
      task = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_policy: UnplacedPolicy, merge_conductor: merge_conductor) end)

      assert_receive {:host_dispatched, run_id, _ticket, :qa, opts}, 10_000
      assert %{passes: [], not_covered: []} = opts[:qa]
      assert journey(opts) =~ "Run the save command"
      assert journey(opts) =~ "Save a row on the phone"
      assert journey(opts) =~ "Read the saved rows"
      end_pass(run_id, opts, @passed)

      assert Task.await(task) == :ok
      assert_received {:memory_tracker_comment, @issue_id, report}
      refute report =~ "### Not covered"
    end

    test "a change the map does not place, its passes picked by labels, walks every QA check in each pass" do
      qa = fn fields -> Map.merge(%{kind: "evidence", statement: "Walked.", proof: "qa", type: "qa_step", expect: "It works"}, fields) end

      checks = [
        qa.(%{action: "Run the save command", part: "cli"}),
        qa.(%{action: "Save a row on the phone", part: "mac", platform: "ios"})
      ]

      plan = %{reason: "Grooming", by: "grooming", shape: "single", layers: ["screen"], summary: "Rows save.", text: "Save rows."}
      {:ok, _plan} = SymphonyElixir.TicketPlan.write(@repo_key, @issue_id, Map.merge(plan, %{checks: checks, size: %{tokens: 1, runs: 1}}))
      clone_at_head!()
      merge_conductor = fn _issue, _repo_key -> {:none, nil} end
      task = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_policy: LabelledUnplacedPolicy, merge_conductor: merge_conductor) end)

      for _pass <- 1..2 do
        assert_receive {:host_dispatched, run_id, _ticket, :qa, opts}, 10_000
        assert %{combined: true, not_covered: []} = opts[:qa]
        assert journey(opts) =~ "Run the save command"
        assert journey(opts) =~ "Save a row on the phone"
        end_pass(run_id, opts, @passed)
      end

      assert Task.await(task) == :ok
      assert_received {:memory_tracker_comment, @issue_id, report}
      refute report =~ "### Not covered"
    end

    test "a pass that does not end ends the QA run, and the next one runs every pass again; all passed is a pass" do
      {_clone, _head} = clone_at_head!()

      # A first pass held: no second pass runs, and the QA run ends held.
      HostDispatchDouble.answer({:held, :no_host})
      held = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_policy: TwoClientPolicy) end)
      assert {:error, {:host_held, :no_host}} = Task.await(held)
      assert_received {:host_dispatched, _held_run, _ticket, :qa, _opts}
      refute_received {:host_dispatched, _second_run, _ticket, :qa, _opts}

      HostDispatchDouble.answer(:placed)
      task = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_policy: TwoClientPolicy) end)

      for _pass <- 1..3 do
        assert_receive {:host_dispatched, run_id, _ticket, :qa, opts}, 10_000
        end_pass(run_id, opts, @passed)
      end

      assert Task.await(task) == :ok
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "cli: pass; mac on macos: pass; the other playbooks: pass."
    end

    test "a pass that ended without a verdict blocks the ticket, naming the pass" do
      clone_at_head!()
      task = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_policy: TwoClientPolicy) end)

      for verdict <- [@passed, nil, @passed] do
        assert_receive {:host_dispatched, run_id, _ticket, :qa, opts}, 10_000
        end_pass(run_id, opts, verdict)
      end

      assert Task.await(task) == :ok
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "mac on macos: the QA run on its host ended without a verdict"
    end

    test "a pass whose change did not build on its host sends the ticket to Rework, naming the pass" do
      clone_at_head!()
      task = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_policy: TwoClientPolicy) end)
      build = %{"kind" => "build", "product" => "mac", "command" => "make app", "exit_status" => 2, "output" => "ld: missing"}

      for faults <- [[], [build], []] do
        assert_receive {:host_dispatched, run_id, _ticket, :qa, opts}, 10_000
        spec = %{kind: "qa", ticket: %{repo_key: @repo_key, issue_id: @issue_id}, qa: opts[:qa]}
        payload = %{"outcome" => "passed", "qa" => %{"verdict" => @passed, "app_started" => true, "faults" => faults}}
        assert QaPass.apply_end(run_id, spec, payload) == :decided
      end

      assert Task.await(task) == :ok
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "make app"
      assert report =~ "mac on macos: "
    end
  end

  describe "a verdict from a host" do
    test "a pass moves to Merging, its gaps listed apart in the report" do
      gaps = [%{tool: "ui_drag", adapter: "web-playwright", reason: "no drag here"}]
      assert :ok = apply_pass(pass_end(@passed, %{gaps: gaps}))

      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** pass → Merging"
      assert report =~ "### Gaps (not failures)\n\n- `ui_drag` on web-playwright: no drag here\n"
    end

    test "a fail sends the ticket to Rework" do
      failed = %{"verdict" => "fail", "summary" => "Broken.", "steps" => [%{"name" => "Save", "status" => "fail", "details" => "no row"}], "findings" => ["Saving shows no row."]}
      assert :ok = apply_pass(pass_end(failed))
      assert_received {:memory_tracker_state_update, @issue_id, "Rework"}
    end

    test "a pass with nothing on screen to judge rests on an app having started" do
      none = %{"verdict" => "pass", "summary" => "Nothing to see.", "scope" => "none", "reason" => "a server-only change", "steps" => []}

      assert :ok = apply_pass(pass_end(none, %{app_started: false}))
      refute_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, rerunning}
      assert rerunning =~ "inconclusive"

      assert :ok = apply_pass(pass_end(none))
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
    end

    test "a run that ended without a verdict, or with one the tool would refuse, is a block naming why" do
      for {pass_end, why} <- [
            {pass_end(nil, %{error: "the sandbox ran out of memory"}), "the sandbox ran out of memory"},
            {pass_end(nil), "its agent recorded no verdict"},
            {pass_end(%{"verdict" => "maybe"}), "the recorded verdict is not one: `verdict` must be one of pass, fail or blocked."}
          ] do
        assert :ok = apply_pass(pass_end)
        refute_received {:memory_tracker_state_update, @issue_id, _state}
        assert_received {:memory_tracker_comment, @issue_id, report}
        assert report =~ "the QA run on its host ended without a verdict: #{why}", why
        flush_comments()
      end
    end
  end

  describe "a pass walked in steps on a host" do
    test "carries its steps to the host when phases.qa walks them" do
      clone_at_head!()
      review = %Step{id: "review", title: "Review", mode: "orchestrated", prompt: "Give the verdict."}
      task = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_step_list: [review]) end)

      assert_receive {:host_dispatched, run_id, _ticket, :qa, opts}, 10_000
      assert {:ok, %{steps: [%{id: "review"}], job: job}} = SteppedQa.read_pass(opts[:qa].stepped)
      assert %{earlier_passes: nil, approved: %{walk: nil, design: nil}} = job
      refute opts[:prompt] =~ "had QA passes before"

      :ok = HostRun.notify_end(run_id, :decided)
      assert Task.await(task) == :ok
    end

    defp commit!(clone, file) do
      File.write!(Path.join(clone, file), "changed")
      {_out, 0} = System.cmd("git", ["add", "."], cd: clone)
      {_out, 0} = System.cmd("git", ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", file], cd: clone)
      {head, 0} = System.cmd("git", ["rev-parse", "HEAD"], cd: clone)
      String.trim(head)
    end

    defp failed_on(details, finding) do
      step = %{"name" => "Walkthrough step 11: Header", "status" => "fail", "details" => details}
      found = %{"step" => "Step 11", "expected" => "right", "actual" => finding}
      %{"verdict" => "fail", "summary" => "No.", "steps" => [step], "findings" => [found]}
    end

    test "carries what the ticket's earlier passes decided, an older ruling the last verdict lacks with it, in the steps and in the one prompt" do
      {clone, first} = clone_at_head!()
      gap = %{"name" => "Step 11: Header", "status" => "pass", "details" => "Remark: links 24px apart, the prototype has 22.4px."}
      frame = %{"step" => "Step 16", "expected" => "48px above the footer", "actual" => "80px"}
      apply_pass(pass_end(%{"verdict" => "fail", "summary" => "No.", "steps" => [gap], "findings" => [frame]}), first)
      [%{id: finding_id}] = TicketEvents.query(@issue_id, types: ["finding.recorded"])
      second = commit!(clone, "shell.css")
      answer = %{finding_id: finding_id, how: "The footer's margin is 16px."}
      {:ok, _resolved} = TicketEvents.record(@repo_key, @issue_id, "finding.resolved", answer, actor: {:agent, "run-rework", "rework"}, head_sha: second)
      ran = %{"name" => "Step 1: Run symphony check", "status" => "pass", "details" => "It printed ok."}
      failed = Map.update!(failed_on("The Pressed story shows a stray outline.", "a stray outline"), "steps", &(&1 ++ [ran]))
      apply_pass(pass_end(failed), second, "run-qa-2")
      HostDispatchDouble.qa_head_at({:ok, %{clone: clone, head: commit!(clone, "header.css")}})

      review = %Step{id: "review", title: "Review", mode: "orchestrated", prompt: "Give the verdict."}
      task = Task.async(fn -> run_on_host(run_profile: @profile, qa_steps: [], qa_step_list: [review]) end)
      assert_receive {:host_dispatched, run_id, _ticket, :qa, opts}, 10_000
      assert {:ok, %{job: %{earlier_passes: earlier, approved: approved}}} = SteppedQa.read_pass(opts[:qa].stepped)
      # The step the last verdict passed is what this pass may leave standing.
      assert approved == %{walk: %{head: second, numbers: [1]}, design: nil}

      for text <- [earlier, opts[:prompt]] do
        assert text =~ "The last verdict: fail, on head #{String.slice(second, 0, 12)}. Files changed since, by a rework or a merge of the base branch (1): header.css."
        assert text =~ "- Walkthrough step 11: Header: fail: The Pressed story shows a stray outline."
        assert text =~ "An earlier verdict: fail, on head #{String.slice(first, 0, 12)}. Files changed since, by a rework or a merge of the base branch (2): header.css, shell.css."
        assert text =~ "- Step 11: Header: pass: Remark: links 24px apart, the prototype has 22.4px."
        assert text =~ "It was answered on head #{String.slice(second, 0, 12)}: The footer's margin is 16px."
        assert text =~ "Open: no run answered it."
      end

      assert opts[:prompt] =~ "This ticket had QA passes before this one."

      :ok = HostRun.notify_end(run_id, :decided)
      assert Task.await(task) == :ok
    end

    test "its end is applied as a stepped pass on this Mac is, and one that could not end is a block naming why" do
      stepped_pass = fn head -> Map.put(pass(head), :stepped, %{"pass" => "kept"}) end
      opts = [settings: settings!(), repo_key: @repo_key, run_id: "run-qa"] ++ stand_ins()
      head = String.duplicate("c", 40)
      passed = %{"result" => %{"verdict" => "pass", "summary" => "Every step worked.", "steps" => [%{"name" => "Open it", "status" => "pass"}]}, "tokens" => %{"total_tokens" => 40}}

      assert :ok = QaVerification.apply_host_pass(issue(), stepped_pass.(head), pass_end(nil, %{stepped: passed}), opts)
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "**Verdict:** pass → Merging"

      failed = %{"error" => "{:qa_agent_failed, :port_exit}", "tokens" => %{}}
      assert :ok = QaVerification.apply_host_pass(issue(), stepped_pass.(head), pass_end(nil, %{stepped: failed}), opts)
      refute_received {:memory_tracker_state_update, @issue_id, _state}
      assert_received {:memory_tracker_comment, @issue_id, blocked}
      assert blocked =~ "The QA run on its host could not end its pass."
    end
  end

  describe "the run's end" do
    defp spec(head), do: %{kind: "qa", ticket: %{repo_key: @repo_key, issue_id: @issue_id}, qa: pass(head)}

    defp await_end(run_id) do
      {:ok, _owner} = Registry.register(HostRun, run_id, nil)
      :ok
    end

    test "applies the verdict the runner held, with the evidence its notes name, records the decision and tells the waiting task" do
      head = String.duplicate("d", 40)
      await_end("run-qa")

      {:ok, _note} = TicketEvents.record(@repo_key, @issue_id, "note", %{text: "QA picture: qa-evidence/open.png"}, run_id: "run-qa", artifacts: ["artifact-open"])
      verdict = put_in(@passed, ["steps", Access.at(0), "evidence"], ["qa-evidence/open.png"])
      payload = %{"outcome" => "passed", "qa" => %{"verdict" => verdict, "gaps" => [%{"tool" => "ui_drag", "adapter" => "web-playwright", "reason" => "no drag"}], "app_started" => true}}

      fetch_issue = fn @issue_id -> {:ok, issue()} end
      opts = [fetch_issue: fetch_issue, settings: settings!(), start_task: &publish_at_once/1]
      assert QaPass.apply_end("run-qa", spec(head), payload, opts) == :decided

      assert_received {HostRun, "run-qa", :decided}
      assert_received {:memory_tracker_state_update, @issue_id, "Merging"}
      assert_received {:memory_tracker_comment, @issue_id, report}
      assert report =~ "artifact-open"
      assert report =~ "`ui_drag` on web-playwright: no drag"
      assert [%{payload: %{result: "decided", run_id: "run-qa"}}] = TicketEvents.query(@issue_id, types: ["run.decided"])
    end

    test "keys the evidence by the path the tool answered and by its artifact, never by a file name two products share" do
      await_end("run-qa")

      for {product, artifact} <- [{"web", "artifact-web"}, {"admin", "artifact-admin"}] do
        note = %{text: "QA picture: qa-evidence/#{product}/screenshot.png"}
        {:ok, _note} = TicketEvents.record(@repo_key, @issue_id, "note", note, run_id: "run-qa", artifacts: [artifact])
      end

      steps = [
        %{"name" => "Open the web page", "status" => "pass", "evidence" => ["qa-evidence/admin/screenshot.png"]},
        %{"name" => "Open the admin page", "status" => "pass", "evidence" => ["artifact-web", "screenshot.png"]}
      ]

      payload = %{"outcome" => "passed", "qa" => %{"verdict" => %{@passed | "steps" => steps}, "app_started" => true}}
      fetch_issue = fn @issue_id -> {:ok, issue()} end
      opts = [fetch_issue: fetch_issue, settings: settings!(), start_task: &publish_at_once/1]
      assert QaPass.apply_end("run-qa", spec("d"), payload, opts) == :decided

      evidence = Map.new(TicketEvents.query(@issue_id, types: ["evidence"]), &{&1.payload.step, &1})
      assert evidence["Open the web page"].artifacts == ["artifact-admin"]
      assert evidence["Open the admin page"].artifacts == ["artifact-web"]
      assert evidence["Open the admin page"].payload.links == ["screenshot.png"]
    end

    test "a usage limit that ended the run holds it as on the Mac: no verdict, no report, no decision, and the task ends on the limit" do
      info = %{
        provider: "anthropic",
        scope: :all,
        source: :rate_limit_event,
        window: "seven_day",
        resets_at: ~U[2026-10-19 16:00:00Z],
        utilization: nil,
        overage: "rejected"
      }

      unreachable = %{provider: "anthropic", scope: :all, source: :api_unreachable, error: "ENOTFOUND", window: nil, resets_at: nil}
      unreachable = Map.put(unreachable, :utilization, nil)
      sign_in = Map.put(unreachable, :cause, :sign_in)

      for held <- [info, unreachable, sign_in] do
        await_end("run-qa")
        payload = %{"outcome" => "failed", "error" => "the agent hit its limit", "usage_limit" => held |> UsageLimit.to_report() |> Jason.encode!() |> Jason.decode!()}

        log = capture_log(fn -> assert QaPass.apply_end("run-qa", spec("e"), payload, settings: settings!()) == :held end)
        assert log =~ "could not run (provider usage limit or unreachable model API)"

        assert_received {HostRun, "run-qa", {:held, {:usage_limited, ^held}}}
        Registry.unregister(HostRun, "run-qa")
      end

      assert verdicts() == []
      assert TicketEvents.query(@issue_id, types: ["run.decided"]) == []
      refute_received {:memory_tracker_comment, _issue_id, _body}
      refute_received {:memory_tracker_state_update, _issue_id, _state}
      refute blocked?(@issue_id)
      refute deciding()
    end

    test "a ticket it cannot read fails the decision; a stopped run applies nothing" do
      await_end("run-qa")

      fetch_issue = fn _id -> {:error, :gone} end
      failed_end = %{outcome: "failed", error: "boom"}
      assert QaPass.apply_end("run-qa", spec("e"), failed_end, fetch_issue: fetch_issue, settings: settings!()) == :failed
      assert_received {HostRun, "run-qa", {:failed, failed}}
      assert failed == "Symphony could not apply the QA verdict. Its log has the details."
      assert [%{payload: %{result: "failed"}}] = TicketEvents.query(@issue_id, types: ["run.decided"])

      refused = %{spec("e") | ticket: %{repo_key: "", issue_id: @issue_id}}
      opts = [fetch_issue: fetch_issue, settings: settings!()]
      log = capture_log(fn -> assert QaPass.apply_end("run-refused", refused, %{outcome: "failed"}, opts) == :failed end)
      assert log =~ "The decision on QA run run-refused was not recorded"

      assert QaPass.apply_end("run-qa", spec("e"), %{"outcome" => "stopped", "error" => "stopped by you"}) == :skipped
      assert_received {HostRun, "run-qa", {:ended, "stopped", "stopped by you"}}
      refute_received {:memory_tracker_state_update, _issue_id, _state}
    end

    test "a run lost with its runner or host applies nothing and records no decision, waited on or not" do
      await_end("run-qa")
      assert QaPass.apply_end("run-qa", spec("e"), %{"outcome" => "lost", "error" => "The runner is gone."}) == :skipped
      assert_received {HostRun, "run-qa", {:ended, "lost", "The runner is gone."}}

      # Symphony restarted under the run: no task waits on it, and the ticket's next pass runs.
      assert QaPass.apply_end("run-gone", spec("e"), %{"outcome" => "lost"}) == :skipped
      assert TicketEvents.query(@issue_id, types: ["run.decided"]) == []
      refute_received {:memory_tracker_state_update, _issue_id, _state}
    end

    test "FinishedRun hands a QA run's end to the pass" do
      await_end("run-qa")
      assert FinishedRun.start("run-qa", spec("f"), %{"outcome" => "stopped"}) == :ok
      assert_receive {HostRun, "run-qa", {:ended, "stopped", nil}}
    end
  end

  describe "an epic review's pass" do
    defp epic_job do
      %{
        issue: issue("Epic Review"),
        epic_review: true,
        epic_checks: [],
        base_ref: "origin/main",
        sha: String.duplicate("a", 40),
        workspace_path: System.tmp_dir!(),
        repo_key: @repo_key,
        run_id: "run-epic",
        playbooks: Selection.playbooks(%{playbooks: %{}}),
        token_limit: nil,
        run_profile: @profile
      }
    end

    defp review_epic(opts \\ []), do: QaPass.review_epic(epic_job(), settings!(), [run_profile: @profile] ++ opts)

    defp epic_spec, do: %{kind: "qa", ticket: %{repo_key: @repo_key, issue_id: @issue_id}, qa: Map.put(pass("a"), :epic_review, true)}

    defp await_epic(answer) do
      task = Task.async(fn -> review_epic() end)
      assert_receive {:host_dispatched, run_id, _ticket, :qa, opts}, 10_000
      :ok = HostRun.notify_end(run_id, answer)
      {Task.await(task), opts}
    end

    test "goes to a host at the base branch's head and comes back as the verdict its agent recorded, with its gaps and evidence" do
      gaps = [%{tool: "ui_drag", adapter: "mac2", reason: "no drag"}]
      pass_end = %{verdict: @passed, gaps: gaps, app_started: true, error: nil, faults: [], files: %{"open.png" => "artifact-open"}}

      assert {{:ok, %{result: result}}, opts} = await_epic({:pass, pass_end})
      assert %{verdict: :pass, gaps: ^gaps, artifacts: %{files: %{"open.png" => "artifact-open"}}} = result
      assert %{head: head, pr_branch: "main", pr_url: nil, epic_review: true, playbooks: [_ | _]} = opts[:qa]
      assert head == String.duplicate("a", 40)
      assert opts[:branch] == "qa/TP-816"
      refute_received {:qa_head, _source}
    end

    test "carries the epic prompt's host form: a sandbox checkout, the CI runs Symphony read, no worktree and no gh" do
      pass_end = %{verdict: @passed, gaps: [], app_started: true, error: nil, faults: [], files: %{}}
      assert {{:ok, _result}, opts} = await_epic({:pass, pass_end})
      prompt = String.replace(opts[:prompt], ~r/\s+/, " ")

      assert prompt =~ "checkout in a sandbox on a host"
      assert prompt =~ "CI runs: Symphony could not read the runs on this commit."
      assert prompt =~ "## This pass runs on a host"
      refute prompt =~ "worktree"
      refute prompt =~ "gh run"
      refute prompt =~ "github_ci_log"
      refute prompt =~ "qa_android_"
    end

    test "a run that ended without a verdict, or whose host could not give what it needed, is a block naming why" do
      pass_end = %{verdict: nil, gaps: [], app_started: false, error: "the sandbox ran out of memory", faults: [], files: %{}}
      assert {{:ok, %{result: result}}, _opts} = await_epic({:pass, pass_end})
      assert %{verdict: :blocked, reason: reason} = result
      assert reason =~ "the QA run on its host ended without a verdict: the sandbox ran out of memory"

      fault = %{"kind" => "environment", "product" => "app", "detail" => "the app environment did not start"}
      blocked = %{"verdict" => "blocked", "summary" => "No window.", "reason" => "the app never showed a window", "steps" => []}
      assert {{:ok, %{result: faulted}}, _opts} = await_epic({:pass, %{pass_end | verdict: blocked, faults: [fault]}})
      assert %{verdict: :blocked, cause: {:qa_host_fault, "environment", "app", _detail}, reason: faulted_reason} = faulted
      assert faulted_reason =~ "the QA host could not give app what it needs"
    end

    test "a base head that does not build comes back, from the run's end, as a fail whose finding the review files, never a block" do
      task = Task.async(fn -> review_epic() end)
      assert_receive {:host_dispatched, run_id, _ticket, :qa, _opts}, 10_000

      build = %{"kind" => "build", "product" => "Web", "detail" => "Web: prepare `make app` exited with status 2: ld: missing", "command" => "make app", "exit_status" => 2, "output" => "ld: missing"}
      blocked = %{"verdict" => "blocked", "summary" => "No app.", "reason" => "the app never started", "steps" => []}
      payload = %{"outcome" => "passed", "qa" => %{"verdict" => blocked, "gaps" => [], "evidence" => [], "app_started" => false, "faults" => [build]}}

      assert QaPass.apply_end(run_id, epic_spec(), payload, settings: settings!()) == :decided
      assert {:ok, %{result: result}} = Task.await(task)
      assert %{verdict: :fail, findings: [finding], needs_person: false} = result
      assert finding =~ "`make app` exits with status 2"
      assert result.summary =~ "ld: missing"
      refute Map.has_key?(result, :cause)
    end

    test "a run that did not end as a pass is the review's error, and a usage limit stays one" do
      assert {{:error, {:host_run_failed, {:host_run_ended, "failed", "boom"}}, _tokens}, _opts} = await_epic({:ended, "failed", "boom"})
      # A run Symphony decided without a pass hands back none.
      assert {{:error, {:host_run_failed, :no_pass}, _tokens}, _opts} = await_epic(:decided)

      held = {:usage_limited, %{provider: "anthropic"}}
      assert {{:error, ^held, _tokens}, _opts} = await_epic({:held, held})
    end

    test "a pass that ended while no review waited is left undecided, and the review that starts again takes it rather than running it again" do
      qa = %{verdict: @passed, gaps: [], evidence: [], app_started: true}
      {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "run.dispatched", %{run_id: "run-epic", host_id: "host-1", kind: "qa"}, run_id: "run-epic")
      {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "run.finished", %{run_id: "run-epic", outcome: "passed", qa: qa}, run_id: "run-epic")

      assert QaPass.apply_end("run-epic", epic_spec(), %{"outcome" => "passed", "qa" => qa}, settings: settings!()) == :skipped
      assert TicketEvents.query(@issue_id, types: ["run.decided"]) == []

      assert {:ok, %{result: %{verdict: :pass}}} = review_epic()
      refute_received {:host_dispatched, _run_id, _ticket, _kind, _opts}
      assert [%{payload: %{result: "decided", run_id: "run-epic"}}] = TicketEvents.query(@issue_id, types: ["run.decided"])

      # Taken once: the next review runs its pass.
      task = Task.async(fn -> review_epic() end)
      assert_receive {:host_dispatched, "run-epic", _ticket, :qa, _opts}, 10_000
      :ok = HostRun.notify_end("run-epic", {:ended, "lost", nil})
      assert {:error, {:host_run_failed, {:host_run_ended, "lost", nil}}, _tokens} = Task.await(task)
    end

    test "a review whose last run was lost, or held on a usage limit, runs its pass again" do
      {:ok, _event} = TicketEvents.record(@repo_key, @issue_id, "run.finished", %{run_id: "run-epic", outcome: "lost"}, run_id: "run-epic")

      task = Task.async(fn -> review_epic() end)
      assert_receive {:host_dispatched, "run-epic", _ticket, :qa, _opts}, 10_000
      :ok = HostRun.notify_end("run-epic", {:held, {:usage_limited, %{}}})
      assert {:error, {:usage_limited, %{}}, _tokens} = Task.await(task)
    end

    test "its run's end is handed back to the review that waits on it and recorded as decided, applying nothing" do
      {:ok, _owner} = Registry.register(HostRun, "run-epic", nil)
      payload = %{"outcome" => "passed", "qa" => %{"verdict" => @passed, "gaps" => [], "app_started" => true}}

      assert QaPass.apply_end("run-epic", epic_spec(), payload, settings: settings!()) == :decided
      assert_received {HostRun, "run-epic", {:pass, %{verdict: verdict, app_started: true}}}
      assert verdict["verdict"] == "pass"
      assert [%{payload: %{result: "decided", run_id: "run-epic"}}] = TicketEvents.query(@issue_id, types: ["run.decided"])
      refute_received {:memory_tracker_state_update, _issue_id, _state}
      assert verdicts() == []
    end
  end

  defp flush_comments do
    receive do
      {:memory_tracker_comment, @issue_id, _comment} -> flush_comments()
    after
      0 -> :ok
    end
  end
end
