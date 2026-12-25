defmodule SymphonyElixir.Runner.PrepareTest do
  # One test puts the run's tokens in this process's environment, which every test shares.
  use ExUnit.Case, async: false

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.{Git, Prepare, ReportBuffer, SavedWork}

  @run_token "run-token-for-tests"

  setup do
    root = Path.join(System.tmp_dir!(), "runner-prepare-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    File.mkdir_p!(root)

    # No git identity of this machine's, as on a run's sandbox, nor the one macOS makes git guess from the account: a
    # merge has the run's own or fails.
    global = Path.join(root, "gitconfig")
    File.write!(global, "[user]\n\tuseConfigOnly = true\n")
    no_identity = %{"GIT_CONFIG_GLOBAL" => global, "GIT_CONFIG_NOSYSTEM" => "1", "EMAIL" => nil}
    machine = Map.new(no_identity, fn {name, _value} -> {name, System.get_env(name)} end)
    System.put_env(no_identity)
    on_exit(fn -> System.put_env(machine) end)

    origin = Path.join(root, "origin.git")
    seed = Path.join(root, "seed")
    File.mkdir_p!(seed)
    git!(root, ["init", "-q", "--bare", "-b", "main", origin])
    git!(seed, ["init", "-q", "-b", "main"])
    File.write!(Path.join(seed, "README.md"), "base\n")
    commit!(seed, "base")
    git!(seed, ["push", "-q", origin, "main"])
    base_commit = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()

    server = :"prepare_buffer_#{System.unique_integer([:positive])}"
    start_supervised!({ReportBuffer, directory: Path.join(root, "buffer"), name: server})

    spec = %{
      "run_id" => "run-1",
      "repo" => %{"git_url" => origin, "base_commit" => base_commit, "branch" => "tp-1-change"},
      "manifest" => manifest(install: ["echo installed"], prepare: ["echo prepared"])
    }

    %{root: root, origin: origin, seed: seed, spec: spec, base_commit: base_commit, server: server, workspace: Path.join(root, "workspace")}
  end

  test "the files attached to the ticket are put beside the clone as a setup step, and one that never arrives fails the run",
       %{root: root, spec: spec, workspace: workspace, server: server} do
    sha256 = :sha256 |> :crypto.hash("<html>") |> Base.encode16(case: :lower)
    attached = [%{"name" => "prototype", "files" => [%{"path" => "index.html", "sha256" => sha256, "bytes" => 6}]}]
    spec = Map.merge(spec, %{"ticket" => %{"issue_id" => "issue-1"}, "ticket_files" => attached})
    runner = recording_runner(start_recording())
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server, command_runner: runner]

    assert Prepare.run(spec, options ++ [ticket_file_download: fn ^sha256, path -> File.write(path, "<html>") end]) == :ok
    placed = Path.join([root, "ticket-files-issue-1", "prototype", "index.html"])
    assert File.read!(placed) == "<html>"
    assert git!(workspace, ["status", "--porcelain"]) == ""
    steps = for %{"type" => "run.setup_step", "payload" => payload} <- ReportBuffer.journal(server), do: {payload["step"], payload["state"]}
    assert {"Fetch the attached files", "done"} in steps

    # The ticket's next run in this sandbox, with no file any more.
    assert Prepare.run(Map.delete(spec, "ticket_files"), options) == :ok
    refute File.exists?(placed)

    other = put_in(spec, ["ticket_files", Access.at(0), "files", Access.at(0), "sha256"], String.duplicate("0", 64))
    assert {:error, "ticket_files", why} = Prepare.run(other, options ++ [ticket_file_download: fn _sha256, _path -> {:error, {:status, 404}} end])
    assert why == "The files attached to the ticket could not be put in place: prototype/index.html could not be fetched: it answered HTTP 404"
  end

  test "a kept clone takes in the branch as it moved on its origin: a merge when apart, nothing on a conflict",
       %{root: root, spec: spec, workspace: workspace, origin: origin, server: server} do
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server]
    options = options ++ [command_runner: recording_runner(start_recording())]
    spec = Map.put(spec, "commit_identity", %{"name" => "Symphony run", "email" => "run@symphony.test"})
    assert Prepare.run(spec, options) == :ok

    # The run commits on its branch and its push is not taken; GitHub's copy moves on apart from it.
    File.write!(Path.join(workspace, "run.txt"), "the run's\n")
    commit!(workspace, "the run's work")
    github = Path.join(root, "github")
    git!(root, ["clone", "-q", "-b", "main", origin, github])
    git!(github, ["checkout", "-q", "-b", "tp-1-change"])
    File.write!(Path.join(github, "main.txt"), "main's\n")
    commit!(github, "Merge main into tp-1-change")
    git!(github, ["push", "-q", "origin", "tp-1-change"])
    moved = github |> git!(["rev-parse", "HEAD"]) |> String.trim()

    # The repository's own hooks, which its last install put there, have no say in it.
    for hook <- ["pre-merge-commit", "commit-msg"] do
      path = Path.join(workspace, ".git/hooks/" <> hook)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "#!/bin/sh\nexit 1\n")
      File.chmod!(path, 0o755)
    end

    assert Prepare.run(spec, options) == :ok
    assert File.read!(Path.join(workspace, "run.txt")) == "the run's\n"
    assert File.read!(Path.join(workspace, "main.txt")) == "main's\n"
    assert {_output, 0} = System.cmd("git", ["-C", workspace, "merge-base", "--is-ancestor", moved, "HEAD"])
    assert workspace |> git!(["log", "-1", "--format=%s"]) |> String.trim() == "Merge GitHub's tp-1-change into the run's branch"

    # Taken in, a later call has nothing to take.
    head = workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()
    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == head

    # A change on origin that conflicts with the run's leaves the run's branch as it was, with no merge going.
    File.write!(Path.join(github, "run.txt"), "someone else's\n")
    commit!(github, "Change the same file")
    git!(github, ["push", "-q", "origin", "tp-1-change"])
    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == head
    refute File.exists?(Path.join(workspace, ".git/MERGE_HEAD"))
  end

  test "the first call clones and checks out a new branch at the base commit; the second fetches into the same clone",
       %{spec: spec, workspace: workspace, seed: seed, origin: origin, base_commit: base_commit, server: server} do
    ran = start_recording()
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server]
    options = options ++ [command_runner: recording_runner(ran)]

    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["rev-parse", "--abbrev-ref", "HEAD"]) |> String.trim() == "tp-1-change"
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == base_commit
    assert Agent.get(ran, & &1) == ["echo installed", "echo prepared"]

    File.write!(Path.join(workspace, "work-in-progress.txt"), "kept\n")
    File.write!(Path.join(seed, "README.md"), "newer\n")
    commit!(seed, "newer")
    git!(seed, ["push", "-q", origin, "main"])
    newer = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()

    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["rev-parse", "origin/main"]) |> String.trim() == newer
    assert File.read!(Path.join(workspace, "work-in-progress.txt")) == "kept\n"
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == base_commit

    journal = ReportBuffer.journal(server)
    assert [%{"payload" => %{"run_id" => "run-1"}}, _second] = Enum.filter(journal, &(&1["type"] == "run.prepared"))

    # Each part is a setup step of the run, reported as it begins and as it ends.
    steps = for %{"type" => "run.setup_step", "payload" => payload} <- journal, do: {payload["step"], payload["state"]}

    assert Enum.take(steps, 4) == [
             {"Clone the repository", "running"},
             {"Clone the repository", "done"},
             {"Install dependencies", "running"},
             {"Install dependencies", "done"}
           ]

    assert %{"started_at" => started_at, "ended_at" => ended_at} = Enum.at(journal, 1)["payload"]
    assert started_at <= ended_at
  end

  test "origin's base is Symphony's last fetch of it, not its clone's local branch, on the first run and later ones",
       %{spec: spec, workspace: workspace, seed: seed, origin: origin, base_commit: base_commit, server: server} do
    File.write!(Path.join(seed, "README.md"), "fetched\n")
    commit!(seed, "fetched")
    fetched = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()
    git!(seed, ["push", "-q", origin, "HEAD:refs/remotes/origin/main"])
    spec = put_in(spec, ["repo", "base_branch"], "main")
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server]
    options = options ++ [command_runner: recording_runner(start_recording())]

    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["rev-parse", "origin/main"]) |> String.trim() == fetched
    assert origin |> git!(["rev-parse", "refs/heads/main"]) |> String.trim() == base_commit

    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["rev-parse", "origin/main"]) |> String.trim() == fetched
  end

  test "a later run fetches from its own git url, set on origin before the fetch", %{spec: spec, workspace: workspace, root: root, origin: origin, server: server} do
    options = [
      workspace: workspace,
      run_token: fn -> @run_token end,
      report_buffer: server,
      command_runner: recording_runner(start_recording())
    ]

    assert Prepare.run(spec, options) == :ok

    # The clone's origin is another run's URL, which no longer exists.
    git!(workspace, ["remote", "set-url", "origin", Path.join(root, "gone-#{@run_token}.git")])

    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["remote", "get-url", "origin"]) |> String.trim() == origin
    refute File.read!(Path.join(workspace, ".git/config")) =~ @run_token
  end

  test "the run token is never written to the clone's config", %{spec: spec, workspace: workspace, server: server} do
    assert Prepare.run(spec, workspace: workspace, run_token: fn -> @run_token end, report_buffer: server, command_runner: recording_runner(start_recording())) == :ok
    refute File.read!(Path.join(workspace, ".git/config")) =~ @run_token
  end

  test "the clone's config resets the machine's credential helpers", %{spec: spec, workspace: workspace, server: server} do
    assert Prepare.run(spec, workspace: workspace, run_token: fn -> @run_token end, report_buffer: server, command_runner: recording_runner(start_recording())) == :ok
    assert workspace |> git!(["config", "--local", "--get-all", "credential.helper"]) == "\n"
  end

  test "the clone commits with the spec's identity, a spec without one leaves the clone's own as it is",
       %{spec: spec, workspace: workspace, server: server} do
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server]
    options = options ++ [command_runner: recording_runner(start_recording())]
    identity = %{"name" => "Pat Example", "email" => "pat@example.com"}

    assert Prepare.run(Map.put(spec, "commit_identity", identity), options) == :ok
    assert workspace |> git!(["config", "--local", "user.name"]) |> String.trim() == "Pat Example"
    assert workspace |> git!(["config", "--local", "user.email"]) |> String.trim() == "pat@example.com"

    File.write!(Path.join(workspace, "change.txt"), "change\n")
    git!(workspace, ["add", "change.txt"])
    no_user_config = [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_NOSYSTEM", "1"}]
    {_output, 0} = System.cmd("git", ["commit", "-q", "-m", "change"], cd: workspace, env: no_user_config)
    assert workspace |> git!(["log", "-1", "--format=%an <%ae> %cn <%ce>"]) |> String.trim() == "Pat Example <pat@example.com> Pat Example <pat@example.com>"

    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["config", "--local", "user.name"]) |> String.trim() == "Pat Example"
  end

  test "a branch origin has is checked out from origin", %{spec: spec, workspace: workspace, seed: seed, origin: origin, server: server} do
    git!(seed, ["checkout", "-q", "-b", "tp-1-change"])
    File.write!(Path.join(seed, "change.txt"), "change\n")
    commit!(seed, "change")
    git!(seed, ["push", "-q", origin, "tp-1-change"])
    pushed = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()

    assert Prepare.run(spec, workspace: workspace, run_token: fn -> @run_token end, report_buffer: server, command_runner: recording_runner(start_recording())) == :ok
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == pushed
  end

  test "a branch behind the base is merged with the base commit when the spec says so, and left as it was when the merge conflicts",
       %{spec: spec, workspace: workspace, seed: seed, origin: origin, server: server} do
    git!(seed, ["checkout", "-q", "-b", "tp-1-change"])
    File.write!(Path.join(seed, "change.txt"), "change\n")
    commit!(seed, "change")
    git!(seed, ["push", "-q", origin, "tp-1-change"])
    branch_head = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()
    git!(seed, ["checkout", "-q", "main"])
    File.write!(Path.join(seed, "base.txt"), "base moved\n")
    commit!(seed, "base moved")
    git!(seed, ["push", "-q", origin, "main"])
    base_commit = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()

    identity = %{"name" => "Pat Example", "email" => "pat@example.com"}
    repo = Map.merge(spec["repo"], %{"base_commit" => base_commit, "base_branch" => "main", "merge_base" => true})
    spec = %{spec | "repo" => repo} |> Map.put("commit_identity", identity)
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server]
    options = options ++ [command_runner: recording_runner(start_recording())]

    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["log", "-1", "--format=%P %s"]) |> String.trim() == "#{branch_head} #{base_commit} Merge main into tp-1-change"
    assert File.read!(Path.join(workspace, "base.txt")) == "base moved\n"

    # Up to date already: no second merge.
    merged = workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()
    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == merged

    # A base that conflicts with the branch: the merge is aborted and the branch stays as it was.
    conflicting = Path.join(Path.dirname(workspace), "conflicting")
    File.write!(Path.join(seed, "change.txt"), "the base's own\n")
    commit!(seed, "conflict")
    git!(seed, ["push", "-q", origin, "main"])
    conflict_base = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()
    spec = put_in(spec, ["repo", "base_commit"], conflict_base)

    assert Prepare.run(spec, Keyword.put(options, :workspace, conflicting)) == :ok
    assert conflicting |> git!(["rev-parse", "HEAD"]) |> String.trim() == branch_head
    assert conflicting |> git!(["status", "--porcelain"]) == ""
    # The ticket is told the merge was left out, and where it conflicted.
    assert notes(server) == ["main was not merged into tp-1-change: it conflicts in change.txt"]
  end

  test "a kept sandbox's commits never pushed get the base that moved since, and stay as they were when it conflicts",
       %{spec: spec, workspace: workspace, seed: seed, origin: origin, server: server} do
    move_base = fn file, text ->
      File.write!(Path.join(seed, file), text)
      commit!(seed, "base moved")
      git!(seed, ["push", "-q", origin, "main"])
      seed |> git!(["rev-parse", "HEAD"]) |> String.trim()
    end

    based_on = fn base_commit ->
      repo = Map.merge(spec["repo"], %{"base_commit" => base_commit, "base_branch" => "main", "merge_base" => true})
      %{spec | "repo" => repo} |> Map.put("commit_identity", %{"name" => "Pat Example", "email" => "pat@example.com"})
    end

    runner = recording_runner(start_recording())
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server, command_runner: runner]
    git!(seed, ["checkout", "-q", "main"])
    first_base = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()

    # A first run on the base itself has nothing to merge; it commits, and never pushes.
    assert Prepare.run(based_on.(first_base), options) == :ok
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == first_base
    File.write!(Path.join(workspace, "change.txt"), "change\n")
    commit!(workspace, "change")
    never_pushed = workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()

    fixed_base = move_base.("base.txt", "the fix on main\n")
    assert Prepare.run(based_on.(fixed_base), options) == :ok
    assert workspace |> git!(["log", "-1", "--format=%P %s"]) |> String.trim() == "#{never_pushed} #{fixed_base} Merge main into tp-1-change"
    merged = workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()

    conflicting_base = move_base.("change.txt", "the base's own\n")
    assert Prepare.run(based_on.(conflicting_base), options) == :ok
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == merged
    assert notes(server) == ["main was not merged into tp-1-change: it conflicts in change.txt"]
  end

  test "a QA run's branch is set to the head its pass verifies, whatever the sandbox held", %{spec: spec, workspace: workspace, seed: seed, origin: origin, server: server} do
    git!(seed, ["checkout", "-q", "-b", "tp-1-change"])
    File.write!(Path.join(seed, "change.txt"), "first\n")
    commit!(seed, "first")
    first = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()
    File.write!(Path.join(seed, "change.txt"), "second\n")
    commit!(seed, "second")
    second = seed |> git!(["rev-parse", "HEAD"]) |> String.trim()
    git!(seed, ["push", "-q", origin, "tp-1-change"])
    runner = recording_runner(start_recording())
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server, command_runner: runner]

    assert Prepare.run(Map.put(spec, "qa", %{"head" => first}), options) == :ok
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == first
    assert workspace |> git!(["rev-parse", "--abbrev-ref", "HEAD"]) |> String.trim() == "tp-1-change"

    # The sandbox already holds the branch, at another commit: the pass's head wins.
    assert Prepare.run(Map.put(spec, "qa", %{"head" => second}), options) == :ok
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == second
  end

  test "a clone that fails answers the clone step and hides the run token", %{spec: spec, root: root, server: server} do
    spec = put_in(spec, ["repo", "git_url"], Path.join(root, "missing-#{@run_token}.git"))

    assert {:error, "clone", output} = Prepare.run(spec, workspace: Path.join(root, "workspace"), run_token: fn -> @run_token end, report_buffer: server)
    refute output =~ @run_token

    assert [
             %{"type" => "run.setup_step", "payload" => %{"step" => "Clone the repository", "state" => "running"}},
             %{"type" => "run.setup_step", "payload" => %{"step" => "Clone the repository", "state" => "failed", "error" => error}}
           ] = ReportBuffer.journal(server)

    refute error =~ @run_token
  end

  test "a clone made new takes the saved work of the ticket's last VM, and so does an older clone it went on from (A to B to A)",
       %{spec: spec, workspace: workspace, seed: seed, root: root, server: server} do
    # The ticket's work on its last VM: a commit origin never got, and a file not yet committed.
    git!(seed, ["checkout", "-q", "-b", "tp-1-change"])
    File.write!(Path.join(seed, "done.txt"), "done\n")
    commit!(seed, "done")
    File.write!(Path.join(seed, "half.txt"), "half\n")
    stored = Path.join(root, "stored")
    File.mkdir_p!(stored)
    upload = fn name, path, _sha256 -> File.cp(path, Path.join(stored, name)) end
    {:ok, saved} = SavedWork.save(%{workspace: seed, branch: "tp-1-change", base: "main", session_id: nil}, upload)
    saved = saved |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end) |> Map.put("run_id", "run-0")

    download = fn name, path -> File.cp(Path.join(stored, name), path) end
    runner = fn _command, _dir, _timeout -> {:ok, {"", 0}} end
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server, command_runner: runner]
    options = options ++ [saved_work_download: download]
    spec = Map.put(spec, "saved_work", saved)

    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == saved["head"]
    assert File.read!(Path.join(workspace, "half.txt")) == "half\n"

    # A spec with no saved work: the sandbox holds the ticket's clone, and its own work stands.
    File.write!(Path.join(workspace, "half.txt"), "further\n")
    assert Prepare.run(Map.delete(spec, "saved_work"), options) == :ok
    assert File.read!(Path.join(workspace, "half.txt")) == "further\n"

    # A to B to A: the sandbox holds the ticket's clone as it was before the ticket went on elsewhere (a commit, a
    # change and a file of its own), and Symphony sends the save made since: the save's work replaces the older clone's.
    File.write!(Path.join(workspace, "older.txt"), "older\n")
    commit!(workspace, "older")
    File.write!(Path.join(workspace, "half.txt"), "older\n")
    File.write!(Path.join(workspace, "stray.txt"), "older\n")

    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == saved["head"]
    assert workspace |> git!(["rev-parse", "--abbrev-ref", "HEAD"]) |> String.trim() == "tp-1-change"
    assert File.read!(Path.join(workspace, "half.txt")) == "half\n"
    refute File.exists?(Path.join(workspace, "older.txt"))
    refute File.exists?(Path.join(workspace, "stray.txt"))
  end

  test "saved changes go back before the base merge, and a branch origin moved on since the save takes origin's commits too",
       %{spec: spec, workspace: workspace, seed: seed, origin: origin, root: root, server: server} do
    # The ticket's work on its last VM: its branch on origin, one commit origin never got and a change to the README.
    git!(seed, ["checkout", "-q", "-b", "tp-1-change"])
    git!(seed, ["push", "-q", origin, "tp-1-change"])
    File.write!(Path.join(seed, "done.txt"), "done\n")
    commit!(seed, "done")
    File.write!(Path.join(seed, "README.md"), "base\nsaved change\n")
    stored = Path.join(root, "stored")
    File.mkdir_p!(stored)
    upload = fn name, path, _sha256 -> File.cp(path, Path.join(stored, name)) end
    {:ok, saved} = SavedWork.save(%{workspace: seed, branch: "tp-1-change", base: "main", session_id: nil}, upload)
    saved = saved |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end) |> Map.put("run_id", "run-0")

    # Since the save, the base changed the README, and GitHub moved the ticket's branch on origin.
    other = Path.join(root, "other")
    git!(root, ["clone", "-q", origin, other])
    File.write!(Path.join(other, "README.md"), "newer base\n")
    commit!(other, "newer base")
    git!(other, ["push", "-q", "origin", "main"])
    newer_base = other |> git!(["rev-parse", "HEAD"]) |> String.trim()
    git!(other, ["checkout", "-q", "tp-1-change"])
    File.write!(Path.join(other, "github.txt"), "github\n")
    commit!(other, "on origin")
    git!(other, ["push", "-q", "origin", "tp-1-change"])
    moved = other |> git!(["rev-parse", "HEAD"]) |> String.trim()

    download = fn name, path -> File.cp(Path.join(stored, name), path) end
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server]
    runner = fn _command, _dir, _timeout -> {:ok, {"", 0}} end
    options = options ++ [saved_work_download: download, command_runner: runner]
    spec = spec |> Map.put("saved_work", saved) |> update_in(["repo"], &Map.merge(&1, %{"merge_base" => true, "base_commit" => newer_base}))

    assert Prepare.run(spec, options) == :ok
    # The saved change is there; the base merge, which would overwrite it, is left out, and the branch has both its
    # saved commit and origin's.
    assert File.read!(Path.join(workspace, "README.md")) == "base\nsaved change\n"
    assert {_output, 0} = System.cmd("git", ["merge-base", "--is-ancestor", saved["head"], "HEAD"], cd: workspace)
    assert {_output, 0} = System.cmd("git", ["merge-base", "--is-ancestor", moved, "HEAD"], cd: workspace)
    assert {_output, 1} = System.cmd("git", ["merge-base", "--is-ancestor", newer_base, "HEAD"], cd: workspace)
  end

  test "after a restore, origin's branch that conflicts with the save is left out and the ticket told where; an abort that fails stops the clone step",
       %{spec: spec, workspace: workspace, seed: seed, origin: origin, root: root, server: server} do
    git!(seed, ["checkout", "-q", "-b", "tp-1-change"])
    git!(seed, ["push", "-q", origin, "tp-1-change"])
    File.write!(Path.join(seed, "README.md"), "saved\n")
    commit!(seed, "saved")
    stored = Path.join(root, "stored")
    File.mkdir_p!(stored)
    upload = fn name, path, _sha256 -> File.cp(path, Path.join(stored, name)) end
    {:ok, saved} = SavedWork.save(%{workspace: seed, branch: "tp-1-change", base: "main", session_id: nil}, upload)
    saved = saved |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end) |> Map.put("run_id", "run-0")

    # Since the save, origin's branch changed the same line.
    other = Path.join(root, "other")
    git!(root, ["clone", "-q", "-b", "tp-1-change", origin, other])
    File.write!(Path.join(other, "README.md"), "on origin\n")
    commit!(other, "on origin")
    git!(other, ["push", "-q", "origin", "tp-1-change"])

    download = fn name, path -> File.cp(Path.join(stored, name), path) end
    runner = fn _command, _dir, _timeout -> {:ok, {"", 0}} end
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server]
    options = options ++ [saved_work_download: download, command_runner: runner]
    spec = Map.put(spec, "saved_work", saved)

    assert Prepare.run(spec, options) == :ok
    assert workspace |> git!(["rev-parse", "HEAD"]) |> String.trim() == saved["head"]
    assert workspace |> git!(["status", "--porcelain"]) == ""
    assert notes(server) == ["origin/tp-1-change was not merged into tp-1-change: it conflicts in README.md"]

    # A merge that can't be aborted leaves the clone half merged: the clone step fails with git's own words.
    failing_abort = fn
      ["merge", "--abort"], _directory, _run_token -> {:error, "fatal: could not abort the merge"}
      args, directory, run_token -> Git.run(args, directory, run_token)
    end

    assert {:error, "clone", "fatal: could not abort the merge"} =
             Prepare.run(spec, Keyword.merge(options, workspace: Path.join(root, "again"), git_command: failing_abort))
  end

  test "a merge that fails for another reason than a conflict or a change it would overwrite stops the clone step with git's words",
       %{spec: spec, workspace: workspace, seed: seed, origin: origin, server: server} do
    options = [workspace: workspace, run_token: fn -> @run_token end, report_buffer: server]
    options = options ++ [command_runner: recording_runner(start_recording())]
    assert Prepare.run(spec, options) == :ok
    File.write!(Path.join(workspace, "run.txt"), "the run's\n")
    commit!(workspace, "the run's work")
    git!(seed, ["checkout", "-q", "-b", "tp-1-change"])
    File.write!(Path.join(seed, "github.txt"), "github\n")
    commit!(seed, "on origin")
    git!(seed, ["push", "-q", origin, "tp-1-change"])

    failing_merge = fn
      ["merge" | _args], _directory, _run_token -> {:error, "fatal: unable to write new index file"}
      args, directory, run_token -> Git.run(args, directory, run_token)
    end

    assert Prepare.run(spec, Keyword.put(options, :git_command, failing_merge)) ==
             {:error, "clone", "origin/tp-1-change could not be merged into tp-1-change: fatal: unable to write new index file"}

    assert notes(server) == []

    # A file not committed that the merge would overwrite leaves it out, as git says, and the file stays.
    File.write!(Path.join(workspace, "github.txt"), "the run's own\n")
    assert Prepare.run(spec, options) == :ok
    assert File.read!(Path.join(workspace, "github.txt")) == "the run's own\n"
    assert [note] = notes(server)
    assert note =~ "origin/tp-1-change was not merged into tp-1-change"
    assert note =~ "github.txt"

    # GitHub's branch begun again with no commit in common: git merges no such branch.
    File.rm!(Path.join(workspace, "github.txt"))
    git!(seed, ["checkout", "-q", "--orphan", "again"])
    commit!(seed, "begun again")
    git!(seed, ["push", "-q", "--force", origin, "again:tp-1-change"])
    assert {:error, "clone", unrelated} = Prepare.run(spec, options)
    assert unrelated =~ "origin/tp-1-change could not be merged into tp-1-change"
    assert unrelated =~ "unrelated histories"
  end

  test "saved work that cannot be put back stops the clone step, saying why", %{spec: spec, root: root, server: server} do
    saved = %{"branch" => "tp-1-change", "pieces" => [%{"name" => "commits.bundle", "sha256" => String.duplicate("0", 64)}]}
    options = [workspace: Path.join(root, "workspace"), run_token: fn -> @run_token end, report_buffer: server, saved_work_download: fn _name, path -> File.write(path, "x") end]

    assert {:error, "clone", "The saved work could not be put back: commits.bundle is not the piece saved: its SHA-256 differs"} =
             Prepare.run(Map.put(spec, "saved_work", saved), options)
  end

  test "a failing install command stops preparing at install, before prepare", %{spec: spec, workspace: workspace, server: server} do
    ran = start_recording()

    failing = fn
      "echo installed", _workspace, _timeout -> {:ok, {"boom", 1}}
      command, workspace, timeout -> recording_runner(ran).(command, workspace, timeout)
    end

    assert Prepare.run(spec, workspace: workspace, run_token: fn -> @run_token end, report_buffer: server, command_runner: failing) ==
             {:error, "install", "boom\n`echo installed` exited with status 1"}

    assert Agent.get(ran, & &1) == []
  end

  test "a command that times out or cannot start stops preparing at its box", %{spec: spec, workspace: workspace, server: server} do
    timing_out = fn _command, _workspace, _timeout -> {:timeout, "slow"} end

    assert Prepare.run(spec, workspace: workspace, report_buffer: server, command_runner: timing_out) ==
             {:error, "install", "slow\n`echo installed` had not ended after 30 minutes"}

    failing = fn _command, _workspace, _timeout -> {:error, :enoent} end

    assert Prepare.run(spec, workspace: workspace, report_buffer: server, command_runner: failing) ==
             {:error, "install", "`echo installed` could not run: no such file or directory"}
  end

  test "another checkout of the repository is prepared as the run's is, in no setup step, and the agent's runtimes stay", %{workspace: workspace, server: server} do
    ran = start_recording()
    {:ok, activate} = Agent.start_link(fn -> :never end)
    options = [report_buffer: server, command_runner: recording_runner(ran), activate_runtimes: fn _runtimes -> Agent.update(activate, fn _never -> :activated end) end]
    toolchain = Prepare.toolchain(manifest(install: ["pnpm install"], prepare: ["pnpm generate"], runtimes: %{"node" => "24"}))

    assert Prepare.prepare_checkout(toolchain, workspace, options) == :ok

    assert Agent.get(ran, & &1) == [
             "mise where node@24 >/dev/null 2>&1 || mise install node@24",
             "mise exec node@24 -- sh -c 'pnpm install'",
             "mise exec node@24 -- sh -c 'pnpm generate'"
           ]

    assert Agent.get(activate, & &1) == :never
    assert ReportBuffer.journal(server) == []
    assert Prepare.prepare_checkout(nil, workspace, options) == :ok

    failing = Keyword.put(options, :command_runner, fn _command, _workspace, _timeout -> {:ok, {"no such tool\n", 1}} end)
    assert {:error, "runtimes", "no such tool\n`mise where node@24" <> _how} = Prepare.prepare_checkout(toolchain, workspace, failing)
  end

  test "toolchain commands run through mise with the manifest's runtimes", %{spec: spec, workspace: workspace, server: server} do
    ran = start_recording()
    spec = Map.put(spec, "manifest", manifest(install: ["mix deps.get"], prepare: [], runtimes: %{"elixir" => "1.19", "erlang" => "28"}))

    activate = fn runtimes -> send(self(), {:activated, runtimes}) && :ok end

    assert Prepare.run(spec, workspace: workspace, report_buffer: server, command_runner: recording_runner(ran), activate_runtimes: activate) == :ok

    assert Agent.get(ran, & &1) == [
             "mise where elixir@1.19 >/dev/null 2>&1 && mise where erlang@28 >/dev/null 2>&1 || mise install elixir@1.19 erlang@28",
             "mise exec elixir@1.19 erlang@28 -- sh -c 'mix deps.get'"
           ]

    assert_received {:activated, %{"elixir" => "1.19", "erlang" => "28"}}
  end

  test "runtimes the agent's shell cannot be given fail the runtimes step", %{spec: spec, workspace: workspace, server: server} do
    ran = start_recording()
    spec = Map.put(spec, "manifest", manifest(install: ["echo installed"], prepare: [], runtimes: %{"elixir" => "1.19"}))
    activate = fn _runtimes -> {:error, "the agent's runtimes could not be written: eacces"} end

    assert Prepare.run(spec, workspace: workspace, report_buffer: server, command_runner: recording_runner(ran), activate_runtimes: activate) ==
             {:error, "runtimes", "the agent's runtimes could not be written: eacces"}
  end

  test "a runtime mise cannot install fails the runtimes step before any command runs", %{spec: spec, workspace: workspace, server: server} do
    spec = Map.put(spec, "manifest", manifest(install: ["touch installed.txt"], prepare: [], runtimes: %{"symphony-no-such-tool" => "0"}))

    assert {:error, "runtimes", _output} = Prepare.run(spec, workspace: workspace, report_buffer: server)
    refute File.exists?(Path.join(workspace, "installed.txt"))

    cannot_start = fn _command, _workspace, _timeout -> {:error, :enoent} end

    assert Prepare.run(spec, workspace: workspace, report_buffer: server, command_runner: cannot_start) ==
             {:error, "runtimes", "`mise where symphony-no-such-tool@0 >/dev/null 2>&1 || mise install symphony-no-such-tool@0` could not run: no such file or directory"}
  end

  test "the commands of the run, mise's install among them, see neither the run token nor the model credential",
       %{spec: spec, workspace: workspace, server: server} do
    fake_claude_token = "sk-ant-oat-test-not-a-real-token"
    previous = Map.new(~w(SYMPHONY_RUN_TOKEN CLAUDE_CODE_OAUTH_TOKEN), &{&1, System.get_env(&1)})
    on_exit(fn -> Enum.each(previous, fn {name, value} -> if value, do: System.put_env(name, value), else: System.delete_env(name) end) end)
    System.put_env(%{"SYMPHONY_RUN_TOKEN" => @run_token, "CLAUDE_CODE_OAUTH_TOKEN" => fake_claude_token})

    spec = Map.put(spec, "manifest", manifest(install: ["env > install-env.txt"], prepare: []))

    assert Prepare.run(spec, workspace: workspace, report_buffer: server) == :ok
    seen = File.read!(Path.join(workspace, "install-env.txt"))
    refute seen =~ @run_token
    refute seen =~ fake_claude_token
  end

  test "with no command runner given, a toolchain command runs in the workspace", %{spec: spec, workspace: workspace, server: server} do
    spec = Map.put(spec, "manifest", manifest(install: ["touch installed.txt"], prepare: ["exit 3"]))

    assert {:error, "prepare", _output} = Prepare.run(spec, workspace: workspace, report_buffer: server)
    assert File.exists?(Path.join(workspace, "installed.txt"))
  end

  test "a spec without a manifest toolchain runs no command", %{spec: spec, workspace: workspace, server: server} do
    ran = start_recording()
    assert Prepare.run(Map.put(spec, "manifest", nil), workspace: workspace, report_buffer: server, command_runner: recording_runner(ran)) == :ok
    assert Prepare.run(Map.put(spec, "manifest", %{"version" => 4}), workspace: workspace, report_buffer: server, command_runner: recording_runner(ran)) == :ok
    assert Agent.get(ran, & &1) == []
  end

  test "the run's command runner runs a command in its directory with the manifest's runtimes and its own env, as a setup step's" do
    test = self()

    run = fn command, directory, worker_host, env, timeout_ms ->
      send(test, {:ran, command, directory, worker_host, env, timeout_ms})
      {:ok, {"", 0}}
    end

    toolchain = Prepare.toolchain(manifest(install: [], prepare: [], runtimes: %{"elixir" => "1.19", "erlang" => "28"}))

    # No runtime added during the run: the default reads the ones of the run this test itself runs in.
    assert Prepare.command_runner(toolchain, run, fn -> %{} end).("mix test 'a b'", "/workspace/app", %{"A" => "1"}, 10) == {:ok, {"", 0}}
    assert_received {:ran, "mise exec elixir@1.19 erlang@28 -- sh -c 'mix test '\\''a b'\\'''", "/workspace/app", nil, %{"A" => "1"}, 10}

    assert Prepare.command_runner(nil, run, fn -> %{} end).("make", "/workspace", %{}, 10) == {:ok, {"", 0}}
    assert_received {:ran, "make", "/workspace", nil, %{}, 10}
  end

  test "the run's command runner reads the runtimes added during the run at each command, an added version winning" do
    test = self()
    {:ok, added} = Agent.start_link(fn -> %{} end)

    run = fn command, _directory, _host, _env, _timeout_ms ->
      send(test, {:ran, command})
      {:ok, {"", 0}}
    end

    toolchain = Prepare.toolchain(manifest(install: [], prepare: [], runtimes: %{"erlang" => "28", "node" => "22"}))
    runner = Prepare.command_runner(toolchain, run, fn -> Agent.get(added, & &1) end)

    runner.("make", "/w", %{}, 10)
    assert_received {:ran, "mise exec erlang@28 node@22 -- sh -c 'make'"}

    Agent.update(added, fn _none -> %{"python" => "3.12", "node" => "24"} end)
    runner.("make", "/w", %{}, 10)
    assert_received {:ran, "mise exec erlang@28 node@24 python@3.12 -- sh -c 'make'"}

    assert Prepare.in_runtimes("make", nil, %{"go" => "1.26"}) == "mise exec go@1.26 -- sh -c 'make'"
    assert Prepare.runtimes_of(toolchain) == %{"erlang" => "28", "node" => "22"}
    assert Prepare.runtimes_of(nil) == %{}
  end

  test "with no runner given, the run's command runner runs the command with the agent's environment and its own env", %{root: root} do
    assert {:ok, {"value", 0}} = Prepare.command_runner(nil).(~s(printf %s "$PREPARE_TEST_VARIABLE"), root, %{"PREPARE_TEST_VARIABLE" => "value"}, 10_000)
  end

  test "the default workspace is in the home folder" do
    assert Prepare.default_workspace() == Path.join(System.user_home!(), "workspace")
  end

  test "the default workspace is the folder the sandbox names, its volume on a Linux host" do
    previous = System.get_env("SYMPHONY_WORKSPACE")
    on_exit(fn -> if previous, do: System.put_env("SYMPHONY_WORKSPACE", previous), else: System.delete_env("SYMPHONY_WORKSPACE") end)

    System.put_env("SYMPHONY_WORKSPACE", "/work")
    assert Prepare.default_workspace() == "/work"

    System.put_env("SYMPHONY_WORKSPACE", "")
    assert Prepare.default_workspace() == Path.join(System.user_home!(), "workspace")
  end

  test "a pass's files go beside the clone, or in the home folder where the user may not write there" do
    root = Path.join(System.tmp_dir!(), "beside-workspace-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "work"))

    on_exit(fn ->
      File.chmod!(root, 0o755)
      File.rm_rf!(root)
    end)

    assert Prepare.beside_workspace(Path.join(root, "work"), "qa") == Path.join(root, "qa")
    File.chmod!(root, 0o555)
    assert Prepare.beside_workspace(Path.join(root, "work"), "qa") == Path.join(System.get_env("HOME"), "qa")
  end

  test "what an install reads differs once a dependency file is changed, added or gone, committed or not, and not for any other file", %{seed: seed, spec: spec} do
    {:ok, manifest} = RepoManifest.from_document(spec["manifest"])
    read = fn -> Prepare.dependency_files(manifest, seed) end
    File.write!(Path.join(seed, ".gitignore"), "deps/\n")
    File.write!(Path.join(seed, "mix.lock"), "one")
    commit!(seed, "lock")
    first = read.()
    assert Map.keys(first) == ["mix.lock"]

    File.mkdir_p!(Path.join(seed, "deps/jason"))
    File.write!(Path.join(seed, "deps/jason/mix.exs"), "a dependency's own")
    File.write!(Path.join(seed, "README.md"), "changed\n")
    assert read.() == first

    File.write!(Path.join(seed, "mix.lock"), "two")
    assert read.() != first
    File.write!(Path.join(seed, "mix.lock"), "one")
    assert read.() == first

    File.write!(Path.join(seed, "mix.exs"), "new")
    assert Map.keys(read.()) == ["mix.exs", "mix.lock"]
    File.rm!(Path.join(seed, "mix.lock"))
    assert Map.keys(read.()) == ["mix.exs"]
    assert Prepare.dependency_files(manifest, System.tmp_dir!()) == %{}
  end

  defp manifest(options) do
    toolchain =
      %{"host" => "linux", "install" => Enum.map(options[:install], &%{"run" => &1, "source" => "test"}), "prepare" => Enum.map(options[:prepare], &%{"run" => &1, "source" => "test"})}
      |> then(fn toolchain -> if runtimes = options[:runtimes], do: Map.put(toolchain, "runtimes", runtimes), else: toolchain end)

    %{"version" => 5, "status" => "mapped", "facts_hash" => "0000000000000000", "products" => [], "toolchain" => toolchain}
  end

  defp start_recording do
    {:ok, ran} = Agent.start_link(fn -> [] end)
    ran
  end

  defp recording_runner(ran) do
    fn command, _workspace, _timeout ->
      Agent.update(ran, &(&1 ++ [command]))
      {:ok, {"", 0}}
    end
  end

  defp commit!(directory, message) do
    git!(directory, ["add", "."])
    git!(directory, ["-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", message])
  end

  defp git!(directory, args) do
    {output, 0} = System.cmd("git", args, cd: directory, stderr_to_stdout: true)
    output
  end

  defp notes(server), do: for(%{"type" => "note", "payload" => %{"text" => text}} <- ReportBuffer.journal(server), do: text)
end
