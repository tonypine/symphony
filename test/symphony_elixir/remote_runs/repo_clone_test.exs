defmodule SymphonyElixir.RemoteRuns.RepoCloneTest do
  # Symphony's clone of a repository, which a run on a host starts from, whichever way symphony.yml
  # names it (SymphonyElixir.RemoteRuns.RepoClone).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.RemoteRuns.RepoClone

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-repo-clone-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous = Application.get_env(:symphony_elixir, :managed_clone_url_base)
    remotes = Path.join(root, "remotes")
    Application.put_env(:symphony_elixir, :managed_clone_url_base, remotes <> "/")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:symphony_elixir, :managed_clone_url_base, previous),
        else: Application.delete_env(:symphony_elixir, :managed_clone_url_base)

      File.rm_rf(root)
    end)

    own = Path.join(root, "own")
    loose = Path.join(root, "loose")
    git!(root, ["init", "-q", "-b", "main", own])
    git!(own, ["remote", "add", "origin", "git@github.com:acme/own.git"])
    git!(root, ["init", "-q", "-b", "main", loose])
    File.mkdir_p!(Path.join(remotes, "acme"))
    git!(root, ["init", "-q", "--bare", "-b", "main", Path.join(remotes, "acme/web.git")])
    %{root: root, own: own, loose: loose, remotes: remotes}
  end

  test "the managed clone of workspace.source is read without being made, made only when asked, and pushed to the GitHub repository it names",
       %{root: root, remotes: remotes} do
    write!(root, "  - key: web\n    route: {projects: [web]}\n    workspace: {source: git@github.com:acme/web.git}\n")
    clone = Path.join([root, "clones", "acme/web"])
    refute File.exists?(clone)

    # A read, as the dispatch gate's, makes nothing: the clone is being made.
    assert RepoClone.path("web") == {:error, {:clone_missing, clone, "Symphony is cloning it"}}
    assert RepoClone.origin_url("web") == {:error, {:clone_missing, clone, "Symphony is cloning it"}}
    refute File.exists?(clone)

    assert RepoClone.path("web", clone_if_missing: true) == {:ok, clone}
    assert File.dir?(Path.join(clone, ".git"))
    assert RepoClone.path("web") == {:ok, clone}
    assert RepoClone.path("web", clone_if_missing: true) == {:ok, clone}
    assert RepoClone.origin_url("web") == {:ok, Path.join(remotes, "acme/web.git")}
  end

  test "a managed clone that cannot be made is missing, saying why, until an attempt makes it", %{root: root, remotes: remotes} do
    write!(root, "  - key: gone\n    route: {projects: [gone]}\n    workspace: {source: git@github.com:acme/gone.git}\n")
    clone = Path.join([root, "clones", "acme/gone"])

    {path, _log} = with_log(fn -> RepoClone.path("gone", clone_if_missing: true) end)
    assert {:error, {:clone_missing, ^clone, "git exited with status" <> _why = why}} = path
    # A read says why the last attempt failed, and tries nothing itself.
    assert RepoClone.path("gone") == {:error, {:clone_missing, clone, why}}
    assert RepoClone.origin_url("gone") == {:error, {:clone_missing, clone, why}}

    git!(root, ["init", "-q", "--bare", "-b", "main", Path.join(remotes, "acme/gone.git")])
    assert RepoClone.path("gone", clone_if_missing: true) == {:ok, clone}
    File.rm_rf!(clone)
    assert RepoClone.path("gone") == {:error, {:clone_missing, clone, "Symphony is cloning it"}}
  end

  test "a checkout workspace.repo names that is not a git checkout is missing", %{root: root} do
    absent = Path.join(root, "absent")
    write!(root, "  - key: absent\n    route: {projects: [absent]}\n    workspace: {repo: #{absent}}\n")

    assert RepoClone.path("absent") == {:error, {:clone_missing, absent, "it is not a git checkout"}}
    assert RepoClone.path("absent", clone_if_missing: true) == {:error, {:clone_missing, absent, "it is not a git checkout"}}
    assert RepoClone.origin_url("absent") == {:error, {:clone_missing, absent, "it is not a git checkout"}}
  end

  test "a checkout workspace.repo names, pushed to its own origin; one with no origin has none", %{root: root, own: own, loose: loose} do
    write!(root, """
      - key: own
        route: {projects: [own]}
        workspace: {repo: #{own}}
      - key: loose
        route: {projects: [loose]}
        workspace: {repo: #{loose}}
    """)

    assert RepoClone.path("own") == {:ok, own}
    assert RepoClone.origin_url("own") == {:ok, "git@github.com:acme/own.git"}
    assert RepoClone.path("loose") == {:ok, loose}
    assert {:error, {:no_origin, _output}} = RepoClone.origin_url("loose")
  end

  test "the map a plan is checked against is read at the clone's base branch, fetched when the clone lacks it: none is nil, one Symphony refuses is unreadable",
       %{root: root, own: own} do
    write!(root, "  - key: own\n    route: {projects: [own]}\n    workspace: {repo: #{own}}\n")
    upstream = Path.join(root, "upstream")
    git!(root, ["init", "-q", "-b", "main", upstream])
    git!(own, ["remote", "set-url", "origin", upstream])

    commit = fn files ->
      for {path, body} <- files, do: File.mkdir_p!(Path.dirname(Path.join(upstream, path))) && File.write!(Path.join(upstream, path), body)
      git!(upstream, ["add", "."])
      git!(upstream, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "change"])
    end

    # The clone holds no base branch yet: it is fetched, and the base has no manifest.
    commit.(%{"README.md" => "x\n"})
    assert SymphonyElixir.RepoManifest.read_at_base("own") == nil
    assert git!(own, ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/main"]) != ""

    commit.(%{".symphony/manifest.yml" => "version: 7\nstatus: mapped\nservices: {}\n"})
    git!(own, ["fetch", "-q", "origin"])
    assert SymphonyElixir.RepoManifest.read_at_base("own") == :unreadable

    commit.(%{".symphony/manifest.yml" => "version: 7\nstatus: empty\n"})
    git!(own, ["fetch", "-q", "origin"])
    assert %SymphonyElixir.RepoManifest{version: 7} = SymphonyElixir.RepoManifest.read_at_base("own")

    # The folders a check's fixture is looked for in, by name.
    commit.(%{"fixtures/busy/a.json" => "{}", "fixtures/quiet/a.json" => "{}", "fixtures/notes.txt" => "x"})
    git!(own, ["fetch", "-q", "origin"])
    assert SymphonyElixir.RepoManifest.folders_at_base("own", "fixtures") == ["busy", "quiet"]
    assert SymphonyElixir.RepoManifest.folders_at_base("other", "fixtures") == nil
    assert SymphonyElixir.RepoManifest.folders_at_base(nil, "fixtures") == nil

    # A base the fetch cannot bring either is unreadable.
    git!(own, ["remote", "set-url", "origin", Path.join(root, "gone")])
    git!(own, ["update-ref", "-d", "refs/remotes/origin/main"])
    assert SymphonyElixir.RepoManifest.read_at_base("own") == :unreadable
  end

  test "a newest commit that could not be fetched says why, and when the last one came", %{root: root, loose: loose} do
    git!(loose, ["remote", "add", "origin", "https://person:token-marker@127.0.0.1:9/acme/loose.git"])
    assert {:error, %{error: error, fetched_at: nil}} = RepoClone.fetch_newest(loose, "main")
    assert error =~ "unable to access 'https://127.0.0.1:9/acme/loose.git/'"
    assert RepoClone.fetch_base(loose, "main") == :ok

    git!(loose, ["remote", "set-url", "origin", Path.join(root, "other")])
    git!(root, ["init", "-q", "-b", "main", Path.join(root, "other")])
    git!(Path.join(root, "other"), ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "--allow-empty", "-m", "One"])
    assert RepoClone.fetch_newest(loose, "main") == :ok
    File.rm_rf!(Path.join(root, "other"))
    assert {:error, %{fetched_at: at}} = RepoClone.fetch_newest(loose, "main")
    assert {:ok, _at, _offset} = DateTime.from_iso8601(at)
  end

  test "git's reason is the line it or ssh ends on, not the advice after it, and says no credential" do
    advice = "\nPlease make sure you have the correct access rights\nand the repository exists.\n"
    assert RepoClone.git_error("git@github.com: Permission denied (publickey).\r\nfatal: Could not read from remote repository.\n" <> advice) == "Could not read from remote repository"

    unresolved = "ssh: Could not resolve hostname github.com: nodename nor servname provided"
    assert RepoClone.git_error(unresolved <> "\nfatal: Could not read from remote repository.\n" <> advice) == unresolved

    for credential <- ["person:token-marker@", "token-marker@", "person:token@marker@"] do
      assert RepoClone.git_error("fatal: Authentication failed for 'https://#{credential}github.com/acme/loose.git/'") ==
               "Authentication failed for 'https://github.com/acme/loose.git/'"
    end

    assert RepoClone.git_error("error: one\nerror: two\n") == "error: two"
    assert RepoClone.git_error("") == "git gave no reason"
  end

  test "workspaces.repo serves a repository that names none of its own", %{root: root, own: own} do
    write!(root, "  - key: own\n    route: {projects: [own]}\n", "  repo: #{own}\n")

    assert RepoClone.path("own") == {:ok, own}
  end

  test "a repository that names no clone has none, nor does one symphony.yml does not know", %{root: root} do
    write!(root, "  - key: hooks\n    route: {projects: [hooks]}\n")

    assert RepoClone.path("hooks") == {:error, :no_clone}
    assert RepoClone.origin_url("hooks") == {:error, :no_clone}
    assert RepoClone.path("nope") == {:error, :no_clone}
  end

  describe "catch_up_branch/3" do
    setup %{root: root, own: own} do
      write!(root, """
        - key: own
          route: {projects: [own]}
          workspace: {repo: #{own}}
        - key: web
          route: {projects: [web]}
          workspace: {source: git@github.com:acme/web.git}
      """)

      # The settings of a repository whose checkout holds no WORKFLOW.md are read beside symphony.yml.
      File.cp!(Workflow.workflow_file_path(), Path.join(Path.dirname(Workflow.symphony_file_path()), "WORKFLOW.md"))
      Cache.clear()

      # GitHub's stand-in, with the ticket's branch, and the person's checkout fetching from it.
      github = Path.join(root, "github")
      git!(root, ["init", "-q", "-b", "main", github])
      commit!(github, "README.md")
      git!(github, ["branch", "auto/SY-1"])
      git!(own, ["remote", "set-url", "origin", github])
      git!(own, ["fetch", "-q", "origin", "main"])
      git!(own, ["reset", "-q", "--hard", "FETCH_HEAD"])
      %{github: github}
    end

    test "a branch the clone lacks, or holds behind GitHub's, moves to GitHub's head; one GitHub lacks stays", %{own: own, github: github} do
      assert RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "own") == :ok
      assert rev!(own, "refs/heads/auto/SY-1") == rev!(github, "auto/SY-1")

      github_head = github |> on_branch("auto/SY-1") |> commit!("more.txt")
      assert RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "own", refused_heads: []) == :ok
      assert rev!(own, "refs/heads/auto/SY-1") == github_head

      assert RepoClone.catch_up_branch(own, "auto/SY-2", repo_key: "own") == :ok
      assert {_output, 1} = System.cmd("git", ["-C", own, "rev-parse", "--verify", "--quiet", "refs/heads/auto/SY-2"])
    end

    test "in a person's checkout, a branch apart from GitHub's stays unless only refused pushes made it", %{own: own, github: github} do
      {leftover, github_head} = apart!(own, github)

      assert RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "own", refused_heads: []) ==
               {:kept, {:apart, %{from: leftover, to: github_head, commits: [leftover]}}}

      # A refused head the clone does not hold counts for nothing.
      unknown = [String.duplicate("e", 40)]
      assert {:kept, {:apart, _heads}} = RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "own", refused_heads: unknown)
      assert rev!(own, "refs/heads/auto/SY-1") == leftover

      moved = {:moved, leftover, github_head, [leftover]}
      assert RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "own", refused_heads: [leftover]) == moved
      assert rev!(own, "refs/heads/auto/SY-1") == github_head
      # The dropped commit stays in the clone.
      assert {_output, 0} = System.cmd("git", ["-C", own, "cat-file", "-e", leftover])

      # A refused head that descends from the branch's covers it too.
      {leftover, github_head} = apart!(own, github)
      refused = own |> git!(["commit-tree", "#{leftover}^{tree}", "-p", leftover, "-m", "refused later"]) |> String.trim()
      moved = {:moved, leftover, github_head, [leftover]}
      assert RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "own", refused_heads: [refused]) == moved
    end

    test "in Symphony's own clone, a branch ahead of or apart from GitHub's moves to GitHub's head", %{own: own, github: github} do
      {leftover, github_head} = apart!(own, github)
      assert RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "web") == {:moved, leftover, github_head, [leftover]}
      assert rev!(own, "refs/heads/auto/SY-1") == github_head

      ahead = own |> git!(["commit-tree", "#{github_head}^{tree}", "-p", github_head, "-m", "ahead"]) |> String.trim()
      git!(own, ["update-ref", "refs/heads/auto/SY-1", ahead])
      assert RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "web") == {:moved, ahead, github_head, [ahead]}
    end

    test "a branch whose fetch fails, or a person's worktree has checked out, stays and says why", %{root: root, own: own, github: github} do
      git!(own, ["remote", "set-url", "origin", Path.join(root, "gone")])
      assert {:kept, {:fetch_failed, error}} = RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "own")
      assert error =~ "gone"

      git!(own, ["remote", "set-url", "origin", github])
      worktree = Path.join(root, "my-review")
      git!(own, ["worktree", "add", "-q", "-b", "auto/SY-1", worktree, "main"])
      github |> on_branch("auto/SY-1") |> commit!("more.txt")

      assert {:kept, {:checked_out, [checked_out]}} = RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "own")
      assert Path.basename(checked_out) == Path.basename(worktree)
      assert rev!(own, "refs/heads/auto/SY-1") == rev!(own, "main")
    end

    test "a catch-up waiting behind a push does not move the branch the push set", %{own: own, github: github} do
      :ok = RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "web")
      github_head = rev!(github, "auto/SY-1")
      pushed = own |> git!(["commit-tree", "#{github_head}^{tree}", "-p", github_head, "-m", "the run's push"]) |> String.trim()
      test = self()

      # The endpoint's push: git moves the clone's branch, then GitHub takes it, under the branch's lock.
      push =
        Task.async(fn ->
          RepoClone.with_branch_lock(own, "auto/SY-1", fn ->
            git!(own, ["update-ref", "refs/heads/auto/SY-1", pushed])
            send(test, :moved)
            receive do: (:github_takes -> git!(own, ["push", "-q", "origin", "auto/SY-1"]))
          end)
        end)

      assert_receive :moved
      catch_up = Task.async(fn -> RepoClone.catch_up_branch(own, "auto/SY-1", repo_key: "web") end)
      assert Task.yield(catch_up, 200) == nil

      send(push.pid, :github_takes)
      Task.await(push)
      assert Task.await(catch_up) == :ok
      assert rev!(own, "refs/heads/auto/SY-1") == pushed
      assert rev!(github, "auto/SY-1") == pushed
    end
  end

  # The clone's branch at a commit GitHub never got, as a refused push leaves it, and GitHub's moved on
  # by a merge of main: `{leftover, github_head}`.
  defp apart!(own, github) do
    git!(own, ["fetch", "-q", "origin", "+auto/SY-1:refs/heads/auto/SY-1"])
    base = rev!(own, "refs/heads/auto/SY-1")
    leftover = own |> git!(["commit-tree", "#{base}^{tree}", "-p", base, "-m", "refused #{System.unique_integer([:positive])}"]) |> String.trim()
    git!(own, ["update-ref", "refs/heads/auto/SY-1", leftover])
    _main = github |> on_branch("main") |> commit!("from_main.txt")
    github |> on_branch("auto/SY-1") |> git!(["merge", "-q", "--no-edit", "main"])
    {leftover, rev!(github, "auto/SY-1")}
  end

  defp on_branch(dir, branch) do
    git!(dir, ["checkout", "-q", branch])
    dir
  end

  defp commit!(dir, file) do
    File.write!(Path.join(dir, file), "#{System.unique_integer([:positive])}\n")
    git!(dir, ["add", file])
    git!(dir, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "change #{file}"])
    rev!(dir, "HEAD")
  end

  defp rev!(dir, ref), do: dir |> git!(["rev-parse", ref]) |> String.trim()

  defp write!(root, repositories, workspaces \\ "") do
    File.write!(Workflow.symphony_file_path(), """
    issues:
      provider: memory
    repositories:
    #{repositories}workspaces:
      root: #{Path.join(root, "workspaces")}
      clones_root: #{Path.join(root, "clones")}
    #{workspaces}execution:
      harnesses:
        codex:
          command: codex app-server
    runs:
      default: {harness: codex, provider: openai, model: gpt-test}
    """)

    Cache.clear()
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}] ++ identity(), stderr_to_stdout: true)
    output
  end

  defp identity, do: for(role <- ["AUTHOR", "COMMITTER"], {field, value} <- [{"NAME", "t"}, {"EMAIL", "t@example.com"}], do: {"GIT_#{role}_#{field}", value})
end
