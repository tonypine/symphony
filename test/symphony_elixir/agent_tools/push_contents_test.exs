defmodule SymphonyElixir.AgentTools.PushContentsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentTools.{BranchManifest, PushContents}

  @key "sk-ant-" <> String.duplicate("a", 24)
  @manifest """
  version: 7
  status: empty
  shared:
    - {paths: ["*.md", ".symphony/**"], reaches: []}
  """
  @refused_manifest "version: 7\nstatus: mapped\nservices: {}\n"

  setup do
    root = Path.join(System.tmp_dir!(), "push-contents-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    File.mkdir_p!(root)
    git!(root, ["init", "-q", "-b", "main"])
    commit!(root, "README.md", "base\n")
    commit!(root, ".symphony/manifest.yml", @manifest)
    git!(root, ["checkout", "-q", "-b", "work"])
    %{root: root}
  end

  test "a protected path is refused first, then a secret, then the manifest, each once the one before is settled", %{root: root} do
    commit!(root, "WORKFLOW.md", "changed\n")
    commit!(root, "notes.md", "key = #{@key}\n")
    commit!(root, ".symphony/manifest.yml", @refused_manifest)

    assert verify(root) == {:error, {:protected_paths_changed, ["WORKFLOW.md"]}}
    assert {:error, {:secret_lines_added, [%{file: "notes.md", line: 1}]}} = verify(root, unlocked_paths: ["WORKFLOW.md"])

    commit!(root, "notes.md", "a placeholder\n")
    assert {:error, {:manifest_invalid, [_problem | _more]}} = verify(root, unlocked_paths: ["WORKFLOW.md"])

    commit!(root, ".symphony/manifest.yml", @manifest)
    assert verify(root, unlocked_paths: ["WORKFLOW.md"]) == :ok
    # A change GitHub already has on the branch is not this push's.
    assert verify(root, pushed: "work") == :ok
  end

  test "a file the branch adds that no entry owns is refused; one the base already had is not the branch's to fix", %{root: root} do
    commit!(root, "app.ex", "x\n")
    assert {:error, {:manifest_invalid, [problem]}} = verify(root)
    assert problem =~ "app.ex"

    git!(root, ["checkout", "-q", "-b", "later"])
    commit!(root, "notes.md", "x\n")
    assert BranchManifest.verify(git(root), "work", "later") == :ok
  end

  test "a manifest the branch removes, or a refused one it left as it was, is not the branch's to fix", %{root: root} do
    commit!(root, ".symphony/manifest.yml", @refused_manifest)
    git!(root, ["checkout", "-q", "-b", "later"])
    commit!(root, "notes.md", "x\n")
    assert BranchManifest.verify(git(root), "work", "later") == :ok

    # Mended on a branch that left a base whose manifest is refused: there is nothing to compare it with.
    commit!(root, ".symphony/manifest.yml", @manifest)
    assert BranchManifest.verify(git(root), "work", "later") == :ok

    git!(root, ["rm", "-q", ".symphony/manifest.yml"])
    commit!(root, "notes.md", "y\n")
    assert BranchManifest.verify(git(root), "work", "later") == :ok
  end

  test "a command with a shell operator is refused at the push that adds it; one the base already had is not the branch's to fix", %{root: root} do
    wider = fn runs -> @manifest <> "toolchain:\n  wider:\n" <> Enum.map_join(runs, &"    - {run: #{&1}, when: ['*.md'], source: src}\n") end
    commit!(root, ".symphony/manifest.yml", wider.(["a && b"]))
    assert {:error, {:manifest_invalid, ["#/toolchain/wider/0/run: `&&` in this `run` would be passed to `a`" <> _why]}} = verify(root)

    git!(root, ["checkout", "-q", "-b", "later"])
    commit!(root, ".symphony/manifest.yml", wider.(["c", "a && b"]))
    assert BranchManifest.verify(git(root), "work", "later") == :ok
  end

  test "a branch git cannot compare is git's own answer", %{root: root} do
    assert {:error, _git_words} = PushContents.verify(git(root), %{base: "no-such-branch", head: "work", pushed: nil, unlocked_paths: []})

    # The secrets' reading alone cannot be made.
    no_merge_base = fn
      ["merge-base" | _refs] -> {:error, "no merge base"}
      args -> git(root).(args)
    end

    assert PushContents.verify(no_merge_base, %{base: "main", head: "work", pushed: nil, unlocked_paths: []}) == {:error, "no merge base"}
  end

  test "the timeline is told what is refused, the agent also what settles it" do
    one = {:protected_paths_changed, ["WORKFLOW.md"]}
    assert PushContents.reason(one) == "WORKFLOW.md is protected"
    assert PushContents.reason({:protected_paths_changed, ["WORKFLOW.md", "mise.toml"]}) == "WORKFLOW.md, mise.toml are protected"
    assert PushContents.refusal(one) =~ "it changes protected paths (WORKFLOW.md). Drop those changes, or ask the Director with your question tool, an option whose `unlocks` names them"

    secret = {:secret_lines_added, [%{file: "a.ex", line: 3, pattern: :anthropic_api_key}]}
    assert PushContents.reason(secret) == "it adds a line that looks like a secret: a.ex line 3"
    assert PushContents.refusal(secret) == PushContents.reason(secret)

    manifest = {:manifest_invalid, ["#/a: one", "#/b: two"]}
    assert PushContents.reason(manifest) == "Symphony does not take its .symphony/manifest.yml, and runs of the repository would be held or fail once it merged: #/a: one; #/b: two"
    assert PushContents.refusal(manifest) == PushContents.reason(manifest) <> ". Fix each, check the file with your manifest check tool, and commit"
  end

  defp verify(root, changes \\ []),
    do: PushContents.verify(git(root), Map.merge(%{base: "main", head: "work", pushed: nil, unlocked_paths: []}, Map.new(changes)))

  defp git(root) do
    fn args ->
      case System.cmd("git", args, cd: root, stderr_to_stdout: true) do
        {output, 0} -> {:ok, output}
        {output, _status} -> {:error, output}
      end
    end
  end

  defp commit!(root, file, text) do
    path = Path.join(root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    git!(root, ["add", "-A"])
    git!(root, ["-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", "change"])
  end

  defp git!(root, args), do: {_output, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
end
