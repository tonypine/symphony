defmodule SymphonyElixir.AgentTools.AddedSecretsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.AgentTools.AddedSecrets

  @key "sk-ant-" <> String.duplicate("a", 24)

  setup do
    root = Path.join(System.tmp_dir!(), "added-secrets-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    File.mkdir_p!(root)
    git!(root, ["init", "-q", "-b", "main"])
    write!(root, "app/config.ts", Enum.map_join(1..5, &"line #{&1}\n"))
    commit!(root)
    git!(root, ["checkout", "-q", "-b", "work"])
    %{root: root}
  end

  test "each added line that looks like a secret is named by its file and its number there, never by what it holds", %{root: root} do
    write!(root, "app/config.ts", "line 1\nline 2\nkey = #{@key}\nline 3\nline 4\nplain\nother = ghp_#{String.duplicate("B", 36)} #{@key}\nline 5\n")
    write!(root, "a folder/new.txt", "++ #{@key}\n")
    commit!(root)

    assert {:ok, secret_lines} = AddedSecrets.find(git(root), "main", "work")

    assert [
             %{file: "a folder/new.txt", line: 1, pattern: :anthropic_api_key},
             %{file: "app/config.ts", line: 3, pattern: :anthropic_api_key},
             %{file: "app/config.ts", line: 7}
           ] = secret_lines

    assert AddedSecrets.refusal(secret_lines) == "it adds lines that look like secrets: a folder/new.txt line 1, app/config.ts line 3, app/config.ts line 7"
    assert AddedSecrets.refusal([hd(secret_lines)]) == "it adds a line that looks like a secret: a folder/new.txt line 1"
    refute inspect(secret_lines) =~ "aaaa"
  end

  test "what a later commit took out, what the branch removes and what the base gained since are not the branch's", %{root: root} do
    write!(root, "new.txt", @key)
    commit!(root)
    write!(root, "new.txt", "a placeholder\n")
    commit!(root)
    git!(root, ["checkout", "-q", "main"])
    write!(root, "fixture.txt", @key)
    commit!(root)
    git!(root, ["checkout", "-q", "work"])

    assert AddedSecrets.find(git(root), "main", "work") == {:ok, []}

    git!(root, ["checkout", "-q", "-b", "removes", "main"])
    File.rm!(Path.join(root, "fixture.txt"))
    commit!(root)
    assert AddedSecrets.find(git(root), "main", "removes") == {:ok, []}
  end

  test "a key over several lines is named where it opens, and a service account's where its private key is", %{root: root} do
    write!(root, "a.pem", "first\n-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----\n")
    write!(root, "b.json", ~s({\n  "type": "service_account",\n  "id": "x",\n  "private_key": "x"\n}\n))
    commit!(root)

    key = %{file: "a.pem", line: 2, pattern: :private_key_block}
    account = %{file: "b.json", line: 4, pattern: :gcp_service_account_key}
    assert AddedSecrets.find(git(root), "main", "work") == {:ok, [key, account]}
  end

  test "a file name that looks like a secret is not repeated, and lines past the tenth are counted", %{root: root} do
    write!(root, @key, Enum.map_join(1..12, &"#{@key}#{&1}\n"))
    commit!(root)

    assert {:ok, secret_lines} = AddedSecrets.find(git(root), "main", "work")
    refusal = AddedSecrets.refusal(secret_lines)
    assert refusal =~ "[REDACTED:anthropic_api_key] line 10 and 2 more"
    refute refusal =~ @key
  end

  test "a branch git cannot compare is git's own answer", %{root: root} do
    assert {:error, _git_words} = AddedSecrets.find(git(root), "no-such-branch", "work")
  end

  defp git(root) do
    fn args ->
      case System.cmd("git", args, cd: root, stderr_to_stdout: true) do
        {output, 0} -> {:ok, output}
        {output, _status} -> {:error, output}
      end
    end
  end

  defp write!(root, file, text) do
    path = Path.join(root, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp commit!(root) do
    git!(root, ["add", "-A"])
    git!(root, ["-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", "change"])
  end

  defp git!(root, args), do: {_output, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
end
