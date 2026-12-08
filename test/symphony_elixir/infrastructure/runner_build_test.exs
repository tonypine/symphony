defmodule SymphonyElixir.Infrastructure.RunnerBuildTest do
  # Changes the app's `:host_agent` and `:build` environment: not async. The build is a fake
  # `scripts/build-runner.sh` in a temporary checkout: no test runs the real script or Docker.
  use ExUnit.Case, async: false

  alias SymphonyElixir.Infrastructure.{RunnerBuild, RunnerTarball}

  @moduletag :tmp_dir
  @tree String.duplicate("e", 40)

  # Writes the platform it was asked for to `calls`, waits for `go` when `hold` exists, says
  # `output` and exits with `status` when they exist, else writes the tarball of the tree in `tree`
  # into the out dir it was given.
  @fake_script """
  #!/bin/sh
  dir="$(cd "$(dirname "$0")/.." && pwd -P)"
  echo "$1 $2" >> "$dir/calls"
  if [ -f "$dir/hold" ]; then while [ ! -f "$dir/go" ]; do sleep 0.02; done; fi
  if [ -f "$dir/status" ]; then cat "$dir/output" 2>/dev/null; exit "$(cat "$dir/status")"; fi
  if [ -f "$dir/no_tarball" ]; then exit 0; fi
  mkdir -p "$2"
  echo runner > "$2/symphony-runner-$(cat "$dir/tree")-$1.tar.gz"
  """

  setup %{tmp_dir: checkout} do
    previous = {Application.get_env(:symphony_elixir, :host_agent), Application.fetch_env(:symphony_elixir, :build)}

    on_exit(fn ->
      {host_agent, build} = previous
      Application.put_env(:symphony_elixir, :host_agent, host_agent)

      case build do
        {:ok, value} -> Application.put_env(:symphony_elixir, :build, value)
        :error -> Application.delete_env(:symphony_elixir, :build)
      end
    end)

    Application.put_env(:symphony_elixir, :host_agent, url: "https://symphony.test/agent")
    Application.put_env(:symphony_elixir, :build, [])
    script = Path.join(checkout, "scripts/build-runner.sh")
    File.mkdir_p!(Path.dirname(script))
    File.write!(script, @fake_script)
    File.chmod!(script, 0o755)
    File.write!(Path.join(checkout, "tree"), @tree)
    %{checkout: checkout}
  end

  defp start_builder!(checkout, opts \\ []) do
    test = self()
    name = :"runner_build_#{System.unique_integer([:positive])}"
    notify = fn -> send(test, :dispatch_cycle) end
    start_supervised!({RunnerBuild, [name: name, checkout: checkout, notify: notify] ++ opts}, id: name)
    name
  end

  defp tarball(checkout, platform), do: Path.join([checkout, "_build/runner-dist", RunnerTarball.file_name(@tree, platform)])
  defp calls(checkout), do: checkout |> Path.join("calls") |> File.read!() |> String.split("\n", trim: true)

  test "a missing runner is built once per runner tree and platform, and its end asks for a dispatch cycle", %{checkout: checkout} do
    File.write!(Path.join(checkout, "hold"), "")
    builder = start_builder!(checkout)

    assert {:building, %DateTime{} = since} = RunnerBuild.request(@tree, "linux-amd64", builder)
    assert RunnerBuild.request(@tree, "linux-amd64", builder) == {:building, since}
    refute_receive :dispatch_cycle

    File.write!(Path.join(checkout, "go"), "")
    assert_receive :dispatch_cycle
    assert File.read!(tarball(checkout, "linux-amd64")) == "runner\n"
    assert calls(checkout) == ["linux-amd64 #{Path.join(checkout, "_build/runner-dist")}"]

    # A runner built that is gone again is built again.
    File.rm!(tarball(checkout, "linux-amd64"))
    assert {:building, _since} = RunnerBuild.request(@tree, "linux-amd64", builder)
    assert_receive :dispatch_cycle
    assert length(calls(checkout)) == 2
  end

  test "each platform has its own build", %{checkout: checkout} do
    builder = start_builder!(checkout)

    assert {:building, _since} = RunnerBuild.request(@tree, "linux-amd64", builder)
    assert {:building, _since} = RunnerBuild.request(@tree, "darwin-arm64", builder)
    assert_receive :dispatch_cycle
    assert_receive :dispatch_cycle
    assert File.exists?(tarball(checkout, "linux-amd64"))
    assert File.exists?(tarball(checkout, "darwin-arm64"))
  end

  test "a failed build says the last lines of its output and is not tried again before its retry is due", %{checkout: checkout} do
    File.write!(Path.join(checkout, "status"), "1")
    File.write!(Path.join(checkout, "output"), "\e[31mstep one\e[0m\n\nstep two\nstep three\ndocker: cannot connect to the daemon.\n")
    builder = start_builder!(checkout)

    assert {:building, _since} = RunnerBuild.request(@tree, "linux-arm64", builder)
    assert_receive :dispatch_cycle

    assert {:failed, "step two step three docker: cannot connect to the daemon", %DateTime{} = retry_at} = RunnerBuild.request(@tree, "linux-arm64", builder)
    assert DateTime.diff(retry_at, DateTime.utc_now(), :second) in 595..600
    assert length(calls(checkout)) == 1
  end

  test "a failed build is tried again once its retry is due, which asks for a dispatch cycle", %{checkout: checkout} do
    File.write!(Path.join(checkout, "status"), "2")
    builder = start_builder!(checkout, retry_after_ms: 50)

    assert {:building, _since} = RunnerBuild.request(@tree, "linux-arm64", builder)
    assert_receive :dispatch_cycle
    # The retry falling due is a trigger too.
    assert_receive :dispatch_cycle

    File.rm!(Path.join(checkout, "status"))
    assert {:building, _since} = RunnerBuild.request(@tree, "linux-arm64", builder)
    assert_receive :dispatch_cycle
    assert File.exists?(tarball(checkout, "linux-arm64"))
    assert length(calls(checkout)) == 2
  end

  test "a build with no output reads its exit status, and one that ends without the tarball fails", %{checkout: checkout} do
    File.write!(Path.join(checkout, "status"), "3")
    builder = start_builder!(checkout)
    assert {:building, _since} = RunnerBuild.request(@tree, "linux-arm64", builder)
    assert_receive :dispatch_cycle
    assert {:failed, "the build exited with status 3", _retry_at} = RunnerBuild.request(@tree, "linux-arm64", builder)

    File.rm!(Path.join(checkout, "status"))
    File.write!(Path.join(checkout, "no_tarball"), "")
    assert {:building, _since} = RunnerBuild.request(@tree, "linux-amd64", builder)
    assert_receive :dispatch_cycle
    assert {:failed, "the build ended without the runner tarball", _retry_at} = RunnerBuild.request(@tree, "linux-amd64", builder)
  end

  test "a build that cannot start fails with why", %{checkout: checkout} do
    File.chmod!(Path.join(checkout, "scripts/build-runner.sh"), 0o644)
    builder = start_builder!(checkout)

    assert {:building, _since} = RunnerBuild.request(@tree, "linux-arm64", builder)
    assert_receive :dispatch_cycle
    assert {:failed, "the build stopped: " <> _why, _retry_at} = RunnerBuild.request(@tree, "linux-arm64", builder)
  end

  test "Symphony builds no runner outside a source checkout", %{checkout: checkout, tmp_dir: tmp_dir} do
    builder = start_builder!(checkout)

    # A configured runner folder is the only one searched: nothing is built into it.
    Application.put_env(:symphony_elixir, :host_agent, runner_dir: tmp_dir)
    assert RunnerBuild.request(@tree, "linux-arm64", builder) == :not_buildable
    Application.put_env(:symphony_elixir, :host_agent, [])

    # A release records its runner tree.
    Application.put_env(:symphony_elixir, :build, runner_tree: @tree)
    assert RunnerBuild.request(@tree, "linux-arm64", builder) == :not_buildable
    Application.put_env(:symphony_elixir, :build, [])

    # No tree (no git checkout), and a checkout with no build script.
    assert RunnerBuild.request(nil, "linux-arm64", builder) == :not_buildable
    no_script = start_builder!(Path.join(checkout, "elsewhere"))
    assert RunnerBuild.request(@tree, "linux-arm64", no_script) == :not_buildable

    # No builder running.
    assert RunnerBuild.request(@tree, "linux-arm64", :no_runner_build) == :not_buildable
    refute File.exists?(Path.join(checkout, "calls"))
  end
end
