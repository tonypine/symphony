defmodule SymphonyElixir.RemoteRuns.RunnerReleaseTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RemoteRuns.RunnerRelease

  test "the runner tree is the git tree of the source this engine was built from" do
    {tree, 0} = System.cmd("git", ["rev-parse", "HEAD^{tree}"], stderr_to_stdout: true)

    assert RunnerRelease.current_tree() == String.trim(tree)
  end
end
