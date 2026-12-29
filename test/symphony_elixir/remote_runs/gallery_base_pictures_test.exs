defmodule SymphonyElixir.RemoteRuns.GalleryBasePicturesTest do
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.RemoteRuns.GalleryBasePictures

  @key String.duplicate("a", 64)
  @day 86_400

  setup do
    root = Path.join(System.tmp_dir!(), "gallery-bases-#{System.unique_integer([:positive])}")
    Application.put_env(:symphony_elixir, :gallery_base_pictures_root, root)

    on_exit(fn ->
      Application.delete_env(:symphony_elixir, :gallery_base_pictures_root)
      File.rm_rf(root)
    end)

    for {run_id, repo_key, kind} <- [{"qa-1", "mayor", :qa}, {"qa-2", "mayor", "qa"}, {"qa-other", "other", "qa"}, {"code", "mayor", "implementation"}] do
      ticket = %{repo_key: repo_key, issue_id: run_id, identifier: run_id}
      :ok = RunStore.put_run_spec(run_id, %{run_id: run_id, kind: kind, ticket: ticket, steps: []})
    end

    %{root: root}
  end

  defp put_picture(run_id, bytes, sha256 \\ nil) do
    received = GalleryBasePictures.receiving_file()
    File.write!(received, bytes)
    {GalleryBasePictures.put_picture(run_id, received, sha256 || digest(bytes)), received}
  end

  # A set of pictures by name, each sent when Symphony says it lacks it: what it lacked, by name.
  defp keep(run_id, key, pictures) do
    set = Map.new(pictures, fn {name, bytes} -> {name, digest(bytes)} end)

    with {:ok, missing} <- GalleryBasePictures.keep(run_id, key, set) do
      lacked = Map.filter(pictures, fn {name, _bytes} -> set[name] in missing end)
      for {_name, bytes} <- lacked, do: assert({:ok, _received} = put_picture(run_id, bytes))
      if missing != [], do: assert(GalleryBasePictures.keep(run_id, key, set) == {:ok, []})
      lacked |> Map.keys() |> Enum.sort()
    end
  end

  defp read(run_id, sha256) do
    with {:ok, path} <- GalleryBasePictures.picture_path(run_id, sha256), do: File.read!(path)
  end

  defp digest(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp key(n), do: n |> Integer.to_string() |> String.pad_leading(64, "0")

  test "what one ticket's QA run kept, another ticket's of the same repository reads, and no other repository's" do
    assert GalleryBasePictures.fetch_set("qa-1", @key) == {:error, :none}
    assert keep("qa-1", @key, %{"a.png" => "one"}) == ["a.png"]
    assert GalleryBasePictures.fetch_set("qa-2", @key) == {:ok, %{"a.png" => digest("one")}}
    assert read("qa-2", digest("one")) == "one"
    assert {GalleryBasePictures.fetch_set("qa-other", @key), read("qa-other", digest("one"))} == {{:error, :none}, {:error, :none}}
    assert GalleryBasePictures.fetch_set("qa-2", key(1)) == {:error, :none}
  end

  test "a picture another set holds is never asked for again, and a set is kept only once all its pictures are", %{root: root} do
    assert keep("qa-1", @key, %{"a.png" => "one", "b.png" => "two", "b-again.png" => "two"}) == ["a.png", "b-again.png", "b.png"]
    set = %{"a.png" => digest("one"), "c.png" => digest("three")}
    assert GalleryBasePictures.keep("qa-2", key(1), set) == {:ok, [digest("three")]}
    assert GalleryBasePictures.fetch_set("qa-2", key(1)) == {:error, :none}
    assert {:ok, _received} = put_picture("qa-2", "three")
    assert GalleryBasePictures.keep("qa-2", key(1), set) == {:ok, []}
    assert GalleryBasePictures.fetch_set("qa-1", key(1)) == {:ok, set}
    assert root |> Path.join("mayor/pictures") |> File.ls!() |> length() == 3
    # Asked again after an answer that was lost.
    assert GalleryBasePictures.keep("qa-2", key(1), set) == {:ok, []}
  end

  test "a run that is no QA run, one Symphony does not know, a name that is none, a set that is none and other bytes are refused, and leave nothing", %{root: root} do
    for {run_id, sha256, refusal} <- [
          {"code", digest("picture"), :not_a_qa_run},
          {"gone", digest("picture"), :unknown_run},
          {"qa-1", "../" <> digest("picture"), :invalid_key},
          {"qa-1", digest("other"), :sha256_differs}
        ] do
      assert {{:error, ^refusal}, received} = put_picture(run_id, "picture", sha256)
      refute File.exists?(received)
    end

    for {run_id, key, set, refusal} <- [
          {"code", @key, %{}, :not_a_qa_run},
          {"qa-1", "../" <> @key, %{}, :invalid_key},
          {"qa-1", @key, nil, :invalid_set},
          {"qa-1", @key, %{"a.png" => "../" <> @key}, :invalid_set},
          {"qa-1", @key, %{"a.png" => 1}, :invalid_set}
        ] do
      assert GalleryBasePictures.keep(run_id, key, set) == {:error, refusal}
    end

    assert GalleryBasePictures.fetch_set("code", @key) == {:error, :not_a_qa_run}
    assert GalleryBasePictures.picture_path("code", @key) == {:error, :not_a_qa_run}
    refute File.exists?(Path.join(root, "mayor"))
  end

  test "a picture whose bytes changed on the disk is removed when asked for, never served, and its set is none until it is sent again" do
    pictures = %{"a.png" => "one", "b.png" => "two"}
    keep("qa-1", @key, pictures)
    {:ok, path} = GalleryBasePictures.picture_path("qa-1", digest("one"))
    File.write!(path, "on")
    assert read("qa-1", digest("one")) == {:error, :damaged}
    assert read("qa-1", digest("one")) == {:error, :none}
    assert GalleryBasePictures.fetch_set("qa-1", @key) == {:error, :none}
    assert keep("qa-1", @key, pictures) == ["a.png"]
    assert {:ok, _set} = GalleryBasePictures.fetch_set("qa-1", @key)
  end

  test "what was last used two days ago, and a sending cut off then, are removed; a picture a newer set holds stays", %{root: root} do
    now = System.os_time(:second)
    keep("qa-1", @key, %{"a.png" => "one", "b.png" => "two"})
    cut_off = GalleryBasePictures.receiving_file()
    File.write!(cut_off, "half")
    for path <- Path.wildcard(Path.join(root, "**"), match_dot: true), File.regular?(path), do: File.touch!(path, now - 2 * @day + 60)
    # Used again: by the new set, whose other picture is new.
    assert keep("qa-1", key(1), %{"b.png" => "two", "c.png" => "three"}) == ["c.png"]

    :ok = GalleryBasePictures.remove_old(now + 120)
    refute File.exists?(cut_off)
    assert {GalleryBasePictures.fetch_set("qa-1", @key), read("qa-1", digest("one"))} == {{:error, :none}, {:error, :none}}
    assert {:ok, _set} = GalleryBasePictures.fetch_set("qa-1", key(1))
    assert read("qa-1", digest("two")) == "two"

    pictures = Path.join(root, "mayor/pictures")
    File.chmod!(pictures, 0o500)
    on_exit(fn -> File.chmod(pictures, 0o700) end)
    assert capture_log(fn -> GalleryBasePictures.remove_old(now + 3 * @day) end) =~ "of the Gallery pictures Symphony keeps: permission denied"
    assert {{:error, {:unwritten, :eacces}}, received} = put_picture("qa-1", "four")
    refute File.exists?(received)
  end

  test "a repository keeps the twenty sets kept or read last, ten trees at two sizes: one more removes the one unused the longest, and no other repository's", %{root: root} do
    now = System.os_time(:second)
    keep("qa-other", @key, %{"a.png" => "other"})

    for n <- 1..20 do
      keep("qa-1", key(n), %{"a.png" => "pictures #{n}"})
      File.touch!(Path.join([root, "mayor", key(n) <> ".json"]), now - 100 + n)
    end

    # The oldest kept is the base a pass reads now.
    assert {:ok, _set} = GalleryBasePictures.fetch_set("qa-2", key(1))
    keep("qa-1", key(21), %{"a.png" => "pictures 21"})
    assert root |> Path.join("mayor/*.json") |> Path.wildcard() |> length() == 20
    assert GalleryBasePictures.fetch_set("qa-1", key(2)) == {:error, :none}
    for n <- [1, 3, 20, 21], do: assert({:ok, _set} = GalleryBasePictures.fetch_set("qa-1", key(n)))
    assert {:ok, _set} = GalleryBasePictures.fetch_set("qa-other", @key)

    # One that can't be read is the first to go.
    unreadable = Path.join([root, "mayor", key(22) <> ".json"])
    File.ln_s!("nowhere", unreadable)
    keep("qa-1", key(23), %{"a.png" => "pictures 23"})
    assert {:error, :enoent} = File.lstat(unreadable)
  end

  test "a set that can't be written is refused with the cause, and leaves nothing", %{root: root} do
    keep("qa-1", @key, %{"a.png" => "one"})
    set = %{"b.png" => digest("one")}
    receiving = Path.join(root, ".receiving")
    folder = Path.join(root, "mayor")
    on_exit(fn -> for path <- [receiving, folder], do: File.chmod(path, 0o700) end)

    File.chmod!(folder, 0o500)
    assert GalleryBasePictures.keep("qa-1", key(1), set) == {:error, {:unwritten, :eacces}}
    assert File.ls!(receiving) == []
    File.chmod!(receiving, 0o500)
    assert GalleryBasePictures.keep("qa-1", key(1), set) == {:error, {:unwritten, :eacces}}
  end

  test "they are kept in Symphony's state folder" do
    Application.delete_env(:symphony_elixir, :gallery_base_pictures_root)
    assert GalleryBasePictures.root() == Path.join(SymphonyElixir.Paths.state_root(), "gallery-bases")
  end
end
