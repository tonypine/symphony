defmodule SymphonyElixir.Infrastructure.AgentBinary do
  @moduledoc """
  Where Symphony finds the host agent's binary it serves at `GET /agent/binary/:arch`, the one a
  host downloads: cloud-init on a Linux machine asks by its Debian architecture (`amd64`, `arm64`),
  a macOS host by `darwin-arm64`, a Windows machine's installer by `windows-amd64`. `make host-agent` cross-compiles them into `host_agent/dist/` (a
  checkout, the QA server); the release carries them in its `priv/host_agent/`. The first that holds
  the architecture's binary answers. A folder configured under `:host_agent` `binary_dir` is the
  only one searched.
  """

  @files %{
    "amd64" => "symphony-agent-linux-amd64",
    "arm64" => "symphony-agent-linux-arm64",
    "darwin-arm64" => "symphony-agent-darwin-arm64",
    "windows-amd64" => "symphony-agent-windows-amd64.exe"
  }

  @doc "The architectures served: Linux's by Debian's names, as `dpkg --print-architecture` prints them, then macOS's and Windows'."
  @spec arches() :: [String.t()]
  def arches, do: ~w(amd64 arm64 darwin-arm64 windows-amd64)

  @doc "The binary for `arch`, or why there is none."
  @spec path(String.t()) :: {:ok, Path.t()} | {:error, :unknown_arch | :not_built}
  def path(arch) do
    case Map.fetch(@files, arch) do
      {:ok, name} -> find(name)
      :error -> {:error, :unknown_arch}
    end
  end

  defp find(name) do
    case Enum.find(Enum.map(folders(), &Path.join(&1, name)), &File.regular?/1) do
      nil -> {:error, :not_built}
      found -> {:ok, found}
    end
  end

  defp folders do
    case Application.get_env(:symphony_elixir, :host_agent, [])[:binary_dir] do
      nil -> [Path.join(List.to_string(:code.priv_dir(:symphony_elixir)), "host_agent"), Path.join(File.cwd!(), "host_agent/dist")]
      configured -> [configured]
    end
  end
end
