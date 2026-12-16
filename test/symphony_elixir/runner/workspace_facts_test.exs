defmodule SymphonyElixir.Runner.WorkspaceFactsTest do
  # The sandbox's clone as a remote run leaves it (SymphonyElixir.Runner.WorkspaceFacts): a failed or
  # passed run's uncommitted work is committed and pushed, a stopped run's committed only, and the
  # facts Symphony decides from are read after.
  use ExUnit.Case, async: true

  alias SymphonyElixir.Runner.WorkspaceFacts

  setup do
    root = Path.join(System.tmp_dir!(), "workspace-facts-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    origin = Path.join(root, "origin.git")
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(workspace)
    git!(root, ["init", "-q", "--bare", "-b", "main", origin])
    git!(workspace, ["init", "-q", "-b", "main"])
    git!(workspace, ["remote", "add", "origin", origin])
    commit_file!(workspace, "README.md", "base\n")
    git!(workspace, ["push", "-q", "origin", "main"])
    git!(workspace, ["fetch", "-q", "origin"])
    git!(workspace, ["checkout", "-q", "-b", "tp-1-change"])
    git!(workspace, ["push", "-q", "-u", "origin", "tp-1-change"])
    start_head = head!(workspace)

    clone = %{workspace: workspace, branch: "tp-1-change", base_branch: "main", run_token: nil}
    %{workspace: workspace, origin: origin, start_head: start_head, clone: clone}
  end

  test "a passed run's pushed head is read as it is; what it left uncommitted is committed and pushed", %{clone: clone, start_head: start_head, workspace: workspace, origin: origin} do
    commit_file!(workspace, "a.txt", "a\n")
    git!(workspace, ["push", "-q", "origin", "tp-1-change"])
    handed_off = head!(workspace)

    assert %{clean: true, unpushed_commits: 0, head: ^handed_off, pushed_head: ^handed_off} = WorkspaceFacts.leave(clone, "passed", start_head)

    File.write!(Path.join(workspace, "loose.txt"), "loose\n")
    facts = WorkspaceFacts.leave(clone, "passed", start_head)

    assert %{clean: true, unpushed_commits: 0, took_base: false} = facts
    assert facts.head != handed_off and facts.pushed_head == facts.head
    assert origin |> git!(["rev-parse", "refs/heads/tp-1-change"]) |> String.trim() == facts.head
  end

  test "a failed run's work is committed and pushed, so it is never only in the sandbox", %{clone: clone, start_head: start_head, workspace: workspace, origin: origin} do
    File.write!(Path.join(workspace, "half.txt"), "half\n")

    facts = WorkspaceFacts.leave(clone, "failed", start_head)

    assert %{clean: true, unpushed_commits: 0, took_base: false} = facts
    assert facts.head != start_head
    assert facts.pushed_head == facts.head
    assert origin |> git!(["rev-parse", "refs/heads/tp-1-change"]) |> String.trim() == facts.head
    assert workspace |> git!(["log", "-1", "--format=%s"]) |> String.trim() == "WIP: parked by Symphony"
  end

  test "the evidence a QA pass left in the clone is never the ticket's work: no commit takes it and the run's head is the one it pushed (SY-46)", context do
    %{clone: clone, start_head: start_head, workspace: workspace} = context
    exclude = Path.join(workspace, ".git/info/exclude")
    File.write!(exclude, "*.local")
    File.mkdir_p!(Path.join(workspace, "qa-evidence"))
    File.write!(Path.join(workspace, "qa-evidence/page-1.png"), "a picture")

    assert WorkspaceFacts.ignore_evidence(workspace) == :ok
    assert WorkspaceFacts.ignore_evidence(workspace) == :ok
    assert File.read!(exclude) == "*.local\n/qa-evidence/\n"

    for outcome <- ["passed", "failed", "stopped"] do
      assert %{clean: true, unpushed_commits: 0, head: ^start_head} = WorkspaceFacts.leave(clone, outcome, start_head)
    end

    # The next pass clears it, but for a file the repository tracks, whose removal a run would commit.
    File.write!(Path.join(workspace, "qa-evidence/README.md"), "kept")
    git!(workspace, ["add", "-f", "qa-evidence/README.md"])
    git!(workspace, ["-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-qm", "a tracked file"])
    assert WorkspaceFacts.clear_evidence(workspace) == :ok
    assert File.ls!(Path.join(workspace, "qa-evidence")) == ["README.md"]
    assert git!(workspace, ["status", "--porcelain"]) == ""
    git!(workspace, ["reset", "-q", "--hard", start_head])

    File.rm_rf!(Path.join(workspace, ".git/info"))
    assert WorkspaceFacts.ignore_evidence(workspace) == :ok
    assert File.read!(exclude) == "/qa-evidence/\n"

    # A clone whose git can't be told is logged with why, as its evidence can then be committed.
    File.rm_rf!(Path.join(workspace, ".git/info"))
    File.write!(Path.join(workspace, ".git/info"), "")
    log = ExUnit.CaptureLog.capture_log(fn -> assert WorkspaceFacts.ignore_evidence(workspace) == :ok end)
    assert log =~ "is not ignored by git" and log =~ ":enotdir"

    log = ExUnit.CaptureLog.capture_log(fn -> assert WorkspaceFacts.clear_evidence(Path.dirname(workspace)) == :ok end)
    assert log =~ "could not be cleared"
  end

  test "a stopped run's work is committed in the sandbox only", %{clone: clone, start_head: start_head, workspace: workspace} do
    File.write!(Path.join(workspace, "half.txt"), "half\n")

    facts = WorkspaceFacts.leave(clone, "stopped", start_head)

    assert %{clean: true, unpushed_commits: 1, pushed_head: ^start_head} = facts
    assert facts.head != start_head
  end

  test "a push the remote refuses leaves the commit in the sandbox and says it is not pushed", %{clone: clone, start_head: start_head, workspace: workspace} do
    git!(workspace, ["remote", "set-url", "origin", Path.join(workspace, "missing.git")])
    File.write!(Path.join(workspace, "half.txt"), "half\n")

    facts = WorkspaceFacts.leave(clone, "failed", start_head)

    assert %{clean: true, unpushed_commits: 1, pushed_head: ^start_head} = facts
  end

  test "a head that moved only by merging the base in took the base", %{clone: clone, start_head: start_head, workspace: workspace} do
    git!(workspace, ["checkout", "-q", "main"])
    commit_file!(workspace, "base.txt", "newer base\n")
    git!(workspace, ["push", "-q", "origin", "main"])
    git!(workspace, ["checkout", "-q", "tp-1-change"])
    git!(workspace, ["fetch", "-q", "origin"])
    git!(workspace, ["-c", "user.email=t@example.com", "-c", "user.name=T", "merge", "-q", "--no-edit", "origin/main"])

    assert %{took_base: true, clean: true} = WorkspaceFacts.leave(clone, "passed", start_head)
  end

  test "a clone that can't be read gives what is known: no heads, not clean, nothing counted" do
    missing = Path.join(System.tmp_dir!(), "no-such-clone-#{System.unique_integer([:positive])}")

    for branch <- ["b", nil] do
      clone = %{workspace: missing, branch: branch, base_branch: "main", run_token: nil}

      assert WorkspaceFacts.leave(clone, "failed", nil) == %{clean: false, unpushed_commits: 0, took_base: false}
    end
  end

  defp commit_file!(workspace, name, content) do
    File.write!(Path.join(workspace, name), content)
    git!(workspace, ["add", "."])
    git!(workspace, ["-c", "user.email=t@example.com", "-c", "user.name=T", "commit", "-q", "-m", name])
  end

  defp head!(workspace), do: workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()

  defp git!(directory, args) do
    {output, 0} = System.cmd("git", args, cd: directory, stderr_to_stdout: true)
    output
  end
end
