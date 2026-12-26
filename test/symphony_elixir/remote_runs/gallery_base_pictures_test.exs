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

  defp put_piece(run_id, key, piece, bytes, digest \\ nil) do
    received = GalleryBasePictures.receiving_file()
    File.write!(received, bytes)
    {GalleryBasePictures.put_piece(run_id, key, piece, received, digest || digest(bytes)), received}
  end

  # Pictures of one piece, sent and kept.
  defp keep(run_id, key, bytes) do
    with {:ok, _received} <- put_piece(run_id, key, "1", bytes), do: GalleryBasePictures.keep(run_id, key, 1, digest(bytes))
  end

  defp receiving(root), do: root |> Path.join(".receiving") |> File.ls!()

  defp digest(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  test "what one ticket's QA run kept, another ticket's of the same repository reads, and no other repository's" do
    assert GalleryBasePictures.fetch_path("qa-1", @key) == {:error, :none}
    assert keep("qa-1", @key, "pictures") == :ok
    assert {:ok, path} = GalleryBasePictures.fetch_path("qa-2", @key)
    assert File.read!(path) == "pictures"
    assert GalleryBasePictures.fetch_path("qa-other", @key) == {:error, :none}
    assert GalleryBasePictures.fetch_path("qa-2", String.duplicate("b", 64)) == {:error, :none}
  end

  test "pictures sent in pieces are kept once every piece and the SHA-256 of the whole are in, and never before", %{root: root} do
    whole = digest("onetwothree")
    # In any order, one of them again.
    for {piece, bytes} <- [{"3", "three"}, {"1", "one"}, {"1", "one"}] do
      assert {:ok, _received} = put_piece("qa-1", @key, piece, bytes)
    end

    assert GalleryBasePictures.fetch_path("qa-1", @key) == {:error, :none}
    assert GalleryBasePictures.keep("qa-1", @key, 3, whole) == {:error, :piece_missing}
    assert GalleryBasePictures.fetch_path("qa-1", @key) == {:error, :none}
    assert receiving(root) == []

    send_all = fn run_id ->
      for {piece, bytes} <- [{"1", "one"}, {"2", "two"}, {"3", "three"}], do: {:ok, _received} = put_piece(run_id, @key, piece, bytes)
    end

    for {pieces, sha256} <- [{2, whole}, {3, digest("other")}, {3, "../../" <> whole}] do
      send_all.("qa-1")
      assert GalleryBasePictures.keep("qa-1", @key, pieces, sha256) == {:error, :sha256_differs}
      assert GalleryBasePictures.fetch_path("qa-1", @key) == {:error, :none}
    end

    # Another run's pieces of the same key are its own.
    send_all.("qa-1")
    assert GalleryBasePictures.keep("qa-2", @key, 3, whole) == {:error, :piece_missing}
    assert GalleryBasePictures.keep("qa-1", @key, 3, whole) == :ok
    assert {:ok, path} = GalleryBasePictures.fetch_path("qa-2", @key)
    assert File.read!(path) == "onetwothree"
    # An answer that was lost is asked for again.
    assert GalleryBasePictures.keep("qa-1", @key, 3, whole) == :ok
    assert receiving(root) == []
  end

  test "pieces that together pass the most an entry may take are refused", %{root: root} do
    Application.put_env(:symphony_elixir, :gallery_base_pictures_max_bytes, 6)
    on_exit(fn -> Application.delete_env(:symphony_elixir, :gallery_base_pictures_max_bytes) end)
    assert {:ok, _received} = put_piece("qa-1", @key, "1", "1234")
    assert {:ok, _received} = put_piece("qa-1", @key, "1", "123456")
    assert {{:error, :too_large}, received} = put_piece("qa-1", @key, "2", "7")
    refute File.exists?(received)
    assert [_the_first] = receiving(root)
  end

  test "a run that is no QA run, one Symphony does not know, a key or a piece that is none and other bytes are refused, and leave nothing" do
    for {run_id, key, piece, digest, refusal} <- [
          {"code", @key, "1", nil, :not_a_qa_run},
          {"gone", @key, "1", nil, :unknown_run},
          {"qa-1", "../" <> @key, "1", nil, :invalid_key},
          {"qa-1", @key, "0", nil, :invalid_piece},
          {"qa-1", @key, "100", nil, :invalid_piece},
          {"qa-1", @key, "../1", nil, :invalid_piece},
          {"qa-1", @key, "1", digest("other"), :sha256_differs}
        ] do
      assert {{:error, ^refusal}, received} = put_piece(run_id, key, piece, "pictures", digest)
      refute File.exists?(received)
    end

    assert GalleryBasePictures.keep("code", @key, 1, digest("pictures")) == {:error, :not_a_qa_run}
    assert GalleryBasePictures.keep("qa-1", @key, nil, digest("pictures")) == {:error, :invalid_piece}

    assert GalleryBasePictures.fetch_path("code", @key) == {:error, :not_a_qa_run}
    assert GalleryBasePictures.fetch_path("qa-1", @key) == {:error, :none}
  end

  test "pictures whose bytes changed on the disk are removed when asked for, never served" do
    :ok = keep("qa-1", @key, "pictures")
    {:ok, path} = GalleryBasePictures.fetch_path("qa-1", @key)
    File.write!(path, "pict")
    assert GalleryBasePictures.fetch_path("qa-1", @key) == {:error, :damaged}
    assert GalleryBasePictures.fetch_path("qa-1", @key) == {:error, :none}
  end

  test "pictures kept two days ago, and a sending cut off then, are removed; newer ones stay", %{root: root} do
    now = System.os_time(:second)
    :ok = keep("qa-1", @key, "old")
    {:ok, old} = GalleryBasePictures.fetch_path("qa-1", @key)
    cut_off = GalleryBasePictures.receiving_file()
    File.write!(cut_off, "half")
    for path <- [old, cut_off], do: File.touch!(path, now - 2 * @day)

    :ok = keep("qa-1", String.duplicate("b", 64), "new")
    refute File.exists?(old) or File.exists?(cut_off)
    assert {:ok, new} = GalleryBasePictures.fetch_path("qa-1", String.duplicate("b", 64))
    :ok = GalleryBasePictures.remove_old(now + @day)
    assert File.exists?(new)

    File.chmod!(Path.join(root, "mayor"), 0o500)
    on_exit(fn -> File.chmod(Path.join(root, "mayor"), 0o700) end)
    assert capture_log(fn -> GalleryBasePictures.remove_old(now + 3 * @day) end) =~ "Couldn't remove the Gallery pictures of a base"
    assert keep("qa-1", @key, "unwritten") == {:error, {:unwritten, :eacces}}
  end

  test "a repository keeps the twenty sets kept or read last, ten trees at two sizes: one more removes the one unused the longest, and no other repository's", %{root: root} do
    now = System.os_time(:second)
    key = fn n -> n |> Integer.to_string() |> String.pad_leading(64, "0") end
    :ok = keep("qa-other", @key, "other")

    for n <- 1..20 do
      :ok = keep("qa-1", key.(n), "pictures #{n}")
      {:ok, path} = GalleryBasePictures.fetch_path("qa-1", key.(n))
      File.touch!(path, now - 100 + n)
    end

    # The oldest kept is the base a pass reads now.
    assert {:ok, _path} = GalleryBasePictures.fetch_path("qa-2", key.(1))
    :ok = keep("qa-1", key.(21), "pictures 21")
    assert root |> Path.join("mayor") |> File.ls!() |> length() == 20
    assert GalleryBasePictures.fetch_path("qa-1", key.(2)) == {:error, :none}
    for n <- [1, 3, 20, 21], do: assert({:ok, _path} = GalleryBasePictures.fetch_path("qa-1", key.(n)))
    assert {:ok, _path} = GalleryBasePictures.fetch_path("qa-other", @key)

    # One that can't be read is the first to go.
    unreadable = Path.join([root, "mayor", key.(22) <> ".gone.tar"])
    File.ln_s!("nowhere", unreadable)
    :ok = keep("qa-1", key.(23), "pictures 23")
    assert {:error, :enoent} = File.lstat(unreadable)
  end

  test "pieces that can't be joined are refused with the cause", %{root: root} do
    {:ok, _received} = put_piece("qa-1", @key, "1", "bytes")
    receiving = Path.join(root, ".receiving")
    File.chmod!(receiving, 0o500)
    on_exit(fn -> File.chmod(receiving, 0o700) end)

    assert GalleryBasePictures.keep("qa-1", @key, 1, digest("bytes")) == {:error, {:unwritten, :eacces}}
  end

  test "they are kept in Symphony's state folder" do
    Application.delete_env(:symphony_elixir, :gallery_base_pictures_root)
    assert GalleryBasePictures.root() == Path.join(SymphonyElixir.Paths.state_root(), "gallery-bases")
  end
end
