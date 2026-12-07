defmodule SymphonyElixir.RemoteRuns.RunnerReleaseTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RemoteRuns.RunnerRelease

  test "the runner tree is the git tree of the source the engine runs from, read now" do
    {tree, 0} = System.cmd("git", ["rev-parse", "HEAD^{tree}"], stderr_to_stdout: true)

    assert RunnerRelease.current_tree() == String.trim(tree)
    assert RunnerRelease.current_tree() =~ ~r/\A[0-9a-f]{40}\z/
  end

  test "a source that is no git checkout, or no folder at all, has no tree" do
    # Outside the repository: a folder under it would read the repository's tree.
    tmp_dir = Path.join(System.tmp_dir!(), "symphony-runner-release-#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp_dir)
    on_exit(fn -> File.rm_rf(tmp_dir) end)

    assert RunnerRelease.current_tree(tmp_dir) == nil
    assert RunnerRelease.current_tree(Path.join(tmp_dir, "missing")) == nil
  end
end
