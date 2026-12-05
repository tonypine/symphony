defmodule SymphonyElixir.RepoManifestTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Toolchain

  @fixtures Path.expand("../fixtures/manifests", __DIR__)

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  @minimal """
  version: 5
  status: mapped
  facts_hash: 0123456789abcdef
  products: []
  toolchain:
    lint:
      - name: credo
        check: mix credo --strict {files}
        files: ["lib/**/*.ex"]
        cost: fast
        tool: credo
        source: "AGENTS.md"
  """

  defp git!(dir, args), do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

  defp repo_with(files) do
    dir = Path.join(System.tmp_dir!(), "manifest-repo-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    git!(dir, ["init", "-q"])
    git!(dir, ["config", "user.email", "t@example.test"])
    git!(dir, ["config", "user.name", "t"])
    File.write!(Path.join(dir, "README.md"), "x")

    for {path, content} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), content)
    end

    git!(dir, ["add", "."])
    git!(dir, ["commit", "-q", "-m", "init"])
    dir
  end

  describe "parse/1" do
    test "the gold Symphony manifest parses to its toolchain, linux host, with macos-only checks" do
      assert {:ok, %RepoManifest{version: 5, toolchains: [%Toolchain{host: :linux} = toolchain]} = manifest} =
               RepoManifest.parse(fixture("symphony.yml"))

      assert %{"elixir" => "1.19.5-otp-28"} = toolchain.runtimes
      assert Enum.any?(toolchain.tests, &(&1["run"] =~ "mix cover.changed"))
      assert manifest.raw["status"] == "mapped"
      assert RepoManifest.host_kind(manifest) == :macos
    end

    test "a JS monorepo manifest parses and runs on linux" do
      assert {:ok, %RepoManifest{toolchains: [%Toolchain{host: :linux}]} = manifest} =
               RepoManifest.parse(fixture("cal_com.yml"))

      assert RepoManifest.host_kind(manifest) == :linux
    end

    test "a check without cost is invalid and names the path" do
      yaml = String.replace(@minimal, "      cost: fast\n", "")
      assert {:error, {:invalid, [message]}} = RepoManifest.parse(yaml)
      assert message =~ "cost"
      assert message =~ "toolchain/lint/0"
    end

    test "a manifest without toolchain has no toolchains" do
      assert {:ok, %RepoManifest{toolchains: []} = manifest} = RepoManifest.parse("version: 5\nstatus: empty\n")
      assert RepoManifest.host_kind(manifest) == :linux
    end

    test "a macos toolchain host makes the manifest macos, and a wrong version is invalid" do
      assert {:ok, manifest} = RepoManifest.parse("version: 5\nstatus: mapped\nfacts_hash: 0123456789abcdef\nproducts: []\ntoolchain:\n  host: macos\n")
      assert [%Toolchain{host: :macos}] = manifest.toolchains
      assert RepoManifest.host_kind(manifest) == :macos

      assert {:error, {:invalid, [_ | _]}} = RepoManifest.parse("version: 4\nstatus: empty\n")
      assert {:error, {:invalid, [_ | _]}} = RepoManifest.parse("version: 5\nstatus: mapped\n")
    end

    test "unreadable YAML and a non-mapping document are invalid" do
      assert {:error, {:invalid, ["yaml: " <> _]}} = RepoManifest.parse("a: [unclosed")
      assert {:error, {:invalid, [_ | _]}} = RepoManifest.parse("- just\n- a list\n")
    end
  end

  describe "read/2" do
    test "reads the manifest from the commit, not the working tree" do
      dir = repo_with(%{".symphony/manifest.yml" => @minimal})
      File.write!(Path.join(dir, ".symphony/manifest.yml"), "garbage: [")

      assert {:ok, %RepoManifest{toolchains: [%Toolchain{lint: [%{"name" => "credo"}]}]}} =
               RepoManifest.read(dir, "HEAD")
    end

    test "no manifest at the commit" do
      assert {:error, :no_manifest} = RepoManifest.read(repo_with(%{}), "HEAD")
    end

    test "a commit that does not resolve is a git error, not no manifest" do
      dir = repo_with(%{".symphony/manifest.yml" => @minimal})
      assert {:error, {:git, _}} = RepoManifest.read(dir, "deadbeefdeadbeefdeadbeef")
    end

    test "a clone path that does not exist is a git error" do
      assert {:error, {:git, _}} = RepoManifest.read("/nonexistent/clone/path", "HEAD")
    end

    test "an invalid manifest at the commit reports the problems" do
      dir = repo_with(%{".symphony/manifest.yml" => "version: 4\n"})
      assert {:error, {:invalid, [_ | _]}} = RepoManifest.read(dir, "HEAD")
    end
  end
end

defmodule SymphonyElixir.RepoManifestMissingGitTest do
  use ExUnit.Case, async: false

  test "a machine without git is a git error" do
    path = System.get_env("PATH")
    System.put_env("PATH", "/nonexistent-bin")
    on_exit(fn -> System.put_env("PATH", path) end)

    assert {:error, {:git, message}} = SymphonyElixir.RepoManifest.read(System.tmp_dir!(), "HEAD")
    assert is_binary(message)
  end
end
