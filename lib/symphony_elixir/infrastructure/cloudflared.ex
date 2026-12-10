defmodule SymphonyElixir.Infrastructure.Cloudflared do
  @moduledoc """
  The `cloudflared` Symphony runs its Cloudflare tunnels with (`SymphonyElixir.Infrastructure.Tunnels`):
  one version, pinned here, which Symphony gets itself from Cloudflare's releases on GitHub
  (`https://github.com/cloudflare/cloudflared/releases/download/<version>/<asset>`) and keeps in its
  own state folder (`<state root>/tools/cloudflared-<version>/cloudflared`). A `cloudflared` on the
  PATH or from Homebrew is never used, so the version that runs is always the one pinned.

  Each platform's binary is checked against its SHA-256 below before it is kept: Cloudflare publishes
  them in the release's notes, the digest of the binary itself (for macOS, the one inside the
  `.tgz`). An upgrade changes the version and the four digests together, read from those notes.

  `install/1` answers the binary's path, downloading it first when the folder lacks it or holds
  another file; folders of other versions are removed then. Each failure is one line.
  """

  require Logger

  alias SymphonyElixir.Paths

  @version "2026.12.0"
  @releases_url "https://github.com/cloudflare/cloudflared/releases/download"
  @timeout_ms 120_000

  # Keyed by the platforms Symphony names machines by: the asset, and the SHA-256 of the binary.
  @assets %{
    "darwin-arm64" => {"cloudflared-darwin-arm64.tgz", "95b34a85e06aa1d11e3b62fc305fa41078f33db0774f9c6ef5a298f52b1ba9dc"},
    "darwin-amd64" => {"cloudflared-darwin-amd64.tgz", "0a36e20797f48bf8db09baa95a99a5f1293ebdc027b46ad9bc82b3166e0d791b"},
    "linux-amd64" => {"cloudflared-linux-amd64", "55a73f40dfac9bee4a3bde83d8e8ff9364ba35816c4921adca949dc4fb9ba3ef"},
    "linux-arm64" => {"cloudflared-linux-arm64", "113022beb797eb4bb1fa4a32f451aac7ea013dbfad1a55ee22b59c424bf2d373"}
  }

  @doc "The pinned version."
  @spec version() :: String.t()
  def version, do: @version

  @doc "The pinned asset of each platform: its file name in the release, and the SHA-256 of the binary."
  @spec assets() :: %{String.t() => {String.t(), String.t()}}
  def assets, do: @assets

  @doc """
  The platform of the machine Symphony runs on (`darwin-arm64`, `linux-amd64`, …), from
  `system_architecture` (`aarch64-apple-darwin24.1.0`), or the architecture itself when it is none
  Symphony knows.
  """
  @spec platform(String.t()) :: String.t()
  def platform(architecture \\ to_string(:erlang.system_info(:system_architecture))) do
    [cpu | rest] = String.split(architecture, "-")
    os = Enum.find(["darwin", "linux"], &Enum.any?(rest, fn part -> String.starts_with?(part, &1) end))
    arch = %{"aarch64" => "arm64", "arm64" => "arm64", "x86_64" => "amd64", "amd64" => "amd64"}[cpu]
    if os && arch, do: "#{os}-#{arch}", else: architecture
  end

  @doc "Where the pinned binary is kept, under `root` (Symphony's state folder)."
  @spec path(Path.t()) :: Path.t()
  def path(root \\ Paths.state_root()), do: Path.join([tools_dir(root), "cloudflared-#{@version}", "cloudflared"])

  @doc """
  The pinned binary's path, downloaded and checked first when it isn't in place (or another file
  is); `getting` is called before a download starts, so the address can show it. `opts`: `:root`
  (the state folder), `:platform`, `:req_options` (merged into the download's; by default those of
  `config :symphony_elixir, cloudflared:`) and `:assets` (in place of the pinned ones), for tests.
  """
  @spec install((-> any()), keyword()) :: {:ok, Path.t()} | {:error, String.t()}
  def install(getting \\ fn -> :ok end, opts \\ []) do
    root = Keyword.get_lazy(opts, :root, &Paths.state_root/0)
    platform = Keyword.get_lazy(opts, :platform, &platform/0)

    case Map.fetch(Keyword.get(opts, :assets, @assets), platform) do
      {:ok, {asset, digest}} -> install_asset(root, asset, digest, getting, opts)
      :error -> {:error, "Symphony has no cloudflared for this machine (#{platform})."}
    end
  end

  defp install_asset(root, asset, digest, getting, opts) do
    path = path(root)

    if File.regular?(path) and sha256(File.read!(path)) == digest do
      {:ok, path}
    else
      getting.()

      with {:ok, body} <- download(asset, Keyword.get_lazy(opts, :req_options, &configured_req_options/0)),
           {:ok, binary} <- unpack(asset, body),
           :ok <- verify(binary, digest),
           :ok <- keep(root, path, binary) do
        Logger.info("address.cloudflared_installed version=#{@version} path=#{path}")
        {:ok, path}
      end
    end
  end

  # `config :symphony_elixir, cloudflared: [req_options: ...]`: tests send the download to a
  # `Req.Test` stub, so none reaches GitHub.
  defp configured_req_options, do: :symphony_elixir |> Application.get_env(:cloudflared, []) |> Keyword.get(:req_options, [])

  defp download(asset, req_options) do
    [
      method: :get,
      url: "#{@releases_url}/#{@version}/#{asset}",
      raw: true,
      retry: false,
      receive_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms]
    ]
    |> Keyword.merge(req_options)
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) -> {:ok, body}
      {:ok, %Req.Response{status: status}} -> {:error, "Couldn't download cloudflared: GitHub answered #{status}."}
      {:error, _exception} -> {:error, "Couldn't download cloudflared: GitHub couldn't be reached."}
    end
  end

  # macOS's binary comes in a `.tgz` that holds it alone; Linux's comes bare.
  defp unpack(asset, body) do
    if String.ends_with?(asset, ".tgz") do
      case :erl_tar.extract({:binary, body}, [:compressed, :memory]) do
        {:ok, files} -> Enum.find_value(files, {:error, "The cloudflared download holds no cloudflared."}, &binary_of/1)
        {:error, _reason} -> {:error, "The cloudflared download couldn't be unpacked."}
      end
    else
      {:ok, body}
    end
  end

  defp binary_of({name, binary}), do: if(Path.basename(to_string(name)) == "cloudflared", do: {:ok, binary})

  defp verify(binary, digest) do
    if sha256(binary) == digest, do: :ok, else: {:error, "The cloudflared download didn't match its checksum."}
  end

  # Written beside, then moved into place, so a half-written file is never the binary.
  defp keep(root, path, binary) do
    partial = path <> ".partial"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(partial, binary),
         :ok <- File.chmod(partial, 0o755),
         :ok <- File.rename(partial, path) do
      remove_other_versions(root)
    else
      {:error, reason} ->
        File.rm(partial)
        {:error, "Couldn't save cloudflared: #{:file.format_error(reason)}."}
    end
  end

  defp remove_other_versions(root) do
    current = "cloudflared-#{@version}"

    for dir <- Path.wildcard(Path.join(tools_dir(root), "cloudflared-*")), Path.basename(dir) != current, do: File.rm_rf(dir)
    :ok
  end

  defp tools_dir(root), do: Path.join(root, "tools")

  defp sha256(binary), do: :sha256 |> :crypto.hash(binary) |> Base.encode16(case: :lower)
end
