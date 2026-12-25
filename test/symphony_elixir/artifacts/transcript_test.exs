defmodule SymphonyElixir.Artifacts.TranscriptTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.Artifacts.Transcript

  @session "5f0c6a52-0e4b-4c4f-9d8e-2a1b3c4d5e6f"

  setup do
    root = Path.join(System.tmp_dir!(), "symphony-transcripts-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous = Application.get_env(:symphony_elixir, :claude_projects_dir)
    Application.put_env(:symphony_elixir, :claude_projects_dir, root)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:symphony_elixir, :claude_projects_dir, previous),
        else: Application.delete_env(:symphony_elixir, :claude_projects_dir)

      File.rm_rf(root)
    end)

    %{root: root}
  end

  test "the root is Claude Code's projects folder unless the application names another", %{root: root} do
    assert Transcript.root(:claude) == root

    Application.delete_env(:symphony_elixir, :claude_projects_dir)
    assert Transcript.root(:claude) == Path.expand("~/.claude/projects")
  end

  describe "a Claude Code session's own transcript" do
    test "sits in the folder named after its working directory, every other character as a dash", %{root: root} do
      repo = write!(root, "-Users-tonypine-repos-symphony/#{@session}.jsonl")
      workspace = write!(root, "-Users-tonypine-symphony-workspaces-symphony-TP-1082/#{@session}.jsonl")

      assert Transcript.locate(:claude, "/Users/tonypine/repos/symphony", @session, nil) == {:ok, repo}
      assert Transcript.locate(:claude, "/Users/tonypine/symphony-workspaces/symphony/TP-1082", @session, nil) == {:ok, workspace}
    end

    # The folder Claude Code 2.1.337 wrote for this working directory (SY-132's trial): a name past 200
    # characters is cut there and ends in a hash of the path.
    test "of a long working directory sits in the folder Claude Code cuts and names with a hash of the path", %{root: root} do
      cwd = "/tmp/wsA/" <> String.duplicate("a", 120) <> "/" <> String.duplicate("b", 120)
      folder = String.slice("-tmp-wsA-" <> String.duplicate("a", 120) <> "-" <> String.duplicate("b", 120), 0, 200) <> "-1l4fcu"

      assert Transcript.session_path(:claude, cwd, @session) == Path.join([root, folder, @session <> ".jsonl"])
      assert Transcript.locate(:claude, cwd, @session, nil) == :none
      path = write!(root, "#{folder}/#{@session}.jsonl")
      assert Transcript.locate(:claude, cwd, @session, nil) == {:ok, path}
    end

    test "names a character outside the letters and digits with one dash, as Claude Code does", %{root: root} do
      assert Transcript.session_path(:claude, "/w/café", @session) == Path.join([root, "-w-caf-", @session <> ".jsonl"])
    end

    test "is none when the file is missing, or the session has no id or working directory", %{root: root} do
      write!(root, "-w/#{@session}.jsonl")

      assert Transcript.locate(:claude, "/w", "another-session", nil) == :none
      assert Transcript.locate(:claude, "/w", nil, nil) == :none
      assert Transcript.locate(:claude, nil, @session, nil) == :none
      assert Transcript.locate(:claude, "", @session, nil) == :none
    end

    test "is none for a session id that would name a path outside its folder", %{root: root} do
      write!(root, "-w/#{@session}.jsonl")
      write!(root, "other/#{@session}.jsonl")

      assert Transcript.locate(:claude, "/w", "../other/#{@session}", nil) == :none
    end
  end

  describe "a session found by its id alone" do
    test "is its file in whichever working directory's folder holds it", %{root: root} do
      qa = write!(root, "-Users-tonypine-symphony-workspaces--qa-symphony-TP-1496-57deb95b1b27/#{@session}.jsonl")

      assert Transcript.find_session(:claude, @session) == {:ok, qa}
    end

    test "is none when no folder holds it, the id names a path, or the runtime keeps none", %{root: root} do
      write!(root, "-w/#{@session}.jsonl")

      assert Transcript.find_session(:claude, "another-session") == :none
      assert Transcript.find_session(:claude, "../-w/#{@session}") == :none
      assert Transcript.find_session(:claude, nil) == :none
      assert Transcript.find_session(:codex, @session) == :none
    end
  end

  describe "a path the run reported" do
    test "is the transcript when it is a .jsonl file in Claude Code's projects folder", %{root: root} do
      reported = write!(root, "-elsewhere/reported.jsonl")
      write!(root, "-w/#{@session}.jsonl")

      assert Transcript.locate(:claude, "/w", @session, reported) == {:ok, reported}
    end

    test "anywhere else, or not .jsonl, is ignored and logged, and the session's own file is used", %{root: root} do
      own = write!(root, "-w/#{@session}.jsonl")
      outside = write!(System.tmp_dir!(), "symphony-outside-#{System.unique_integer([:positive])}.jsonl")
      on_exit(fn -> File.rm(outside) end)
      not_jsonl = write!(root, "-w/notes.txt")

      for reported <- [outside, not_jsonl, root <> "-sibling/x.jsonl"] do
        log = capture_log(fn -> assert Transcript.locate(:claude, "/w", @session, reported) == {:ok, own} end)
        assert log =~ "Ignoring the reported transcript path #{inspect(reported)}: a transcript is a .jsonl file under #{root}"
      end

      assert capture_log(fn -> assert Transcript.locate(:claude, "/nowhere", @session, outside) == :none end) =~ "Ignoring"
      assert capture_log(fn -> assert Transcript.locate(:claude, "/w", @session, "") == {:ok, own} end) == ""
    end
  end

  describe "a session file split in parts" do
    test "stays whole while it fits, and is cut between entries when it does not" do
      assert Transcript.split(~s({"n":1}\n{"n":2}\n), 16) == [~s({"n":1}\n{"n":2}\n)]
      assert Transcript.split(~s({"n":1}\n{"n":2}\n), 10) == [~s({"n":1}\n), ~s({"n":2}\n)]
      assert Enum.map(1..2, &Transcript.part_label("Session", &1, 2)) == ["Session, part 1 of 2", "Session, part 2 of 2"]
      assert Transcript.part_label("Session", 1, 1) == "Session"
    end

    test "says in the place of an entry cut off inside a character how large it was, and keeps the rest" do
      assert [kept] = Transcript.split(~s({"n":1}\n{"n":"\xC3), 1_000)
      assert [~s({"n":1}), left_out] = String.split(kept, "\n", trim: true)
      assert %{"subtype" => "entry_left_out", "content" => "An entry of 7 bytes is left out here: it is not text."} = Jason.decode!(left_out)
    end
  end

  test "a Codex session, or one of no known runtime, has none", %{root: root} do
    reported = write!(root, "-w/#{@session}.jsonl")

    assert Transcript.locate(:codex, "/w", @session, reported) == :none
    assert Transcript.locate(nil, "/w", @session, reported) == :none
  end

  defp write!(dir, relative) do
    path = Path.join(dir, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, ~s({"type":"user"}\n))
    path
  end
end
