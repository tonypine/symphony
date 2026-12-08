defmodule SymphonyElixir.Infrastructure.RunnerTarball do
  @moduledoc """
  Where Symphony finds the runner release it serves a host at `GET /agent/runner/:tree/:arch`, for
  every host kind: a Linux host mounts it read-only into a run's container, whose run image holds
  base tools only, and a macOS host starts it in a run's sandbox. Each host caches it by tree and
  checks it against the digest `run.start` carries (`digests/2`). Only this build's runner tree
  (`SymphonyElixir.BuildInfo.runner_tree/0`) is served, the one its run specs name.

  `scripts/build-runner.sh <platform>` builds a platform's tarball into `_build/runner-dist/` (a
  checkout); the release carries every platform's in its `priv/runner/`. The first folder that holds
  the tree's tarball answers. A folder configured under `:host_agent` `runner_dir` is the only one
  searched. A run whose host kind's platforms are not all held waits (`missing_platforms/2`).
  """

  alias SymphonyElixir.BuildInfo

  @platforms %{linux: ~w(linux-amd64 linux-arm64), macos: ~w(darwin-arm64)}

  @type host_kind :: :linux | :macos

  @doc "The platforms served: Linux hosts', by Go's architecture names, then macOS hosts'."
  @spec platforms() :: [String.t()]
  def platforms, do: platforms(:linux) ++ platforms(:macos)

  @doc "The platforms a host of `host_kind` may run on: the tarballs a run of that kind needs."
  @spec platforms(host_kind()) :: [String.t()]
  def platforms(host_kind), do: Map.fetch!(@platforms, host_kind)

  @doc "The tarball's file name for runner `tree` on `platform`, as `scripts/build-runner.sh` writes it."
  @spec file_name(String.t(), String.t()) :: String.t()
  def file_name(tree, platform), do: "symphony-runner-#{tree}-#{platform}.tar.gz"

  @doc "The tarball of runner `tree` for `platform`, or why there is none."
  @spec path(String.t(), String.t()) :: {:ok, Path.t()} | {:error, :unknown_arch | :unknown_tree | :not_built}
  def path(tree, platform) do
    cond do
      platform not in platforms() -> {:error, :unknown_arch}
      tree != BuildInfo.runner_tree() -> {:error, :unknown_tree}
      true -> find(file_name(tree, platform))
    end
  end

  @doc """
  The platforms of `host_kind` whose tarball of runner `tree` Symphony does not hold: a run of that
  kind waits until it holds them all. Every platform when there is no tree (no git checkout).
  """
  @spec missing_platforms(String.t() | nil, host_kind()) :: [String.t()]
  def missing_platforms(tree, host_kind) do
    platforms = platforms(host_kind)
    if is_binary(tree), do: Enum.reject(platforms, &match?({:ok, _path}, path(tree, &1))), else: platforms
  end

  @doc """
  The SHA-256 of each tarball of runner `tree` for `host_kind`'s platforms, lowercase hex by
  platform: what `run.start` carries, and what the host checks the tarball it downloads against.
  `{:error, {:not_built, platforms}}` names the platforms Symphony does not hold.
  """
  @spec digests(String.t() | nil, host_kind()) ::
          {:ok, %{String.t() => String.t()}} | {:error, {:not_built, [String.t()]}}
  def digests(tree, host_kind) do
    case missing_platforms(tree, host_kind) do
      [] -> {:ok, Map.new(platforms(host_kind), &{&1, digest(tree, &1)})}
      missing -> {:error, {:not_built, missing}}
    end
  end

  # A tarball is tens of megabytes and every dispatch asks for its digest: it is read once per file,
  # and again when the file changes (a checkout's rebuild).
  defp digest(tree, platform) do
    {:ok, path} = path(tree, platform)
    %File.Stat{size: size, mtime: mtime} = File.stat!(path)
    key = {__MODULE__, :digest, path}

    case :persistent_term.get(key, nil) do
      {^size, ^mtime, digest} ->
        digest

      _unread ->
        digest = path |> File.stream!(1_048_576) |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1)) |> :crypto.hash_final()
        hex = Base.encode16(digest, case: :lower)
        :persistent_term.put(key, {size, mtime, hex})
        hex
    end
  end

  defp find(name) do
    case Enum.find(Enum.map(folders(), &Path.join(&1, name)), &File.regular?/1) do
      nil -> {:error, :not_built}
      found -> {:ok, found}
    end
  end

  defp folders do
    case Application.get_env(:symphony_elixir, :host_agent, [])[:runner_dir] do
      nil -> [Path.join(List.to_string(:code.priv_dir(:symphony_elixir)), "runner"), Path.join(File.cwd!(), "_build/runner-dist")]
      configured -> [configured]
    end
  end
end
