defmodule SymphonyElixir.ClaudeCode.ReleaseTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.ClaudeCode.Release
  alias SymphonyElixir.Infrastructure.RunnerTarball

  test "every platform a host runs has the pinned version's digest" do
    for platform <- RunnerTarball.platforms() do
      assert {:ok, %{version: version, platform: ^platform, sha256: digest}} = Release.for_platform(platform)
      assert version == Release.version()
      assert digest =~ ~r/\A[0-9a-f]{64}\z/
    end
  end

  test "a platform with no pinned digest is unknown" do
    assert Release.for_platform("win32-x64") == {:error, :unknown_platform}
  end
end
