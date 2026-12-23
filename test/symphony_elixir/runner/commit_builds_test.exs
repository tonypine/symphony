defmodule SymphonyElixir.Runner.CommitBuildsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.CommitBuilds

  @manifest """
  version: 7
  status: empty
  parts:
    - id: web
      kind: client
      platforms: [web]
      paths: [web]
      delivery: deploy
      app:
        prepare:
          - {run: touch migrated, source: package.json}
          - {run: BUILD, artifacts: [web/dist], source: package.json}
    - id: mac
      kind: client
      platforms: [macos]
      paths: [mac]
      delivery: release
      app:
        builds:
          - {name: app, run: make app, artifact: mac/App.app, source: Makefile}
          - {name: notes, run: make notes, source: Makefile}
    - {id: docs, kind: library, paths: [docs]}
  """

  setup do
    root = Path.join(System.tmp_dir!(), "commit-builds-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    workspace = Path.join(root, "workspace")
    File.mkdir_p!(Path.join(workspace, "web"))
    git!(workspace, ["init", "-q", "-b", "main"])
    File.write!(Path.join(workspace, ".gitignore"), "deps/\n")
    commit!(workspace, "web/page", "base")
    git!(workspace, ["update-ref", "refs/remotes/origin/main", "HEAD"])
    File.mkdir_p!(Path.join(workspace, "deps"))
    File.write!(Path.join(workspace, "deps/lib"), "installed")
    %{root: root, workspace: workspace, built: Path.join(root, "built")}
  end

  defp git!(directory, args) do
    {output, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@example.com" | args], cd: directory, stderr_to_stdout: true)
    output
  end

  defp commit!(workspace, file, contents) do
    path = Path.join(workspace, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    git!(workspace, ["add", "-A"])
    git!(workspace, ["commit", "-q", "-m", contents])
  end

  defp manifest(build \\ "true") do
    {:ok, manifest} = RepoManifest.parse(String.replace(@manifest, "BUILD", inspect(build)))
    manifest
  end

  defp start(context, build) do
    test = self()

    in_turn = fn builds ->
      send(test, {:turn, self()})
      builds.()
      send(test, :made)
      :ok
    end

    start_supervised!(
      {CommitBuilds, [workspace: context.workspace, base_branch: "main", manifest: manifest(build), log_directory: Path.join(context.root, "logs"), in_turn: in_turn, stored?: true, host: :linux]}
    )
  end

  test "a change's builds are those of the clients it reaches, that name what they leave, on a host that can make them" do
    steps = fn files, host -> for {product, step} <- CommitBuilds.builds(manifest(), files, host), do: {product.name, step["run"]} end

    assert steps.(["web/a"], :linux) == [{"web", "true"}]
    assert steps.(["mac/a"], :macos) == [{"mac", "make app"}]
    assert steps.(["mac/a"], :linux) == []
    assert steps.(["web/a", "mac/a"], :macos) == [{"web", "true"}, {"mac", "make app"}]
    assert steps.(["docs/a"], :macos) == []
  end

  test "a new commit is built with what is installed, and without what the agent has not committed", context do
    server = start(context, "cat web/page deps/lib > #{context.built}; ls web >> #{context.built}")

    # The commit the run started from is no new one.
    CommitBuilds.step_started(server)
    commit!(context.workspace, "web/page", "feature ")
    File.write!(Path.join(context.workspace, "web/page"), "half an edit")
    File.write!(Path.join(context.workspace, "web/untracked"), "")
    CommitBuilds.step_started(server)

    assert_receive {:turn, _builds}, 10_000
    assert_receive :made, 10_000
    assert File.read!(context.built) == "feature installedpage\n"
    assert File.read!(Path.join(context.workspace, "web/page")) == "half an edit"
    refute File.exists?(context.workspace <> ".commit-build")

    CommitBuilds.step_started(server)
    :sys.get_state(server)
    refute_received {:turn, _again}
  end

  test "a newer commit ends the build of the one before it, and the run's end ends its own", context do
    server = start(context, "cat web/page >> #{context.built}; grep -q last web/page || sleep 60")

    commit!(context.workspace, "web/page", "first ")
    CommitBuilds.step_started(server)
    assert_receive {:turn, first}, 10_000
    monitor = Process.monitor(first)

    commit!(context.workspace, "web/page", "last")
    CommitBuilds.step_started(server)
    assert_receive {:DOWN, ^monitor, :process, _pid, _killed}, 10_000
    assert_receive :made, 10_000
    assert File.read!(context.built) =~ ~r/last\z/

    commit!(context.workspace, "web/page", "another")
    CommitBuilds.step_started(server)
    assert_receive {:turn, another}, 10_000
    assert_receive {:turn, _last}, 10_000
    monitor = Process.monitor(another)
    stop_supervised!(CommitBuilds)
    assert_receive {:DOWN, ^monitor, :process, _pid, _reason}, 10_000
    refute File.exists?(context.workspace <> ".commit-build")
  end

  test "a build that fails is the log's alone", context do
    log =
      capture_log(fn ->
        server = start(context, "echo oops; exit 3")
        commit!(context.workspace, "web/page", "broken")
        CommitBuilds.step_started(server)
        assert_receive :made, 10_000
        assert Process.alive?(server)
      end)

    assert log =~ "exited 3 ahead of its QA pass: oops"
  end

  test "a sandbox with no build store has none, and a run without it goes on" do
    assert CommitBuilds.start_link(stored?: false) == :ignore
    assert CommitBuilds.step_started(nil) == :ok
  end
end
