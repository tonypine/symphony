defmodule Mix.Tasks.Manifest.ReachedScenariosTest do
  use ExUnit.Case, async: false

  alias Mix.Tasks.Manifest.ReachedScenarios

  import ExUnit.CaptureIO

  @manifest """
  version: 7
  status: empty
  parts:
    - {id: runner, kind: worker, paths: [runner], delivery: deploy}
    - {id: server, kind: service, paths: [lib], delivery: deploy}
    - {id: app, kind: client, platforms: [macos], paths: [macos], delivery: release}
  connections:
    - {from: runner, to: server, protocol: http}
  scenarios:
    - {id: app-e2e, covers: [app], tool: xcuitest, run: make e2e, source: Makefile}
    - {id: host-e2e, covers: [runner>server], workflow: .github/workflows/host-e2e.yml, test_files: ["scripts/host-e2e.sh"], source: .github/workflows/host-e2e.yml}
  shared:
    - {paths: [docs, .github], reaches: []}
  """

  setup do
    Mix.Task.reenable("manifest.reached_scenarios")
    repo = Path.join(System.tmp_dir!(), "manifest-reached-scenarios-#{System.unique_integer([:positive])}")
    File.mkdir_p!(repo)
    on_exit(fn -> File.rm_rf(repo) end)

    git!(repo, ["init", "-q", "-b", "main"])
    git!(repo, ["config", "user.name", "Test User"])
    git!(repo, ["config", "user.email", "test@example.com"])
    commit_files!(repo, %{".symphony/manifest.yml" => @manifest, "lib/a.ex" => "a\n", "macos/App.swift" => "app\n", "docs/a.md" => "a\n"})

    %{repo: repo}
  end

  test "prints help" do
    assert capture_io(fn -> ReachedScenarios.run(["--help"]) end) =~ "mix manifest.reached_scenarios --base"
  end

  test "rejects invalid options and a missing --base" do
    assert_raise Mix.Error, ~r/Invalid option/, fn -> ReachedScenarios.run(["--wat"]) end
    assert_raise Mix.Error, ~r/Missing required option --base/, fn -> ReachedScenarios.run([]) end
  end

  test "a change to a part a CI scenario's connection holds reaches it, and to the app the app's suite", %{repo: repo} do
    commit_files!(repo, %{"lib/a.ex" => "a2\n"})
    assert reached(repo) == ~s(scenarios=["host-e2e"]\n)

    commit_files!(repo, %{"macos/App.swift" => "app2\n"})
    assert reached(repo) == ~s(scenarios=["app-e2e"]\n)
  end

  test "a change that reaches nothing prints an empty list; the scenario's own workflow or scripts reach it", %{repo: repo} do
    commit_files!(repo, %{"docs/a.md" => "a2\n"})
    assert reached(repo) == "scenarios=[]\n"

    commit_files!(repo, %{".github/workflows/host-e2e.yml" => "on: push\n"})
    assert reached(repo) == ~s(scenarios=["host-e2e"]\n)

    commit_files!(repo, %{"scripts/host-e2e.sh" => "true\n"})
    assert reached(repo) == ~s(scenarios=["host-e2e"]\n)
  end

  test "a change to the manifest reaches every scenario, read from the head's map", %{repo: repo} do
    commit_files!(repo, %{".symphony/manifest.yml" => @manifest <> "# a comment\n"})
    assert reached(repo) == ~s(scenarios=["app-e2e","host-e2e"]\n)
  end

  test "a rename reaches what the path it leaves owned", %{repo: repo} do
    git!(repo, ["mv", "lib/a.ex", "docs/b.md"])
    git!(repo, ["commit", "-q", "-m", "move"])
    assert reached(repo) == ~s(scenarios=["host-e2e"]\n)
  end

  test "an unknown commit or a head with no manifest fails", %{repo: repo} do
    assert_raise Mix.Error, ~r/git diff nope HEAD failed/, fn -> ReachedScenarios.run(["--base", "nope", "--repo", repo]) end

    git!(repo, ["rm", "-q", ".symphony/manifest.yml"])
    git!(repo, ["commit", "-q", "-m", "drop the map"])
    Mix.Task.reenable("manifest.reached_scenarios")

    assert_raise Mix.Error, ~r/The manifest at HEAD could not be read: :no_manifest/, fn ->
      ReachedScenarios.run(["--base", "HEAD^1", "--repo", repo])
    end
  end

  # A Mix project whose runner calls lib/shared.ex directly and lib/deep.ex only through it.
  @calling_manifest """
  version: 7
  status: empty
  parts:
    - {id: runner, kind: worker, paths: [lib/runner], reach: direct_calls, delivery: deploy}
    - {id: server, kind: service, paths: [lib, mix.exs], delivery: deploy}
  scenarios:
    - {id: host-e2e, covers: [runner], workflow: .github/workflows/host-e2e.yml, source: .github/workflows/host-e2e.yml}
  shared:
    - {paths: [.github], reaches: []}
  """

  describe "a part reached by what its code calls directly" do
    setup %{repo: repo} do
      git!(repo, ["rm", "-rq", "."])

      commit_files!(repo, %{
        ".symphony/manifest.yml" => @calling_manifest,
        "mix.exs" => "defmodule Calling.MixProject do\n  use Mix.Project\n  def project, do: [app: :calling, version: \"0.1.0\"]\nend\n",
        "lib/runner/run.ex" => "defmodule Calling.Run do\n  def go, do: Calling.Shared.go()\nend\n",
        "lib/shared.ex" => "defmodule Calling.Shared do\n  def go, do: Calling.Deep.go()\nend\n",
        "lib/deep.ex" => "defmodule Calling.Deep do\n  def go, do: :ok\nend\n",
        ".github/workflows/host-e2e.yml" => "on: push\n"
      })

      :ok
    end

    test "a change to a file the runner calls directly reaches its scenario; one it calls through another does not", %{repo: repo} do
      commit_files!(repo, %{"lib/shared.ex" => "defmodule Calling.Shared do\n  def go, do: Calling.Deep.go()\n  def other, do: :ok\nend\n"})
      assert reached(repo) == ~s(scenarios=["host-e2e"]\n)

      commit_files!(repo, %{"lib/deep.ex" => "defmodule Calling.Deep do\n  def go, do: :changed\nend\n"})
      assert reached(repo) == "scenarios=[]\n"
    end

    test "code that does not compile fails the task, never reads the runner as unreached", %{repo: repo} do
      commit_files!(repo, %{"lib/deep.ex" => "defmodule Calling.Deep do\n  def go, do:\nend\n"})
      assert_raise Mix.Error, ~r/What the map's direct_calls parts call could not be read: mix xref graph exited with/, fn -> reached(repo) end
    end
  end

  defp reached(repo) do
    Mix.Task.reenable("manifest.reached_scenarios")
    capture_io(fn -> ReachedScenarios.run(["--base", "HEAD^1", "--head", "HEAD", "--repo", repo]) end)
  end

  defp commit_files!(repo, files) do
    for {path, content} <- files do
      File.mkdir_p!(Path.dirname(Path.join(repo, path)))
      File.write!(Path.join(repo, path), content)
    end

    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-q", "-m", "change"])
  end

  defp git!(repo, args) do
    {output, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true)
    output
  end
end
