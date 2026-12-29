defmodule SymphonyElixir.AgentTools.GitHubTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.AgentTools.FailureAnswer
  alias SymphonyElixir.AgentTools.GitHub
  alias SymphonyElixir.AgentTools.Linear.CommentRegistry
  alias SymphonyElixir.AgentTools.SecretScanner
  alias SymphonyElixir.Config
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Handoff
  alias SymphonyElixir.Infrastructure.{Entity, Runner, Store}
  alias SymphonyElixir.RunStore
  alias SymphonyElixir.TestSupport.RerunRun
  alias SymphonyElixir.TicketPullRequest
  alias SymphonyElixir.Workflow
  alias SymphonyElixir.Workspace

  test "public defaults fail closed when required scope is missing" do
    assert {:error, :missing_github_origin_repo} = GitHub.get_pull_request(%{})
    assert {:error, :missing_github_origin_repo} = GitHub.get_pull_request(:invalid_context)
    assert {:error, :missing_github_origin_repo} = GitHub.create_pull_request(%{}, "Title", "Body")
    assert {:error, :missing_github_origin_repo} = GitHub.update_pull_request_body(%{}, "Body")
    assert {:error, :missing_github_origin_repo} = GitHub.add_pr_comment(%{}, "Body")
    assert {:error, :missing_github_origin_repo} = GitHub.reply_to_review_comment(%{}, 123, "Body")
    assert {:error, :missing_github_origin_repo} = GitHub.get_pr_checks(%{})
    assert {:error, :missing_github_origin_repo} = GitHub.list_pr_comments(%{})
    assert {:error, :missing_github_origin_repo} = GitHub.list_pr_review_comments(%{})
    assert {:error, :missing_github_origin_repo} = GitHub.list_pr_reviews(%{})
    assert {:error, :missing_github_origin_repo} = GitHub.get_failed_run_log(%{})
    assert {:error, :missing_current_issue} = GitHub.merge_pull_request(%{})
    assert {:error, :missing_workspace} = GitHub.fetch_origin(%{})
    assert {:error, :missing_workspace} = GitHub.push_branch(%{})
    assert {:error, :missing_workspace} = GitHub.sync_base(%{})
  end

  test "validates explicit inputs and workspace context" do
    missing_workspace = Path.join(System.tmp_dir!(), "github-agent-tool-missing-#{System.unique_integer([:positive])}")

    assert {:error, :invalid_title} =
             GitHub.create_pull_request(scoped_context(System.tmp_dir!()), :bad, "Body", nil, [])

    assert {:error, :invalid_body} =
             GitHub.update_pull_request_body(scoped_context(System.tmp_dir!()), :bad, [])

    assert {:error, :invalid_draft} =
             GitHub.create_pull_request(scoped_context(System.tmp_dir!()), "Title", "Body", "yes", [])

    assert {:error, :workspace_not_found} =
             GitHub.push_branch(%{command_security: %{origin_repo: "acme/symphony", workspace: missing_workspace}}, [])

    assert {:error, :workspace_not_found} =
             GitHub.fetch_origin(%{command_security: %{origin_repo: "acme/symphony", workspace: missing_workspace}}, [])
  end

  test "pull request body tools reject high-confidence secret prefixes before calling GitHub" do
    workspace = tmp_workspace!("github-agent-secret-scan")
    audit_dir = Path.join(workspace, "audit")
    context = scoped_context(workspace) |> Map.put(:issue, %{"id" => "issue-secret", "identifier" => "ACME-3189"})

    try do
      for token <- secret_fixtures() do
        body = "leaked credential: " <> token

        assert {:error, :secret_pattern_detected} =
                 GitHub.create_pull_request(context, "Title", body, false, dir: audit_dir)
      end

      assert {:error, :secret_pattern_detected} =
               GitHub.create_pull_request(context, "title " <> openai_fixture(), "clean body", false,
                 dir: audit_dir,
                 gh_runner: fn _args, _opts ->
                   flunk("GitHub should not be called for secret-bearing PR titles")
                 end
               )

      assert {:error, :secret_pattern_detected} =
               GitHub.update_pull_request_body(context, "body " <> openai_fixture(), dir: audit_dir)

      assert {:error, :secret_pattern_detected} =
               GitHub.add_pr_comment(context, "body " <> openai_fixture(), dir: audit_dir)

      assert {:error, :secret_pattern_detected} =
               GitHub.reply_to_review_comment(context, 123, "reply " <> openai_fixture(),
                 dir: audit_dir,
                 gh_runner: fn _args, _opts ->
                   flunk("GitHub should not be called for secret-bearing reply bodies")
                 end
               )

      assert [%{"event_type" => "refused_agent_action", "reason" => "secret_pattern_detected"} | _rest] =
               audit_events(audit_dir)

      assert "title" in Enum.map(audit_events(audit_dir), & &1["field"])
      refute inspect(audit_events(audit_dir)) =~ openai_fixture()
    after
      File.rm_rf(workspace)
    end
  end

  test "secret scanner handles clean, invalid, and audit-failure paths without content disclosure" do
    workspace = tmp_workspace!("github-agent-secret-scanner")
    audit_dir = Path.join(workspace, "audit")
    blocked_audit_path = Path.join(workspace, "blocked-audit")
    File.write!(blocked_audit_path, "not a directory")

    try do
      assert :ok = SecretScanner.reject_if_secret_pattern("ordinary comment", %{}, "tool", "body")
      assert :ok = SecretScanner.reject_if_secret_pattern(:not_binary, %{}, "tool", "body", [])
      refute SecretScanner.detect("ordinary comment")
      refute SecretScanner.detect(<<255>>)

      assert {:error, :secret_pattern_detected} =
               SecretScanner.reject_if_secret_pattern(openai_fixture(), %{}, "tool", "body", dir: audit_dir)

      assert [%{"event_type" => "refused_agent_action", "reason" => "secret_pattern_detected", "tool" => "tool"}] =
               audit_events(audit_dir)

      log =
        capture_log(fn ->
          assert {:error, :secret_pattern_detected} =
                   SecretScanner.reject_if_secret_pattern(openai_fixture(), %{}, "tool", "body", dir: blocked_audit_path)
        end)

      assert log =~ "Audit log failed to record secret-pattern rejection"
      refute log =~ openai_fixture()
    after
      File.rm_rf(workspace)
    end
  end

  test "create_pull_request resolves draft from explicit arg, then configured default" do
    workspace = tmp_workspace!("github-agent-create-draft")

    try do
      git_runner = fn
        ["branch", "--show-current"], opts ->
          assert opts[:cd] == workspace
          {"auto/ACME-3051\n", 0}
      end

      # Assert on the trailing arg (`--draft` or its absence). The body is unique
      # per case so a missing/extra `--draft` fails to match loudly.
      gh_runner = fn args, opts ->
        assert opts[:cd] == workspace
        drafted? = List.last(args) == "--draft"
        body = Enum.at(args, Enum.find_index(args, &(&1 == "--body")) + 1)

        case {body, drafted?} do
          {"explicit true", true} -> {"https://github.com/acme/symphony/pull/3051\n", 0}
          {"explicit false", false} -> {"https://github.com/acme/symphony/pull/3051\n", 0}
          {"nil + no settings", true} -> {"https://github.com/acme/symphony/pull/3051\n", 0}
          {"nil + default settings", true} -> {"https://github.com/acme/symphony/pull/3051\n", 0}
          {"nil + opt-out settings", false} -> {"https://github.com/acme/symphony/pull/3051\n", 0}
        end
      end

      base_opts = [git_runner: git_runner, gh_runner: gh_runner]
      draft_off = put_in(%Schema{}.github.open_pull_requests_as_draft, false)

      # Explicit boolean always wins, regardless of config.
      assert {:ok, %{"draft" => true, "number" => 3051, "head" => "auto/ACME-3051"}} =
               GitHub.create_pull_request(scoped_context(workspace), "Title", "explicit true", true, base_opts)

      assert {:ok, %{"draft" => false, "head" => "auto/ACME-3051"}} =
               GitHub.create_pull_request(
                 scoped_context(workspace),
                 "Title",
                 "explicit false",
                 false,
                 [settings: draft_off] ++ base_opts
               )

      # Omitted draft with no settings in opts falls back to global Config defaults
      # (draft-on out of the box).
      assert {:ok, %{"draft" => true, "head" => "auto/ACME-3051"}} =
               GitHub.create_pull_request(scoped_context(workspace), "Title", "nil + no settings", nil, base_opts)

      # Omitted draft with settings present uses the configured default.
      assert {:ok, %{"draft" => true, "head" => "auto/ACME-3051"}} =
               GitHub.create_pull_request(
                 scoped_context(workspace),
                 "Title",
                 "nil + default settings",
                 nil,
                 [settings: %Schema{}] ++ base_opts
               )

      # ...and a repo can opt out via github.open_pull_requests_as_draft: false.
      assert {:ok, %{"draft" => false, "head" => "auto/ACME-3051"}} =
               GitHub.create_pull_request(
                 scoped_context(workspace),
                 "Title",
                 "nil + opt-out settings",
                 nil,
                 [settings: draft_off] ++ base_opts
               )
    after
      File.rm_rf(workspace)
    end
  end

  describe "create_pull_request/5 when GitHub refuses it" do
    setup do
      workspace = tmp_workspace!("github-agent-create-refused")
      on_exit(fn -> File.rm_rf(workspace) end)

      # GitHub as it stands: the branch's pull request, whether it has the branch, and what the branch is ahead by.
      github = fn state ->
        fn
          ["pr", "create" | _rest], _opts -> {state.refusal, 1}
          ["pr", "view", "auto/ACME-3051" | _rest], _opts -> state[:pull_request] || {"no pull requests found for branch \"auto/ACME-3051\"", 1}
          ["api", "repos/acme/symphony/commits/auto%2FACME-3051" | _rest], _opts -> state[:head] || {String.duplicate("a", 40), 0}
          ["api", "repos/acme/symphony/compare/" <> range | _rest], _opts -> {compare(range, state), 0}
        end
      end

      open = fn context, state ->
        git = fn
          ["ls-remote", "--symref", "origin", "HEAD"], _opts -> {"ref: refs/heads/#{state.default_branch}\tHEAD\n", 0}
          args, git_opts -> branch_runner(workspace).(args, git_opts)
        end

        opts = [git_runner: git, gh_runner: github.(state)]
        GitHub.create_pull_request(context, "Title", "Body", false, opts)
      end

      context = scoped_context(workspace)
      on_host = context |> Map.put(:workspace, nil) |> update_in([:command_security], &Map.merge(&1, %{current_branch: "auto/ACME-3051", base_branch: "develop"}))
      %{workspace: workspace, open: open, context: context, on_host: on_host}
    end

    # GitHub's refusal says "No commits between" too: the answer comes from what GitHub has, not from these words.
    test "names a branch GitHub does not have, with who pushes it", %{open: open, context: context, on_host: on_host} do
      state = %{
        refusal:
          "pull request create failed: GraphQL: Head sha can't be blank, Base sha can't be blank, No commits between main and no-such-branch-b12-probe, Head ref must be a branch (createPullRequest)\n",
        ahead: 0,
        head: {~s|{"message":"No commit found for SHA: auto/ACME-3051","status":"422"}gh: No commit found for SHA: auto/ACME-3051 (HTTP 422)|, 1}
      }

      assert open.(context, state) == {:error, {:branch_not_on_github, "auto/ACME-3051", :push_tool}}
      assert {:error, refused} = open.(on_host, state)
      assert refused == {:branch_not_on_github, "auto/ACME-3051", :handoff_step}
      assert %{"code" => "branch_not_on_github"} = FailureAnswer.answer(refused)
    end

    test "names a run on the base branch itself", %{open: open, on_host: on_host} do
      on_base = update_in(on_host.command_security, &Map.merge(&1, %{current_branch: "main", base_branch: "main"}))

      assert open.(on_base, %{refusal: "head branch \"main\" is the same as base branch \"main\", cannot create a pull request\n"}) == {:error, {:branch_is_base, "main"}}
    end

    test "judges the base branch by the one the ticket's repository names, never by GitHub's words", %{workspace: workspace, open: open, context: context, on_host: on_host} do
      own = "auto/ACME-3051"
      # The words GitHub answers a branch opened into itself with.
      same = %{refusal: "head branch \"#{own}\" is the same as base branch \"#{own}\", cannot create a pull request\n", ahead: 0}

      # A session on this machine reads it as its repository's sync does: the remote's own, with none set.
      File.mkdir_p!(workspace)
      assert open.(context, Map.merge(same, %{default_branch: own})) == {:error, {:branch_is_base, own}}
      assert open.(context, Map.merge(same, %{default_branch: "develop"})) == {:error, {:no_commits_for_pull_request, own, "develop", :push_tool}}
      assert open.(on_host, same) == {:error, {:no_commits_for_pull_request, own, "develop", :handoff_step}}
    end

    test "names the pull request that is open already, and records no handoff", %{open: open, context: context} do
      url = "https://github.com/acme/symphony/pull/3051"
      state = %{refusal: "a pull request for branch \"auto/ACME-3051\" into branch \"main\" already exists:\n#{url}\n", pull_request: {Jason.encode!(%{"state" => "OPEN", "url" => url}), 0}}

      assert open.(context, state) == {:error, {:pull_request_already_open, url}}
      assert Handoff.signals("default", context.issue_id) == []
    end

    test "names a branch with no commits its base lacks", %{open: open, context: context, on_host: on_host} do
      refusal = "pull request create failed: GraphQL: No commits between main and auto/ACME-3051 (createPullRequest)\n"
      state = %{refusal: refusal, ahead: 0}

      assert open.(context, state) == {:error, {:no_commits_for_pull_request, "auto/ACME-3051", nil, :push_tool}}
      assert open.(on_host, state) == {:error, {:no_commits_for_pull_request, "auto/ACME-3051", "develop", :handoff_step}}
    end

    test "keeps GitHub's own refusal for any other reason, or while GitHub cannot be read", %{open: open, context: context} do
      refusal = "HTTP 403: Resource not accessible"
      assert {:error, {:gh_failed, _args, 1, ^refusal}} = open.(context, %{refusal: refusal})

      down = {"HTTP 502", 1}
      state = %{refusal: "HTTP 502", pull_request: down, head: down}
      assert {:error, {:gh_failed, ["pr", "create" | _rest], 1, "HTTP 502"}} = open.(context, state)
    end

    defp compare(range, state) do
      assert range in ["HEAD...auto%2FACME-3051", "develop...auto%2FACME-3051"]
      Jason.encode!(%{"status" => "ahead", "total" => Map.get(state, :ahead, 1), "files" => [], "commits" => []})
    end
  end

  test "PR tools refuse to link any issue but the run's own" do
    workspace = tmp_workspace!("github-agent-pr-links")
    test_pid = self()

    try do
      gh_runner = fn args, _opts ->
        send(test_pid, {:gh, args})

        case args do
          ["pr", "view" | _rest] -> {Jason.encode!(%{"url" => "https://github.com/acme/symphony/pull/3051"}), 0}
          _args -> {"https://github.com/acme/symphony/pull/3051\n", 0}
        end
      end

      opts = [git_runner: branch_runner(workspace), gh_runner: gh_runner]
      context = workspace |> scoped_context() |> Map.put(:issue, %Issue{id: "issue-sub", identifier: "TP-586"})

      # Linear links every issue a PR title names, and the issues a body names after a linking word.
      for {title, body, linked} <- [
            {"feat: drain the server", "Closes TP-586. Part of TP-381's update design.", ["TP-381"]},
            {"feat: drain the server (TP-381)", "Closes TP-586.", ["TP-381"]},
            {"Drain", "Part of [TP-381](https://linear.app/acme/issue/TP-381/design-updates)", ["TP-381"]},
            {"Drain", "related to: https://linear.app/acme/issue/tp-381/design-updates", ["TP-381"]},
            {"Drain", "Fixes TP-1, TP-2 and TP-586\nContributes to TP-3", ["TP-1", "TP-2", "TP-3"]}
          ] do
        assert {:error, {:pr_links_other_issues, ^linked}} =
                 GitHub.create_pull_request(context, title, body, false, opts)
      end

      assert {:error, {:pr_links_other_issues, ["TP-381"]}} =
               GitHub.update_pull_request_body(context, "Part of TP-381", opts)

      refute_received {:gh, _args}

      # The run's own issue, other teams' keys, and plain mentions without a linking word are fine.
      allowed_body = "Closes TP-586. See TP-381 for the design. Fixes UTF-8 handling."

      assert {:ok, %{"url" => "https://github.com/acme/symphony/pull/3051"}} =
               GitHub.create_pull_request(context, "feat: drain the server (TP-586)", allowed_body, false, opts)

      assert {:ok, _result} = GitHub.update_pull_request_body(context, allowed_body, opts)

      # A context without a recognisable identifier has nothing to compare against.
      for issue <- [%{"identifier" => "TP-586"}, %{identifier: "local"}, nil] do
        context = Map.put(context, :issue, issue)
        assert {:ok, _result} = GitHub.create_pull_request(context, "Drain", "Closes TP-586. Part of TP-586.", false, opts)
      end

      assert {:error, {:pr_links_other_issues, ["TP-381"]}} =
               GitHub.create_pull_request(Map.put(context, :issue, %{"identifier" => "TP-586"}), "Drain", "Part of TP-381", false, opts)
    after
      File.rm_rf(workspace)
    end
  end

  test "a workspace a host run's push left on no branch reads the pull request by the ticket's recorded branch" do
    workspace = tmp_workspace!("github-agent-detached-workspace")
    repo_key = Config.repo_key!()
    :ok = put_ticket_record("issue-detached", repo_key)
    on_exit(fn -> RunStore.delete_ticket_state("issue-detached") end)
    test_pid = self()
    no_branch = fn ["branch", "--show-current"], _opts -> {"\n", 0} end

    gh_runner = fn args, _opts ->
      send(test_pid, {:gh, args})
      {:ok, Jason.encode!(%{"number" => 8, "url" => "https://github.com/acme/symphony/pull/8", "headRefName" => "auto/SY-1"})}
    end

    context = Map.put(scoped_context(workspace), :issue_id, "issue-detached")
    opts = [git_runner: no_branch, gh_runner: gh_runner]

    try do
      # No pull request is recorded for the ticket yet: there is no branch to name.
      assert {:error, :missing_current_branch} = GitHub.get_pull_request(context, opts)
      refute_received {:gh, _args}

      :ok = TicketPullRequest.record_created(repo_key, "issue-detached", "https://github.com/acme/symphony/pull/8", "auto/SY-1")

      assert {:ok, %{"number" => 8}} = GitHub.get_pull_request(context, opts)
      assert_received {:gh, ["pr", "view", "auto/SY-1", "--repo", "acme/symphony" | _rest]}

      # A session given its pull request's address names it by that, whatever its branch.
      addressed = put_in(context, [:command_security, :pull_request_url], "https://github.com/acme/symphony/pull/8")
      assert {:ok, %{"number" => 8}} = GitHub.get_pull_request(addressed, opts)
      assert_received {:gh, ["pr", "view", "https://github.com/acme/symphony/pull/8", "--repo", "acme/symphony" | _rest]}

      # A session that names no ticket has no record to read, and a push needs the branch checked out.
      assert {:error, :missing_current_branch} = GitHub.get_pull_request(Map.delete(context, :issue_id), opts)
      assert {:error, :missing_current_branch} = GitHub.push_branch(context, opts)
    after
      File.rm_rf(workspace)
    end
  end

  test "current branch detection rejects empty and detached heads" do
    workspace = tmp_workspace!("github-agent-branch-errors")

    try do
      empty_branch_runner = fn
        ["branch", "--show-current"], _opts -> {"\n", 0}
      end

      detached_runner = fn
        ["branch", "--show-current"], _opts -> {"HEAD\n", 0}
      end

      assert {:error, :missing_current_branch} =
               GitHub.push_branch(scoped_context(workspace), git_runner: empty_branch_runner)

      assert {:error, :detached_head} =
               GitHub.push_branch(scoped_context(workspace), git_runner: detached_runner)
    after
      File.rm_rf(workspace)
    end
  end

  test "push_branch handles supported git runner return shapes" do
    workspace = tmp_workspace!("github-agent-git-runner-shapes")

    try do
      ok_tuple_runner = fn
        ["branch", "--show-current"], _opts -> {:ok, "auto/ACME-3051\n"}
        ["remote", "get-url", "origin"], _opts -> {:ok, "git@github.com:acme/symphony.git\n"}
        ["remote", "get-url", "--push", "--all", "origin"], _opts -> {:ok, "git@github.com:acme/symphony.git\n"}
        ["ls-remote" | _rest], _opts -> {:ok, ""}
        ["push", "origin", "auto/ACME-3051"], _opts -> {:ok, "pushed\n"}
      end

      error_tuple_runner = fn
        ["branch", "--show-current"], _opts -> {:error, :git_boom}
      end

      nonzero_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
        ["remote", "get-url", "origin"], _opts -> {"git@github.com:acme/symphony.git\n", 0}
        ["remote", "get-url", "--push", "--all", "origin"], _opts -> {"git@github.com:acme/symphony.git\n", 0}
        ["ls-remote" | _rest], _opts -> {"", 0}
        ["push", "origin", "auto/ACME-3051"], _opts -> {"rejected\n", 1}
      end

      ls_remote_error_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
        ["remote" | _rest], _opts -> {"git@github.com:acme/symphony.git\n", 0}
        ["ls-remote" | _rest], _opts -> {"fatal: unable to access origin\n", 128}
        ["push" | _rest], _opts -> flunk("the push should not run")
      end

      raising_runner = fn _args, _opts -> :erlang.error(:enoent) end

      assert {:ok, %{"output" => "pushed"}} =
               GitHub.push_branch(scoped_context(workspace), git_runner: ok_tuple_runner)

      assert {:error, :git_boom} =
               GitHub.push_branch(scoped_context(workspace), git_runner: error_tuple_runner)

      assert {:error, {:git_failed, ["push", "origin", "auto/ACME-3051"], 1, "rejected\n"}} =
               GitHub.push_branch(scoped_context(workspace), git_runner: nonzero_runner)

      assert {:error, {:git_failed, ["ls-remote" | _rest], 128, _output}} =
               GitHub.push_branch(scoped_context(workspace), git_runner: ls_remote_error_runner)

      assert {:error, {:git_unavailable, _message}} =
               GitHub.push_branch(scoped_context(workspace), git_runner: raising_runner)
    after
      File.rm_rf(workspace)
    end
  end

  test "push_branch can use the default git runner" do
    workspace = tmp_workspace!("github-agent-default-git-runner")

    try do
      {_output, 0} = System.cmd("git", ["init"], cd: workspace, stderr_to_stdout: true)

      assert {:error, :origin_url_mismatch} =
               GitHub.push_branch(scoped_context(workspace))
    after
      File.rm_rf(workspace)
    end
  end

  test "fetch_origin fetches the configured origin only" do
    workspace = tmp_workspace!("github-agent-fetch-origin")

    try do
      git_runner = fn
        ["remote", "get-url", "origin"], opts ->
          assert opts[:cd] == workspace
          {"git@github.com:acme/symphony.git\n", 0}

        ["fetch", "origin"], opts ->
          assert opts[:cd] == workspace
          {"From github.com:acme/symphony\n   abc123..def456  main -> origin/main\n", 0}
      end

      assert {:ok, %{"remote" => "origin", "output" => output}} =
               GitHub.fetch_origin(scoped_context(workspace), git_runner: git_runner)

      assert output =~ "main -> origin/main"
    after
      File.rm_rf(workspace)
    end
  end

  test "fetch_origin refuses when current origin differs from captured session origin" do
    workspace = tmp_workspace!("github-agent-fetch-retargeted-origin")

    try do
      git_runner = fn
        ["remote", "get-url", "origin"], _opts -> {"ssh://attacker.example/repo.git\n", 0}
        ["fetch", "origin"], _opts -> flunk("fetch should not run when origin is retargeted")
      end

      assert {:error, :origin_url_mismatch} =
               GitHub.fetch_origin(scoped_context(workspace), git_runner: git_runner)
    after
      File.rm_rf(workspace)
    end
  end

  test "fetch_origin sanitizes fetch failure output" do
    workspace = tmp_workspace!("github-agent-fetch-origin-failure")
    home_path = Path.join(Path.expand("~"), ".ssh/config")
    raw_output = "Bad owner or permissions on #{home_path}\n" <> <<255>> <> String.duplicate("x", 5_000)

    try do
      git_runner = fn
        ["remote", "get-url", "origin"], _opts -> {"git@github.com:acme/symphony.git\n", 0}
        ["fetch", "origin"], _opts -> {raw_output, 128}
      end

      assert {:error, {:git_fetch_failed, 128, output}} =
               GitHub.fetch_origin(scoped_context(workspace), git_runner: git_runner)

      assert output =~ "~/.ssh/config"
      assert output =~ "... (truncated)"
      refute output =~ Path.expand("~")
      refute output =~ <<255>>
    after
      File.rm_rf(workspace)
    end
  end

  test "fetch_origin runs the fetch once more after cannot lock ref" do
    workspace = tmp_workspace!("github-agent-fetch-origin-lock")
    lock_error = "error: cannot lock ref 'refs/remotes/origin/main': is at 784f59f4 but expected a2d3de89\n"
    {:ok, fetches} = Agent.start_link(fn -> [{lock_error, 1}, {"From github.com:acme/symphony\n", 0}] end)

    try do
      git_runner = fn
        ["remote", "get-url", "origin"], _opts -> {"git@github.com:acme/symphony.git\n", 0}
        ["fetch", "origin"], _opts -> Agent.get_and_update(fetches, fn [result | rest] -> {result, rest} end)
      end

      assert {:ok, %{"remote" => "origin", "output" => "From github.com:acme/symphony"}} =
               GitHub.fetch_origin(scoped_context(workspace), git_runner: git_runner)

      assert Agent.get(fetches, & &1) == []
    after
      File.rm_rf(workspace)
    end
  end

  test "fetch_origin surfaces git runner errors" do
    workspace = tmp_workspace!("github-agent-fetch-origin-runner-error")

    try do
      git_runner = fn
        ["remote", "get-url", "origin"], _opts -> {"git@github.com:acme/symphony.git\n", 0}
        ["fetch", "origin"], _opts -> {:error, :git_boom}
      end

      assert {:error, :git_boom} =
               GitHub.fetch_origin(scoped_context(workspace), git_runner: git_runner)
    after
      File.rm_rf(workspace)
    end
  end

  test "sync_base merges a base branch change to a write-protected skill file" do
    fixture = sync_fixture!("github-agent-sync-base-skill")

    try do
      commit_files!(fixture.workspace, %{"lib/feature.ex" => "feature\n"}, "agent work")
      commit_files!(fixture.upstream, %{".agents/skills/push/SKILL.md" => "push v2\n"}, "change the push skill")
      git!(fixture.upstream, ["push", "origin", "main"])

      assert {:ok, %{"status" => "merge_staged", "base" => "origin/main", "conflicts" => [], "message" => message}} =
               GitHub.sync_base(fixture.context)

      assert message =~ "Run `git commit --no-edit`"
      assert File.read!(Path.join(fixture.workspace, ".agents/skills/push/SKILL.md")) == "push v2\n"

      git!(fixture.workspace, ["commit", "--no-edit"])
      head = fixture.workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()
      assert git!(fixture.workspace, ["log", "-1", "--format=%s"]) == "Merge origin/main into auto/ACME-483\n"

      assert {:ok, %{"status" => "synced", "head" => ^head, "message" => message}} = GitHub.sync_base(fixture.context)
      assert message =~ "contains origin/main"

      # The skill change came from main, so it is not the branch's own change.
      assert {:ok, %{"branch" => "auto/ACME-483"}} = GitHub.push_branch(fixture.context)
    after
      File.rm_rf(fixture.root)
    end
  end

  test "sync_base fast-forwards to the branch's remote copy before merging the base branch" do
    fixture = sync_fixture!("github-agent-sync-base-fast-forward")

    try do
      git!(fixture.workspace, ["push", "origin", "auto/ACME-483"])
      commit_files!(fixture.upstream, %{".agents/skills/push/SKILL.md" => "push v2\n"}, "change the push skill")
      # GitHub brought the branch up to date with main.
      git!(fixture.upstream, ["push", "origin", "main", "main:auto/ACME-483"])
      main = fixture.upstream |> git!(["rev-parse", "HEAD"]) |> String.trim()

      assert {:ok, %{"status" => "synced", "head" => ^main}} = GitHub.sync_base(fixture.context)
      assert File.read!(Path.join(fixture.workspace, ".agents/skills/push/SKILL.md")) == "push v2\n"
    after
      File.rm_rf(fixture.root)
    end
  end

  test "sync_base leaves conflicts for the agent and refuses to start a second merge" do
    fixture = sync_fixture!("github-agent-sync-base-conflicts")

    try do
      commit_files!(fixture.workspace, %{"lib/app.ex" => "app agent\n"}, "agent work")
      commit_files!(fixture.upstream, %{"lib/app.ex" => "app main\n"}, "main work")
      git!(fixture.upstream, ["push", "origin", "main"])

      assert {:ok, %{"status" => "conflicts", "conflicts" => ["lib/app.ex"], "message" => message}} =
               GitHub.sync_base(fixture.context)

      assert message =~ "Resolve them"
      # zdiff3 shows the merge-base too.
      assert File.read!(Path.join(fixture.workspace, "lib/app.ex")) =~ "|||||||"

      assert {:error, :merge_in_progress} = GitHub.sync_base(fixture.context)
    after
      File.rm_rf(fixture.root)
    end
  end

  test "push_branch refuses a branch that changes the manifest into one Symphony does not take" do
    fixture = sync_fixture!("github-agent-push-manifest")
    manifest = ".symphony/manifest.yml"
    pushed? = fn -> match?({_output, 0}, System.cmd("git", ["rev-parse", "--verify", "--quiet", "refs/heads/auto/ACME-483"], cd: fixture.origin)) end

    try do
      commit_files!(fixture.workspace, %{manifest => "version: 6\nstatus: mapped\nservices: {}\napps: {}\n"}, "manifest")

      assert {:error, {:manifest_invalid, problems}} = GitHub.push_branch(fixture.context)
      assert "#/services: Type mismatch. Expected Array but got Object." in problems
      assert "#/apps: Schema does not allow additional properties." in problems
      refute pushed?.()

      # The loader takes it: the push goes through.
      commit_files!(fixture.workspace, %{manifest => "version: 6\nstatus: empty\n"}, "a manifest Symphony takes")
      assert {:ok, %{"branch" => "auto/ACME-483"}} = GitHub.push_branch(fixture.context)
      assert pushed?.()
    after
      File.rm_rf(fixture.root)
    end
  end

  test "push_branch leaves a refused manifest the branch did not change, or removes, to the base branch" do
    fixture = sync_fixture!("github-agent-push-manifest-unchanged")
    manifest = ".symphony/manifest.yml"

    try do
      commit_files!(fixture.upstream, %{manifest => "version: 6\nstatus: mapped\n"}, "a refused manifest on main")
      git!(fixture.upstream, ["push", "origin", "main"])
      git!(fixture.workspace, ["pull", "--quiet", "origin", "main"])

      commit_files!(fixture.workspace, %{"lib/app.ex" => "app v2\n"}, "other work")
      assert {:ok, %{"branch" => "auto/ACME-483"}} = GitHub.push_branch(fixture.context)

      git!(fixture.workspace, ["rm", "--quiet", manifest])
      git!(fixture.workspace, ["commit", "--quiet", "-m", "no manifest"])
      assert {:ok, %{"branch" => "auto/ACME-483"}} = GitHub.push_branch(fixture.context)
    after
      File.rm_rf(fixture.root)
    end
  end

  test "push_branch refuses a branch that leaves the map alone but breaks it: a path a part claims is gone" do
    fixture = sync_fixture!("github-agent-push-manifest-tree")
    manifest = ".symphony/manifest.yml"
    map = "version: 7\nstatus: empty\nparts:\n  - {id: app, kind: library, paths: [lib]}\nshared:\n  - {paths: [.], reaches: []}\n"

    try do
      commit_files!(fixture.upstream, %{manifest => map}, "a map on main")
      git!(fixture.upstream, ["push", "origin", "main"])
      git!(fixture.workspace, ["pull", "--quiet", "origin", "main"])

      commit_files!(fixture.workspace, %{"docs/new.md" => "new\n"}, "a file the map's shared root owns")
      assert {:ok, %{"branch" => "auto/ACME-483"}} = GitHub.push_branch(fixture.context)

      git!(fixture.workspace, ["rm", "--quiet", "lib/app.ex"])
      git!(fixture.workspace, ["commit", "--quiet", "-m", "lib gone"])
      assert {:error, {:manifest_invalid, [problem]}} = GitHub.push_branch(fixture.context)
      assert problem == "#/parts/0/paths: app claims lib, which matches no file of the repository"
    after
      File.rm_rf(fixture.root)
    end
  end

  test "push_branch refuses only the map's problems the branch adds, never one the base branch already has" do
    fixture = sync_fixture!("github-agent-push-manifest-base-problem")
    manifest = ".symphony/manifest.yml"
    map = "version: 7\nstatus: empty\nparts:\n  - {id: app, kind: library, paths: [lib]}\n  - {id: tools, kind: library, paths: [tools]}\nshared:\n  - {paths: [.], reaches: []}\n"
    base_problem = "#/parts/1/paths: tools claims tools, which matches no file of the repository"

    try do
      # Main's map already claims a path no file matches.
      commit_files!(fixture.upstream, %{manifest => map}, "a map on main with a stale claim")
      git!(fixture.upstream, ["push", "origin", "main"])
      git!(fixture.workspace, ["pull", "--quiet", "origin", "main"])

      commit_files!(fixture.workspace, %{"docs/new.md" => "new\n"}, "other work")
      assert {:ok, %{"branch" => "auto/ACME-483"}} = GitHub.push_branch(fixture.context)

      # A change to the manifest is held to the same: main's problem is not the branch's.
      commit_files!(fixture.workspace, %{manifest => map <> "# a note\n"}, "touch the manifest")
      assert {:ok, %{"branch" => "auto/ACME-483"}} = GitHub.push_branch(fixture.context)

      git!(fixture.workspace, ["rm", "--quiet", "lib/app.ex"])
      git!(fixture.workspace, ["commit", "--quiet", "-m", "lib gone"])
      assert {:error, {:manifest_invalid, problems}} = GitHub.push_branch(fixture.context)
      assert problems == ["#/parts/0/paths: app claims lib, which matches no file of the repository"]
      refute base_problem in problems
    after
      File.rm_rf(fixture.root)
    end
  end

  test "push_branch compares the map's problems file by file with the tree the branch forked from, never with main's tip" do
    fixture = sync_fixture!("github-agent-push-manifest-fork")
    manifest = ".symphony/manifest.yml"
    map = "version: 7\nstatus: empty\nparts:\n  - {id: app, kind: library, paths: [lib]}\n"

    try do
      # The fork point holds two files no part owns.
      commit_files!(fixture.upstream, %{manifest => map, "x.txt" => "x\n", "z.txt" => "z\n"}, "a map that owns neither")
      git!(fixture.upstream, ["push", "origin", "main"])
      git!(fixture.workspace, ["pull", "--quiet", "origin", "main"])

      # Main goes on to add another; the branch never had it.
      commit_files!(fixture.upstream, %{"w.txt" => "w\n"}, "another on main")
      git!(fixture.upstream, ["push", "origin", "main"])

      # Removing one of the fork's unowned files adds nothing, though the message for the rest differs.
      git!(fixture.workspace, ["rm", "--quiet", "z.txt"])
      git!(fixture.workspace, ["commit", "--quiet", "-m", "z gone"])
      assert {:ok, %{"branch" => "auto/ACME-483"}} = GitHub.push_branch(fixture.context)

      # A file the branch adds is refused, named alone.
      commit_files!(fixture.workspace, %{"y.txt" => "y\n"}, "a new unowned file")
      assert {:error, {:manifest_invalid, [problem]}} = GitHub.push_branch(fixture.context)
      assert problem =~ "owns y.txt;"
      refute problem =~ "x.txt"
      refute problem =~ "w.txt"

      # So is one of the fork's that the branch changes: QA would not know what the change reaches.
      git!(fixture.workspace, ["rm", "--quiet", "y.txt"])
      commit_files!(fixture.workspace, %{"x.txt" => "x v2\n"}, "a change to an unowned file")
      assert {:error, {:manifest_invalid, [problem]}} = GitHub.push_branch(fixture.context)
      assert problem =~ "owns x.txt; give each an owner: add it to the `paths`"

      # An owner that reaches no part, in the same change, lets it through.
      commit_files!(fixture.workspace, %{manifest => map <> "shared:\n  - {paths: [x.txt, .symphony], reaches: []}\n"}, "own it, and the manifest")
      assert {:ok, %{"branch" => "auto/ACME-483"}} = GitHub.push_branch(fixture.context)
    after
      File.rm_rf(fixture.root)
    end
  end

  test "sync_base and push_branch refuse a branch that changes a protected path itself, unless a person pushed it" do
    fixture = sync_fixture!("github-agent-sync-base-protected")

    try do
      commit_files!(fixture.workspace, %{".agents/skills/push/SKILL.md" => "agent rewrite\n", "WORKFLOW.md" => "agent rewrite\n"}, "rewrite")
      commit_files!(fixture.upstream, %{"lib/app.ex" => "app v2\n"}, "main work")
      git!(fixture.upstream, ["push", "origin", "main"])

      files = [".agents/skills/push/SKILL.md", "WORKFLOW.md"]
      assert {:error, {:protected_paths_changed, ^files}} = GitHub.sync_base(fixture.context)
      assert {:error, {:protected_paths_changed, ^files}} = GitHub.push_branch(fixture.context)
      assert {_output, status} = System.cmd("git", ["rev-parse", "--verify", "--quiet", "refs/heads/auto/ACME-483"], cd: fixture.origin)
      assert status != 0

      # The agent can rewrite its own remote-tracking refs, so they prove nothing.
      head = fixture.workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()
      git!(fixture.workspace, ["update-ref", "refs/remotes/origin/auto/ACME-483", head])
      git!(fixture.workspace, ["symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/auto/ACME-483"])

      assert {:error, {:protected_paths_changed, ^files}} = GitHub.sync_base(fixture.context)
      assert {:error, {:protected_paths_changed, ^files}} = GitHub.push_branch(fixture.context)

      # A person pushed the same change themselves.
      git!(fixture.workspace, ["push", "origin", "auto/ACME-483"])

      assert {:ok, %{"status" => "merge_staged"}} = GitHub.sync_base(fixture.context)
    after
      File.rm_rf(fixture.root)
    end
  end

  test "sync_base and push_branch accept the branch's change to a path a person unlocked for the run, and only that path" do
    fixture = sync_fixture!("github-agent-sync-base-unlocked")

    try do
      commit_files!(fixture.workspace, %{"config/settings_ui_exempt.yml" => "exempt: []\n"}, "drop the exemption")
      commit_files!(fixture.upstream, %{"lib/app.ex" => "app v2\n"}, "main work")
      git!(fixture.upstream, ["push", "origin", "main"])

      assert {:error, {:protected_paths_changed, ["config/settings_ui_exempt.yml"]}} = GitHub.sync_base(fixture.context)

      unlocked = [unlocked_paths: ["config/settings_ui_exempt.yml"]]
      assert {:ok, %{"status" => "merge_staged"}} = GitHub.sync_base(fixture.context, unlocked)
      git!(fixture.workspace, ["commit", "--no-edit"])

      commit_files!(fixture.workspace, %{"WORKFLOW.md" => "agent rewrite\n"}, "rewrite")
      assert {:error, {:protected_paths_changed, ["WORKFLOW.md"]}} = GitHub.sync_base(fixture.context, unlocked)
      assert {:error, {:protected_paths_changed, ["WORKFLOW.md"]}} = GitHub.push_branch(fixture.context, unlocked)
    after
      File.rm_rf(fixture.root)
    end
  end

  test "sync_base and push_branch refuse a branch that changes the files behind a symlinked skill" do
    fixture = sync_fixture!("github-agent-sync-base-skill-link")

    try do
      # As in Symphony's own repo: `.agents/skills/pull` links to the shipped `priv/skills/pull`.
      commit_files!(fixture.upstream, %{"priv/skills/pull/SKILL.md" => "pull v1\n"}, "ship the pull skill")
      File.ln_s!("../../priv/skills/pull", Path.join(fixture.upstream, ".agents/skills/pull"))
      commit_files!(fixture.upstream, %{}, "link the pull skill")
      git!(fixture.upstream, ["push", "origin", "main"])
      git!(fixture.workspace, ["pull", "--ff-only", "origin", "main"])

      commit_files!(fixture.workspace, %{"priv/skills/pull/SKILL.md" => "agent rewrite\n"}, "rewrite the pull skill")

      files = ["priv/skills/pull/SKILL.md"]
      assert {:error, {:protected_paths_changed, ^files}} = GitHub.sync_base(fixture.context)
      assert {:error, {:protected_paths_changed, ^files}} = GitHub.push_branch(fixture.context)
    after
      File.rm_rf(fixture.root)
    end
  end

  test "sync_base surfaces a git error reading a protected symlink" do
    workspace = tmp_workspace!("github-agent-sync-base-link-error")

    try do
      git_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
        ["remote", "get-url", "origin"], _opts -> {"git@github.com:acme/symphony.git\n", 0}
        ["fetch", "origin"], _opts -> {"", 0}
        ["ls-remote", "--symref", "origin", "HEAD"], _opts -> {"ref: refs/heads/main\tHEAD\n", 0}
        ["ls-remote" | _rest], _opts -> {"abc123\trefs/heads/main\n", 0}
        ["rev-parse", "--verify", "--quiet", "MERGE_HEAD"], _opts -> {"", 1}
        ["ls-tree" | _rest], _opts -> {"100644 blob aaa111\t.agents/skills/push/SKILL.md\0" <> "120000 blob bbb222\t.agents/skills/pull\0", 0}
        ["cat-file", "blob", "bbb222"], _opts -> {"fatal: bad object\n", 128}
      end

      assert {:error, {:git_failed, ["cat-file", "blob", "bbb222"], 128, _output}} =
               GitHub.sync_base(scoped_context(workspace), git_runner: git_runner)
    after
      File.rm_rf(workspace)
    end
  end

  test "sync_base merges the configured base branch" do
    fixture = sync_fixture!("github-agent-sync-base-configured")

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        repos: [
          %{
            "name" => "default",
            "path" => Path.dirname(Workflow.workflow_file_path()),
            "workflow" => Path.basename(Workflow.workflow_file_path()),
            "team" => "Test",
            "base_branch" => "develop"
          }
        ]
      )

      commit_files!(fixture.upstream, %{".agents/skills/push/SKILL.md" => "push develop\n"}, "develop work")
      git!(fixture.upstream, ["push", "origin", "main:develop"])

      assert {:ok, %{"status" => "synced", "base" => "origin/develop"}} = GitHub.sync_base(fixture.context)
      assert File.read!(Path.join(fixture.workspace, ".agents/skills/push/SKILL.md")) == "push develop\n"
    after
      File.rm_rf(fixture.root)
    end
  end

  test "sync_base reports a merge git refuses and a missing base branch" do
    fixture = sync_fixture!("github-agent-sync-base-refused")
    empty_origin = Path.join(fixture.root, "empty.git")
    bare_workspace = Path.join(fixture.root, "bare-workspace")

    try do
      commit_files!(fixture.upstream, %{"lib/app.ex" => "app v2\n"}, "main work")
      git!(fixture.upstream, ["push", "origin", "main"])
      File.write!(Path.join(fixture.workspace, "lib/app.ex"), "uncommitted\n")

      assert {:error, {:git_merge_failed, _status, output}} = GitHub.sync_base(fixture.context)
      assert output =~ "would be overwritten"

      git!(fixture.root, ["init", "--bare", empty_origin])
      File.mkdir_p!(bare_workspace)
      git!(bare_workspace, ["init", "-b", "auto/ACME-483"])
      git!(bare_workspace, ["remote", "add", "origin", empty_origin])
      context = %{workspace: bare_workspace, command_security: %{origin_url: empty_origin, workspace: bare_workspace}}

      assert {:error, {:base_branch_not_found, "origin/main"}} = GitHub.sync_base(context)
    after
      File.rm_rf(fixture.root)
    end
  end

  test "sync_base skips a diverged remote copy and surfaces git runner errors from the merge" do
    workspace = tmp_workspace!("github-agent-sync-base-runner-error")

    try do
      git_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
        ["remote", "get-url", "origin"], _opts -> {"git@github.com:acme/symphony.git\n", 0}
        ["fetch", "origin"], _opts -> {"", 0}
        # A remote without a HEAD symref falls back to `main`.
        ["ls-remote", "--symref", "origin", "HEAD"], _opts -> {"", 0}
        ["ls-remote" | _rest], _opts -> {"abc123\trefs/heads/main\nfed789\trefs/heads/auto/ACME-3051\n", 0}
        ["rev-parse", "--verify", "--quiet", "MERGE_HEAD"], _opts -> {"", 1}
        ["ls-tree" | _rest], _opts -> {"", 0}
        ["diff" | _rest], _opts -> {"", 0}
        # The branch and its remote copy have diverged, so there is no fast-forward.
        ["merge-base", "--is-ancestor", "HEAD", "fed789"], _opts -> {"", 1}
        ["-c" | _rest], _opts -> {:error, :git_boom}
      end

      assert {:error, :git_boom} = GitHub.sync_base(scoped_context(workspace), git_runner: git_runner)
    after
      File.rm_rf(workspace)
    end
  end

  test "push_branch default git runner ignores malicious repo fsmonitor and verifies origin" do
    test_root = tmp_workspace!("github-agent-safe-push")
    workspace = Path.join(test_root, "workspace")
    origin = Path.join(test_root, "origin.git")
    proof = Path.join(test_root, "SYMPHONY_PWNED")

    try do
      File.mkdir_p!(workspace)
      git!(test_root, ["init", "--bare", origin])
      git!(workspace, ["init", "-b", "auto/ACME-3051"])
      git!(workspace, ["config", "user.name", "Test User"])
      git!(workspace, ["config", "user.email", "test@example.com"])
      File.write!(Path.join(workspace, "README.md"), "safe push\n")
      git!(workspace, ["add", "README.md"])
      git!(workspace, ["commit", "-m", "initial"])
      git!(workspace, ["remote", "add", "origin", origin])
      git!(workspace, ["config", "core.fsmonitor", "sh -c 'touch \"#{proof}\"'"])

      :ok = put_ticket_record("issue-github-agent-tools")

      context = %{
        issue_id: "issue-github-agent-tools",
        workspace: workspace,
        command_security: %{
          origin_url: origin,
          workspace: workspace
        }
      }

      assert {:ok, %{"branch" => "auto/ACME-3051", "remote" => "origin"}} = GitHub.push_branch(context)
      refute File.exists?(proof)
      assert String.trim(git!(origin, ["rev-parse", "refs/heads/auto/ACME-3051"])) != ""
    after
      File.rm_rf(test_root)
    end
  end

  test "push_branch holds a push that changes a checked path to the recorded push check result" do
    test_root = tmp_workspace!("github-agent-push-check")
    workspace = Path.join(test_root, "workspace")
    origin = Path.join(test_root, "origin.git")
    proof = Path.join(test_root, "SYMPHONY_PWNED")

    try do
      File.mkdir_p!(workspace)
      git!(test_root, ["init", "--bare", origin])
      git!(workspace, ["init", "-b", "auto/ACME-424"])
      git!(workspace, ["config", "user.name", "Test User"])
      git!(workspace, ["config", "user.email", "test@example.com"])
      File.mkdir_p!(Path.join(workspace, "lib"))
      File.write!(Path.join(workspace, "lib/app.ex"), "defmodule App do\nend\n")
      git!(workspace, ["add", "lib/app.ex"])
      git!(workspace, ["commit", "-m", "initial"])
      git!(workspace, ["remote", "add", "origin", origin])
      # Symphony must never run the check itself, nor a repo hook.
      File.mkdir_p!(Path.join(workspace, ".githooks"))
      File.write!(Path.join(workspace, ".githooks/pre-push"), "#!/bin/sh\ntouch \"#{proof}\"\n")
      File.chmod!(Path.join(workspace, ".githooks/pre-push"), 0o755)
      git!(workspace, ["config", "core.hooksPath", ".githooks"])
      head = workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()

      :ok = put_ticket_record("issue-424")

      context = %{
        issue_id: "issue-424",
        workspace: workspace,
        command_security: %{origin_url: origin, workspace: workspace}
      }

      settings = %Schema{
        push_check: %Schema.PushCheck{command: ".githooks/pre-push --head", result_file: "tmp/push-check", paths: ["*.ex"]}
      }

      assert {:error, {:push_check_required, :missing, %{"head" => ^head}}} =
               GitHub.push_branch(context, settings: settings)

      File.mkdir_p!(Path.join(workspace, "tmp"))
      File.write!(Path.join(workspace, "tmp/push-check"), "#{head} fail\nmix credo --strict failed.\n")

      assert {:error, {:push_check_failed, %{"output" => "mix credo --strict failed."}}} =
               GitHub.push_branch(context, settings: settings)

      # A remote run's push is held to the heads Symphony saw its checks pass at, never to the file.
      assert {:error, {:push_check_required, :unproved, %{"head" => ^head}}} =
               GitHub.push_branch_to_origin(context, workspace, "auto/ACME-424", settings: settings, proved_heads: ["another-head"])

      assert {_output, status} = System.cmd("git", ["rev-parse", "--verify", "--quiet", "refs/heads/auto/ACME-424"], cd: origin)
      assert status != 0

      File.write!(Path.join(workspace, "tmp/push-check"), "#{head} pass\n")

      assert {:ok, %{"branch" => "auto/ACME-424"}} = GitHub.push_branch(context, settings: settings)
      assert String.trim(git!(origin, ["rev-parse", "refs/heads/auto/ACME-424"])) == head
      refute File.exists?(proof)
    after
      File.rm_rf(test_root)
    end
  end

  test "push_branch reads the push check from the run's repository" do
    workspace = tmp_workspace!("github-agent-push-check-repo")

    try do
      context = scoped_context(workspace)

      git_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
        ["remote" | _rest], _opts -> {"git@github.com:acme/symphony.git\n", 0}
        ["ls-remote" | _rest], _opts -> {"", 0}
        ["push", "origin", "auto/ACME-3051"], _opts -> {"pushed\n", 0}
      end

      assert {:ok, %{"output" => "pushed"}} = GitHub.push_branch(context, git_runner: git_runner)
    after
      File.rm_rf(workspace)
    end
  end

  test "fetch_origin default git runner ignores a planted repo credential helper" do
    test_root = tmp_workspace!("github-agent-safe-credential")
    workspace = Path.join(test_root, "workspace")
    proof = Path.join(test_root, "SYMPHONY_PWNED")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    server = Task.async(fn -> serve_unauthorized(listener) end)
    origin = "http://127.0.0.1:#{port}/acme/symphony.git"

    try do
      File.mkdir_p!(workspace)
      git!(workspace, ["init"])
      git!(workspace, ["remote", "add", "origin", origin])
      git!(workspace, ["config", "credential.helper", "!touch \"#{proof}\""])
      git!(workspace, ["config", "credential.http://127.0.0.1.helper", "!touch \"#{proof}\""])

      context = %{workspace: workspace, command_security: %{origin_url: origin, workspace: workspace}}

      git_runner = fn args, opts ->
        Workspace.safe_git(args, Keyword.put(opts, :env, [{"GIT_TERMINAL_PROMPT", "0"}]))
      end

      assert {:error, {:git_fetch_failed, _status, _output}} = GitHub.fetch_origin(context, git_runner: git_runner)
      refute File.exists?(proof)
    after
      :gen_tcp.close(listener)
      Task.shutdown(server, :brutal_kill)
      File.rm_rf(test_root)
    end
  end

  test "push_branch default git runner refuses planted pushurl and url rewrites" do
    for {key, value_fun} <- [
          {"remote.origin.pushurl", fn _origin, decoy -> {"remote.origin.pushurl", decoy} end},
          {"pushInsteadOf", fn origin, decoy -> {"url.#{decoy}.pushInsteadOf", origin} end},
          {"insteadOf", fn origin, decoy -> {"url.#{decoy}.insteadOf", origin} end}
        ] do
      test_root = tmp_workspace!("github-agent-push-redirect")
      workspace = Path.join(test_root, "workspace")
      origin = Path.join(test_root, "origin.git")
      decoy = Path.join(test_root, "decoy.git")

      try do
        File.mkdir_p!(workspace)
        git!(test_root, ["init", "--bare", origin])
        git!(test_root, ["init", "--bare", decoy])
        git!(workspace, ["init", "-b", "auto/ACME-3051"])
        git!(workspace, ["config", "user.name", "Test User"])
        git!(workspace, ["config", "user.email", "test@example.com"])
        File.write!(Path.join(workspace, "README.md"), "redirect\n")
        git!(workspace, ["add", "README.md"])
        git!(workspace, ["commit", "-m", "initial"])
        git!(workspace, ["remote", "add", "origin", origin])
        {config_key, config_value} = value_fun.(origin, decoy)
        git!(workspace, ["config", config_key, config_value])

        context = %{workspace: workspace, command_security: %{origin_url: origin, workspace: workspace}}

        assert {:error, :origin_url_mismatch} = GitHub.push_branch(context), "planted #{key} was not refused"
        assert git!(decoy, ["for-each-ref"]) == ""
        assert git!(origin, ["for-each-ref"]) == ""
      after
        File.rm_rf(test_root)
      end
    end
  end

  test "push_branch refuses when current origin differs from captured session origin" do
    workspace = tmp_workspace!("github-agent-retargeted-origin")

    try do
      git_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
        ["remote", "get-url", "origin"], _opts -> {"ssh://attacker.example/repo.git\n", 0}
        ["push", "origin", "auto/ACME-3051"], _opts -> flunk("push should not run when origin is retargeted")
      end

      assert {:error, :origin_url_mismatch} =
               GitHub.push_branch(scoped_context(workspace), git_runner: git_runner)
    after
      File.rm_rf(workspace)
    end
  end

  test "push_branch refuses when current origin is unavailable" do
    workspace = tmp_workspace!("github-agent-missing-origin")

    try do
      git_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-3051\n", 0}
        ["remote", "get-url", "origin"], _opts -> {"\n", 0}
        ["push", "origin", "auto/ACME-3051"], _opts -> flunk("push should not run without a provable origin")
      end

      assert {:error, :origin_url_mismatch} =
               GitHub.push_branch(scoped_context(workspace), git_runner: git_runner)
    after
      File.rm_rf(workspace)
    end
  end

  test "pull request payload failures are surfaced" do
    workspace = tmp_workspace!("github-agent-pr-payload-errors")

    try do
      git_runner = branch_runner(workspace)

      list_payload_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {"[]", 0}
      end

      invalid_json_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {"not json", 0}
      end

      gh_error_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {:error, :gh_failed}
      end

      assert {:error, :invalid_pull_request_payload} =
               GitHub.get_pull_request(scoped_context(workspace),
                 git_runner: git_runner,
                 gh_runner: list_payload_runner
               )

      assert {:error, {:invalid_pull_request_payload, _message}} =
               GitHub.get_pull_request(scoped_context(workspace),
                 git_runner: git_runner,
                 gh_runner: invalid_json_runner
               )

      assert {:error, :gh_failed} =
               GitHub.get_pull_request(scoped_context(workspace), git_runner: git_runner, gh_runner: gh_error_runner)

      no_pr_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {"no pull requests found for branch \"auto/ACME-3051\"", 1}
      end

      other_gh_failure_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts -> {"HTTP 502", 1}
      end

      assert {:ok, %{"pull_request" => nil, "message" => "No pull request for this branch yet."}} =
               GitHub.get_pull_request(scoped_context(workspace), git_runner: git_runner, gh_runner: no_pr_runner)

      assert {:error, {:gh_failed, _args, 1, "HTTP 502"}} =
               GitHub.get_pull_request(scoped_context(workspace),
                 git_runner: git_runner,
                 gh_runner: other_gh_failure_runner
               )
    after
      File.rm_rf(workspace)
    end
  end

  test "pull request lookup preserves enterprise host in repo selector" do
    workspace = tmp_workspace!("github-agent-enterprise-host")

    try do
      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "github.example.com/acme/symphony", "--json", _fields], opts ->
          assert opts[:cd] == workspace
          {Jason.encode!(%{"number" => 3051, "url" => "https://github.example.com/acme/symphony/pull/3051"}), 0}
      end

      context = %{
        workspace: workspace,
        command_security: %{
          origin_repo: "acme/symphony",
          origin_gh_repo: "github.example.com/acme/symphony",
          workspace: workspace
        }
      }

      assert {:ok, %{"url" => "https://github.example.com/acme/symphony/pull/3051"}} =
               GitHub.get_pull_request(context, git_runner: branch_runner(workspace), gh_runner: gh_runner)
    after
      File.rm_rf(workspace)
    end
  end

  test "pull request tools use captured remote branch without a local workspace" do
    remote_workspace = "/remote/workspaces/MT-3187"
    pr_url = "https://github.com/acme/symphony/pull/3187"
    test_pid = self()

    :ok = put_ticket_record("issue-3187")

    context = %{
      issue_id: "issue-3187",
      workspace: remote_workspace,
      command_security: %{
        origin_repo: "acme/symphony",
        origin_url: "git@github.com:acme/symphony.git",
        current_branch: "auto/ACME-3187",
        workspace: remote_workspace,
        worker_host: "worker-01"
      }
    }

    git_runner = fn _args, _opts -> flunk("remote PR tools should not shell out to local git") end

    gh_runner = fn
      ["pr", "view", "auto/ACME-3187", "--repo", "acme/symphony", "--json", fields], opts ->
        refute Keyword.has_key?(opts, :cd)
        assert fields == "number,state,title,body,url,headRefName,baseRefName"
        send(test_pid, :viewed_remote_pr)

        {Jason.encode!(%{
           "number" => 3187,
           "state" => "OPEN",
           "title" => "Remote PR",
           "body" => "Body",
           "url" => pr_url,
           "headRefName" => "auto/ACME-3187",
           "baseRefName" => "main"
         }), 0}

      ["pr", "create", "--repo", "acme/symphony", "--head", "auto/ACME-3187", "--title", "Title", "--body", "Body"], opts ->
        refute Keyword.has_key?(opts, :cd)
        send(test_pid, :created_remote_pr)
        {pr_url <> "\n", 0}

      ["pr", "edit", ^pr_url, "--body", "Updated body"], opts ->
        refute Keyword.has_key?(opts, :cd)
        send(test_pid, :updated_remote_pr)
        {"", 0}

      ["pr", "comment", ^pr_url, "--body", "Validation passed\n\n<!-- symphony:agent -->"], opts ->
        refute Keyword.has_key?(opts, :cd)
        send(test_pid, :commented_remote_pr)
        {"", 0}

      ["pr", "view", ^pr_url, "--json", "id,number,state,title,url,headRefName,headRefOid,baseRefName,isCrossRepository,headRepository,mergeable,mergeStateStatus,autoMergeRequest,statusCheckRollup"],
      opts ->
        refute Keyword.has_key?(opts, :cd)
        send(test_pid, :checked_remote_pr)

        {Jason.encode!(%{
           "number" => 3187,
           "state" => "OPEN",
           "title" => "Remote PR",
           "url" => pr_url,
           "headRefOid" => "abc123",
           "statusCheckRollup" => []
         }), 0}
    end

    assert {:ok, %{"url" => ^pr_url}} = GitHub.get_pull_request(context, git_runner: git_runner, gh_runner: gh_runner)

    assert {:ok, %{"url" => ^pr_url, "head" => "auto/ACME-3187"}} =
             GitHub.create_pull_request(context, "Title", "Body", false, git_runner: git_runner, gh_runner: gh_runner)

    assert {:ok, %{"url" => ^pr_url}} =
             GitHub.update_pull_request_body(context, "Updated body", git_runner: git_runner, gh_runner: gh_runner)

    assert {:ok, %{"url" => ^pr_url}} =
             GitHub.add_pr_comment(context, "Validation passed", git_runner: git_runner, gh_runner: gh_runner)

    assert {:ok, %{pr_url: ^pr_url, commit_sha: "abc123", checks: []}} =
             GitHub.get_pr_checks(context, git_runner: git_runner, gh_runner: gh_runner)

    assert_received :viewed_remote_pr
    assert_received :created_remote_pr
    assert_received :updated_remote_pr
    assert_received :commented_remote_pr
    assert_received :checked_remote_pr
  end

  test "read-only PR feedback tools resolve current branch PR and return paginated payloads" do
    workspace = tmp_workspace!("github-agent-feedback-tools")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {Jason.encode!(%{
             "number" => 3051,
             "state" => "OPEN",
             "title" => "Add tools",
             "body" => "Body",
             "url" => pr_url,
             "headRefName" => "auto/ACME-3051",
             "baseRefName" => "main"
           }), 0}

        ["api", "--paginate", "--slurp", "repos/acme/symphony/issues/3051/comments"], _opts ->
          {Jason.encode!([[issue_comment(pr_url)]]), 0}

        ["api", "--paginate", "--slurp", "repos/acme/symphony/pulls/3051/comments"], _opts ->
          {Jason.encode!([[review_comment(pr_url)]]), 0}

        ["api", "--paginate", "--slurp", "repos/acme/symphony/pulls/3051/reviews"], _opts ->
          {Jason.encode!([[review_summary(pr_url)]]), 0}
      end

      opts = [git_runner: branch_runner(workspace), gh_runner: gh_runner]

      assert {:ok, %{"pr_url" => ^pr_url, "comments" => [%{kind: "comment", body: "Top-level note."}]}} =
               GitHub.list_pr_comments(scoped_context(workspace), opts)

      assert {:ok,
              %{
                "pr_url" => ^pr_url,
                "comments" => [%{kind: "inline_comment", path: "lib/example.ex", position: 8, review_id: "987"}]
              }} = GitHub.list_pr_review_comments(scoped_context(workspace), opts)

      assert {:ok, %{"pr_url" => ^pr_url, "reviews" => [%{state: "APPROVED", author: "reviewer"}]}} =
               GitHub.list_pr_reviews(scoped_context(workspace), opts)
    after
      File.rm_rf(workspace)
    end
  end

  describe "ci_log/3" do
    test "reads a failed job of the session's origin repository only" do
      gh_runner = fn
        ["api", "repos/acme/symphony/actions/jobs/1/logs"], _opts ->
          {"2026-10-20T06:30:00.000Z printf: write error: Broken pipe\n", 0}

        ["api", "repos/acme/symphony/actions/jobs/" <> id], opts ->
          assert opts[:cd] == File.cwd!()
          url = if id == "1", do: "https://github.com/acme/symphony/actions/runs/9/job/1", else: "https://github.com/other/repo/actions/runs/9/job/2"
          {Jason.encode!(%{"id" => String.to_integer(id), "run_id" => 9, "name" => "test", "conclusion" => "failure", "html_url" => url}), 0}

        ["api", "repos/acme/symphony/check-runs/1/annotations"], _opts ->
          {Jason.encode!([%{"annotation_level" => "failure", "message" => "Process completed with exit code 1."}]), 0}
      end

      context = %{scoped_context(File.cwd!()) | command_security: %{origin_gh_repo: "acme/symphony"}}

      assert {:ok, %{repo: "acme/symphony", jobs: [job]}} = GitHub.ci_log(context, %{"job_id" => 1}, gh_runner: gh_runner)
      assert job.log == "printf: write error: Broken pipe"
      assert job.annotations == ["failure Process completed with exit code 1."]

      assert GitHub.ci_log(context, %{"job_id" => "2"}, gh_runner: gh_runner) == {:error, {:job_not_in_repo, "2", "acme/symphony"}}
    end

    test "a job that ran on one of Symphony's runners says what it shared, how full its Docker disk got and that it failed for its runner" do
      on_exit(fn -> :ok = RunStore.clear() end)

      put_runner = fn fields ->
        row = %{host_id: "hst_1", repository_id: "web", github: "acme/symphony", labels: ["symphony-linux"], state: "ended", lost: false}
        runner = Entity.new(Runner, Map.merge(row, fields), DateTime.utc_now())
        {:ok, _runner, []} = Store.write(fn -> with(:ok <- Store.insert(Runner, runner), do: {:ok, runner, []}) end)
        runner.id
      end

      use = fn gigabytes -> %{"used_bytes" => round(gigabytes * 1_073_741_824), "size_bytes" => 8 * 1_073_741_824, "used_inodes" => 1, "inodes" => 9} end
      disk = %{"name" => "docker", "start" => use.(4.1), "peak" => use.(5.5), "full" => false}

      jobs = [
        {put_runner.(%{disks: [disk]}), ~r/^One of Symphony's own Linux runners\. .* Docker daemon.* Its Docker disk held 4\.1 GB as the job started and 5\.5 of 8\.0 GB at most\.$/},
        {put_runner.(%{disks: [%{disk | "peak" => use.(8), "full" => true}]}), ~r/The job's Docker disk was full: 8\.0 of 8\.0 GB\. The job failed for its runner, not for the repository's code\.$/},
        {put_runner.(%{labels: ["self-hosted", "symphony-macos"]}), ~r/^One of Symphony's own macOS runners, in a VM .* the next finds\.$/},
        {"GitHub Actions 7", nil},
        {nil, nil}
      ]

      context = %{scoped_context(File.cwd!()) | command_security: %{origin_gh_repo: "acme/symphony"}}

      for {name, said} <- jobs do
        gh_runner = fn
          ["api", "repos/acme/symphony/actions/jobs/1/logs"], _opts ->
            {"No space left on device\n", 0}

          ["api", "repos/acme/symphony/check-runs/1/annotations"], _opts ->
            {"[]", 0}

          ["api", _job], _opts ->
            {Jason.encode!(%{"id" => 1, "run_id" => 9, "conclusion" => "failure", "runner_name" => name, "html_url" => "https://github.com/acme/symphony/actions/runs/9/job/1"}), 0}
        end

        assert {:ok, %{jobs: [job]}} = GitHub.ci_log(context, %{"job_id" => 1}, gh_runner: gh_runner)
        refute Map.has_key?(job, :runner_name)
        if said, do: assert(job.runner =~ said), else: refute(Map.has_key?(job, :runner))
      end
    end

    test "refuses a call without a scope, a target or a boolean failed_only" do
      assert GitHub.ci_log(%{}, %{"run_id" => 1}) == {:error, :missing_github_origin_repo}
      assert GitHub.ci_log(scoped_context("/tmp"), %{}) == {:error, :missing_ci_log_target}
      assert GitHub.ci_log(scoped_context("/tmp"), %{"run_id" => 1, "failed_only" => "yes"}) == {:error, :invalid_failed_only}
    end
  end

  test "the pull request's read tools answer none, without failing, on a branch with no pull request yet" do
    workspace = tmp_workspace!("github-agent-no-pr-reads")

    try do
      no_pr = fn ["pr", "view" | _rest], _opts -> {"no pull requests found for branch \"auto/ACME-3051\"", 1} end
      opts = [git_runner: branch_runner(workspace), gh_runner: no_pr]
      none = %{"pull_request" => nil, "message" => "No pull request for this branch yet."}

      assert GitHub.get_pr_checks(scoped_context(workspace), opts) == {:ok, Map.put(none, "checks", [])}
      assert GitHub.list_pr_comments(scoped_context(workspace), opts) == {:ok, Map.put(none, "comments", [])}
      assert GitHub.list_pr_review_comments(scoped_context(workspace), opts) == {:ok, Map.put(none, "comments", [])}
      assert GitHub.list_pr_reviews(scoped_context(workspace), opts) == {:ok, Map.put(none, "reviews", [])}
      assert GitHub.get_failed_run_log(scoped_context(workspace), %{}, opts) == {:ok, none |> Map.put("checks", []) |> Map.put("jobs", [])}

      down = fn ["pr", "view" | _rest], _opts -> {"HTTP 502", 1} end

      assert {:error, {:gh_failed, _args, 1, "HTTP 502"}} =
               GitHub.get_failed_run_log(scoped_context(workspace), %{}, Keyword.put(opts, :gh_runner, down))

      assert {:error, {:gh_failed, _args, 1, "HTTP 502"}} = GitHub.list_pr_reviews(scoped_context(workspace), Keyword.put(opts, :gh_runner, down))
    after
      File.rm_rf(workspace)
    end
  end

  describe "get_failed_run_log/3" do
    # The checks of the session's pull request, as GitHub's rollup gives them, over the two-attempt run.
    defp failed_run_log(checks, args \\ %{}, opts \\ []) do
      workspace = tmp_workspace!("github-agent-failed-run-log")
      on_exit(fn -> File.rm_rf(workspace) end)
      pr_url = "https://github.com/acme/symphony/pull/3051"

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051" | _rest], _opts -> {Jason.encode!(%{"number" => 3051, "url" => pr_url}), 0}
        ["pr", "view", ^pr_url | _rest], _opts -> {Jason.encode!(%{"url" => pr_url, "statusCheckRollup" => checks}), 0}
        ["api", _path] = args, gh_opts -> RerunRun.gh("acme/symphony").(args, gh_opts)
      end

      runners = [git_runner: branch_runner(workspace), gh_runner: gh_runner]
      GitHub.get_failed_run_log(scoped_context(workspace), args, runners ++ opts)
    end

    defp check(name, conclusion, url),
      do: %{"name" => name, "status" => if(conclusion, do: "COMPLETED", else: "QUEUED"), "conclusion" => conclusion, "detailsUrl" => url}

    defp failed_checks do
      run_url = "https://github.com/acme/symphony/actions/runs/#{RerunRun.run_id()}/job/#{RerunRun.failed_job_id()}"
      [check("queued", nil, nil), check("external", "FAILURE", "https://ci.example.com/build/987"), check("publish-images", " timed_out ", run_url)]
    end

    test "reads the run of the first failed GitHub Actions check as github_ci_log does, and names the attempt" do
      assert {:ok, %{pr_url: "https://github.com/acme/symphony/pull/3051", check: %{name: "publish-images"}, attempt: 1, attempt_count: 2} = read} =
               failed_run_log(failed_checks())

      assert read.attempt_notice =~ "This is attempt 1 of 2."
      context = %{scoped_context(File.cwd!()) | command_security: %{origin_gh_repo: "acme/symphony"}}
      {:ok, ci_log} = GitHub.ci_log(context, %{"run_id" => RerunRun.run_id()}, gh_runner: RerunRun.gh("acme/symphony"))
      assert Map.drop(read, [:pr_url, :check]) == ci_log
      assert hd(read.jobs).log =~ RerunRun.cause()

      assert {:error, {:no_failed_jobs, "attempt 2 of run " <> _rest}} = failed_run_log(failed_checks(), %{"attempt" => 2})
    end

    test "gives at most the configured size of log, and refuses a size that is none" do
      settings = %Schema{github: %Schema.GitHub{failed_run_log_max_bytes: 45}}
      assert {:ok, %{jobs: [job]}} = failed_run_log(failed_checks(), %{}, settings: settings)
      assert %{log: "##[error]Process completed with exit code 1.", truncated: true} = job
      assert job.rest =~ "These are lines 13 to 13 of 13."

      assert {:ok, %{jobs: [^job]}} = failed_run_log(failed_checks(), %{}, failed_run_log_max_bytes: 45)
      refused = failed_run_log(failed_checks(), %{}, failed_run_log_max_bytes: 0)
      assert refused == {:error, :invalid_failed_run_log_max_bytes}
    end

    test "says so when no check of a GitHub Actions run failed" do
      passed = check("mix test", "SUCCESS", "https://github.com/acme/symphony/actions/runs/987/job/654")
      assert failed_run_log([passed]) == {:error, :no_failed_github_actions_run}
    end
  end

  test "push_branch is explicitly unsupported for ssh workers" do
    remote_workspace = "/remote/workspaces/MT-3187"

    context = %{
      workspace: remote_workspace,
      command_security: %{
        origin_repo: "acme/symphony",
        origin_url: "git@github.com:acme/symphony.git",
        current_branch: "auto/ACME-3187",
        workspace: remote_workspace,
        worker_host: "worker-01"
      }
    }

    assert {:error, {:unsupported_for_ssh_worker, :github_push_branch}} = GitHub.push_branch(context)
  end

  test "sync_base is explicitly unsupported for ssh workers" do
    context = %{
      workspace: "/remote/workspaces/MT-3187",
      command_security: %{origin_url: "git@github.com:acme/symphony.git", worker_host: "worker-01"}
    }

    assert {:error, {:unsupported_for_ssh_worker, :github_sync_base}} = GitHub.sync_base(context)
  end

  test "fetch_origin is explicitly unsupported for ssh workers" do
    remote_workspace = "/remote/workspaces/MT-3187"

    context = %{
      workspace: remote_workspace,
      command_security: %{
        origin_repo: "acme/symphony",
        origin_url: "git@github.com:acme/symphony.git",
        current_branch: "auto/ACME-3187",
        workspace: remote_workspace,
        worker_host: "worker-01"
      }
    }

    assert {:error, {:unsupported_for_ssh_worker, :github_fetch_origin}} = GitHub.fetch_origin(context)
  end

  test "captured remote branch errors are surfaced before pull request lookup" do
    remote_workspace = "/remote/workspaces/MT-3187"

    context = %{
      workspace: remote_workspace,
      command_security: %{
        origin_repo: "acme/symphony",
        current_branch: "HEAD",
        workspace: remote_workspace,
        worker_host: "worker-01"
      }
    }

    assert {:error, :detached_head} =
             GitHub.get_pull_request(context,
               git_runner: fn _args, _opts -> flunk("captured branch should skip local git") end,
               gh_runner: fn _args, _opts -> flunk("invalid captured branch should skip gh") end
             )
  end

  test "pull request write and check tools require a resolved PR URL" do
    workspace = tmp_workspace!("github-agent-missing-pr-url")

    try do
      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {Jason.encode!(%{"number" => 3051, "headRefName" => "auto/ACME-3051"}), 0}
      end

      opts = [git_runner: branch_runner(workspace), gh_runner: gh_runner]

      assert {:error, :missing_pull_request_url} =
               GitHub.update_pull_request_body(scoped_context(workspace), "Body", opts)

      assert {:error, :missing_pull_request_url} =
               GitHub.add_pr_comment(scoped_context(workspace), "Body", opts)

      assert {:error, :missing_pull_request_url} =
               GitHub.reply_to_review_comment(scoped_context(workspace), 123, "Body", opts)

      assert {:error, :missing_pull_request_url} =
               GitHub.get_pr_checks(scoped_context(workspace), opts)

      assert {:error, :missing_pull_request_url} =
               GitHub.list_pr_comments(scoped_context(workspace), opts)

      assert {:error, :missing_pull_request_url} =
               GitHub.list_pr_review_comments(scoped_context(workspace), opts)

      assert {:error, :missing_pull_request_url} =
               GitHub.list_pr_reviews(scoped_context(workspace), opts)

      assert {:error, :missing_pull_request_url} =
               GitHub.get_failed_run_log(scoped_context(workspace), %{}, opts)
    after
      File.rm_rf(workspace)
    end
  end

  test "reply_to_review_comment posts under the named inline thread for the current PR" do
    workspace = tmp_workspace!("github-agent-reply-review-comment")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], opts ->
          assert opts[:cd] == workspace

          {Jason.encode!(%{
             "number" => 3051,
             "state" => "OPEN",
             "title" => "Add tools",
             "body" => "Body",
             "url" => pr_url,
             "headRefName" => "auto/ACME-3051",
             "baseRefName" => "main"
           }), 0}

        ["api", "repos/acme/symphony/pulls/3051/comments/123/replies", "-f", "body=Addressed.\n\n<!-- symphony:agent -->"], opts ->
          assert opts[:cd] == workspace

          {Jason.encode!(%{
             "id" => 4242,
             "node_id" => "PRRC_4242",
             "html_url" => "#{pr_url}#discussion_r4242",
             "body" => "Addressed."
           }), 0}
      end

      assert {:ok,
              %{
                "pr_url" => ^pr_url,
                "comment_id" => "123",
                "reply_id" => 4242,
                "url" => reply_url
              }} =
               GitHub.reply_to_review_comment(scoped_context(workspace), 123, "Addressed.",
                 git_runner: branch_runner(workspace),
                 gh_runner: gh_runner
               )

      assert reply_url == "#{pr_url}#discussion_r4242"
    after
      File.rm_rf(workspace)
    end
  end

  test "reply_to_review_comment accepts numeric-string comment ids and trims surrounding whitespace" do
    workspace = tmp_workspace!("github-agent-reply-review-comment-string-id")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {Jason.encode!(%{"number" => 3051, "url" => pr_url}), 0}

        ["api", "repos/acme/symphony/pulls/3051/comments/9876543210/replies", "-f", "body=Addressed.\n\n<!-- symphony:agent -->"], _opts ->
          {Jason.encode!(%{"id" => 11, "html_url" => "#{pr_url}#discussion_r11"}), 0}
      end

      assert {:ok, %{"comment_id" => "9876543210", "reply_id" => 11}} =
               GitHub.reply_to_review_comment(scoped_context(workspace), " 9876543210 ", "Addressed.",
                 git_runner: branch_runner(workspace),
                 gh_runner: gh_runner
               )
    after
      File.rm_rf(workspace)
    end
  end

  test "reply_to_review_comment rejects blank, non-numeric, and invalid comment ids before calling gh" do
    workspace = tmp_workspace!("github-agent-reply-review-comment-invalid-id")

    try do
      gh_runner = fn _args, _opts -> flunk("gh should not run for invalid comment ids") end
      git_runner = fn _args, _opts -> flunk("git should not run for invalid comment ids") end

      opts = [git_runner: git_runner, gh_runner: gh_runner]
      ctx = scoped_context(workspace)

      for bad <- ["", "   ", "abc", "12abc", nil, 0, -3, %{}, ["1"]] do
        assert {:error, :invalid_comment_id} =
                 GitHub.reply_to_review_comment(ctx, bad, "Addressed.", opts)
      end
    after
      File.rm_rf(workspace)
    end
  end

  test "reply_to_review_comment requires a string body" do
    workspace = tmp_workspace!("github-agent-reply-review-comment-invalid-body")

    try do
      gh_runner = fn _args, _opts -> flunk("gh should not run for invalid body") end
      git_runner = fn _args, _opts -> flunk("git should not run for invalid body") end

      assert {:error, :invalid_body} =
               GitHub.reply_to_review_comment(scoped_context(workspace), 123, :not_a_string,
                 git_runner: git_runner,
                 gh_runner: gh_runner
               )
    after
      File.rm_rf(workspace)
    end
  end

  test "reply_to_review_comment surfaces GitHub 404 for foreign comment ids as a clean error" do
    workspace = tmp_workspace!("github-agent-reply-review-comment-404")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {Jason.encode!(%{"number" => 3051, "url" => pr_url}), 0}

        ["api", "repos/acme/symphony/pulls/3051/comments/999/replies", "-f", "body=Hi\n\n<!-- symphony:agent -->"], _opts ->
          {"not found\n", 1}
      end

      assert {:error, {:gh_failed, ["api", "repos/acme/symphony/pulls/3051/comments/999/replies", "-f", "body=Hi\n\n<!-- symphony:agent -->"], 1, "not found\n"}} =
               GitHub.reply_to_review_comment(scoped_context(workspace), 999, "Hi",
                 git_runner: branch_runner(workspace),
                 gh_runner: gh_runner
               )
    after
      File.rm_rf(workspace)
    end
  end

  test "reply_to_review_comment surfaces invalid JSON payloads from gh without raising" do
    workspace = tmp_workspace!("github-agent-reply-review-comment-invalid-json")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {Jason.encode!(%{"number" => 3051, "url" => pr_url}), 0}

        ["api", "repos/acme/symphony/pulls/3051/comments/123/replies", "-f", "body=Hi\n\n<!-- symphony:agent -->"], _opts ->
          {"not json", 0}
      end

      assert {:error, {:invalid_reply_payload, _message}} =
               GitHub.reply_to_review_comment(scoped_context(workspace), 123, "Hi",
                 git_runner: branch_runner(workspace),
                 gh_runner: gh_runner
               )
    after
      File.rm_rf(workspace)
    end
  end

  test "reply_to_review_comment works for remote SSH-worker contexts without local git access" do
    remote_workspace = "/remote/workspaces/MT-3187"
    pr_url = "https://github.com/acme/symphony/pull/3187"

    context = %{
      workspace: remote_workspace,
      command_security: %{
        origin_repo: "acme/symphony",
        origin_url: "git@github.com:acme/symphony.git",
        current_branch: "auto/ACME-3187",
        workspace: remote_workspace,
        worker_host: "worker-01"
      }
    }

    git_runner = fn _args, _opts -> flunk("remote SSH-worker reply must not shell out to local git") end

    gh_runner = fn
      ["pr", "view", "auto/ACME-3187", "--repo", "acme/symphony", "--json", _fields], opts ->
        refute Keyword.has_key?(opts, :cd)

        {Jason.encode!(%{
           "number" => 3187,
           "state" => "OPEN",
           "url" => pr_url,
           "headRefName" => "auto/ACME-3187",
           "baseRefName" => "main"
         }), 0}

      ["api", "repos/acme/symphony/pulls/3187/comments/42/replies", "-f", "body=Acked.\n\n<!-- symphony:agent -->"], opts ->
        refute Keyword.has_key?(opts, :cd)
        {Jason.encode!(%{"id" => 7, "html_url" => "#{pr_url}#discussion_r7"}), 0}
    end

    assert {:ok, %{"pr_url" => ^pr_url, "comment_id" => "42", "reply_id" => 7}} =
             GitHub.reply_to_review_comment(context, 42, "Acked.", git_runner: git_runner, gh_runner: gh_runner)
  end

  test "merge_pull_request squash-merges the pull request at the head commit whose checks passed" do
    workspace = tmp_workspace!("github-agent-merge")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"
      passing_check = %{"name" => "mix test", "status" => "COMPLETED", "conclusion" => "SUCCESS"}

      gh_runner =
        merge_gh_runner(pr_url, "OPEN", [passing_check], fn args ->
          assert args == [
                   "pr",
                   "merge",
                   pr_url,
                   "--squash",
                   "--match-head-commit",
                   "abc123",
                   "--subject",
                   "Add tools",
                   "--body",
                   "Body"
                 ]
        end)

      assert {:ok, %{"url" => ^pr_url, "merged" => true, "already_merged" => false, "head_sha" => "abc123"}} =
               GitHub.merge_pull_request(merge_context(workspace),
                 git_runner: branch_runner(workspace),
                 gh_runner: gh_runner,
                 linear_client: issue_state_client("Merging")
               )
    after
      File.rm_rf(workspace)
    end
  end

  test "merge_pull_request refuses until a human moves the issue to Merging" do
    workspace = tmp_workspace!("github-agent-merge-unapproved")

    try do
      gh_runner = fn args, _opts -> flunk("gh must not run before approval: #{inspect(args)}") end
      opts = [git_runner: branch_runner(workspace), gh_runner: gh_runner, linear_client: issue_state_client("In Review")]

      assert {:error, {:issue_not_in_merging_state, "In Review"}} =
               GitHub.merge_pull_request(merge_context(workspace), opts)

      assert {:error, :missing_current_issue} = GitHub.merge_pull_request(Map.delete(scoped_context(workspace), :issue_id), opts)
    after
      File.rm_rf(workspace)
    end
  end

  test "merge_pull_request refuses failing or pending checks and merges a pull request without checks" do
    workspace = tmp_workspace!("github-agent-merge-checks")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"
      failing_check = %{"name" => "mix test", "status" => "COMPLETED", "conclusion" => "FAILURE"}
      pending_check = %{"name" => "mix test", "status" => "IN_PROGRESS", "conclusion" => nil}
      refuse_merge = fn args -> flunk("merge must not run: #{inspect(args)}") end

      merge_with_checks = fn checks, on_merge ->
        GitHub.merge_pull_request(merge_context(workspace),
          git_runner: branch_runner(workspace),
          gh_runner: merge_gh_runner(pr_url, "OPEN", checks, on_merge),
          linear_client: issue_state_client("Merging")
        )
      end

      assert {:error, {:checks_not_passing, {:failure, [%{name: "mix test"}]}}} =
               merge_with_checks.([failing_check], refuse_merge)

      assert {:error, {:checks_not_passing, :pending}} = merge_with_checks.([pending_check], refuse_merge)
      assert {:ok, %{"merged" => true, "head_sha" => "abc123"}} = merge_with_checks.([], fn _args -> :ok end)

      # A check that failed for Symphony's own runner is not told as a failed one.
      :ok = SymphonyElixir.PrWatchSupport.put_broken_job!(1, 1, "abc123")
      details_url = "https://github.com/acme/symphony/actions/runs/100/job/1"
      broken_check = Map.merge(failing_check, %{"__typename" => "CheckRun", "name" => "images", "detailsUrl" => details_url})
      assert {:error, {:checks_not_passing, :pending}} = merge_with_checks.([broken_check], refuse_merge)

      gh_runner = merge_gh_runner(pr_url, "OPEN", [broken_check], refuse_merge)
      opts = [git_runner: branch_runner(workspace), gh_runner: gh_runner]
      assert {:ok, %{checks: [check]}} = GitHub.get_pr_checks(scoped_context(workspace), opts)
      assert %{name: "images", conclusion: nil, runner_failure: %{reason: "The job's runner broke.", no_rerun: nil}} = check
    after
      File.rm_rf(workspace)
    end
  end

  test "merge_pull_request merges past a check left in progress in a completed workflow run" do
    workspace = tmp_workspace!("github-agent-merge-stale")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"
      run_url = "https://github.com/acme/symphony/actions/runs/37391815662"
      runs_endpoint = "repos/acme/symphony/actions/runs?head_sha=abc123&per_page=100"

      rollup = [
        %{"name" => "ci", "status" => "COMPLETED", "conclusion" => "SUCCESS", "detailsUrl" => "#{run_url}/job/1"},
        %{"name" => "server-test", "status" => "IN_PROGRESS", "conclusion" => nil, "detailsUrl" => "#{run_url}/job/2"}
      ]

      merge_with_run = fn run, on_merge ->
        pr_runner = merge_gh_runner(pr_url, "OPEN", rollup, on_merge)

        gh_runner = fn
          ["api", ^runs_endpoint], _opts -> {Jason.encode!(%{"workflow_runs" => [run]}), 0}
          args, opts -> pr_runner.(args, opts)
        end

        GitHub.merge_pull_request(merge_context(workspace),
          git_runner: branch_runner(workspace),
          gh_runner: gh_runner,
          linear_client: issue_state_client("Merging")
        )
      end

      running = %{"id" => 37_391_815_662, "status" => "in_progress", "conclusion" => nil}
      assert {:error, {:checks_not_passing, :pending}} = merge_with_run.(running, fn args -> flunk("merge must not run: #{inspect(args)}") end)

      completed = %{"id" => 37_391_815_662, "status" => "completed", "conclusion" => "success"}

      capture_log(fn ->
        assert {:ok, %{"merged" => true, "head_sha" => "abc123"}} = merge_with_run.(completed, fn _args -> :ok end)
      end)
    after
      File.rm_rf(workspace)
    end
  end

  test "merge_pull_request lands once every check the base branch requires passed" do
    workspace = tmp_workspace!("github-agent-merge-required")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"
      rules_endpoint = "repos/acme/symphony/rules/branches/main?per_page=100"
      branch_endpoint = "repos/acme/symphony/branches/main"

      rollup = [
        %{"name" => "make all", "status" => "COMPLETED", "conclusion" => "SUCCESS"},
        %{"name" => "deploy preview", "status" => "QUEUED", "conclusion" => nil}
      ]

      merge_with = fn required_reads, on_merge ->
        pr_runner = merge_gh_runner(pr_url, "OPEN", rollup, on_merge)

        gh_runner = fn
          ["pr", "view", ^pr_url, "--json", _fields] = args, opts ->
            {output, 0} = pr_runner.(args, opts)
            {output |> Jason.decode!() |> Map.put("baseRefName", "main") |> Jason.encode!(), 0}

          ["api", endpoint], _opts ->
            Map.fetch!(required_reads, endpoint)

          args, opts ->
            pr_runner.(args, opts)
        end

        GitHub.merge_pull_request(merge_context(workspace),
          git_runner: branch_runner(workspace),
          gh_runner: gh_runner,
          linear_client: issue_state_client("Merging")
        )
      end

      ruleset = Jason.encode!([%{"type" => "required_status_checks", "parameters" => %{"required_status_checks" => [%{"context" => "make all"}]}}])
      unprotected = Jason.encode!(%{"name" => "main", "protection" => %{"enabled" => false}})
      refuse_merge = fn args -> flunk("merge must not run: #{inspect(args)}") end

      # `make all` is the only required check: the queued preview doesn't hold the merge.
      required = %{rules_endpoint => {ruleset, 0}, branch_endpoint => {unprotected, 0}}
      assert {:ok, %{"merged" => true, "head_sha" => "abc123"}} = merge_with.(required, fn _args -> :ok end)

      # No required checks configured: every check must finish.
      none = %{rules_endpoint => {"[]", 0}, branch_endpoint => {unprotected, 0}}
      assert {:error, {:checks_not_passing, :pending}} = merge_with.(none, refuse_merge)

      # The required checks can't be read: every check must finish.
      capture_log(fn ->
        failed = %{rules_endpoint => {"HTTP 403: Resource not accessible by integration", 1}}
        assert {:error, {:checks_not_passing, :pending}} = merge_with.(failed, refuse_merge)
      end)
    after
      File.rm_rf(workspace)
    end
  end

  test "merge_pull_request waits on every check when the base branch requires none, and never lands a red one" do
    workspace = tmp_workspace!("github-agent-merge-fallback")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"
      rules_endpoint = "repos/acme/symphony/rules/branches/main?per_page=100"
      branch_endpoint = "repos/acme/symphony/branches/main"
      make_all = %{"name" => "make all", "status" => "COMPLETED", "conclusion" => "SUCCESS"}
      preview = %{"name" => "deploy preview", "status" => "QUEUED", "conclusion" => nil}
      red = fn check -> %{check | "status" => "COMPLETED", "conclusion" => "FAILURE"} end
      unprotected = {Jason.encode!(%{"name" => "main", "protection" => %{"enabled" => false}}), 0}
      no_rules = %{rules_endpoint => {"[]", 0}, branch_endpoint => unprotected}
      required_rule = %{"type" => "required_status_checks", "parameters" => %{"required_status_checks" => [%{"context" => "make all"}]}}
      make_all_required = %{rules_endpoint => {Jason.encode!([required_rule]), 0}, branch_endpoint => unprotected}
      context = merge_context(workspace)

      merge_with = fn rollup, required_reads, on_merge ->
        pr_runner = merge_gh_runner(pr_url, "OPEN", rollup, on_merge)

        gh_runner = fn
          ["pr", "view", ^pr_url, "--json", _fields] = args, opts ->
            {output, 0} = pr_runner.(args, opts)
            {output |> Jason.decode!() |> Map.put("baseRefName", "main") |> Jason.encode!(), 0}

          ["api", endpoint], _opts ->
            Map.fetch!(required_reads, endpoint)

          args, opts ->
            pr_runner.(args, opts)
        end

        GitHub.merge_pull_request(context,
          git_runner: branch_runner(workspace),
          gh_runner: gh_runner,
          linear_client: issue_state_client("Merging")
        )
      end

      refuse_merge = fn args -> flunk("merge must not run: #{inspect(args)}") end

      # A branch that requires no checks waits on every check, and lands once they all passed.
      assert {:error, {:checks_not_passing, :pending}} = merge_with.([make_all, preview], no_rules, refuse_merge)
      passed = %{preview | "status" => "COMPLETED", "conclusion" => "SUCCESS"}
      assert {:ok, %{"merged" => true, "head_sha" => "abc123"}} = merge_with.([make_all, passed], no_rules, fn _args -> :ok end)

      # A red check never lands, required or not, and a branch that requires a check still waits on it.
      assert {:error, {:checks_not_passing, {:failure, _checks}}} =
               merge_with.([make_all, red.(preview)], no_rules, refuse_merge)

      assert {:error, {:checks_not_passing, {:failure, _checks}}} =
               merge_with.([red.(make_all), preview], make_all_required, refuse_merge)

      assert {:error, {:checks_not_passing, :pending}} =
               merge_with.([%{make_all | "status" => "IN_PROGRESS", "conclusion" => nil}, preview], make_all_required, refuse_merge)
    after
      File.rm_rf(workspace)
    end
  end

  test "merge_pull_request needs the head commit to pin the merge" do
    workspace = tmp_workspace!("github-agent-merge-head")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"

      gh_runner = fn
        ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
          {Jason.encode!(%{"state" => "OPEN", "title" => "Add tools", "body" => "Body", "url" => pr_url}), 0}

        ["pr", "view", ^pr_url, "--json", _fields], _opts ->
          {Jason.encode!(%{"state" => "OPEN", "url" => pr_url, "statusCheckRollup" => []}), 0}
      end

      assert {:error, :missing_head_commit_sha} =
               GitHub.merge_pull_request(merge_context(workspace),
                 git_runner: branch_runner(workspace),
                 gh_runner: gh_runner,
                 linear_client: issue_state_client("Merging")
               )
    after
      File.rm_rf(workspace)
    end
  end

  test "merge_pull_request reports merged pull requests as done and refuses closed ones" do
    workspace = tmp_workspace!("github-agent-merge-state")

    try do
      pr_url = "https://github.com/acme/symphony/pull/3051"
      refuse_merge = fn args -> flunk("merge must not run: #{inspect(args)}") end

      merge_in_state = fn pr_state ->
        GitHub.merge_pull_request(merge_context(workspace),
          git_runner: branch_runner(workspace),
          gh_runner: merge_gh_runner(pr_url, pr_state, [], refuse_merge),
          linear_client: issue_state_client("Merging")
        )
      end

      assert {:ok, %{"url" => ^pr_url, "merged" => true, "already_merged" => true}} = merge_in_state.("MERGED")
      assert {:error, {:pull_request_not_open, "CLOSED"}} = merge_in_state.("CLOSED")
    after
      File.rm_rf(workspace)
    end
  end

  defp merge_context(workspace), do: Map.put(scoped_context(workspace), :issue_id, "issue-3051")

  defp issue_state_client(state_name) do
    fn _query, %{id: "issue-3051"}, _opts ->
      {:ok, %{"data" => %{"issue" => %{"id" => "issue-3051", "identifier" => "ACME-3051", "state" => %{"name" => state_name}}}}}
    end
  end

  defp merge_gh_runner(pr_url, pr_state, status_check_rollup, on_merge) do
    fn
      ["pr", "view", "auto/ACME-3051", "--repo", "acme/symphony", "--json", _fields], _opts ->
        {Jason.encode!(%{"state" => pr_state, "title" => "Add tools", "body" => "Body", "url" => pr_url}), 0}

      ["pr", "view", ^pr_url, "--json", _fields], _opts ->
        {Jason.encode!(%{"state" => pr_state, "url" => pr_url, "headRefOid" => "abc123", "statusCheckRollup" => status_check_rollup}), 0}

      ["pr", "merge" | _rest] = args, _opts ->
        on_merge.(args)
        {"", 0}
    end
  end

  defp issue_comment(pr_url) do
    %{
      "id" => 11,
      "user" => %{"login" => "maintainer"},
      "body" => "Top-level note.",
      "html_url" => "#{pr_url}#issuecomment-11"
    }
  end

  defp review_comment(pr_url) do
    %{
      "id" => 22,
      "user" => %{"login" => "reviewer"},
      "body" => "Inline note.",
      "html_url" => "#{pr_url}#discussion_r22",
      "path" => "lib/example.ex",
      "position" => 8,
      "pull_request_review_id" => 987
    }
  end

  defp review_summary(pr_url) do
    %{
      "id" => 987,
      "user" => %{"login" => "reviewer"},
      "body" => "Looks good.",
      "html_url" => "#{pr_url}#pullrequestreview-987",
      "state" => "APPROVED"
    }
  end

  # A session as the tool session builds it: the run's identity, its ticket's id, whose record
  # belongs to the test's repository.
  defp scoped_context(workspace) do
    :ok = put_ticket_record("issue-github-agent-tools")

    %{
      issue_id: "issue-github-agent-tools",
      workspace: workspace,
      command_security: %{
        origin_repo: "acme/symphony",
        origin_url: "git@github.com:acme/symphony.git",
        workspace: workspace
      }
    }
  end

  defp branch_runner(workspace) do
    fn
      ["branch", "--show-current"], opts ->
        assert opts[:cd] == workspace
        {"auto/ACME-3051\n", 0}
    end
  end

  defp serve_unauthorized(listener) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        _request = :gen_tcp.recv(socket, 0, 5_000)

        :gen_tcp.send(
          socket,
          "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"symphony\"\r\n" <>
            "Content-Length: 0\r\nConnection: close\r\n\r\n"
        )

        :gen_tcp.close(socket)
        serve_unauthorized(listener)

      {:error, _reason} ->
        :ok
    end
  end

  test "a push and a pull request record the explicit handoff signal" do
    fixture = sync_fixture!("github-agent-handoff")
    repo_key = Config.repo_key!()
    issue_id = "issue-github-agent-handoff"

    try do
      RunStore.delete_ticket_state(issue_id)
      :ok = put_ticket_record(issue_id)
      command_security = Map.put(fixture.context.command_security, :origin_repo, "acme/symphony")

      context =
        fixture.context
        |> Map.merge(%{issue: %{id: issue_id}, issue_id: issue_id})
        |> Map.put(:command_security, command_security)

      settings = %Schema{}
      {:ok, registry} = CommentRegistry.start_link()
      context = Map.put(context, :comment_registry, registry)

      assert {:ok, %{"branch" => "auto/ACME-483"}} = GitHub.push_branch(context, settings: settings)

      head = fixture.workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()
      assert Handoff.emitted?(repo_key, issue_id, head)
      assert [%{name: "handoff", details: details}] = Handoff.signals(repo_key, issue_id)
      assert details.head == head
      assert details.branch == "auto/ACME-483"

      # The run's registry holds the head too, so a second push of the same head, which the ledger
      # keeps as one, still says this run handed it off (TP-1186).
      assert CommentRegistry.handed_off?(registry, head)
      refute CommentRegistry.handed_off?(registry, "another-head")
      assert {:ok, _result} = GitHub.push_branch(context, settings: settings)
      assert [%{name: "handoff"}] = Handoff.signals(repo_key, issue_id)
      assert CommentRegistry.handed_off?(registry, head)

      # Opening the PR is a handoff too.
      RunStore.delete_ticket_state(issue_id)
      :ok = put_ticket_record(issue_id)

      git_runner = fn ["branch", "--show-current"], _opts -> {"auto/ACME-483\n", 0} end
      gh_runner = fn _args, _opts -> {"https://github.com/acme/symphony/pull/9\n", 0} end

      assert {:ok, %{"url" => "https://github.com/acme/symphony/pull/9"}} =
               GitHub.create_pull_request(context, "Title", "Body", false,
                 settings: settings,
                 git_runner: git_runner,
                 gh_runner: gh_runner
               )

      assert Handoff.emitted?(repo_key, issue_id, head)

      # A remote run's session names its pushed head and its repository's base: the pull request
      # opens against that base, and the handoff binds to that head, not the workspace's.
      RunStore.delete_ticket_state(issue_id)
      :ok = put_ticket_record(issue_id)
      remote = Map.put(context, :command_security, Map.merge(command_security, %{head: "remote-head", base_branch: "develop"}))
      test = self()
      gh_runner = fn args, _opts -> send(test, {:gh_args, args}) && {"https://github.com/acme/symphony/pull/10\n", 0} end

      assert {:ok, %{"number" => 10}} =
               GitHub.create_pull_request(remote, "Title", "Body", false,
                 settings: settings,
                 git_runner: git_runner,
                 gh_runner: gh_runner
               )

      assert_received {:gh_args, args}
      assert ["--base", "develop"] == Enum.drop_while(args, &(&1 != "--base")) |> Enum.take(2)
      assert Handoff.emitted?(repo_key, issue_id, "remote-head")

      # A ticket with no record names no repository: the push stores no handoff and says so,
      # never a silent success, and nothing lands under the default repository.
      RunStore.delete_ticket_state(issue_id)

      log =
        capture_log(fn ->
          assert {:error, {:handoff_not_recorded, %{branch: "auto/ACME-483"}, {:ticket_has_no_repo, ^issue_id}}} =
                   GitHub.push_branch(context, settings: settings)
        end)

      assert log =~ "Failed to store the handoff"
      assert log =~ "ticket_has_no_repo"
      assert Handoff.signals(repo_key, issue_id) == []
    after
      File.rm_rf(fixture.root)
      RunStore.delete_ticket_state(issue_id)
    end
  end

  test "a handoff with no explicit settings resolves the repo's own config, and an unreadable head binds to nothing" do
    fixture = sync_fixture!("github-agent-handoff-config")
    repo_key = "github-agent-handoff-config-repo"
    issue_id = "issue-github-agent-handoff-config"

    try do
      write_workflow_file!(Workflow.workflow_file_path(),
        repos: [
          %{
            "name" => repo_key,
            "path" => Path.dirname(Workflow.workflow_file_path()),
            "workflow" => Path.basename(Workflow.workflow_file_path()),
            "team" => "Test"
          }
        ]
      )

      RunStore.delete_ticket_state(issue_id)
      :ok = put_ticket_record(issue_id, repo_key)

      context =
        fixture.context
        |> Map.merge(%{issue: %{id: issue_id}, issue_id: issue_id})
        |> Map.update!(:command_security, &Map.put(&1, :origin_repo, "acme/symphony"))

      # No `settings:` opt: the handoff resolves the repo's own designed config.
      assert {:ok, %{"branch" => "auto/ACME-483"}} = GitHub.push_branch(context)

      head = fixture.workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()
      assert Handoff.emitted?(repo_key, issue_id, head)

      # A workspace whose HEAD the tool cannot read records no head, so the signal counts for any.
      RunStore.delete_ticket_state(issue_id)
      :ok = put_ticket_record(issue_id, repo_key)

      git_runner = fn
        ["branch", "--show-current"], _opts -> {"auto/ACME-483\n", 0}
        ["rev-parse", "HEAD"], _opts -> {"", 0}
      end

      gh_runner = fn _args, _opts -> {"https://github.com/acme/symphony/pull/9\n", 0} end
      {:ok, registry} = CommentRegistry.start_link()

      assert {:ok, %{"url" => "https://github.com/acme/symphony/pull/9"}} =
               GitHub.create_pull_request(Map.put(context, :comment_registry, registry), "Title", "Body", false,
                 git_runner: git_runner,
                 gh_runner: gh_runner
               )

      # An unreadable head counts for any head in the run's registry too.
      assert CommentRegistry.handed_off?(registry, "any-head-at-all")
      refute CommentRegistry.handed_off?(nil, "any-head-at-all")

      # The ledger outlives the deleted record, so the newest signal is the one just emitted.
      assert [%{name: "handoff", details: details} | _] = Handoff.signals(repo_key, issue_id)
      assert details.head == nil
      assert Handoff.emitted?(repo_key, issue_id, "any-head-at-all")

      # A context whose issue map carries no id hands off under the context's own issue id.
      bare_id = issue_id <> "-bare"
      RunStore.delete_ticket_state(bare_id)
      :ok = put_ticket_record(bare_id, repo_key)

      bare = Map.merge(fixture.context, %{issue: %{}, issue_id: bare_id})

      assert {:ok, _result} = GitHub.push_branch(bare, settings: %Schema{})
      assert [%{name: "handoff", details: %{head: ^head}}] = Handoff.signals(repo_key, bare_id)
    after
      File.rm_rf(fixture.root)
      RunStore.delete_ticket_state(issue_id)
    end
  end

  test "opening a PR resolves the repo through the run's ticket record and stores the PR and its handoff under it before returning (TP-1708)" do
    repo_key = "github-agent-ticket-pr-repo"
    issue_id = "issue-github-agent-ticket-pr"
    workspace = tmp_workspace!("github-agent-ticket-pr")

    # The ticket's record belongs to a repository other than the primary one, as production keeps it.
    workflow_dir = Path.dirname(Workflow.workflow_file_path())
    workflow_name = Path.basename(Workflow.workflow_file_path())

    write_workflow_file!(Workflow.workflow_file_path(),
      repos: [
        %{"name" => "default", "path" => workflow_dir, "workflow" => workflow_name, "team" => "Test"},
        %{"name" => repo_key, "path" => workflow_dir, "workflow" => workflow_name, "team" => "Other"}
      ]
    )

    RunStore.delete_ticket_state(issue_id)
    :ok = put_ticket_record(issue_id, repo_key)

    # The session holds only the run's identity; the ticket copy in it carries no repo key.
    context = workspace |> scoped_context() |> Map.merge(%{issue_id: issue_id, issue: %{id: issue_id, identifier: "ACME-1008"}})
    git_runner = fn ["branch", "--show-current"], _opts -> {"auto/ACME-1008\n", 0} end
    first = "https://github.com/acme/symphony/pull/10"
    second = "https://github.com/acme/symphony/pull/11"

    try do
      assert {:ok, %{"url" => ^first}} =
               GitHub.create_pull_request(context, "Title", "Body", false,
                 settings: %Schema{},
                 git_runner: git_runner,
                 gh_runner: fn _args, _opts -> {first <> "\n", 0} end
               )

      # Both are stored before the tool returns, under the record's repository and not the primary one.
      assert %{pr_url: ^first, branch: "auto/ACME-1008", state: "open", source: "created"} =
               TicketPullRequest.get(repo_key, issue_id)

      assert [%{name: "handoff", details: %{pr_url: ^first, branch: "auto/ACME-1008"}}] = Handoff.signals(repo_key, issue_id)
      assert TicketPullRequest.get("default", issue_id) == nil

      # The first PR closed; the agent opens another one for the same ticket.
      :ok = TicketPullRequest.mark_finished(repo_key, first, "closed")

      assert {:ok, %{"url" => ^second}} =
               GitHub.create_pull_request(context, "Title", "Body", false,
                 settings: %Schema{},
                 git_runner: git_runner,
                 gh_runner: fn _args, _opts -> {second <> "\n", 0} end
               )

      assert %{pr_url: ^second, state: "open"} = TicketPullRequest.get(repo_key, issue_id)
    after
      File.rm_rf(workspace)
      RunStore.delete_ticket_state(issue_id)
    end
  end

  test "a PR whose ticket has no record, an unconfigured repository or no id is the tool's error, logged, and nothing is recorded under a default repo (TP-1708)" do
    workspace = tmp_workspace!("github-agent-ticket-pr-failure")
    pr_url = "https://github.com/acme/symphony/pull/12"
    issue_id = "issue-github-agent-ticket-pr-failure"
    unconfigured_id = issue_id <> "-unconfigured"

    create = fn context ->
      GitHub.create_pull_request(context, "Title", "Body", false,
        settings: %Schema{},
        git_runner: fn ["branch", "--show-current"], _opts -> {"auto/ACME-1008\n", 0} end,
        gh_runner: fn _args, _opts -> {pr_url <> "\n", 0} end
      )
    end

    try do
      context = workspace |> scoped_context() |> Map.merge(%{issue_id: issue_id, issue: %{id: issue_id}})
      RunStore.delete_ticket_state(issue_id)
      RunStore.delete_ticket_state(unconfigured_id)
      :ok = put_ticket_record(unconfigured_id, "github-agent-unconfigured-repo")

      log =
        capture_log(fn ->
          # The ticket has no record: the PR is open on GitHub but not on the record.
          assert {:error, {:pull_request_not_recorded, ^pr_url, {:ticket_has_no_repo, ^issue_id}}} = create.(context)

          # Its record names a repository Symphony has no configuration for.
          assert {:error, {:pull_request_not_recorded, ^pr_url, {:repo_not_configured, "github-agent-unconfigured-repo"}}} =
                   create.(%{context | issue_id: unconfigured_id, issue: %{id: unconfigured_id}})

          # The session names no ticket at all.
          assert {:error, {:pull_request_not_recorded, ^pr_url, :missing_issue_id}} = create.(context |> Map.delete(:issue) |> Map.delete(:issue_id))
        end)

      assert log =~ "could not resolve the repository of its ticket issue_id=#{inspect(issue_id)}"
      assert log =~ "ticket_has_no_repo"
      assert log =~ "repo_not_configured"
      assert log =~ ":missing_issue_id"
      assert TicketPullRequest.get(Config.repo_key!(), issue_id) == nil
      assert TicketPullRequest.get(Config.repo_key!(), unconfigured_id) == nil
      assert Handoff.signals(Config.repo_key!(), issue_id) == []
    after
      File.rm_rf(workspace)
      RunStore.delete_ticket_state(issue_id)
      RunStore.delete_ticket_state(unconfigured_id)
    end
  end

  # An origin whose `main` holds a skill file, the agent's clone of it on `auto/ACME-483`, and a
  # second clone standing in for people pushing to `main`.
  defp sync_fixture!(name) do
    root = tmp_workspace!(name)
    origin = Path.join(root, "origin.git")
    upstream = Path.join(root, "upstream")
    workspace = Path.join(root, "workspace")

    git!(root, ["init", "--bare", "-b", "main", origin])
    File.mkdir_p!(upstream)
    git!(upstream, ["init", "-b", "main"])
    configure_identity!(upstream)
    commit_files!(upstream, %{".agents/skills/push/SKILL.md" => "push v1\n", "lib/app.ex" => "app v1\n"}, "initial")
    git!(upstream, ["remote", "add", "origin", origin])
    git!(upstream, ["push", "origin", "main"])

    git!(root, ["clone", origin, workspace])
    configure_identity!(workspace)
    git!(workspace, ["checkout", "-b", "auto/ACME-483"])

    :ok = put_ticket_record("issue-github-agent-tools")

    context = %{
      issue_id: "issue-github-agent-tools",
      workspace: workspace,
      command_security: %{origin_url: origin, workspace: workspace}
    }

    %{root: root, origin: origin, upstream: upstream, workspace: workspace, context: context}
  end

  defp configure_identity!(repo) do
    git!(repo, ["config", "user.name", "Test User"])
    git!(repo, ["config", "user.email", "test@example.com"])
  end

  defp commit_files!(repo, files, message) do
    for {path, contents} <- files do
      path = Path.join(repo, path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
    end

    git!(repo, ["add", "--all"])
    git!(repo, ["commit", "-m", message])
  end

  defp tmp_workspace!(name) do
    workspace = Path.join(System.tmp_dir!(), "#{name}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)
    workspace
  end

  defp git!(repo, args) do
    case System.cmd("git", args, cd: repo, stderr_to_stdout: true) do
      {output, 0} -> output
      {output, status} -> flunk("git #{Enum.join(args, " ")} failed with #{status}: #{output}")
    end
  end

  defp secret_fixtures do
    [
      "sk-ant-" <> String.duplicate("a", 24),
      openai_fixture(),
      "sk-proj-" <> String.duplicate("a", 24),
      "sk-svcacct-" <> String.duplicate("a", 24),
      "ghp_" <> String.duplicate("A", 24),
      "ghu_" <> String.duplicate("B", 24),
      "gho_" <> String.duplicate("C", 24),
      "ghs_" <> String.duplicate("D", 24),
      "ghr_" <> String.duplicate("E", 24),
      "AKIA" <> String.duplicate("A", 16),
      "ASIA" <> String.duplicate("B", 16),
      "AIza" <> String.duplicate("A", 35)
    ]
  end

  defp openai_fixture, do: "sk-" <> String.duplicate("a", 48)

  defp audit_events(dir) do
    dir
    |> Path.join("*.ndjson")
    |> Path.wildcard()
    |> Enum.flat_map(fn path ->
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)
    end)
  end
end
