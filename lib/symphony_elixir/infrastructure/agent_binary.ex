defmodule SymphonyElixir.Infrastructure.AgentBinary do
  @moduledoc """
  Where Symphony finds the host agent's binary it serves at `GET /agent/binary/:arch`, the one
  cloud-init downloads. `make host-agent` cross-compiles it into `host_agent/dist/` (a checkout, the
  QA server); the release carries it in its `priv/host_agent/`. The first that holds the
  architecture's binary answers. A folder configured under `:host_agent` `binary_dir` is the only one
  searched.
  """

  @arches ~w(amd64 arm64)

  @doc "The architectures served: Debian's names, as `dpkg --print-architecture` prints them."
  @spec arches() :: [String.t()]
  def arches, do: @arches

  @doc "The binary for `arch`, or why there is none."
  @spec path(String.t()) :: {:ok, Path.t()} | {:error, :unknown_arch | :not_built}
  def path(arch) when arch in @arches do
    name = "symphony-agent-linux-#{arch}"

    case Enum.find(Enum.map(folders(), &Path.join(&1, name)), &File.regular?/1) do
      nil -> {:error, :not_built}
      found -> {:ok, found}
    end
  end

  def path(_arch), do: {:error, :unknown_arch}

  defp folders do
    case Application.get_env(:symphony_elixir, :host_agent, [])[:binary_dir] do
      nil -> [Path.join(List.to_string(:code.priv_dir(:symphony_elixir)), "host_agent"), Path.join(File.cwd!(), "host_agent/dist")]
      configured -> [configured]
    end
  end
end
