defmodule SymphonyElixir.RemoteRuns.LockfilesTest do
  # The dependency caches of a remote run (SymphonyElixir.RemoteRuns.Lockfiles): the lockfiles where
  # the manifest's installs run, hashed at the base commit.
  use ExUnit.Case, async: true

  alias SymphonyElixir.RemoteRuns.Lockfiles
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Toolchain

  @git_env [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}]

  @moduletag :tmp_dir

  setup %{tmp_dir: repo} do
    git!(repo, ["init", "-q", "-b", "main"])
    File.mkdir_p!(Path.join(repo, "apps/web"))
    File.write!(Path.join(repo, "mix.lock"), "root lock\n")
    File.write!(Path.join(repo, "apps/web/pnpm-lock.yaml"), "web lock\n")
    File.write!(Path.join(repo, "apps/web/package.json"), "{}\n")
    File.write!(Path.join(repo, "README.md"), "hello\n")
    git!(repo, ["add", "."])
    git!(repo, ["-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "-m", "seed"])
    {commit, 0} = System.cmd("git", ["-C", repo, "rev-parse", "HEAD"], env: @git_env)

    # A later change the base commit does not hold.
    File.write!(Path.join(repo, "mix.lock"), "changed\n")
    %{repo: repo, commit: String.trim(commit)}
  end

  test "each lockfile where an install runs, with its content's hash at the base commit", %{repo: repo, commit: commit} do
    manifest = manifest([%{"run" => "mix deps.get"}, %{"run" => "pnpm install", "dir" => "apps/web/"}, %{"run" => "make", "dir" => "."}, %{"run" => "x", "dir" => "missing"}])

    assert Lockfiles.caches(repo, commit, manifest) == [
             %{path: "apps/web/pnpm-lock.yaml", sha256: sha256("web lock\n")},
             %{path: "mix.lock", sha256: sha256("root lock\n")}
           ]
  end

  test "a toolchain with no install, or a commit the clone lacks, has no cache", %{repo: repo, commit: commit} do
    assert Lockfiles.caches(repo, commit, manifest([])) == []
    assert Lockfiles.caches(repo, String.duplicate("f", 40), manifest([%{"run" => "mix deps.get"}])) == []
    assert "mix.lock" in Lockfiles.names()
  end

  defp manifest(install), do: %RepoManifest{version: 6, toolchains: [%Toolchain{host: :linux, install: install}]}

  defp sha256(content), do: :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)

  defp git!(dir, args) do
    {_output, 0} = System.cmd("git", ["-C", dir | args], env: @git_env, stderr_to_stdout: true)
  end
end
