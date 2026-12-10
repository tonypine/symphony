defmodule SymphonyElixir.Infrastructure.RunnerTarballTest do
  # Changes the app's `:host_agent` and `:build` environment: not async.
  use ExUnit.Case, async: false

  alias SymphonyElixir.BuildInfo
  alias SymphonyElixir.Infrastructure.RunnerTarball
  alias SymphonyElixir.RemoteRuns.RunnerRelease

  @moduletag :tmp_dir
  @tree String.duplicate("e", 40)

  setup %{tmp_dir: tmp_dir} do
    previous = {Application.get_env(:symphony_elixir, :host_agent), Application.fetch_env(:symphony_elixir, :build)}

    on_exit(fn ->
      {host_agent, build} = previous
      Application.put_env(:symphony_elixir, :host_agent, host_agent)
      restore_build(build)
    end)

    Application.put_env(:symphony_elixir, :host_agent, runner_dir: tmp_dir)
    Application.put_env(:symphony_elixir, :build, runner_tree: @tree)
    :ok
  end

  test "the tarball of this build's runner tree answers for every platform it is built for", %{tmp_dir: tmp_dir} do
    for platform <- ~w(linux-amd64 linux-arm64 darwin-arm64) do
      path = Path.join(tmp_dir, "symphony-runner-#{@tree}-#{platform}.tar.gz")
      File.write!(path, "tarball")

      assert RunnerTarball.file_name(@tree, platform) == "symphony-runner-#{@tree}-#{platform}.tar.gz"
      assert RunnerTarball.path(@tree, platform) == {:ok, path}
    end

    assert RunnerTarball.platforms() == ~w(linux-amd64 linux-arm64 darwin-arm64)
    assert RunnerTarball.platforms(:linux) == ~w(linux-amd64 linux-arm64)
    assert RunnerTarball.platforms(:macos) == ~w(darwin-arm64)
  end

  test "a platform reads in plain words" do
    assert RunnerTarball.platform_name("linux-amd64") == "Linux"
    assert RunnerTarball.platform_name("linux-arm64") == "Linux (ARM)"
    assert RunnerTarball.platform_name("darwin-arm64") == "macOS"
    # Every platform served has a name: the hold of a run on it says it.
    assert Enum.all?(RunnerTarball.platforms(), &is_binary(RunnerTarball.platform_name(&1)))
  end

  test "another tree, a platform not served, or a tarball not built has none", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "symphony-runner-#{String.duplicate("f", 40)}-darwin-arm64.tar.gz"), "old")

    assert RunnerTarball.path(String.duplicate("f", 40), "darwin-arm64") == {:error, :unknown_tree}
    assert RunnerTarball.path(@tree, "arm64") == {:error, :unknown_platform}
    assert RunnerTarball.path(@tree, "darwin-arm64") == {:error, :not_built}
  end

  test "a platform's digest names its tarball once it is built, and is read again when it changes", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "symphony-runner-#{@tree}-linux-amd64.tar.gz"), "amd64")

    assert RunnerTarball.digest(@tree, "linux-amd64") == {:ok, sha256("amd64")}
    assert RunnerTarball.digest(@tree, "linux-arm64") == {:error, :not_built}
    assert RunnerTarball.digest(nil, "darwin-arm64") == {:error, :unknown_tree}
    assert RunnerTarball.digest(@tree, "amd64") == {:error, :unknown_platform}

    arm64 = Path.join(tmp_dir, "symphony-runner-#{@tree}-linux-arm64.tar.gz")
    File.write!(arm64, "arm64")
    assert RunnerTarball.digest(@tree, "linux-arm64") == {:ok, sha256("arm64")}

    # Read again once the file changes, as a checkout's rebuild changes it.
    File.write!(arm64, "rebuilt arm64")
    File.touch!(arm64, System.os_time(:second) + 5)
    assert RunnerTarball.digest(@tree, "linux-arm64") == {:ok, sha256("rebuilt arm64")}

    # A new tree's tarball takes the platform's place.
    tree = String.duplicate("d", 40)
    Application.put_env(:symphony_elixir, :build, runner_tree: tree)
    File.write!(Path.join(tmp_dir, "symphony-runner-#{tree}-linux-arm64.tar.gz"), "next")
    assert RunnerTarball.digest(tree, "linux-arm64") == {:ok, sha256("next")}
  end

  test "with no folder configured, the release's priv folder, then the checkout's build" do
    Application.put_env(:symphony_elixir, :host_agent, [])
    Application.put_env(:symphony_elixir, :build, [])
    tree = BuildInfo.runner_tree()
    built = Path.join(RunnerRelease.source_dir(), "_build/runner-dist/symphony-runner-#{tree}-darwin-arm64.tar.gz")
    expected = if File.regular?(built), do: {:ok, built}, else: {:error, :not_built}
    assert RunnerTarball.path(tree, "darwin-arm64") == expected
  end

  defp sha256(contents), do: :sha256 |> :crypto.hash(contents) |> Base.encode16(case: :lower)

  defp restore_build({:ok, build}), do: Application.put_env(:symphony_elixir, :build, build)
  defp restore_build(:error), do: Application.delete_env(:symphony_elixir, :build)
end
