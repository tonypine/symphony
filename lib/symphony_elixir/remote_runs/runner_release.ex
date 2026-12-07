defmodule SymphonyElixir.RemoteRuns.RunnerRelease do
  @moduledoc """
  The runner a remote run starts (`runner_tree` in the run spec): the git tree of Symphony's own
  source this engine runs from, which pins the runner to the engine that dispatched it.

  The tree is read from the source at each dispatch, never at compile time, so a commit never
  leaves it stale; an engine with no git checkout of its source has none. Publishing a runner per
  tree hash comes later; until then the tree only names the source.
  """

  alias SymphonyElixir.GitConfigCommands

  @source_dir Path.expand("../../..", __DIR__)

  @doc """
  The git tree hash of `source_dir`'s `HEAD` (Symphony's own source by default), nil when it is no
  git checkout.
  """
  @spec current_tree(Path.t()) :: String.t() | nil
  def current_tree(source_dir \\ @source_dir) do
    with true <- File.dir?(source_dir),
         {output, 0} <- System.cmd("git", ["-C", source_dir | GitConfigCommands.subcommand_args(["rev-parse", "HEAD^{tree}"])], stderr_to_stdout: true) do
      String.trim(output)
    else
      _none -> nil
    end
  end
end
