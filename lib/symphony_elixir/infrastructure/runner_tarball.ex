defmodule SymphonyElixir.Infrastructure.RunnerTarball do
  @moduledoc """
  Where Symphony finds the runner release it serves a host at `GET /agent/runner/:tree/:platform`,
  for every host kind: a Linux host mounts it read-only into a run's container, whose run image
  holds base tools only, and a macOS host starts it in a run's sandbox. A host reports the platform
  its sandboxes run (`capacity.platform`: a Docker host's daemon architecture), and a run on it needs
  that platform's tarball alone; the host caches it by tree and checks it against the digest
  `run.start` carries (`digest/2`). Only this build's runner tree
  (`SymphonyElixir.BuildInfo.runner_tree/0`) is served, the one its run specs name.

  `scripts/build-runner.sh <platform>` builds a platform's tarball into `_build/runner-dist/` of
  Symphony's source checkout (`RunnerRelease.source_dir/0`, the one the runner tree is read from); the release carries every platform's in its `priv/runner/`. The first folder that holds
  the tree's tarball answers. A folder configured under `:host_agent` `runner_dir` is the only one
  searched. A run whose host's platform Symphony holds no tarball for waits; from a checkout,
  Symphony builds it (`SymphonyElixir.Infrastructure.RunnerBuild`).
  """

  alias SymphonyElixir.BuildInfo
  alias SymphonyElixir.RemoteRuns.RunnerRelease

  @platforms %{linux: ~w(linux-amd64 linux-arm64), macos: ~w(darwin-arm64)}

  @platform_names %{"linux-amd64" => "Linux", "linux-arm64" => "Linux (ARM)", "darwin-arm64" => "macOS"}

  @type host_kind :: :linux | :macos

  @doc "The platforms served: Linux hosts', by Go's architecture names, then macOS hosts'."
  @spec platforms() :: [String.t()]
  def platforms, do: platforms(:linux) ++ platforms(:macos)

  @doc "The platforms a host of `host_kind` may run on."
  @spec platforms(host_kind()) :: [String.t()]
  def platforms(host_kind), do: Map.fetch!(@platforms, host_kind)

  @doc "`platform` in plain words, as a person reads it: Linux, Linux (ARM), macOS."
  @spec platform_name(String.t()) :: String.t()
  def platform_name(platform), do: Map.fetch!(@platform_names, platform)

  @doc "The tarball's file name for runner `tree` on `platform`, as `scripts/build-runner.sh` writes it."
  @spec file_name(String.t(), String.t()) :: String.t()
  def file_name(tree, platform), do: "symphony-runner-#{tree}-#{platform}.tar.gz"

  @doc "The tarball of runner `tree` for `platform`, or why there is none."
  @spec path(String.t() | nil, String.t()) :: {:ok, Path.t()} | {:error, :unknown_platform | :unknown_tree | :not_built}
  def path(tree, platform) do
    cond do
      platform not in platforms() -> {:error, :unknown_platform}
      tree != BuildInfo.runner_tree() -> {:error, :unknown_tree}
      true -> find(file_name(tree, platform))
    end
  end

  @doc """
  The SHA-256 of the tarball of runner `tree` for `platform`, lowercase hex: what `run.start`
  carries, and what the host checks the tarball it downloads against. `{:error, :not_built}` when
  Symphony does not hold it, which holds a run on that platform; also when there is no tree (no git
  checkout).
  """
  @spec digest(String.t() | nil, String.t()) ::
          {:ok, String.t()} | {:error, :unknown_platform | :unknown_tree | :not_built}
  def digest(tree, platform) do
    with {:ok, path} <- path(tree, platform), do: {:ok, read_digest(path, platform)}
  end

  # A tarball is tens of megabytes and every dispatch asks for its digest: it is read once per file,
  # and again when the file changes (a checkout's rebuild, a new tree). One term per platform, so a
  # checkout's new trees replace it rather than pile up.
  defp read_digest(path, platform) do
    %File.Stat{size: size, mtime: mtime} = File.stat!(path)
    key = {__MODULE__, :digest, platform}

    case :persistent_term.get(key, nil) do
      {^path, ^size, ^mtime, digest} ->
        digest

      _unread ->
        digest = path |> File.stream!(1_048_576) |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1)) |> :crypto.hash_final()
        hex = Base.encode16(digest, case: :lower)
        :persistent_term.put(key, {path, size, mtime, hex})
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
      nil -> [Path.join(List.to_string(:code.priv_dir(:symphony_elixir)), "runner"), Path.join(RunnerRelease.source_dir(), "_build/runner-dist")]
      configured -> [configured]
    end
  end
end
