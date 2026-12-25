defmodule SymphonyElixir.RemoteRuns.GitEndpointTest do
  # Symphony's smart-HTTP git endpoint for remote runs (SymphonyElixir.RemoteRuns.GitEndpoint), driven
  # by a real `git` client against a real server: a run clones Symphony's managed clone and may push
  # its own branch only, which Symphony then pushes to GitHub (stubbed at the push's git runner).
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, post: 3, get: 2, response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.{ManagedClone, PathUnlock, PhaseSteps, Questions, RepoManifest}
  alias SymphonyElixir.PhaseSteps.LocalSink
  alias SymphonyElixir.RemoteRuns.{GitEndpoint, RunQuestions, RunToken}
  alias SymphonyElixir.Runner.Git
  alias SymphonyElixir.{StepList, TicketEvents, WorkflowSource}
  alias SymphonyElixirWeb.Endpoint

  @endpoint Endpoint
  @issue_id "issue-1"
  @branch "sy-1"
  @zero String.duplicate("0", 40)
  @git_env [
    {"GIT_AUTHOR_NAME", "Symphony Test"},
    {"GIT_AUTHOR_EMAIL", "symphony@example.com"},
    {"GIT_COMMITTER_NAME", "Symphony Test"},
    {"GIT_COMMITTER_EMAIL", "symphony@example.com"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_CONFIG_SYSTEM", "/dev/null"},
    {"GIT_TERMINAL_PROMPT", "0"}
  ]

  setup context do
    root = Path.join(System.tmp_dir!(), "symphony-git-endpoint-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous = Map.new([Endpoint, :managed_clone_url_base, :remote_runs_github_git_runner, :remote_runs_git_executable], &{&1, Application.get_env(:symphony_elixir, &1)})
    Application.put_env(:symphony_elixir, :managed_clone_url_base, Path.join(root, "remotes") <> "/")

    origin = origin!(root, context[:push_check])
    # A repository named by its own checkout (`workspace.repo`), whose origin is the same remote,
    # and one whose checkout has no origin.
    git!(root, ["clone", "-q", origin, Path.join(root, "own")])
    git!(root, ["init", "-q", "-b", "main", Path.join(root, "loose")])
    write_symphony!(root)
    clone = Path.join([root, "clones", "acme/web"])
    :ok = ManagedClone.sync("web", "acme/web", clone)
    {:ok, system_config} = Config.system()
    :ok = WorkflowSource.refresh_all(system_config)

    test_pid = self()

    # Only the network push to GitHub is stubbed; the guards before it run real git.
    Application.put_env(:symphony_elixir, :remote_runs_github_git_runner, fn
      ["push" | _rest] = args, opts ->
        send(test_pid, {:github_push, args, Keyword.fetch!(opts, :cd)})
        {"pushed\n", 0}

      args, opts ->
        Workspace.safe_git(args, opts)
    end)

    :ok = put_ticket_record(@issue_id, "web")

    endpoint_config =
      (previous[Endpoint] || [])
      |> Keyword.merge(server: true, http: [ip: {127, 0, 0, 1}, port: 0], secret_key_base: String.duplicate("s", 64))

    Application.put_env(:symphony_elixir, Endpoint, endpoint_config)
    start_supervised!({Endpoint, []})
    {:ok, {_ip, port}} = Bandit.PhoenixAdapter.server_info(Endpoint, :http)

    :ok = put_spec("run-1", "web")
    {token, _digest} = RunToken.mint("run-1")

    on_exit(fn ->
      Enum.each(previous, fn
        {key, nil} -> Application.delete_env(:symphony_elixir, key)
        {key, value} -> Application.put_env(:symphony_elixir, key, value)
      end)

      File.rm_rf(root)
    end)

    %{root: root, origin: origin, clone: clone, token: token, url: "http://127.0.0.1:#{port}/run-api/run-1/git"}
  end

  describe "a run's git client" do
    test "clones Symphony's managed clone with its run token", %{root: root, url: url, token: token, origin: origin} do
      work = Path.join(root, "work")
      assert {_output, 0} = git(root, token, ["clone", url, work])
      assert File.read!(Path.join(work, "README.md")) == "hello\n"
      assert rev!(work, "HEAD") == rev!(origin, "main")
    end

    test "is refused with a wrong token", %{root: root, url: url, token: token} do
      assert {output, status} = git(root, token <> "x", ["clone", url, Path.join(root, "work")])
      assert status != 0
      # The 401 makes git ask for a user, which a runner never has.
      assert output =~ "could not read Username"

      assert {:ok, %{status: 401}} = Req.get(url <> "/info/refs?service=git-upload-pack", headers: [{"authorization", "Bearer wrong"}], retry: false)
    end

    test "pushes its own branch: the clone is updated, then GitHub, then the ledger", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      head = rev!(work, "HEAD")

      assert {_output, 0} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
      assert rev!(clone, "refs/heads/#{@branch}") == head
      assert_received {:github_push, ["push", "origin", @branch], ^clone}

      assert [%{payload: payload}] = TicketEvents.query(@issue_id, types: ["git.pushed"], limit: :all)
      assert payload.branch == @branch and payload.head == head and payload.run_id == "run-1"
    end

    test "a person's worktree with the branch checked out keeps it, and the push is refused", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      own = Path.join(root, "my-review")
      git!(clone, ["worktree", "add", "-q", "-b", @branch, own, "main"])

      assert {output, status} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
      assert status != 0
      assert output =~ "checked out"
      assert {"refs/heads/" <> @branch <> "\n", 0} = System.cmd("git", ["-C", own, "symbolic-ref", "-q", "HEAD"], env: @git_env)
      refute_received {:github_push, _args, _clone}
    end

    test "pushes its branch while a Symphony workspace of the clone has it checked out, detaching that workspace", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      main = rev!(clone, "refs/heads/main")
      review = Path.join([root, "workspaces", "web", "review"])
      git!(clone, ["worktree", "add", "-q", "-b", @branch, review, "main"])

      assert {_output, 0} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
      assert rev!(clone, "refs/heads/#{@branch}") == rev!(work, "HEAD")
      assert {_output, 1} = System.cmd("git", ["-C", review, "symbolic-ref", "-q", "HEAD"], env: @git_env)
      assert rev!(review, "HEAD") == main
    end

    test "a large push arrives in chunks and is pushed too", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      File.write!(Path.join(work, "noise.bin"), :crypto.strong_rand_bytes(300_000))
      git!(work, ["add", "noise.bin"])
      git!(work, ["commit", "-q", "-m", "noise"])

      assert {_output, 0} = git(work, token, ["-c", "http.postBuffer=65536", "push", "origin", "HEAD:refs/heads/#{@branch}"])
      assert rev!(clone, "refs/heads/#{@branch}") == rev!(work, "HEAD")
    end

    test "pushing main is refused, with the reason on git's stderr", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      main = rev!(clone, "refs/heads/main")

      assert {output, status} = git(work, token, ["push", "origin", "HEAD:main"])
      assert status != 0
      assert output =~ "may push only refs/heads/#{@branch}"
      assert output =~ "[remote rejected]"
      assert rev!(clone, "refs/heads/main") == main
      refute_received {:github_push, _args, _cd}
    end

    test "deleting its branch is refused", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      assert {_output, 0} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
      head = rev!(clone, "refs/heads/#{@branch}")

      assert {output, status} = git(work, token, ["push", "origin", ":refs/heads/#{@branch}"])
      assert status != 0
      assert output =~ "may not delete refs/heads/#{@branch}"
      assert rev!(clone, "refs/heads/#{@branch}") == head
    end

    test "a push that is not a fast-forward is refused by git itself", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      assert {_output, 0} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
      head = rev!(clone, "refs/heads/#{@branch}")
      assert_received {:github_push, _args, _cd}

      git!(work, ["commit", "-q", "--amend", "-m", "rewritten"])
      assert {output, status} = git(work, token, ["push", "--force", "origin", "HEAD:refs/heads/#{@branch}"])
      assert status != 0
      assert output =~ "non-fast-forward"
      assert rev!(clone, "refs/heads/#{@branch}") == head
      refute_received {:github_push, _args, _cd}
    end

    test "a failed GitHub push is refused to the client, undone in the clone and recorded", %{root: root, url: url, token: token, clone: clone} do
      Application.put_env(:symphony_elixir, :remote_runs_github_git_runner, fn
        ["push" | _rest], _opts -> {"remote: permission denied\n", 128}
        args, opts -> Workspace.safe_git(args, opts)
      end)

      work = clone_and_commit!(root, url, token)

      log =
        capture_log(fn ->
          assert {output, status} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
          assert status != 0
          assert output =~ "refs/heads/#{@branch} was not updated: Symphony could not push it to GitHub"
        end)

      assert log =~ "remote_runs.git_push"
      assert log =~ "outcome=failed"
      assert {_output, status} = System.cmd("git", ["-C", clone, "rev-parse", "--verify", "--quiet", "refs/heads/#{@branch}"], env: @git_env)
      assert status != 0
      assert [%{payload: payload}] = TicketEvents.query(@issue_id, types: ["git.push_failed"], limit: :all)
      assert payload.error =~ "permission denied"
      assert payload.reason == "Push refused: Symphony could not push it to GitHub: permission denied"

      # git that says nothing of GitHub's leaves its own reason; git that did not run leaves none.
      for {answer, reason} <- [
            {{"fatal: unable to access 'https://user:secret@github.com/acme/web.git/'\n", 128}, ": unable to access 'https://github.com/acme/web.git/'"},
            {{:error, :enoent}, ""}
          ] do
        Application.put_env(:symphony_elixir, :remote_runs_github_git_runner, fn
          ["push" | _rest], _opts -> answer
          args, opts -> Workspace.safe_git(args, opts)
        end)

        capture_log(fn -> assert {_output, 1} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"]) end)
        reasons = for event <- TicketEvents.query(@issue_id, types: ["git.push_failed"], limit: :all), do: event.payload.reason
        assert ("Push refused: Symphony could not push it to GitHub" <> reason) in reasons
      end
    end
  end

  describe "Cloudflare's limits on a push" do
    test "a push larger than one request goes in parts; only the branch reaches GitHub, and the parts are dropped", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)

      for index <- 1..3 do
        File.write!(Path.join(work, "noise-#{index}.bin"), :crypto.strong_rand_bytes(300_000))
        git!(work, ["add", "noise-#{index}.bin"])
        git!(work, ["commit", "-q", "-m", "noise #{index}"])
      end

      # Each part's pack fits 700 KB; the whole push (900 KB) doesn't.
      assert {:ok, _output} = Git.push_branch(work, @branch, fn -> token end, max_bytes: 700_000)
      assert rev!(clone, "refs/heads/#{@branch}") == rev!(work, "HEAD")
      assert_received {:github_push, ["push", "origin", @branch], ^clone}
      refute_received {:github_push, _args, _clone}
      assert git!(work, ["for-each-ref", "refs/symphony-parts/"]) != ""
      assert git!(clone, ["for-each-ref", "refs/symphony/parts/"]) == ""
      assert [%{payload: %{head: head}}] = TicketEvents.query(@issue_id, types: ["git.pushed"], limit: :all)

      # Parts a run left are dropped by branch: another branch's, a/b's too, stay.
      sha = rev!(clone, "refs/heads/#{@branch}")
      for branch <- [@branch, @branch <> "/b"], do: git!(clone, ["update-ref", GitEndpoint.part_ref(branch, sha), sha])
      assert GitEndpoint.drop_parts(clone, @branch) == :ok
      assert git!(clone, ["for-each-ref", "--format=%(refname)", "refs/symphony/parts/"]) == GitEndpoint.part_ref(@branch <> "/b", sha) <> "\n"
      assert head == rev!(work, "HEAD")

      # A push that fits goes at once, in one request.
      File.write!(Path.join(work, "small.txt"), "small\n")
      git!(work, ["add", "small.txt"])
      git!(work, ["commit", "-q", "-m", "small"])
      assert {:ok, _output} = Git.push_branch(work, @branch, fn -> token end)
      assert rev!(clone, "refs/heads/#{@branch}") == rev!(work, "HEAD")
      # Nothing left to send: the branch's push says so.
      assert {:ok, output} = Git.push_branch(work, @branch, fn -> token end)
      assert output =~ "Everything up-to-date"
    end

    test "a commit whose objects alone are over the limit is refused with why, and nothing is pushed", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      File.write!(Path.join(work, "big.bin"), :crypto.strong_rand_bytes(300_000))
      git!(work, ["add", "big.bin"])
      git!(work, ["commit", "-q", "-m", "big"])

      assert {:error, why} = Git.push_branch(work, @branch, fn -> token end, max_bytes: 200_000)
      assert why =~ ~r/^Commit [0-9a-f]{12} alone carries 0 MB of new objects, more than the 0 MB one push to Symphony carries/
      assert {_output, status} = System.cmd("git", ["-C", clone, "rev-parse", "--verify", "--quiet", "refs/heads/#{@branch}"], env: @git_env)
      assert status != 0
    end

    test "a refused part stops the push with git's answer", %{root: root, url: url, token: token} do
      work = clone_and_commit!(root, url, token)

      for index <- 1..2 do
        File.write!(Path.join(work, "noise-#{index}.bin"), :crypto.strong_rand_bytes(300_000))
        git!(work, ["add", "noise-#{index}.bin"])
        git!(work, ["commit", "-q", "-m", "noise #{index}"])
      end

      assert {:error, output} = Git.push_branch(work, @branch, fn -> token <> "x" end, max_bytes: 400_000)
      assert output =~ "could not read Username"
    end

    test "while GitHub takes the push, the client hears a keep-alive; the answer still comes, accepted or refused", %{root: root, url: url, token: token, clone: clone} do
      previous = Application.get_env(:symphony_elixir, :run_api_keep_alive_ms)
      # 1 ms: git's own answer, after it takes the pack, is waited on with keep-alives too.
      Application.put_env(:symphony_elixir, :run_api_keep_alive_ms, 1)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:symphony_elixir, :run_api_keep_alive_ms, previous),
          else: Application.delete_env(:symphony_elixir, :run_api_keep_alive_ms)
      end)

      test_pid = self()

      # GitHub takes many keep-alives' time.
      Application.put_env(:symphony_elixir, :remote_runs_github_git_runner, fn
        ["push" | _rest] = args, opts ->
          Process.sleep(200)
          send(test_pid, {:github_push, args, Keyword.fetch!(opts, :cd)})
          {"pushed\n", 0}

        args, opts ->
          Workspace.safe_git(args, opts)
      end)

      work = clone_and_commit!(root, url, token)
      assert {output, 0} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
      refute output =~ "error"
      assert rev!(clone, "refs/heads/#{@branch}") == rev!(work, "HEAD")
      assert_received {:github_push, _args, ^clone}

      Application.put_env(:symphony_elixir, :remote_runs_github_git_runner, fn
        ["push" | _rest], _opts ->
          Process.sleep(200)
          {"remote: permission denied\n", 128}

        args, opts ->
          Workspace.safe_git(args, opts)
      end)

      File.write!(Path.join(work, "more.txt"), "more\n")
      git!(work, ["add", "more.txt"])
      git!(work, ["commit", "-q", "-m", "more"])

      capture_log(fn ->
        assert {output, status} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
        assert status != 0
        assert output =~ "refs/heads/#{@branch} was not updated: Symphony could not push it to GitHub"
      end)
    end

    test "a client with no side band gets the whole answer at the end, refused by GitHub too", %{root: root, url: url, token: token, clone: clone} do
      Application.put_env(:symphony_elixir, :remote_runs_github_git_runner, fn
        ["push" | _rest], _opts -> {"remote: permission denied\n", 128}
        args, opts -> Workspace.safe_git(args, opts)
      end)

      work = clone_and_commit!(root, url, token)
      head = rev!(work, "HEAD")
      revs = Path.join(root, "revs")
      File.write!(revs, "#{head}\n^#{rev!(work, "origin/main")}\n")
      {pack, 0} = System.cmd("sh", ["-c", ~s(git pack-objects --stdout --revs -q < "$0"), revs], cd: work, env: @git_env)
      body = pkt("#{@zero} #{head} refs/heads/#{@branch}\0report-status\n") <> "0000" <> pack

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("content-type", "application/x-git-receive-pack-request")

      capture_log(fn ->
        report = post(conn, "/run-api/run-1/git/git-receive-pack", body) |> response(200)
        assert report =~ "ng refs/heads/#{@branch} refs/heads/#{@branch} was not updated"
        refute report =~ "\x02"
      end)

      assert {_output, status} = System.cmd("git", ["-C", clone, "rev-parse", "--verify", "--quiet", "refs/heads/#{@branch}"], env: @git_env)
      assert status != 0
    end
  end

  describe "the guards of github_push_branch" do
    test "a push changing a protected path is refused and undone", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      File.mkdir_p!(Path.join(work, ".github/workflows"))
      File.write!(Path.join(work, ".github/workflows/x.yml"), "on: push\n")
      git!(work, ["add", ".github"])
      git!(work, ["commit", "-q", "-m", "workflow"])

      capture_log(fn ->
        assert {output, status} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
        assert status != 0
        assert output =~ "it changes protected paths (.github/workflows/x.yml)"
      end)

      refute_received {:github_push, _args, _cd}
      assert {_output, status} = System.cmd("git", ["-C", clone, "rev-parse", "--verify", "--quiet", "refs/heads/#{@branch}"], env: @git_env)
      assert status != 0
      assert [%{payload: %{error: error, reason: reason}}] = TicketEvents.query(@issue_id, types: ["git.push_failed"], limit: :all)
      assert error =~ "protected_paths_changed"
      assert reason == "Push refused: .github/workflows/x.yml is protected"
    end

    test "a push that changes the manifest into one Symphony does not take is refused with the loader's problems", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      File.mkdir_p!(Path.join(work, ".symphony"))
      File.write!(Path.join(work, ".symphony/manifest.yml"), "version: 6\nstatus: mapped\nservices: {}\n")
      git!(work, ["add", ".symphony"])
      git!(work, ["commit", "-q", "-m", "manifest"])

      capture_log(fn ->
        assert {output, status} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
        assert status != 0
        assert output =~ "Symphony does not take its .symphony/manifest.yml"
        assert output =~ "#/services: Type mismatch. Expected Array but got Object."
        assert output =~ "check the file with your manifest check tool"
      end)

      refute_received {:github_push, _args, _cd}
      assert {_output, status} = System.cmd("git", ["-C", clone, "rev-parse", "--verify", "--quiet", "refs/heads/#{@branch}"], env: @git_env)
      assert status != 0
      assert [%{payload: %{error: error, reason: reason}}] = TicketEvents.query(@issue_id, types: ["git.push_failed"], limit: :all)
      assert error =~ "manifest_invalid"
      assert reason =~ "Push refused: Symphony does not take its .symphony/manifest.yml"
      assert reason =~ "#/services: Type mismatch. Expected Array but got Object."
    end

    test "a protected path the run's question unlocks, once the Director picks it, lets the push through", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      File.mkdir_p!(Path.join(work, ".github/workflows"))
      File.write!(Path.join(work, ".github/workflows/ci.yml"), "on: push\n")
      git!(work, ["add", ".github"])
      git!(work, ["commit", "-q", "-m", "ci"])

      capture_log(fn ->
        assert {output, status} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
        assert status != 0
        assert output =~ "an option whose `unlocks` names them"
      end)

      # The agent asks through the question tool, as the runner forwards it (`Runner.Mcp`).
      body = %{
        "step_id" => "code",
        "title" => "Add the CI workflow",
        "question" => "May this ticket add the workflow that runs its checks on every pull request?",
        "why" => "The ticket asks for checks on every pull request, and they run from a workflow file.",
        "if_unanswered" => "SY-1 waits on this step and the run keeps its session open.",
        "recommendation_reason" => "The checks are what the ticket asks for.",
        "options" => [
          %{"label" => "Allow this ticket to add the CI workflow", "effect" => "The workflow is added.", "recommended" => true, "unlocks" => [".github/workflows/ci.yml"]},
          %{"label" => "Leave it out", "effect" => "The ticket ships without its checks."}
        ]
      }

      {question_id, _log} =
        with_log(fn ->
          assert {:ok, %{id: question_id, answer: nil}} = RunQuestions.ask("run-1", body)
          assert PathUnlock.grants(%{id: @issue_id, identifier: "SY-1"}) == []
          assert {:ok, _answered} = Questions.answer({:ticket, "web", @issue_id}, question_id, "Allow this ticket to add the CI workflow")
          question_id
        end)

      assert [%{path: ".github/workflows/ci.yml"}] = PathUnlock.grants(%{id: @issue_id, identifier: "SY-1"})

      # Taken back (Undo) with none given yet: the push gate refuses the path again, at once.
      capture_log(fn ->
        assert {:ok, _reopened} = Questions.reopen({:ticket, "web", @issue_id}, question_id)
        assert PathUnlock.grants(%{id: @issue_id, identifier: "SY-1"}) == []
        assert {output, status} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
        assert status != 0
        assert output =~ "an option whose `unlocks` names them"
        assert {:ok, _answered} = Questions.answer({:ticket, "web", @issue_id}, question_id, "Allow this ticket to add the CI workflow")
      end)

      assert {_output, 0} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
      assert rev!(clone, "refs/heads/#{@branch}") == rev!(work, "HEAD")
      assert_received {:github_push, ["push", "origin", @branch], ^clone}
    end

    test "a push adding a secret is refused", %{root: root, url: url, token: token} do
      work = clone_and_commit!(root, url, token)
      File.write!(Path.join(work, "config.txt"), "token = ghp_" <> String.duplicate("A", 36) <> "\n")
      git!(work, ["add", "config.txt"])
      git!(work, ["commit", "-q", "-m", "config"])

      capture_log(fn ->
        assert {output, status} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
        assert status != 0
        assert output =~ "it adds a line that looks like a secret: config.txt line 1"
        refute output =~ "ghp_"
      end)

      refute_received {:github_push, _args, _cd}
      assert [%{payload: payload}] = TicketEvents.query(@issue_id, types: ["git.push_failed"], limit: :all)
      assert payload.reason == "Push refused: it adds a line that looks like a secret: config.txt line 1"
      refute inspect(payload) =~ "ghp_"
    end

    test "an added line that starts with ++ is scanned too", %{root: root, url: url, token: token} do
      work = clone_and_commit!(root, url, token)
      File.write!(Path.join(work, "notes.txt"), "++ ghp_" <> String.duplicate("A", 36) <> "\n")
      git!(work, ["add", "notes.txt"])
      git!(work, ["commit", "-q", "-m", "notes"])

      capture_log(fn ->
        assert {output, status} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
        assert status != 0
        assert output =~ "it adds a line that looks like a secret: notes.txt line 1"
      end)
    end

    test "what the base gained after the branch left it is not the branch's", %{root: root, url: url, token: token, origin: origin} do
      work = clone_and_commit!(root, url, token)
      seed = Path.join(root, "seed")
      File.write!(Path.join(seed, "fixture.txt"), "ghp_" <> String.duplicate("B", 36) <> "\n")
      git!(seed, ["add", "fixture.txt"])
      git!(seed, ["commit", "-q", "-m", "fixture"])
      git!(seed, ["push", "-q", origin, "main"])

      assert {_output, 0} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
      assert_received {:github_push, _args, _cd}
    end
  end

  describe "the push check, proved from the run's recorded steps" do
    @describetag push_check: true

    test "a push whose checks have not passed at its head is refused", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      head = rev!(work, "HEAD")
      record_step!("fast_checks", "passed", String.duplicate("c", 40))
      record_step!("types", "failed", head)
      File.mkdir_p!(Path.join(work, "tmp"))
      File.write!(Path.join(work, "tmp/push-check"), head <> " pass\n")

      capture_log(fn ->
        assert {output, status} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
        assert status != 0
        assert output =~ "the push check is not proved: the run's fast_checks and types steps have not passed at #{head}"
      end)

      refute_received {:github_push, _args, _cd}
      assert {_output, status} = System.cmd("git", ["-C", clone, "rev-parse", "--verify", "--quiet", "refs/heads/#{@branch}"], env: @git_env)
      assert status != 0
    end

    test "a push whose check steps passed at its head is pushed", %{root: root, url: url, token: token, clone: clone} do
      work = clone_and_commit!(root, url, token)
      head = rev!(work, "HEAD")
      record_step!("fast_checks", "passed", head)
      record_step!("types", "passed", head)

      assert {_output, 0} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
      assert_received {:github_push, ["push", "origin", @branch], ^clone}
      assert [%{payload: %{head: ^head}}] = TicketEvents.query(@issue_id, types: ["git.pushed"], limit: :all)
    end

    test "a check step with nothing to run at the head counts as passed, from Symphony's steps alone", %{root: root, url: url, token: token} do
      work = clone_and_commit!(root, url, token)
      head = rev!(work, "HEAD")
      # The agent's own word for a step is no proof.
      {:ok, _event} =
        TicketEvents.record("web", @issue_id, "step.completed", %{step_id: "fast_checks", title: "Format and lint", mode: "delegated", outcome: "skipped", reason: "said so"},
          run_id: "run-1",
          head_sha: head
        )

      # The step runner's own events, as a run records them: the manifest has a format check for
      # Elixir files alone, which the change has none of, and no types check.
      run_check_step!("types", work, false)
      run_check_step!("fast_checks", work, false)

      capture_log(fn ->
        assert {_output, status} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
        assert status != 0
      end)

      # Decided on a clean workspace, each names the head, and the push goes.
      run_check_step!("types", work, true)
      run_check_step!("fast_checks", work, true)
      assert ["empty", "skipped"] = for(%{head_sha: ^head, payload: %{mode: "machine", outcome: outcome}} <- step_ends(), do: outcome) |> Enum.sort()
      assert {_output, 0} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
      assert_received {:github_push, _args, _cd}
    end

    test "a run whose spec has no types step needs only fast_checks", %{root: root, url: url, token: token} do
      :ok = put_spec("run-1", "web", [%{id: "fast_checks"}])
      work = clone_and_commit!(root, url, token)
      record_step!("fast_checks", "passed", rev!(work, "HEAD"))

      assert {_output, 0} = git(work, token, ["push", "origin", "HEAD:refs/heads/#{@branch}"])
      assert_received {:github_push, _args, _cd}
    end
  end

  describe "what a run can fetch" do
    test "a fetch takes GitHub's head past commits only the ticket's refused pushes made, and records a branch it keeps",
         %{root: root, origin: origin, url: url} do
      own = Path.join(root, "own")
      :ok = put_spec("run-own", "own")
      {token, _digest} = RunToken.mint("run-own")
      url = String.replace(url, "run-1", "run-own")

      # GitHub's branch moved on, and the person's checkout holds a commit GitHub never took.
      main = rev!(own, "refs/heads/main")
      github_head = own |> git!(["commit-tree", "main^{tree}", "-p", main, "-m", "merge of main on GitHub"]) |> String.trim()
      git!(own, ["push", "-q", origin, "#{github_head}:refs/heads/#{@branch}"])
      leftover = own |> git!(["commit-tree", "main^{tree}", "-p", main, "-m", "a refused push"]) |> String.trim()
      git!(own, ["update-ref", "refs/heads/#{@branch}", leftover])

      # Another branch's refusal does not count.
      refuse!("sy-2", leftover)
      assert GitEndpoint.refused_heads(@issue_id, @branch) == []
      assert {_output, 0} = git(root, token, ["ls-remote", url])
      assert rev!(own, "refs/heads/#{@branch}") == leftover
      assert [kept] = notes()
      assert kept =~ "kept its copy of #{@branch} at #{leftover}, apart from GitHub's head #{github_head}"
      assert kept =~ String.slice(leftover, 0, 12)

      # The same outcome is recorded once per run.
      assert {_output, 0} = git(root, token, ["ls-remote", url])
      assert length(notes()) == 1

      refuse!(@branch, leftover)
      assert GitEndpoint.refused_heads(@issue_id, @branch) == [leftover]
      assert {output, 0} = git(root, token, ["ls-remote", url])
      assert output =~ "#{github_head}\trefs/heads/#{@branch}"
      assert rev!(own, "refs/heads/#{@branch}") == github_head
      assert [_kept, moved] = notes()
      assert moved =~ "moved its copy of #{@branch} from #{leftover} to GitHub's head #{github_head}"

      git!(own, ["remote", "set-url", "origin", Path.join(root, "gone")])
      assert {_output, 0} = git(root, token, ["ls-remote", url])
      assert [_kept, _moved, failed] = notes()
      assert failed =~ "could not fetch GitHub's #{@branch}"
    end

    test "a fetch brings the base branch up to GitHub's too; one GitHub does not give stays as it was", %{root: root, origin: origin, url: url, token: token, clone: clone} do
      git!(clone, ["config", "user.name", "t"])
      before = rev!(clone, "refs/remotes/origin/main")
      moved = clone |> git!(["commit-tree", "#{before}^{tree}", "-p", before, "-m", "main moves on GitHub"]) |> String.trim()
      git!(clone, ["push", "-q", origin, "#{moved}:refs/heads/main"])
      git!(clone, ["update-ref", "refs/remotes/origin/main", before])

      assert {output, 0} = git(root, token, ["ls-remote", url])
      assert output =~ "#{moved}\trefs/remotes/origin/main"

      git!(clone, ["remote", "set-url", "origin", Path.join(root, "gone")])
      log = capture_log(fn -> assert {_output, 0} = git(root, token, ["ls-remote", url]) end)
      assert log =~ "remote_runs.base_not_fetched issue_id=#{@issue_id}"
      assert log =~ "base_branch=main"
      assert rev!(clone, "refs/remotes/origin/main") == moved
    end

    test "its own branch and the base branch, never another ticket's", %{root: root, url: url, token: token, clone: clone} do
      main = rev!(clone, "refs/heads/main")
      git!(clone, ["update-ref", "refs/heads/sy-2", main])
      git!(clone, ["update-ref", "refs/heads/#{@branch}", main])

      assert {output, 0} = git(root, token, ["ls-remote", url])
      refs = for line <- String.split(output, "\n", trim: true), do: line |> String.split("\t") |> List.last()
      assert "refs/heads/#{@branch}" in refs
      assert "refs/heads/main" in refs
      assert "refs/remotes/origin/main" in refs
      refute Enum.any?(refs, &String.contains?(&1, "sy-2"))
    end

    test "protocol v2 is not served, so a hidden branch's commit cannot be asked for by id", %{root: root, url: url, token: token, clone: clone} do
      hidden = clone |> git!(["commit-tree", "main^{tree}", "-p", "main", "-m", "another ticket's work"]) |> String.trim()
      git!(clone, ["update-ref", "refs/heads/sy-2", hidden])
      work = clone_and_commit!(root, url, token)

      assert {output, status} = git(work, token, ["-c", "protocol.version=2", "fetch", "origin", hidden])
      assert status != 0, output
      assert {_output, status} = System.cmd("git", ["-C", work, "cat-file", "-e", hidden], env: @git_env, stderr_to_stdout: true)
      assert status != 0
    end
  end

  describe "requests outside a git client's" do
    setup %{token: token} do
      %{conn: put_req_header(build_conn(), "authorization", "Bearer " <> token)}
    end

    test "a path git does not serve, a dumb-protocol read and an unknown service are not found", %{conn: conn} do
      assert get(conn, "/run-api/run-1/git/HEAD") |> response(404)
      assert get(conn, "/run-api/run-1/git/info/refs") |> response(404)
      assert get(conn, "/run-api/run-1/git/info/refs?service=git-annex") |> response(404)
      assert conn |> put_req_header("content-type", "application/x-git-upload-pack-request") |> post("/run-api/run-1/git/objects", "") |> response(404)
    end

    test "a run with no spec, or whose repository Symphony does not clone, is not found" do
      {other, _digest} = RunToken.mint("run-2")
      conn = put_req_header(build_conn(), "authorization", "Bearer " <> other)
      assert get(conn, "/run-api/run-2/git/info/refs?service=git-upload-pack") |> response(404) =~ "No such run"

      :ok = put_spec("run-2", "elsewhere")
      assert get(conn, "/run-api/run-2/git/info/refs?service=git-upload-pack") |> response(404) =~ "not served"
    end

    test "a repository named by its own checkout is served from it; one whose checkout has no origin is not", %{root: root, origin: origin, url: url} do
      :ok = put_spec("run-3", "own")
      {own, _digest} = RunToken.mint("run-3")
      work = Path.join(root, "own-work")
      assert {_output, 0} = git(root, own, ["clone", "-q", String.replace(url, "run-1", "run-3"), work])
      assert rev!(work, "HEAD") == rev!(origin, "main")

      :ok = put_spec("run-4", "loose")
      {loose, _digest} = RunToken.mint("run-4")
      conn = put_req_header(build_conn(), "authorization", "Bearer " <> loose)
      assert get(conn, "/run-api/run-4/git/info/refs?service=git-upload-pack") |> response(404) =~ "not served"
    end

    test "Symphony's own clone, removed, is made again; a person's checkout that is gone is not found", %{root: root, conn: conn, clone: clone} do
      File.rm_rf!(clone)
      assert get(conn, "/run-api/run-1/git/info/refs?service=git-upload-pack") |> response(200)
      assert File.dir?(Path.join(clone, ".git"))

      :ok = put_spec("run-3", "own")
      {own, _digest} = RunToken.mint("run-3")
      File.rm_rf!(Path.join(root, "own"))
      conn = put_req_header(build_conn(), "authorization", "Bearer " <> own)
      assert get(conn, "/run-api/run-3/git/info/refs?service=git-upload-pack") |> response(404) =~ "not served"
    end

    test "a body of another content type is refused", %{conn: conn} do
      conn = put_req_header(conn, "content-type", "application/octet-stream")
      assert post(conn, "/run-api/run-1/git/git-receive-pack", "0000") |> response(415)
    end

    test "an upload request over its limit is refused", %{conn: conn} do
      conn = put_req_header(conn, "content-type", "application/x-git-upload-pack-request")
      assert post(conn, "/run-api/run-1/git/git-upload-pack", :binary.copy("0", 32 * 1024 * 1024 + 1)) |> response(413)
    end

    test "a receive-pack body that is not commands is refused", %{conn: conn} do
      conn = put_req_header(conn, "content-type", "application/x-git-receive-pack-request")

      for body <- ["", "zzzz", "0005", "00aa" <> "short", pkt("push-cert\0report-status\n") <> "0000"] do
        assert post(conn, "/run-api/run-1/git/git-receive-pack", body) |> response(400) =~ "receive-pack"
      end
    end

    test "a refused push without side-band gets a plain report naming every refused ref", %{conn: conn} do
      conn = put_req_header(conn, "content-type", "application/x-git-receive-pack-request")
      new = String.duplicate("1", 40)
      refs = for n <- 1..30, do: "refs/heads/other-#{n}"
      [first | rest] = Enum.map(refs, &"#{@zero} #{new} #{&1}")
      body = pkt("shallow #{new}\n") <> pkt(first <> "\0report-status\n") <> Enum.map_join(rest, &pkt(&1 <> "\n")) <> "0000"

      report = post(conn, "/run-api/run-1/git/git-receive-pack", body) |> response(200)
      assert report =~ "unpack ok"
      for ref <- refs, do: assert(report =~ "ng #{ref} ")

      sideband = post(conn, "/run-api/run-1/git/git-receive-pack", pkt(first <> "\0report-status side-band-64k\n") <> Enum.map_join(rest, &pkt(&1 <> "\n")) <> "0000")
      assert sideband |> response(200) =~ "\x02error: "
    end

    test "a push naming no ref goes to git, which updates nothing", %{conn: conn} do
      conn = put_req_header(conn, "content-type", "application/x-git-receive-pack-request")
      assert post(conn, "/run-api/run-1/git/git-receive-pack", "0000") |> response(200)
      refute_received {:github_push, _args, _cd}
    end

    test "git http-backend that ends before its headers is a bad gateway", %{conn: conn, root: root} do
      fake_git!(root, "exit 3")

      log = capture_log(fn -> assert get(conn, "/run-api/run-1/git/info/refs?service=git-upload-pack") |> response(502) end)
      assert log =~ "git http-backend failed issue_id="
      assert log =~ "run_id=run-1 service=git-upload-pack status=none exit_status=3 reason=git gave no reason"
    end

    test "SY-73: git's own reason for a 5xx, or for ending with an error, is logged with the run and the ticket, with no credential", %{conn: conn, root: root} do
      said = "printf 'warning: slow\\nfatal: could not read https://user:hunter2@github.com/acme/web: EMFILE\\n' >&2"
      fake_git!(root, "printf 'Status: 500 Internal Server Error\\r\\n\\r\\n'; #{said}")

      log = capture_log(fn -> assert get(conn, "/run-api/run-1/git/info/refs?service=git-upload-pack") |> response(500) end)
      assert log =~ ~r/git http-backend failed issue_id=\S+ issue_identifier=\S+ repo_key=web run_id=run-1 service=git-upload-pack status=500 exit_status=0/
      assert log =~ "reason=warning: slow; fatal: could not read https://github.com/acme/web: EMFILE"
      refute log =~ "hunter2"

      # A push whose git ends with an error after its headers.
      fake_git!(root, "printf 'Content-Type: application/x-git-receive-pack-result\\r\\n\\r\\n'; #{said}; exit 1")
      conn = put_req_header(conn, "content-type", "application/x-git-receive-pack-request")
      log = capture_log(fn -> assert post(conn, "/run-api/run-1/git/git-receive-pack", "0000") |> response(200) end)
      assert log =~ "service=git-receive-pack status=200 exit_status=1 reason=warning: slow; fatal: could not read"
    end

    test "git http-backend that ends well logs nothing", %{conn: conn} do
      log = capture_log(fn -> assert get(conn, "/run-api/run-1/git/info/refs?service=git-upload-pack") |> response(200) end)
      refute log =~ "git http-backend"
    end

    defp fake_git!(root, script) do
      fake = Path.join(root, "fake-git")
      File.write!(fake, "#!/bin/sh\n#{script}\n")
      File.chmod!(fake, 0o755)
      Application.put_env(:symphony_elixir, :remote_runs_git_executable, fake)
    end
  end

  describe "check_push/2" do
    @spec_map %{repo: %{branch: "sy-1"}}
    @new String.duplicate("a", 40)

    test "the run's branch, created or moved, is allowed" do
      assert GitEndpoint.check_push(@spec_map, [{@zero, @new, "refs/heads/sy-1"}]) == :ok
      assert GitEndpoint.check_push(@spec_map, [{String.duplicate("b", 40), @new, "refs/heads/sy-1"}]) == :ok
      assert GitEndpoint.check_push(@spec_map, []) == :ok
    end

    test "a part of a push is made once, under the run's branch, at its own commit" do
      assert GitEndpoint.part_ref("sy-1", @new) == "refs/symphony/parts/#{Base.encode16("sy-1", case: :lower)}/#{@new}"
      # A branch's parts are never under another's: a/b's aren't a's.
      parts_of_sy_1 = String.replace_suffix(GitEndpoint.part_ref("sy-1", @new), @new, "")
      refute String.starts_with?(GitEndpoint.part_ref("sy-1/b", @new), parts_of_sy_1)
      assert GitEndpoint.check_push(@spec_map, [{@zero, @new, GitEndpoint.part_ref("sy-1", @new)}]) == :ok
      assert {:refused, _moved} = GitEndpoint.check_push(@spec_map, [{@new, @new, GitEndpoint.part_ref("sy-1", @new)}])
      another_commit = GitEndpoint.part_ref("sy-1", String.duplicate("b", 40))
      assert {:refused, _another_commit} = GitEndpoint.check_push(@spec_map, [{@zero, @new, another_commit}])
      another_branch = GitEndpoint.part_ref("sy-2", @new)
      assert {:refused, _another_branch} = GitEndpoint.check_push(@spec_map, [{@zero, @new, another_branch}])
    end

    test "another branch, a tag or a deletion is refused" do
      assert {:refused, "this run may push only refs/heads/sy-1, not refs/heads/main"} = GitEndpoint.check_push(@spec_map, [{@zero, @new, "refs/heads/main"}])
      assert {:refused, _reason} = GitEndpoint.check_push(@spec_map, [{@zero, @new, "refs/heads/sy-1"}, {@zero, @new, "refs/tags/v1"}])
      assert {:refused, "this run may not delete refs/heads/sy-1"} = GitEndpoint.check_push(@spec_map, [{@new, @zero, "refs/heads/sy-1"}])
    end
  end

  defp put_spec(run_id, repo_key, steps \\ [%{id: "fast_checks"}, %{id: "types"}]) do
    RunStore.put_run_spec(run_id, %{
      run_id: run_id,
      ticket: %{repo_key: repo_key, issue_id: @issue_id, identifier: "SY-1"},
      repo: %{git_url: "unused", base_commit: "unused", branch: @branch},
      steps: steps
    })
  end

  defp refuse!(branch, head) do
    payload = %{run_id: "run-0", branch: branch, head: head, error: "non-fast-forward"}
    {:ok, _event} = TicketEvents.record("web", @issue_id, "git.push_failed", payload, run_id: "run-0")
  end

  defp notes, do: for(event <- TicketEvents.query(@issue_id, types: ["note"], limit: :all), do: event.payload.text)

  defp step_ends, do: TicketEvents.query(@issue_id, types: ["step.completed"], limit: :all)

  # Runs the check step `step_id` of the central list on a change of one file no check takes.
  defp run_check_step!(step_id, workspace, clean?) do
    lint = [%{"check" => "mix format", "files" => ["lib/**/*.ex"], "cost" => "fast", "tool" => "mix", "source" => "mix.exs"}]
    toolchain = %{"host" => "linux", "lint" => lint}

    {:ok, manifest} =
      RepoManifest.from_document(%{"version" => 6, "status" => "mapped", "facts_hash" => "0000000000000000", "products" => [], "toolchain" => toolchain})

    step = :implementation |> StepList.steps(manifest) |> Enum.find(&(&1.id == step_id))

    context = %{
      repo_key: "web",
      issue_id: @issue_id,
      identifier: "SY-1",
      phase: "In Progress",
      run_id: "run-1",
      sink: LocalSink,
      host: :linux,
      workspace: workspace,
      manifest: manifest,
      changes: %{head: rev!(workspace, "HEAD"), clean: clean?, changed: ["README.md"], existing: ["README.md"]},
      runner: fn command, _env, _timeout -> flunk("ran #{command}") end
    }

    assert PhaseSteps.run_machine_step(step, context) == :skipped
  end

  defp record_step!(step_id, outcome, head) do
    payload = %{step_id: step_id, title: step_id, mode: "machine", outcome: outcome}
    payload = if outcome == "failed", do: Map.merge(payload, %{returns_to: "code", returns_to_title: "Write the code", reason: "a check failed"}), else: payload
    {:ok, _event} = TicketEvents.record("web", @issue_id, "step.completed", payload, run_id: "run-1", head_sha: head)
  end

  defp pkt(line), do: (byte_size(line) + 4) |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(4, "0") |> Kernel.<>(line)

  defp clone_and_commit!(root, url, token) do
    work = Path.join(root, "work")
    {_output, 0} = git(root, token, ["clone", "-q", url, work])
    File.write!(Path.join(work, "change.txt"), "change\n")
    git!(work, ["add", "change.txt"])
    git!(work, ["commit", "-q", "-m", "change"])
    work
  end

  defp git(dir, token, args) do
    System.cmd("git", ["-C", dir, "-c", "http.extraHeader=Authorization: Bearer #{token}" | args], env: @git_env, stderr_to_stdout: true)
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], env: @git_env, stderr_to_stdout: true)
    output
  end

  defp rev!(dir, ref), do: dir |> git!(["rev-parse", ref]) |> String.trim()

  # GitHub's stand-in: the bare repository the managed clone is made from.
  defp origin!(root, push_check) do
    origin = Path.join([root, "remotes", "acme/web.git"])
    seed = Path.join(root, "seed")
    File.mkdir_p!(Path.dirname(origin))
    git!(root, ["init", "-q", "--bare", "-b", "main", origin])
    git!(root, ["init", "-q", "-b", "main", seed])
    File.write!(Path.join(seed, "README.md"), "hello\n")
    front_matter = if push_check, do: "---\npush_check:\n  command: make check\n---\n", else: ""
    File.write!(Path.join(seed, "WORKFLOW.md"), front_matter <> "Work the ticket.\n")
    git!(seed, ["add", "README.md", "WORKFLOW.md"])
    git!(seed, ["commit", "-q", "-m", "seed"])
    git!(seed, ["push", "-q", origin, "main"])
    origin
  end

  defp write_symphony!(root) do
    path = Workflow.symphony_file_path()

    File.write!(path, """
    issues:
      provider: memory
    repositories:
      - key: web
        route:
          projects: [web]
        workspace:
          source: git@github.com:acme/web.git
      - key: own
        route:
          projects: [own]
        workspace:
          repo: #{Path.join(root, "own")}
      - key: loose
        route:
          projects: [loose]
        workspace:
          repo: #{Path.join(root, "loose")}
    workspaces:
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
end
