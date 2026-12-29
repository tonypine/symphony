defmodule SymphonyElixir.RemoteRuns.GalleryBasePictures do
  @moduledoc """
  The pictures QA passes drew of a base's Gallery, and of a change's, whose tree is the next base once it is merged, kept by
  Symphony so that no later pass of any ticket, on any host, draws the same base again.

  A picture is kept once, whatever sets hold it, under the SHA-256 of its bytes:
  `gallery-bases/<repo_key>/pictures/<sha256>` of the state folder. A set, the pictures drawn so far at one width and the file of
  what their Gallery lists, is the list of their names with each one's SHA-256: `gallery-bases/<repo_key>/<key>.json`. Two sets of one Gallery differ by the few pictures a change
  changed, so a run sends, and reads, those few alone.

  A run asks to keep a set (`keep/3`) and is told which of its pictures are not here: it sends each (`put_picture/3`) and
  asks again. A set is kept only once all its pictures are, and served only while they are.

  The key is the runner's (`SymphonyElixir.Runner.GalleryBasePictures.key/3`): it is made from all the pictures depend
  on. The repository is the run's own spec's, never the caller's word, and only a QA run reads or writes.

  What is kept is removed when, and only when:

    * it was kept, or last read or asked for, `@kept_days` ago or more: a set's key names the day it was drawn, so no pass asks for it by
      then, and a picture is used whenever a set that holds it is (`remove_old/1`, as a set is kept, the one moment the
      store grows, with what a sending cut off left);
    * a set: another is kept for its repository, and `@most_kept` of the repository's were kept or read since it was;
    * a picture: its bytes are not the ones its name says, when a run asks for it (`picture_path/2`).
  """

  require Logger

  alias SymphonyElixir.Paths
  alias SymphonyElixir.RemoteRuns.RunSpec

  # The bounds of the store: by age, and by how many sets a repository has. A pass keeps two at most for each width it
  # draws at, its base's and its change's, and only the ones of the latest passes are asked for again: ten trees at two
  # widths.
  @kept_days 2
  @most_kept 20
  @sha256 ~r/\A[0-9a-f]{64}\z/

  @type refusal :: :unknown_run | :not_a_qa_run | :invalid_key

  @typedoc "A set: the SHA-256 of each picture's bytes by the picture's name."
  @type set :: %{String.t() => String.t()}

  @doc "Where Symphony keeps the pictures."
  @spec root() :: Path.t()
  def root, do: Application.get_env(:symphony_elixir, :gallery_base_pictures_root) || Path.join(Paths.state_root(), "gallery-bases")

  @doc "A new file to receive a picture into."
  @spec receiving_file() :: Path.t()
  def receiving_file do
    folder = Path.join(root(), ".receiving")
    File.mkdir_p!(folder)
    Path.join(folder, Integer.to_string(System.unique_integer([:positive])))
  end

  @doc "Keeps the file `received` as the picture of SHA-256 `sha256` run `run_id` sends, when its bytes are; the file is moved, or removed when it is refused."
  @spec put_picture(String.t(), Path.t(), String.t()) :: :ok | {:error, refusal() | :sha256_differs | {:unwritten, File.posix()}}
  def put_picture(run_id, received, sha256) do
    with {:ok, folder} <- repository_folder(run_id, sha256),
         :ok <- same_digest(received, sha256),
         :ok <- move(received, picture_file(folder, sha256)) do
      :ok
    else
      {:error, _reason} = error ->
        _removed = File.rm(received)
        error
    end
  end

  @doc """
  Keeps `set` under `key` for run `run_id`'s repository when all its pictures are here, and answers the SHA-256s of those
  that are not: none once it is kept. Those here stay for the run that sends the others.
  """
  @spec keep(String.t(), String.t(), term()) :: {:ok, [String.t()]} | {:error, refusal() | :invalid_set | {:unwritten, File.posix()}}
  def keep(run_id, key, set) do
    with {:ok, folder} <- repository_folder(run_id, key),
         :ok <- valid_set(set),
         :ok = remove_old(),
         [] <- use_pictures(folder, set) do
      write_set(set_file(folder, key), set)
    else
      {:error, _refusal} = error -> error
      missing -> {:ok, missing}
    end
  end

  @doc "The set of `key` of run `run_id`'s repository, which is from now on the last one read; none while one of its pictures is not here."
  @spec fetch_set(String.t(), String.t()) :: {:ok, set()} | {:error, refusal() | :none}
  def fetch_set(run_id, key) do
    with {:ok, folder} <- repository_folder(run_id, key),
         {:read, {:ok, json}} <- {:read, File.read(set_file(folder, key))},
         set = Jason.decode!(json),
         [] <- use_pictures(folder, set) do
      :ok = stamp_used(set_file(folder, key))
      {:ok, set}
    else
      {:error, _refusal} = error -> error
      _not_whole -> {:error, :none}
    end
  end

  @doc "The file of the picture of SHA-256 `sha256` of run `run_id`'s repository. One whose bytes changed since it was kept is removed, and answered `:damaged`."
  @spec picture_path(String.t(), String.t()) :: {:ok, Path.t()} | {:error, refusal() | :none | :damaged}
  def picture_path(run_id, sha256) do
    with {:ok, folder} <- repository_folder(run_id, sha256) do
      path = picture_file(folder, sha256)

      cond do
        not File.regular?(path) ->
          {:error, :none}

        same_digest(path, sha256) == :ok ->
          {:ok, path}

        true ->
          remove(path)
          {:error, :damaged}
      end
    end
  end

  @doc "Removes what was kept or last used, or was being received, `@kept_days` before `now` (a Unix time) or earlier."
  @spec remove_old(integer()) :: :ok
  def remove_old(now \\ System.os_time(:second)) do
    cutoff = now - @kept_days * 86_400

    for path <- Path.wildcard(Path.join(root(), "**"), match_dot: true),
        File.regular?(path),
        last_used(path) <= cutoff,
        do: remove(path)

    :ok
  end

  defp valid_set(set) when is_map(set) do
    if Enum.all?(set, fn {_name, sha256} -> is_binary(sha256) and sha256 =~ @sha256 end), do: :ok, else: {:error, :invalid_set}
  end

  defp valid_set(_no_set), do: {:error, :invalid_set}

  # The SHA-256s of the set's pictures that are not here; the others are used now.
  defp use_pictures(folder, set) do
    set
    |> Map.values()
    |> Enum.uniq()
    |> Enum.reject(fn sha256 ->
      path = picture_file(folder, sha256)
      File.regular?(path) and File.touch(path) == :ok
    end)
  end

  defp write_set(path, set) do
    written = receiving_file()

    with {:write, :ok} <- {:write, File.write(written, Jason.encode!(set))},
         :ok <- move(written, path) do
      :ok = stamp_used(path)
      :ok = remove_past_most(path)
      {:ok, []}
    else
      {:write, {:error, reason}} ->
        {:error, {:unwritten, reason}}

      {:error, _unmoved} = error ->
        _removed = File.rm(written)
        error
    end
  end

  # A use is stamped later than every other set's of its folder: a file's time is in whole seconds, and the order
  # of use is what decides which sets go.
  defp stamp_used(path) do
    latest = path |> other_sets() |> Enum.map(&last_used/1) |> Enum.max(fn -> 0 end)
    _stamped_or_removed_meanwhile = File.touch(path, max(System.os_time(:second), latest + 1))
    :ok
  end

  # The ones kept or read the longest ago go, never the one just kept.
  defp remove_past_most(kept) do
    kept
    |> other_sets()
    |> Enum.sort_by(&last_used/1, :desc)
    |> Enum.drop(@most_kept - 1)
    |> Enum.each(&remove/1)
  end

  defp other_sets(path), do: path |> Path.dirname() |> Path.join("*.json") |> Path.wildcard() |> List.delete(path)

  defp last_used(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> mtime
      {:error, _removed_meanwhile} -> 0
    end
  end

  defp remove(path) do
    with {:error, reason} when reason != :enoent <- File.rm(path) do
      Logger.warning("Couldn't remove #{path} of the Gallery pictures Symphony keeps: #{:file.format_error(reason)}")
    end

    :ok
  end

  defp set_file(folder, key), do: Path.join(folder, key <> ".json")
  defp picture_file(folder, sha256), do: Path.join([folder, "pictures", sha256])

  # `name` is a set's key or a picture's SHA-256: a file's name either way.
  defp repository_folder(run_id, name) do
    with {:ok, %{ticket: %{repo_key: repo_key}, kind: kind}} <- RunSpec.stored(run_id) do
      cond do
        to_string(kind) != "qa" -> {:error, :not_a_qa_run}
        not String.match?(name, @sha256) -> {:error, :invalid_key}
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
end
