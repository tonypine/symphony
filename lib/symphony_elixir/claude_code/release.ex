defmodule SymphonyElixir.ClaudeCode.Release do
  @moduledoc """
  The Claude Code a remote run uses: one version, pinned here, with the SHA-256 of its native binary
  for each platform a host runs (`SymphonyElixir.Infrastructure.RunnerTarball.platforms/0`). The run
  image holds no Claude Code, so an upgrade rebuilds no image: `run.start` carries `claude_code`
  (`version`, `platform`, `sha256`, `for_platform/1`) beside the runner, and the host's agent
  downloads Anthropic's native release of that version for its platform
  (`https://downloads.claude.ai/claude-code-releases/<version>/<platform>/claude`), checks it
  against the digest, and caches it by version beside the runner releases.

  The digests are the ones Anthropic publishes in the release's `manifest.json`
  (`…/claude-code-releases/<version>/manifest.json`, `platforms.<platform>.checksum`): an upgrade
  changes the version and the three digests together, read from that manifest.
  """

  @version "2.1.337"

  # Keyed by the platforms Symphony names hosts by; Anthropic's own names are in the comments.
  @digests %{
    # linux-x64
    "linux-amd64" => "e102f5752019657477a0f39f9c8eed2bab7bf99e6adbbe4be10f939a8990e282",
    # linux-arm64
    "linux-arm64" => "1159d8c5981163c3c988f8f543f0314ae2decee19d9c97926bad203ce93fb5ca",
    # darwin-arm64
    "darwin-arm64" => "75b51a9f6ec341865954479a8ea2096e4831222816712b51bb32ace1ee45657f"
  }

  @doc "The Claude Code version every remote run uses."
  @spec version() :: String.t()
  def version, do: @version

  @doc """
  What `run.start` carries of Claude Code for a host on `platform`: the version, the platform and
  the SHA-256 of that platform's binary; `:unknown_platform` for a platform with none pinned.
  """
  @spec for_platform(String.t()) ::
          {:ok, %{version: String.t(), platform: String.t(), sha256: String.t()}} | {:error, :unknown_platform}
  def for_platform(platform) do
    case Map.fetch(@digests, platform) do
      {:ok, digest} -> {:ok, %{version: @version, platform: platform, sha256: digest}}
      :error -> {:error, :unknown_platform}
    end
  end

  @doc "Whether a host whose agent last reported `capacity` holds the pinned version, so a run can start there."
  @spec ready_on?(map() | nil) :: boolean()
  def ready_on?(%{"claude_code" => %{"version" => @version, "state" => "ready"}}), do: true
  def ready_on?(_capacity), do: false
end
