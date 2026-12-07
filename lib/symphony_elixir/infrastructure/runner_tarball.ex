defmodule SymphonyElixir.Infrastructure.RunnerTarball do
  @moduledoc """
  Where Symphony finds the runner release it serves a macOS host at `GET /agent/runner/:tree/:arch`:
  the host copies it into a run's sandbox, where a Linux host's run image already holds it. Only
  this build's runner tree (`SymphonyElixir.BuildInfo.runner_tree/0`) is served, the one its run
  specs name. `scripts/build-runner.sh darwin-arm64` builds it into `_build/runner-dist/` (a
  checkout); the release carries it in its `priv/runner/`. The first that holds the tree's tarball
  answers. A folder configured under `:host_agent` `runner_dir` is the only one searched.
  """

  alias SymphonyElixir.BuildInfo

  @arches ~w(darwin-arm64)

  @doc "The architectures served: macOS hosts'. A Linux host runs the runner of its run image."
  @spec arches() :: [String.t()]
  def arches, do: @arches

  @doc "The tarball's file name for runner `tree` on `arch`, as `scripts/build-runner.sh` writes it."
  @spec file_name(String.t(), String.t()) :: String.t()
  def file_name(tree, arch), do: "symphony-runner-#{tree}-#{arch}.tar.gz"

  @doc "The tarball of runner `tree` for `arch`, or why there is none."
  @spec path(String.t(), String.t()) :: {:ok, Path.t()} | {:error, :unknown_arch | :unknown_tree | :not_built}
  def path(tree, arch) do
    cond do
      arch not in @arches -> {:error, :unknown_arch}
      tree != BuildInfo.runner_tree() -> {:error, :unknown_tree}
      true -> find(file_name(tree, arch))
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
