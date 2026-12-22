defmodule SymphonyElixir.Infrastructure.AgentBinary do
  @moduledoc """
  Where Symphony finds the host agent's binary it serves at `GET /agent/binary/:arch`, the one a
  host downloads: cloud-init on a Linux machine asks by its Debian architecture (`amd64`, `arm64`),
  a macOS host by `darwin-arm64`, a Windows machine's installer by `windows-amd64`. `make host-agent` cross-compiles them into `host_agent/dist/` (a
  checkout, the QA server); the release carries them in its `priv/host_agent/`. The first that holds
  the architecture's binary answers. A folder configured under `:host_agent` `binary_dir` is the
  only one searched. The tests search a folder of their own in place of both (`:agent_build_dirs`), so a build on this
  machine's disk changes none of them.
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

  @doc """
  The SHA-256 of the binary for `arch` (lowercase hex), or why there is none: the Windows installer
  compares it with the running agent's own (`agent_digest` on its status page) and installs this one
  when they differ. A file is hashed once and its digest kept until its size, modification time or
  inode changes (a new build put in place), since the installer asks at every read.
  """
  @spec sha256(String.t()) :: {:ok, String.t()} | {:error, :unknown_arch | :not_built}
  def sha256(arch), do: arch |> path() |> digest()

  @doc "The SHA-256 of the Windows installer's program, without the address served after it, kept as `sha256/1` keeps one."
  @spec installer_sha256() :: {:ok, String.t()} | {:error, :unknown_arch | :not_built}
  def installer_sha256, do: digest(installer_path())

  defp digest(found) do
    with {:ok, path} <- found,
         {:ok, %File.Stat{size: size, mtime: mtime, inode: inode}} <- File.stat(path, time: :posix) do
      {:ok, kept_digest(path, {size, mtime, inode})}
    else
      # A file gone since it was found (a build being replaced) is not built.
      {:error, reason} -> {:error, if(reason == :unknown_arch, do: :unknown_arch, else: :not_built)}
    end
  end

  defp kept_digest(path, version) do
    key = {__MODULE__, :sha256, path}

    case :persistent_term.get(key, nil) do
      {^version, digest} ->
        digest

      _other ->
        digest = hash(path)
        :persistent_term.put(key, {version, digest})
        digest
    end
  end

  defp hash(path) do
    path
    |> File.stream!(65_536)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  @installer "symphony-agent-installer-windows-amd64.exe"
  # Ends the installer Symphony serves: the agent channel's address, its length (4 bytes, big
  # endian) and this marker, which the installer reads from its own file.
  @address_marker "SYMPHONY-ADDRESS"
  # Ends the block before the address when Symphony serves hosts under its own CA: the CA's PEM, its
  # length (4 bytes, big endian) and this marker.
  @ca_marker "SYMPHONY-CA"

  @doc "The binary for `arch`, or why there is none."
  @spec path(String.t()) :: {:ok, Path.t()} | {:error, :unknown_arch | :not_built}
  def path(arch) do
    case Map.fetch(@files, arch) do
      {:ok, name} -> find(name)
      :error -> {:error, :unknown_arch}
    end
  end

  @doc """
  The Windows installer (`host_agent/cmd/symphony-agent-installer`, built by
  `scripts/build-agent-installer.sh`), or `:not_built`. It is served with Symphony's address after
  it (`installer_with_address/2`).
  """
  @spec installer_path() :: {:ok, Path.t()} | {:error, :not_built}
  def installer_path, do: find(@installer)

  @doc """
  The installer at `path` with `agent_url` after it: the address, its length in 4 bytes (big
  endian) and the marker `#{@address_marker}`. Windows runs the program and ignores what follows it;
  the installer reads the address from there. The address is no secret. When hosts reach Symphony
  under its own certificate authority (`ca_pem`, `SymphonyElixir.Infrastructure.HostsListener.ca_pem_for/2`),
  the CA comes before the address the same way, ended by `#{@ca_marker}`: the installer's calls and
  the agent it installs trust it. The CA is no secret either.
  """
  @spec installer_with_address(Path.t(), String.t(), String.t() | nil) :: binary()
  def installer_with_address(path, agent_url, ca_pem \\ nil) when is_binary(agent_url),
    do: File.read!(path) <> ca_block(ca_pem) <> agent_url <> <<byte_size(agent_url)::32-big>> <> @address_marker

  defp ca_block(nil), do: ""
  defp ca_block(ca_pem), do: ca_pem <> <<byte_size(ca_pem)::32-big>> <> @ca_marker

  defp find(name) do
    case Enum.find(Enum.map(folders(), &Path.join(&1, name)), &File.regular?/1) do
      nil -> {:error, :not_built}
      found -> {:ok, found}
    end
  end

  defp folders do
    case Application.get_env(:symphony_elixir, :host_agent, [])[:binary_dir] do
      nil -> Application.get_env(:symphony_elixir, :agent_build_dirs) || build_dirs()
      configured -> [configured]
    end
  end

  @doc "Where the builds are put: the release's `priv/host_agent/`, then a checkout's `host_agent/dist/`."
  @spec build_dirs() :: [Path.t()]
  def build_dirs, do: [Path.join(List.to_string(:code.priv_dir(:symphony_elixir)), "host_agent"), Path.join(File.cwd!(), "host_agent/dist")]
end
