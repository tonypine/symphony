defmodule SymphonyElixir.RemoteRuns.RepoCloneTest do
  # Symphony's clone of a repository, which a run on a host starts from, whichever way symphony.yml
  # names it (SymphonyElixir.RemoteRuns.RepoClone).
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.RemoteRuns.RepoClone

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-repo-clone-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous = Application.get_env(:symphony_elixir, :managed_clone_url_base)
    Application.put_env(:symphony_elixir, :managed_clone_url_base, "https://example.test/")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:symphony_elixir, :managed_clone_url_base, previous),
        else: Application.delete_env(:symphony_elixir, :managed_clone_url_base)

      File.rm_rf(root)
    end)

    own = Path.join(root, "own")
    loose = Path.join(root, "loose")
    git!(root, ["init", "-q", "-b", "main", own])
    git!(own, ["remote", "add", "origin", "git@github.com:acme/own.git"])
    git!(root, ["init", "-q", "-b", "main", loose])
    %{root: root, own: own, loose: loose}
  end

  test "the managed clone of workspace.source, pushed to the GitHub repository it names", %{root: root} do
    write!(root, "  - key: web\n    route: {projects: [web]}\n    workspace: {source: git@github.com:acme/web.git}\n")

    assert RepoClone.path("web") == {:ok, Path.join([root, "clones", "acme/web"])}
    assert RepoClone.origin_url("web") == {:ok, "https://example.test/acme/web.git"}
  end

  test "a checkout workspace.repo names, pushed to its own origin; one with no origin has none", %{root: root, own: own, loose: loose} do
    write!(root, """
      - key: own
        route: {projects: [own]}
        workspace: {repo: #{own}}
      - key: loose
        route: {projects: [loose]}
        workspace: {repo: #{loose}}
    """)

    assert RepoClone.path("own") == {:ok, own}
    assert RepoClone.origin_url("own") == {:ok, "git@github.com:acme/own.git"}
    assert RepoClone.path("loose") == {:ok, loose}
    assert {:error, {:no_origin, _output}} = RepoClone.origin_url("loose")
  end

  test "workspaces.repo serves a repository that names none of its own", %{root: root, own: own} do
    write!(root, "  - key: own\n    route: {projects: [own]}\n", "  repo: #{own}\n")

    assert RepoClone.path("own") == {:ok, own}
  end

  test "a repository that names no clone has none, nor does one symphony.yml does not know", %{root: root} do
    write!(root, "  - key: hooks\n    route: {projects: [hooks]}\n")

    assert RepoClone.path("hooks") == {:error, :no_clone}
    assert RepoClone.origin_url("hooks") == {:error, :no_clone}
    assert RepoClone.path("nope") == {:error, :no_clone}
  end

  defp write!(root, repositories, workspaces \\ "") do
    File.write!(Workflow.symphony_file_path(), """
    issues:
      provider: memory
    repositories:
    #{repositories}workspaces:
      root: #{Path.join(root, "workspaces")}
      clones_root: #{Path.join(root, "clones")}
    #{workspaces}execution:
      harnesses:
        codex:
          command: codex app-server
    runs:
      default: {harness: codex, provider: openai, model: gpt-test}
    """)

    Cache.clear()
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", ["-C", dir | args], env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}], stderr_to_stdout: true)
    output
  end
end
