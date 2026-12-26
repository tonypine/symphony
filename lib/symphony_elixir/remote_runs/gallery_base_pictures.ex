defmodule SymphonyElixir.RemoteRuns.GalleryBasePictures do
  @moduledoc """
  The pictures QA passes drew of a base's Gallery, and of a change's, whose tree is the next base once it is merged, kept by
  Symphony so that no later pass of any ticket, on any host, draws the same base again. One tar per key, a set of the
  pictures of one width, under
  `gallery-bases/<repo_key>/` of the state folder, named `<key>.<sha256 of its bytes>.tar`.

  The runner sends the tar as saved work is sent (`SymphonyElixir.RemoteRuns.SavedWork`): in pieces, each with its
  SHA-256 and in one request (`put_piece/5`), then names the whole by how many they are and its SHA-256 (`keep/4`), which
  joins them. Until then nothing of it is in the store: a tar missing a piece, or whose SHA-256 is another, is never
  kept nor served.

  The key is the runner's (`SymphonyElixir.Runner.GalleryBasePictures.key/3`): it is made from all the pictures depend
  on. The repository is the run's own spec's, never the caller's word, and only a QA run reads or writes.

  An entry is removed when, and only when:

    * it was kept, or last read, `@kept_days` ago or more: its key names the day it was drawn, so no pass asks for it by then
      (`remove_old/1`, at each piece received, the one moment the store grows, with what a sending cut off left);
    * another is kept for its repository, and `@most_kept` of the repository's were kept or read since it was;
    * its bytes are not the ones its name says, when a run asks for it (`fetch_path/2`).
  """

  require Logger

  alias SymphonyElixir.Paths
  alias SymphonyElixir.RemoteRuns.RunSpec

  # The bounds of the store: by age, and by how many a repository has. A pass keeps two at most for each width it
  # draws at, its base's and its change's, and only the ones of the latest passes are asked for again: ten trees at two
  # widths. mayor-profile's take 47 MB each (2026-12-26), 1 GB in all.
  @kept_days 2
  @most_kept 20
  # The bound of an entry: ten times the largest Gallery measured (mayor-profile's, 2026-12-25: 506 pictures, a tar of
  # 46 MB), and still what a runner can hold in memory, as it does to compare a base's pictures with the change's.
  @max_bytes 500_000_000
  @most_pieces 99
  @key ~r/\A[0-9a-f]{64}\z/

  @type refusal :: :unknown_run | :not_a_qa_run | :invalid_key | :invalid_piece

  @doc "Where Symphony keeps the pictures."
  @spec root() :: Path.t()
  def root, do: Application.get_env(:symphony_elixir, :gallery_base_pictures_root) || Path.join(Paths.state_root(), "gallery-bases")

  @doc "The most the pictures of one base at one width may take, as one tar; a test sets less."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: Application.get_env(:symphony_elixir, :gallery_base_pictures_max_bytes, @max_bytes)

  @doc "A new file to receive a piece into."
  @spec receiving_file() :: Path.t()
  def receiving_file do
    folder = Path.join(root(), ".receiving")
    File.mkdir_p!(folder)
    Path.join(folder, Integer.to_string(System.unique_integer([:positive])))
  end

  @doc """
  Receives the file `received` as piece `piece` (from "1") of the pictures of `key` run `run_id` sends, when its SHA-256
  is `sha256`; the file is moved, or removed when it is refused. `:too_large` when the pieces with it would pass `max_bytes/0`.
  """
  @spec put_piece(String.t(), String.t(), String.t(), Path.t(), String.t()) ::
          :ok | {:error, refusal() | :sha256_differs | :too_large | {:unwritten, File.posix()}}
  def put_piece(run_id, key, piece, received, sha256) do
    :ok = remove_old()

    with {:ok, _folder} <- repository_folder(run_id, key),
         {:ok, number} <- piece_number(piece),
         :ok <- same_digest(received, sha256),
         :ok <- within_max(run_id, key, number, received),
         :ok <- move(received, piece_file(run_id, key, number)) do
      :ok
    else
      {:error, _reason} = error ->
        _removed = File.rm(received)
        error
    end
  end

  @doc """
  Keeps the `pieces` pieces run `run_id` sent, joined, as the pictures of `key` for its repository, when the SHA-256 of the
  whole is `sha256`. The pieces are removed, kept or not. Asked to keep pictures under a key it holds some of, it keeps
  the ones it holds and answers the same.
  """
  @spec keep(String.t(), String.t(), pos_integer(), String.t()) ::
          :ok | {:error, refusal() | :piece_missing | :sha256_differs | {:unwritten, File.posix()}}
  def keep(run_id, key, pieces, sha256) do
    with {:ok, folder} <- repository_folder(run_id, key),
         :ok <- piece_count(pieces) do
      files = Enum.map(1..pieces, &piece_file(run_id, key, &1))
      # The key says what the pictures were drawn from, so the ones already kept under it stay, used now: the same
      # pictures packed a second later are other bytes, and a second set of them would only take another's place.
      answer =
        case folder |> list_files() |> Enum.find(&String.starts_with?(&1, key <> ".")) do
          nil -> join(files, sha256, Path.join(folder, "#{key}.#{sha256}.tar"))
          name -> stamp_used(Path.join(folder, name))
        end

      Enum.each(files, &File.rm/1)
      answer
    end
  end

  defp join(files, sha256, kept) do
    joined = receiving_file()

    answer =
      with :ok <- append_all(files, joined),
           :ok <- same_digest(joined, sha256),
           :ok <- move(joined, kept),
           do: stamp_used(kept)

    _moved_or_removed = File.rm(joined)
    if answer == :ok, do: remove_past_most(kept)
    answer
  end

  # A use is stamped later than every other of its folder: a file's time is in whole seconds, and the order of use is
  # what decides which sets go.
  defp stamp_used(path) do
    folder = Path.dirname(path)
    others = folder |> list_files() |> Enum.map(&Path.join(folder, &1)) |> List.delete(path)
    latest = others |> Enum.map(&last_used/1) |> Enum.max(fn -> 0 end)
    _stamped_or_removed_meanwhile = File.touch(path, max(System.os_time(:second), latest + 1))
    :ok
  end

  # The ones kept or read the longest ago go, never the one just kept.
  defp remove_past_most(kept) do
    folder = Path.dirname(kept)

    folder
    |> list_files()
    |> Enum.map(&Path.join(folder, &1))
    |> List.delete(kept)
    |> Enum.sort_by(&last_used/1, :desc)
    |> Enum.drop(@most_kept - 1)
    |> Enum.each(&remove/1)
  end

  defp last_used(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> mtime
      {:error, _removed_meanwhile} -> 0
    end
  end

  defp append_all(files, joined) do
    Enum.reduce_while(files, :ok, fn file, :ok ->
      case append(file, joined) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # A piece is at most what one request carries, so it is read whole.
  defp append(file, joined) do
    with {:read, {:ok, bytes}} <- {:read, File.read(file)},
         :ok <- File.write(joined, bytes, [:append]) do
      :ok
    else
      {:read, {:error, _none}} -> {:error, :piece_missing}
      {:error, reason} -> {:error, {:unwritten, reason}}
    end
  end

  defp piece_number(piece) do
    case Integer.parse(piece) do
      {number, ""} -> with :ok <- piece_count(number), do: {:ok, number}
      _no_number -> {:error, :invalid_piece}
    end
  end

  defp piece_count(number) when number in 1..@most_pieces, do: :ok
  defp piece_count(_number), do: {:error, :invalid_piece}

  defp piece_file(run_id, key, number), do: Path.join([root(), ".receiving", "#{run_id}.#{key}.#{number}"])

  defp within_max(run_id, key, number, received) do
    others = for other <- 1..@most_pieces, other != number, do: piece_file(run_id, key, other)
    if Enum.sum_by([received | others], &size/1) <= max_bytes(), do: :ok, else: {:error, :too_large}
  end

  defp size(file) do
    case File.stat(file) do
      {:ok, %File.Stat{size: size}} -> size
      {:error, _none} -> 0
    end
  end

  @doc "The file of the pictures of `key` for run `run_id`'s repository, which is from now on the last one read. One whose bytes changed since it was kept is removed, and answered `:damaged`."
  @spec fetch_path(String.t(), String.t()) :: {:ok, Path.t()} | {:error, refusal() | :none | :damaged}
  def fetch_path(run_id, key) do
    with {:ok, folder} <- repository_folder(run_id, key) do
      # Two passes that drew the same base at once left one each: either serves.
      case folder |> list_files() |> Enum.filter(&String.starts_with?(&1, key <> ".")) |> Enum.sort() do
        [] -> {:error, :none}
        [name | _another] -> intact(Path.join(folder, name))
      end
    end
  end

  @doc "Removes what was kept or last read, or was being received, `@kept_days` before `now` (a Unix time) or earlier."
  @spec remove_old(integer()) :: :ok
  def remove_old(now \\ System.os_time(:second)) do
    cutoff = now - @kept_days * 86_400

    for folder <- list_files(root()),
        name <- list_files(Path.join(root(), folder)),
        path = Path.join([root(), folder, name]),
        last_used(path) <= cutoff,
        do: remove(path)

    :ok
  end

  defp intact(path) do
    [_key, sha256, "tar"] = path |> Path.basename() |> String.split(".")

    case same_digest(path, sha256) do
      :ok ->
        :ok = stamp_used(path)
        {:ok, path}

      {:error, :sha256_differs} ->
        remove(path)
        {:error, :damaged}
    end
  end

  defp remove(path) do
    with {:error, reason} when reason != :enoent <- File.rm(path) do
      Logger.warning("Couldn't remove the Gallery pictures of a base at #{path}: #{:file.format_error(reason)}")
    end
  end

  defp repository_folder(run_id, key) do
    with {:ok, %{ticket: %{repo_key: repo_key}, kind: kind}} <- RunSpec.stored(run_id) do
      cond do
        to_string(kind) != "qa" -> {:error, :not_a_qa_run}
        not String.match?(key, @key) -> {:error, :invalid_key}
        true -> {:ok, Path.join(root(), repo_key)}
      end
    end
  end

  defp move(received, path) do
    with :ok <- File.mkdir_p(Path.dirname(path)), :ok <- File.rename(received, path) do
      :ok
    else
      {:error, reason} -> {:error, {:unwritten, reason}}
    end
  end

  defp same_digest(path, sha256) do
    digest = path |> File.stream!(65_536) |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1)) |> :crypto.hash_final()
    if Base.encode16(digest, case: :lower) == sha256, do: :ok, else: {:error, :sha256_differs}
  end

  defp list_files(folder) do
    case File.ls(folder) do
      {:ok, names} -> names
      {:error, _none} -> []
    end
  end
end
