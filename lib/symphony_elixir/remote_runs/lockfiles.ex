defmodule SymphonyElixir.RemoteRuns.Lockfiles do
  @moduledoc """
  The dependency caches a remote run's sandbox mounts (`caches` in `run.start`): one per lockfile
  the repository's installs read, keyed by the SHA-256 of its content at the run's base commit, so
  a host shares a cache between the runs whose lockfile is the same.

  The manifest names no lockfile itself. A toolchain's `install` steps run in their `dir` (the
  repository's root by default), and a lockfile there is one of the package managers' own names
  (`@names`). A toolchain with no install step has no cache.
  """

  alias SymphonyElixir.{GitConfigCommands, RepoManifest}

  @names ~w(pnpm-lock.yaml package-lock.json yarn.lock bun.lockb bun.lock mix.lock Cargo.lock go.sum Gemfile.lock poetry.lock uv.lock Pipfile.lock composer.lock Package.resolved Podfile.lock gradle.lockfile)

  @type cache :: %{path: String.t(), sha256: String.t()}

  @doc "The lockfile names a cache is kept for."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc """
  The caches of `manifest`'s installs, read from `commit` in the clone at `clone_path`: each
  lockfile's path from the repository's root and its content's SHA-256, sorted by path. `[]` when
  the installs run where no lockfile is.
  """
  @spec caches(Path.t(), String.t(), RepoManifest.t()) :: [cache()]
  def caches(clone_path, commit, %RepoManifest{toolchains: toolchains}) do
    toolchains
    |> Enum.flat_map(& &1.install)
    |> Enum.map(&install_dir/1)
    |> Enum.uniq()
    |> Enum.flat_map(&lockfiles(clone_path, commit, &1))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map(&%{path: &1, sha256: sha256(clone_path, commit, &1)})
  end

  defp install_dir(step) do
    case step["dir"] do
      dir when is_binary(dir) and dir not in ["", "."] -> String.trim_trailing(dir, "/") <> "/"
      _root -> ""
    end
  end

  # The lockfiles among the files `dir` holds at `commit`.
  defp lockfiles(clone_path, commit, dir) do
    pathspec = if dir == "", do: [], else: ["--", dir]

    case git(clone_path, ["ls-tree", "--name-only", commit | pathspec]) do
      {:ok, output} -> output |> String.split("\n", trim: true) |> Enum.filter(&(Path.basename(&1) in @names))
      :error -> []
    end
  end

  defp sha256(clone_path, commit, path) do
    {:ok, content} = git(clone_path, ["show", "#{commit}:#{path}"])
    :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)
  end

  defp git(clone_path, args) do
    case System.cmd("git", ["-C", clone_path | GitConfigCommands.subcommand_args(args)], stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      _failed -> :error
    end
  end
end
