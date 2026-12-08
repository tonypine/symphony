defmodule SymphonyElixir.Infrastructure.RunnerBuildTest do
  # Changes the app's `:host_agent` and `:build` environment: not async. The build is a fake
  # `scripts/build-runner.sh` in a temporary git checkout: no test runs the real script or Docker.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.Infrastructure.{RunnerBuild, RunnerTarball}

  @moduletag :tmp_dir
  @tree String.duplicate("e", 40)
  @ticket %{issue_id: "issue-1", identifier: "SY-1"}
  @git_env [
    {"GIT_AUTHOR_NAME", "Symphony Test"},
    {"GIT_AUTHOR_EMAIL", "symphony@example.com"},
    {"GIT_COMMITTER_NAME", "Symphony Test"},
    {"GIT_COMMITTER_EMAIL", "symphony@example.com"},
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_CONFIG_SYSTEM", "/dev/null"}
  ]

  # Writes the platform it was asked for to `calls`, waits for `go` when `hold` exists, starts a
  # child that writes its pid and sleeps when `child` exists, says `output` and exits with `status`
  # when they exist, else writes the tarball of the tree in `tree` into the out dir it was given.
  @fake_script """
  #!/bin/sh
  dir="$(cd "$(dirname "$0")/.." && pwd -P)"
  echo "$1 $2" >> "$dir/calls"
  if [ -f "$dir/child" ]; then sleep 300 & echo $! > "$dir/child_pid"; wait; fi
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
    # The checkout is a git checkout with its script and tree committed; the test's control files
    # stay untracked, so they are no uncommitted changes.
    git!(checkout, ["init", "--quiet"])
    git!(checkout, ["add", "scripts", "tree"])
    git!(checkout, ["commit", "--quiet", "-m", "checkout"])
    %{checkout: checkout}
  end

  defp git!(checkout, args), do: {_output, 0} = System.cmd("git", ["-C", checkout | args], env: @git_env, stderr_to_stdout: true)

  defp start_builder!(checkout, opts \\ []) do
    test = self()
    name = :"runner_build_#{System.unique_integer([:positive])}"
    notify = fn -> send(test, :dispatch_cycle) end
    start_supervised!({RunnerBuild, [name: name, checkout: checkout, notify: notify] ++ opts}, id: name)
    name
  end

  defp request(builder, platform), do: RunnerBuild.request(@tree, platform, server: builder, ticket: @ticket)
  defp tarball(checkout, platform), do: Path.join([checkout, "_build/runner-dist", RunnerTarball.file_name(@tree, platform)])
  defp calls(checkout), do: checkout |> Path.join("calls") |> File.read!() |> String.split("\n", trim: true)

  defp fail_with!(checkout, status, output) do
    File.write!(Path.join(checkout, "status"), Integer.to_string(status))
    File.write!(Path.join(checkout, "output"), output)
  end

  test "a missing runner is built once per runner tree and platform, and its end asks for a dispatch cycle", %{checkout: checkout} do
    File.write!(Path.join(checkout, "hold"), "")
    builder = start_builder!(checkout)

    log =
      capture_log(fn ->
        assert {:building, %DateTime{} = since} = request(builder, "linux-amd64")
        assert request(builder, "linux-amd64") == {:building, since}
        refute_receive :dispatch_cycle

        File.write!(Path.join(checkout, "go"), "")
        assert_receive :dispatch_cycle
      end)

    assert log =~ "runner_build.started issue_id=issue-1 issue_identifier=SY-1 runner_tree=#{@tree} platform=linux-amd64"
    assert log =~ "runner_build.done issue_id=issue-1 issue_identifier=SY-1"
    assert File.read!(tarball(checkout, "linux-amd64")) == "runner\n"
    assert calls(checkout) == ["linux-amd64 #{Path.join(checkout, "_build/runner-dist")}"]

    # A runner built that is gone again is built again.
    File.rm!(tarball(checkout, "linux-amd64"))
    assert {:building, _since} = request(builder, "linux-amd64")
    assert_receive :dispatch_cycle
    assert length(calls(checkout)) == 2
  end

  test "each platform has its own build", %{checkout: checkout} do
    builder = start_builder!(checkout)

    assert {:building, _since} = request(builder, "linux-amd64")
    assert {:building, _since} = request(builder, "darwin-arm64")
    assert_receive :dispatch_cycle
    assert_receive :dispatch_cycle
    assert File.exists?(tarball(checkout, "linux-amd64"))
    assert File.exists?(tarball(checkout, "darwin-arm64"))
  end

  test "a failure a person reads is a plain sentence; the build's output goes to the log", %{checkout: checkout} do
    fail_with!(checkout, 1, "\e[31mstep one\e[0m\nmix compile\n** (CompileError) lib/x.ex:1: undefined function\n")
    builder = start_builder!(checkout)

    log =
      capture_log(fn ->
        assert {:building, _since} = request(builder, "linux-arm64")
        assert_receive :dispatch_cycle
      end)

    assert {:failed, "the build failed (see the Symphony log)", %DateTime{} = retry_at} = request(builder, "linux-arm64")
    assert DateTime.diff(retry_at, DateTime.utc_now(), :second) in 595..600
    assert log =~ "runner_build.failed issue_id=issue-1 issue_identifier=SY-1 runner_tree=#{@tree} platform=linux-arm64 cause=failed exit_status=1"
    assert log =~ "CompileError"
    assert length(calls(checkout)) == 1
  end

  test "Docker not running reads as such", %{checkout: checkout} do
    fail_with!(checkout, 125, "docker: Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?\n")
    builder = start_builder!(checkout)

    capture_log(fn ->
      assert {:building, _since} = request(builder, "linux-arm64")
      assert_receive :dispatch_cycle
    end)

    assert {:failed, "Docker isn't running on this Mac", %DateTime{}} = request(builder, "linux-arm64")
  end

  test "uncommitted changes hold the build, with no timer, until the checkout has none", %{checkout: checkout} do
    fail_with!(checkout, 1, "build-runner: uncommitted changes to tracked files; the runner is built from HEAD's tree only\n")
    File.write!(Path.join(checkout, "tree"), @tree <> "\n# edited")
    builder = start_builder!(checkout, retry_after_ms: 0)

    capture_log(fn ->
      assert {:building, _since} = request(builder, "linux-arm64")
      assert_receive :dispatch_cycle
    end)

    assert request(builder, "linux-arm64") == {:failed, "the source checkout has uncommitted changes", nil}
    refute_receive :dispatch_cycle
    assert request(builder, "linux-arm64") == {:failed, "the source checkout has uncommitted changes", nil}
    assert length(calls(checkout)) == 1

    # Committed: the next ask builds again.
    git!(checkout, ["commit", "--quiet", "-am", "edit"])
    File.rm!(Path.join(checkout, "status"))
    assert {:building, _since} = request(builder, "linux-arm64")
    assert_receive :dispatch_cycle
    assert length(calls(checkout)) == 2
  end

  test "a failed build is tried again once its retry is due, which asks for a dispatch cycle", %{checkout: checkout} do
    fail_with!(checkout, 2, "")
    builder = start_builder!(checkout, retry_after_ms: 50)

    capture_log(fn ->
      assert {:building, _since} = request(builder, "linux-arm64")
      assert_receive :dispatch_cycle
      # The retry falling due is a trigger too.
      assert_receive :dispatch_cycle
    end)

    File.rm!(Path.join(checkout, "status"))
    assert {:building, _since} = request(builder, "linux-arm64")
    assert_receive :dispatch_cycle
    assert File.exists?(tarball(checkout, "linux-arm64"))
    assert length(calls(checkout)) == 2
  end

  test "a build that ends without the tarball, or cannot start, fails plainly", %{checkout: checkout} do
    File.write!(Path.join(checkout, "no_tarball"), "")
    builder = start_builder!(checkout)

    log =
      capture_log(fn ->
        assert {:building, _since} = request(builder, "linux-amd64")
        assert_receive :dispatch_cycle
      end)

    assert {:failed, "the build failed (see the Symphony log)", _retry_at} = request(builder, "linux-amd64")
    assert log =~ "no runner tarball written"

    File.chmod!(Path.join(checkout, "scripts/build-runner.sh"), 0o644)

    log =
      capture_log(fn ->
        assert {:building, _since} = request(builder, "linux-arm64")
        assert_receive :dispatch_cycle
      end)

    assert {:failed, "the build failed (see the Symphony log)", _retry_at} = request(builder, "linux-arm64")
    assert log =~ "eacces"
  end

  test "a build past its deadline is killed with every process it started", %{checkout: checkout} do
    File.write!(Path.join(checkout, "child"), "")
    builder = start_builder!(checkout, build_timeout_ms: 300)

    log =
      capture_log(fn ->
        assert {:building, _since} = request(builder, "linux-arm64")
        assert_receive :dispatch_cycle, 5_000
      end)

    assert {:failed, "the build took longer than 20 minutes", %DateTime{}} = request(builder, "linux-arm64")
    assert log =~ "cause=timeout"
    child = checkout |> Path.join("child_pid") |> File.read!() |> String.trim()
    assert {_output, status} = System.cmd("kill", ["-0", child], stderr_to_stdout: true)
    assert status != 0
  end

  test "Symphony builds no runner outside a source checkout", %{checkout: checkout, tmp_dir: tmp_dir} do
    builder = start_builder!(checkout)

    # A configured runner folder is the only one searched: nothing is built into it.
    Application.put_env(:symphony_elixir, :host_agent, runner_dir: tmp_dir)
    assert request(builder, "linux-arm64") == :not_buildable
    Application.put_env(:symphony_elixir, :host_agent, [])

    # A release records its runner tree.
    Application.put_env(:symphony_elixir, :build, runner_tree: @tree)
    assert request(builder, "linux-arm64") == :not_buildable
    Application.put_env(:symphony_elixir, :build, [])

    # No tree (no git checkout), and a checkout with no build script.
    assert RunnerBuild.request(nil, "linux-arm64", server: builder) == :not_buildable
    no_script = start_builder!(Path.join(checkout, "elsewhere"))
    assert request(no_script, "linux-arm64") == :not_buildable

    # No builder running.
    assert request(:no_runner_build, "linux-arm64") == :not_buildable
    refute File.exists?(Path.join(checkout, "calls"))
  end

  test "a builder that does not answer in time reads as building, never as a build with no runner" do
    busy = spawn(fn -> Process.sleep(:infinity) end)
    Process.register(busy, :busy_runner_build)
    on_exit(fn -> Process.exit(busy, :kill) end)

    assert RunnerBuild.request(@tree, "linux-arm64", server: {:busy_runner_build, node()}, timeout: 50) == {:building, nil}
  end
end
