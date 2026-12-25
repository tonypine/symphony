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

  defp keep(run_id, key, bytes, digest \\ nil) do
    received = GalleryBasePictures.receiving_file()
    File.write!(received, bytes)
    {GalleryBasePictures.keep(run_id, key, received, digest || digest(bytes)), received}
  end

  defp digest(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  test "what one ticket's QA run kept, another ticket's of the same repository reads, and no other repository's" do
    assert GalleryBasePictures.fetch_path("qa-1", @key) == {:error, :none}
    assert {:ok, _received} = keep("qa-1", @key, "pictures")
    assert {:ok, path} = GalleryBasePictures.fetch_path("qa-2", @key)
    assert File.read!(path) == "pictures"
    assert GalleryBasePictures.fetch_path("qa-other", @key) == {:error, :none}
    assert GalleryBasePictures.fetch_path("qa-2", String.duplicate("b", 64)) == {:error, :none}
  end

  test "a run that is no QA run, one Symphony does not know, a key that is none and other bytes are refused, and leave nothing" do
    for {run_id, key, digest, refusal} <- [
          {"code", @key, nil, :not_a_qa_run},
          {"gone", @key, nil, :unknown_run},
          {"qa-1", "../" <> @key, nil, :invalid_key},
          {"qa-1", @key, digest("other"), :sha256_differs}
        ] do
      assert {{:error, ^refusal}, received} = keep(run_id, key, "pictures", digest)
      refute File.exists?(received)
    end

    assert GalleryBasePictures.fetch_path("code", @key) == {:error, :not_a_qa_run}
    assert GalleryBasePictures.fetch_path("qa-1", @key) == {:error, :none}
  end

  test "pictures whose bytes changed on the disk are removed when asked for, never served" do
    {:ok, _received} = keep("qa-1", @key, "pictures")
    {:ok, path} = GalleryBasePictures.fetch_path("qa-1", @key)
    File.write!(path, "pict")
    assert GalleryBasePictures.fetch_path("qa-1", @key) == {:error, :damaged}
    assert GalleryBasePictures.fetch_path("qa-1", @key) == {:error, :none}
  end

  test "pictures kept two days ago, and an upload cut off then, are removed; newer ones stay", %{root: root} do
    now = System.os_time(:second)
    {:ok, _received} = keep("qa-1", @key, "old")
    {:ok, old} = GalleryBasePictures.fetch_path("qa-1", @key)
    cut_off = GalleryBasePictures.receiving_file()
    File.write!(cut_off, "half")
    for path <- [old, cut_off], do: File.touch!(path, now - 2 * @day)

    {:ok, _received} = keep("qa-1", String.duplicate("b", 64), "new")
    refute File.exists?(old) or File.exists?(cut_off)
    assert {:ok, new} = GalleryBasePictures.fetch_path("qa-1", String.duplicate("b", 64))
    :ok = GalleryBasePictures.remove_old(now + @day)
    assert File.exists?(new)

    File.chmod!(Path.join(root, "mayor"), 0o500)
    on_exit(fn -> File.chmod(Path.join(root, "mayor"), 0o700) end)
    assert capture_log(fn -> GalleryBasePictures.remove_old(now + 3 * @day) end) =~ "Couldn't remove the Gallery pictures of a base"
    assert {{:error, {:unwritten, :eacces}}, _received} = keep("qa-1", @key, "unwritten")
  end

  test "they are kept in Symphony's state folder" do
    Application.delete_env(:symphony_elixir, :gallery_base_pictures_root)
    assert GalleryBasePictures.root() == Path.join(SymphonyElixir.Paths.state_root(), "gallery-bases")
  end
end
