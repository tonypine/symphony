defmodule SymphonyElixir.RemoteRuns.RunnerRelease do
  @moduledoc """
  The runner a remote run starts (`runner_tree` in the run spec): the git tree of Symphony's own
  source this engine was built from, which pins the runner to the engine that dispatched it.

  The tree is read when this module compiles; a build outside a git checkout has none. Publishing
  a runner per tree hash comes later; until then the tree only names the source.
  """

  @tree (try do
           case System.cmd("git", SymphonyElixir.GitConfigCommands.subcommand_args(["rev-parse", "HEAD^{tree}"]), cd: Path.expand("../../..", __DIR__), stderr_to_stdout: true) do
             {output, 0} -> String.trim(output)
             _failed -> nil
           end
         rescue
           _no_git -> nil
         end)

  @doc "The git tree hash of the source this engine was built from, nil when it was built outside git."
  @spec current_tree() :: String.t() | nil
  def current_tree, do: @tree
end
