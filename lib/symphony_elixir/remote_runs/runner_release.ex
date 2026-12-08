defmodule SymphonyElixir.RemoteRuns.RunnerRelease do
  @moduledoc """
  The runner tree of an engine run from a checkout of Symphony's own source: the git tree of its
  `HEAD`, which pins the runner to the engine that dispatched it. A released engine records the
  tree it was built from instead; `SymphonyElixir.BuildInfo.runner_tree/0` is the one answer
  dispatch asks, and falls back to this one.

  The tree is read from the source each time, never at compile time, so a commit never leaves it
  stale; an engine with no git checkout of its source has none.
  """

  alias SymphonyElixir.GitConfigCommands

  @source_dir Path.expand("../../..", __DIR__)

  @doc """
  Symphony's own source folder, the checkout the runner tree is read from: where a runner is built
  (`SymphonyElixir.Infrastructure.RunnerBuild`) and its tarball found (`_build/runner-dist`).
  """
  @spec source_dir() :: Path.t()
  def source_dir, do: @source_dir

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

  @doc """
  The git tree hash of the folder at `path` in `source_dir`'s `HEAD` (Symphony's own source by
  default), such as a UI adapter's folder (`adapters/web-playwright`); nil when the folder is not
  in `HEAD` or `source_dir` is no git checkout.
  """
  @spec folder_tree(String.t(), Path.t()) :: String.t() | nil
  def folder_tree(path, source_dir \\ @source_dir) do
    with true <- File.dir?(source_dir),
         {output, 0} <- System.cmd("git", ["-C", source_dir | GitConfigCommands.subcommand_args(["ls-tree", "-d", "HEAD", "--", path])], stderr_to_stdout: true),
         [_mode, "tree", tree, ^path] <- String.split(output, ~r/\s+/, trim: true) do
      tree
    else
      _none -> nil
    end
  end
end
