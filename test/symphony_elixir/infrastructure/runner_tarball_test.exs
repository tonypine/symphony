defmodule SymphonyElixir.Infrastructure.RunnerTarballTest do
  # Changes the app's `:host_agent` and `:build` environment: not async.
  use ExUnit.Case, async: false

  alias SymphonyElixir.BuildInfo
  alias SymphonyElixir.Infrastructure.RunnerTarball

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

  test "the tarball of this build's runner tree answers for a macOS host", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "symphony-runner-#{@tree}-darwin-arm64.tar.gz")
    File.write!(path, "tarball")

    assert RunnerTarball.file_name(@tree, "darwin-arm64") == "symphony-runner-#{@tree}-darwin-arm64.tar.gz"
    assert RunnerTarball.path(@tree, "darwin-arm64") == {:ok, path}
    assert RunnerTarball.arches() == ["darwin-arm64"]
  end

  test "another tree, an architecture not served, or a tarball not built has none", %{tmp_dir: tmp_dir} do
    File.write!(Path.join(tmp_dir, "symphony-runner-#{String.duplicate("f", 40)}-darwin-arm64.tar.gz"), "old")

    assert RunnerTarball.path(String.duplicate("f", 40), "darwin-arm64") == {:error, :unknown_tree}
    assert RunnerTarball.path(@tree, "arm64") == {:error, :unknown_arch}
    assert RunnerTarball.path(@tree, "darwin-arm64") == {:error, :not_built}
  end

  test "with no folder configured, the release's priv folder, then the checkout's build" do
    Application.put_env(:symphony_elixir, :host_agent, [])
    Application.put_env(:symphony_elixir, :build, [])
    tree = BuildInfo.runner_tree()
    built = Path.join(File.cwd!(), "_build/runner-dist/symphony-runner-#{tree}-darwin-arm64.tar.gz")
    expected = if File.regular?(built), do: {:ok, built}, else: {:error, :not_built}
    assert RunnerTarball.path(tree, "darwin-arm64") == expected
  end

  defp restore_build({:ok, build}), do: Application.put_env(:symphony_elixir, :build, build)
  defp restore_build(:error), do: Application.delete_env(:symphony_elixir, :build)
end
