defmodule SymphonyElixir.Runner.SavedWorkTest do
  # A ticket's work saved by its runner (SymphonyElixir.Runner.SavedWork) and put back in a clone made new,
  # as on another VM.
  use ExUnit.Case, async: false

  alias SymphonyElixir.Artifacts.Transcript
  alias SymphonyElixir.Runner.{SavedWork, SecretRedaction}

  setup do
    root = Path.join(System.tmp_dir!(), "saved-work-#{System.unique_integer([:positive])}")
    projects = Path.join(root, "claude-projects")
    previous = Application.get_env(:symphony_elixir, :claude_projects_dir)
    Application.put_env(:symphony_elixir, :claude_projects_dir, projects)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:symphony_elixir, :claude_projects_dir, previous),
        else: Application.delete_env(:symphony_elixir, :claude_projects_dir)

      File.rm_rf(root)
    end)

    origin = Path.join(root, "origin.git")
    workspace = Path.join([root, "vm-a", "workspace"])
    File.mkdir_p!(workspace)
    git!(root, ["init", "-q", "--bare", "-b", "main", origin])
    git!(root, ["clone", "-q", origin, workspace])
    identity!(workspace)
    commit_file!(workspace, "README.md", "base\n")
    git!(workspace, ["push", "-q", "origin", "main"])
    git!(workspace, ["checkout", "-q", "-b", "tp-1-change"])

    stored = Path.join(root, "stored")
    File.mkdir_p!(stored)
    upload = fn name, path, _sha256 -> File.cp(path, Path.join(stored, name)) end
    download = fn name, path -> File.cp(Path.join(stored, name), path) end

    %{root: root, origin: origin, workspace: workspace, upload: upload, download: download, stored: stored}
  end

  test "a ticket with one commit, one change and one new file comes back equal, with its session", context do
    %{workspace: workspace, root: root} = context
    commit_file!(workspace, "a.txt", "committed\n")
    File.write!(Path.join(workspace, "README.md"), "base\nchanged\n")
    File.write!(Path.join(workspace, "new.txt"), "new\n")
    File.write!(Path.join(workspace, "binary.bin"), <<0, 1, 2, 255>>)
    session = Transcript.session_path(:claude, workspace, "session-1")
    File.mkdir_p!(Path.dirname(session))
    File.write!(session, ~s({"type":"user"}\n))
    File.mkdir_p!(Path.join(Path.dirname(session), "memory"))
    File.write!(Path.join([Path.dirname(session), "memory", "MEMORY.md"]), "the word\n")

    clone = %{workspace: workspace, branch: "tp-1-change", base: "main", session_id: "session-1"}
    assert {:ok, saved} = SavedWork.save(clone, context.upload)

    assert saved.head == head!(workspace)
    assert saved.session_id == "session-1"
    assert Enum.map(saved.pieces, & &1["name"]) == SavedWork.pieces()
    assert Enum.all?(saved.pieces, &(String.length(&1["sha256"]) == 64 and &1["bytes"] > 0))

    # Another VM: a clone made new from the remote, with its own folder.
    other = Path.join([root, "vm-b", "workspace"])
    git!(root, ["clone", "-q", context.origin, other])
    spec_saved = saved |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)

    assert :ok = SavedWork.restore_commits(spec_saved, other, context.download)
    git!(other, ["checkout", "-q", "tp-1-change"])
    assert :ok = SavedWork.restore_files(spec_saved, other, context.download)

    assert head!(other) == saved.head
    assert File.read!(Path.join(other, "README.md")) == "base\nchanged\n"
    assert File.read!(Path.join(other, "new.txt")) == "new\n"
    assert File.read!(Path.join(other, "binary.bin")) == <<0, 1, 2, 255>>
    assert File.read!(Path.join(other, "a.txt")) == "committed\n"
    assert git!(other, ["status", "--porcelain"]) == git!(workspace, ["status", "--porcelain"])
    assert File.read!(Transcript.session_path(:claude, other, "session-1")) == ~s({"type":"user"}\n)
    other_folder = Path.dirname(Transcript.session_path(:claude, other, "session-1"))
    assert File.read!(Path.join([other_folder, "memory", "MEMORY.md"])) == "the word\n"
    refute Enum.any?(File.ls!(other), &String.starts_with?(&1, ".saved-work"))
  end

  test "the saved session and notes do not hold the run's secrets; a note that cannot be redacted fails the save, saying which", context do
    %{workspace: workspace, stored: stored} = context
    secret = "secret-value-of-the-run"
    SecretRedaction.hold([secret])
    on_exit(fn -> SecretRedaction.hold([]) end)

    session = Transcript.session_path(:claude, workspace, "session-1")
    notes = Path.join(Path.dirname(session), "memory")
    File.mkdir_p!(Path.join(notes, "more"))
    File.write!(session, ~s({"type":"user","message":"the token is #{secret}"}\n))
    File.write!(Path.join(notes, "MEMORY.md"), "token: #{secret}\n")
    File.write!(Path.join([notes, "more", "plain.md"]), "nothing secret\n")

    clone = %{workspace: workspace, branch: "tp-1-change", base: "main", session_id: "session-1"}
    assert {:ok, %{pieces: pieces}} = SavedWork.save(clone, context.upload)
    assert "session.jsonl" in Enum.map(pieces, & &1["name"])
    refute File.read!(Path.join(stored, "session.jsonl")) =~ secret
    assert File.read!(Path.join(stored, "session.jsonl")) =~ "the token is [redacted]"
    {listed, 0} = System.cmd("tar", ["-tf", Path.join(stored, "memory.tar")])
    assert "memory/more/plain.md" in String.split(listed)
    refute File.read!(Path.join(stored, "memory.tar")) =~ secret

    File.write!(Path.join([notes, "more", "picture.bin"]), <<0, 1>> <> secret)
    assert {:error, "memory.tar: more/picture.bin: it holds the value of one of the run's secrets" <> _rest} = SavedWork.save(clone, context.upload)

    File.rm!(Path.join([notes, "more", "picture.bin"]))
    File.chmod!(Path.join(notes, "MEMORY.md"), 0o000)
    on_exit(fn -> File.chmod(Path.join(notes, "MEMORY.md"), 0o600) end)
    assert {:error, "memory.tar: MEMORY.md: it could not be read: permission denied"} = SavedWork.save(clone, context.upload)
  end

  # SY-132: lines in the shape Claude Code 2.1.337 writes a session (`claude -p --output-format stream-json`), saved in
  # one sandbox and put back in another (another clone path, another home), where the process the runner launches reads
  # it: its HOME's `.claude/projects`, in the folder Claude Code names after the clone's path, long ones cut and hashed.
  test "a session saved in one sandbox and put back in another lands where Claude Code reads it, every line whole and the run's secret gone",
       context do
    %{root: root} = context
    secret = "secret-value-of-the-run"
    SecretRedaction.hold([secret])
    on_exit(fn -> SecretRedaction.hold([]) end)

    long = String.duplicate("w", 210)
    workspace = Path.join([root, "vm-a", long, "workspace"])
    git!(root, ["clone", "-q", context.origin, workspace])
    git!(workspace, ["checkout", "-q", "main"])
    home_a = Path.join(root, "home-a")
    Application.put_env(:symphony_elixir, :claude_projects_dir, Path.join(home_a, ".claude/projects"))

    id = "8844309d-f4c0-4093-92ce-ae5f9d0ab693"
    lines = claude_session_lines(id, workspace, secret)
    session = Transcript.session_path(:claude, workspace, id)
    assert session |> Path.dirname() |> Path.basename() |> String.length() > 200
    File.mkdir_p!(Path.dirname(session))
    File.write!(session, Enum.map_join(lines, "\n", &Jason.encode!/1) <> "\n")

    assert {:ok, saved} = SavedWork.save(%{workspace: workspace, branch: "main", base: "main", session_id: id}, context.upload)
    assert saved.session_id == id
    assert "session.jsonl" in Enum.map(saved.pieces, & &1["name"])

    other = Path.join([root, "vm-b", String.duplicate("v", 220), "workspace"])
    git!(root, ["clone", "-q", context.origin, other])
    home_b = Path.join(root, "home-b")
    Application.put_env(:symphony_elixir, :claude_projects_dir, Path.join(home_b, ".claude/projects"))
    spec_saved = saved |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)
    assert :ok = SavedWork.restore_files(spec_saved, other, context.download)

    folder = String.slice(String.replace(other, ~r/[^A-Za-z0-9]/, "-"), 0, 200)
    [put_back] = Path.wildcard(Path.join([home_b, ".claude/projects", folder <> "-*", id <> ".jsonl"]))
    assert put_back == Transcript.session_path(:claude, other, id)

    restored = put_back |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    assert length(restored) == length(lines)

    for {before, after_round_trip} <- Enum.zip(lines, restored) do
      assert Map.take(after_round_trip, ~w(type sessionId uuid parentUuid cwd)) == Map.take(before, ~w(type sessionId uuid parentUuid cwd))
    end

    refute File.read!(put_back) =~ secret
    assert File.read!(put_back) =~ "the token is [redacted]"
  end

  test "a session that holds no message of the conversation is not saved: Claude Code would not resume it", context do
    %{workspace: workspace} = context
    id = "8844309d-f4c0-4093-92ce-ae5f9d0ab693"
    session = Transcript.session_path(:claude, workspace, id)
    File.mkdir_p!(Path.dirname(session))
    meta = id |> claude_session_lines(workspace, "nothing") |> Enum.take(3)
    File.write!(session, Enum.map_join(meta, "\n", &Jason.encode!/1) <> "\n")

    assert {:ok, %{session_id: nil, pieces: pieces}} = SavedWork.save(%{workspace: workspace, branch: "tp-1-change", base: "main", session_id: id}, context.upload)
    refute "session.jsonl" in Enum.map(pieces, & &1["name"])
  end

  defp claude_session_lines(id, cwd, secret) do
    [
      %{"type" => "api-request-route", "provider" => "anthropic", "credential" => "none", "sessionId" => id},
      %{"type" => "queue-operation", "operation" => "enqueue", "timestamp" => "2026-12-23T09:16:52.424Z", "sessionId" => id, "content" => "say hi"},
      %{"type" => "queue-operation", "operation" => "dequeue", "timestamp" => "2026-12-23T09:16:52.426Z", "sessionId" => id},
      %{
        "parentUuid" => nil,
        "isSidechain" => false,
        "type" => "user",
        "message" => %{"role" => "user", "content" => "the token is #{secret}"},
        "uuid" => "cb982f64-053b-466e-9c30-bf444d073459",
        "timestamp" => "2026-12-23T09:16:52.486Z",
        "cwd" => cwd,
        "sessionId" => id,
        "version" => "2.1.337"
      },
      %{
        "parentUuid" => "cb982f64-053b-466e-9c30-bf444d073459",
        "isSidechain" => false,
        "type" => "assistant",
        "message" => %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "hi"}]},
        "uuid" => "39d02059-9c19-45c6-bfe3-bbcbfcc893ac",
        "timestamp" => "2026-12-23T09:16:52.562Z",
        "cwd" => cwd,
        "sessionId" => id,
        "version" => "2.1.337"
      }
    ]
  end

  test "a change or a new file that holds the run's secret fails the save, naming the file: taking it out would change the work",
       context do
    %{workspace: workspace} = context
    secret = "secret-value-of-the-run"
    SecretRedaction.hold([secret])
    on_exit(fn -> SecretRedaction.hold([]) end)
    clone = %{workspace: workspace, branch: "tp-1-change", base: "main", session_id: nil}

    File.write!(Path.join(workspace, "README.md"), "base\ntoken: #{secret}\n")
    assert {:error, "changes.patch: README.md holds the value of one of the run's secrets" <> _why} = SavedWork.save(clone, context.upload)

    File.write!(Path.join(workspace, "README.md"), "base\nchanged\n")
    File.mkdir_p!(Path.join(workspace, "config"))
    File.write!(Path.join([workspace, "config", "plain.txt"]), "nothing secret\n")
    File.write!(Path.join([workspace, "config", "local.bin"]), <<0, 1>> <> secret)
    assert {:error, "untracked.tar: config/local.bin holds the value of one of the run's secrets" <> _why} = SavedWork.save(clone, context.upload)

    File.rm!(Path.join([workspace, "config", "local.bin"]))
    File.chmod!(Path.join([workspace, "config", "plain.txt"]), 0o000)
    on_exit(fn -> File.chmod(Path.join([workspace, "config", "plain.txt"]), 0o644) end)
    assert {:error, "untracked.tar: config/plain.txt could not be read: permission denied"} = SavedWork.save(clone, context.upload)

    File.chmod!(Path.join([workspace, "config", "plain.txt"]), 0o644)
    assert {:ok, %{pieces: pieces}} = SavedWork.save(clone, context.upload)
    assert Enum.map(pieces, & &1["name"]) == ["changes.patch", "untracked.tar"]
  end

  test "a clean clone whose branch its remote has saves nothing but its head", context do
    %{workspace: workspace} = context
    git!(workspace, ["push", "-q", "-u", "origin", "tp-1-change"])

    assert {:ok, %{pieces: [], session_id: nil}} = SavedWork.save(%{workspace: workspace, branch: "tp-1-change", base: "main", session_id: "gone"}, context.upload)
    assert {:ok, %{pieces: []}} = SavedWork.save(%{workspace: workspace, branch: nil, base: "main", session_id: nil}, context.upload)
    assert :ok = SavedWork.restore_commits(%{"branch" => "tp-1-change", "pieces" => []}, workspace, context.download)
    assert :ok = SavedWork.restore_files(%{"pieces" => []}, workspace, context.download)
  end

  test "a branch with no remote branch saves its commits past the base", context do
    %{workspace: workspace} = context
    commit_file!(workspace, "a.txt", "a\n")

    assert {:ok, %{pieces: [%{"name" => "commits.bundle"}]}} = SavedWork.save(%{workspace: workspace, branch: "tp-1-change", base: "gone", session_id: nil}, context.upload)
    assert {:ok, %{pieces: [%{"name" => "commits.bundle"}]}} = SavedWork.save(%{workspace: workspace, branch: "tp-1-change", session_id: nil}, context.upload)
  end

  test "a clone whose run ended before it made the branch saves its files, and no commits", context do
    %{workspace: workspace} = context
    File.write!(Path.join(workspace, "notes.txt"), "kept\n")

    assert {:ok, %{branch: "never-made", pieces: [%{"name" => "untracked.tar"}]}} =
             SavedWork.save(%{workspace: workspace, branch: "never-made", base: "main", session_id: nil}, context.upload)
  end

  test "a piece that is not sent, or fails to be made, says which and why", context do
    %{workspace: workspace} = context
    File.write!(Path.join(workspace, "new.txt"), "new\n")
    refusing = fn _name, _path, _sha256 -> {:error, :closed} end

    assert {:error, "untracked.tar could not be sent: the connection closed before an answer came"} =
             SavedWork.save(%{workspace: workspace, branch: "tp-1-change", base: "main", session_id: nil}, refusing)

    assert {:error, "git rev-parse exited " <> _rest} = SavedWork.save(%{workspace: Path.join(context.root, "none"), branch: nil, base: "main", session_id: nil}, refusing)

    File.mkdir_p!(Path.join(context.root, "empty"))
    git!(context.root, ["init", "-q", Path.join(context.root, "empty")])
    File.write!(Path.join([context.root, "empty", "x"]), "x")
    assert {:error, "git rev-parse exited " <> _rest} = SavedWork.save(%{workspace: Path.join(context.root, "empty"), branch: nil, base: "main", session_id: nil}, refusing)
  end

  test "a piece is fetched where the sandbox's user may write: a Linux sandbox's clone has the container's root beside it" do
    root = Path.join(System.tmp_dir!(), "saved-work-root-#{System.unique_integer([:positive])}")
    workspace = Path.join(root, "work")
    File.mkdir_p!(workspace)
    File.chmod!(root, 0o555)

    on_exit(fn ->
      File.chmod!(root, 0o755)
      File.rm_rf!(root)
    end)

    saved = %{"pieces" => [%{"name" => "changes.patch", "sha256" => "unused"}]}
    test = self()

    fetch = fn _name, path ->
      send(test, {:fetched_to, Path.dirname(path)})
      {:error, :enoent}
    end

    assert {:error, "changes.patch could not be fetched: no such file or directory"} = SavedWork.restore_files(saved, workspace, fetch)
    assert_received {:fetched_to, folder}
    assert %File.Stat{access: :read_write} = File.stat!(folder)
  end

  test "a piece whose SHA-256 differs, or that cannot be fetched or applied, stops the restore", context do
    %{workspace: workspace} = context
    File.write!(Path.join(workspace, "README.md"), "changed\n")
    {:ok, saved} = SavedWork.save(%{workspace: workspace, branch: "tp-1-change", base: "main", session_id: nil}, context.upload)
    saved = saved |> Map.new(fn {key, value} -> {Atom.to_string(key), value} end)

    File.write!(Path.join(context.stored, "changes.patch"), "tampered")
    assert {:error, "changes.patch is not the piece saved: its SHA-256 differs"} = SavedWork.restore_files(saved, workspace, context.download)
    assert {:error, "changes.patch could not be fetched: no such file or directory"} = SavedWork.restore_files(saved, workspace, fn _name, _path -> {:error, :enoent} end)

    garbage = "garbage\n"
    piece = %{"name" => "changes.patch", "sha256" => sha256(garbage)}
    put = fn _name, path -> File.write(path, garbage) end
    assert {:error, "changes.patch: git apply exited " <> _rest} = SavedWork.restore_files(%{"pieces" => [piece]}, workspace, put)

    session = %{"name" => "session.jsonl", "sha256" => sha256(garbage)}
    assert {:error, "session.jsonl: the saved work names no session for its session file"} = SavedWork.restore_files(%{"pieces" => [session]}, workspace, put)

    bundle = %{"name" => "commits.bundle", "sha256" => sha256(garbage)}
    assert {:error, "git fetch exited " <> _rest} = SavedWork.restore_commits(%{"branch" => "tp-1-change", "pieces" => [bundle]}, workspace, put)
  end

  defp sha256(text), do: :sha256 |> :crypto.hash(text) |> Base.encode16(case: :lower)

  defp identity!(workspace) do
    git!(workspace, ["config", "user.name", "Test"])
    git!(workspace, ["config", "user.email", "test@example.com"])
  end

  defp commit_file!(workspace, name, content) do
    File.write!(Path.join(workspace, name), content)
    git!(workspace, ["add", name])
    git!(workspace, ["commit", "-q", "-m", "add #{name}"])
  end

  defp head!(workspace), do: workspace |> git!(["rev-parse", "HEAD"]) |> String.trim()

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    output
  end
end
