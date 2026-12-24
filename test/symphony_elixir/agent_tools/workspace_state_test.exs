defmodule SymphonyElixir.AgentTools.WorkspaceStateTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentTools.WorkspaceState

  setup do
    workspace = Path.join(System.tmp_dir!(), "workspace-state-#{System.unique_integer([:positive])}")
    File.mkdir_p!(workspace)
    on_exit(fn -> File.rm_rf(workspace) end)
    git!(workspace, ["init", "-q"])
    File.write!(Path.join(workspace, "a.ex"), "one")
    commit!(workspace)
    %{workspace: workspace}
  end

  defp git!(folder, args) do
    {_out, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "protocol.file.allow=always" | args], cd: folder, stderr_to_stdout: true)
  end

  defp commit!(folder) do
    git!(folder, ["add", "-A"])
    git!(folder, ["commit", "-qm", "all"])
  end

  test "an edit of the same size and the same time as the commit before it is a change", ctx do
    file = Path.join(ctx.workspace, "a.ex")
    # The index, the committed file and the edited one all of one second, as an edit right after a commit is.
    # (A time of the change itself, which git also reads, cannot be set back: git is told to leave it out.)
    git!(ctx.workspace, ["config", "core.trustctime", "false"])
    second = System.os_time(:second) - 100
    File.touch!(file, second)
    git!(ctx.workspace, ["update-index", "--refresh"])
    File.touch!(Path.join(ctx.workspace, ".git/index"), second)
    before = WorkspaceState.read(ctx.workspace, 0)
    assert before == WorkspaceState.read(ctx.workspace, 0)

    File.write!(file, "two")
    File.touch!(file, second)
    assert WorkspaceState.read(ctx.workspace, 0) != before
  end

  test "a submodule with changes of its own leaves the state unknown; a clean one is its commit", ctx do
    library = ctx.workspace <> "-library"
    File.mkdir_p!(library)
    on_exit(fn -> File.rm_rf(library) end)
    git!(library, ["init", "-q"])
    File.write!(Path.join(library, "lib.ex"), "one")
    commit!(library)
    git!(ctx.workspace, ["submodule", "add", "-q", library, "deps/library"])
    commit!(ctx.workspace)

    checkout = Path.join(ctx.workspace, "deps/library")
    clean = WorkspaceState.read(ctx.workspace, 0)
    assert is_binary(clean)

    File.write!(Path.join(checkout, "lib.ex"), "two, edited")
    assert WorkspaceState.read(ctx.workspace, 0) == nil
    commit!(checkout)
    committed = WorkspaceState.read(ctx.workspace, 0)
    assert is_binary(committed) and committed != clean
    File.write!(Path.join(checkout, "new.ex"), "untracked")
    assert WorkspaceState.read(ctx.workspace, 0) == nil
  end

  test "the tree is HEAD's on a clean checkout, and an uncommitted edit or an untracked file each change it; an ignored file does not", ctx do
    {head_tree, 0} = System.cmd("git", ["rev-parse", "HEAD^{tree}"], cd: ctx.workspace)
    assert WorkspaceState.tree(ctx.workspace) == {:ok, String.trim(head_tree)}

    File.write!(Path.join(ctx.workspace, ".gitignore"), "out/\n")
    commit!(ctx.workspace)
    {:ok, clean} = WorkspaceState.tree(ctx.workspace)
    File.mkdir_p!(Path.join(ctx.workspace, "out"))
    File.write!(Path.join(ctx.workspace, "out/built.html"), "built")
    assert WorkspaceState.tree(ctx.workspace) == {:ok, clean}

    File.write!(Path.join(ctx.workspace, "a.ex"), "edited")
    {:ok, edited} = WorkspaceState.tree(ctx.workspace)
    assert edited != clean

    File.write!(Path.join(ctx.workspace, "new.ex"), "new")
    {:ok, untracked} = WorkspaceState.tree(ctx.workspace)
    assert untracked not in [clean, edited]
  end

  test "a folder inside a checkout, or none, has no tree", ctx do
    inside = Path.join(ctx.workspace, "sub")
    File.mkdir_p!(inside)
    assert {:error, "the workspace's tree could not be read: the folder is inside a checkout, not its root"} = WorkspaceState.tree(inside)
    assert WorkspaceState.read(inside, 0) == nil

    outside = Path.join(System.tmp_dir!(), "no-checkout-#{System.unique_integer([:positive])}")
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf(outside) end)
    assert {:error, "the workspace's tree could not be read: " <> _why} = WorkspaceState.tree(outside)
  end
end
