defmodule SymphonyElixir.RemoteRuns.GalleryBasePictures do
  @moduledoc """
  The pictures QA passes drew of a base's Gallery, kept by Symphony so that no later pass of any ticket, on any
  host, draws the same base again. One tar per key under `gallery-bases/<repo_key>/` of the state folder, named
  `<key>.<sha256 of its bytes>.tar`.

  The key is the runner's (`SymphonyElixir.Runner.GalleryBasePictures.key/3`): it is made from all the pictures depend
  on. The repository is the run's own spec's, never the caller's word, and only a QA run reads or writes.

  An entry is removed when, and only when:

    * it was kept `@kept_days` ago or more: its key names the day it was drawn, so no pass asks for it by then
      (`remove_old/1`, at each keep, the one moment the store grows, with what an upload cut off left);
    * its bytes are not the ones its name says, when a run asks for it (`fetch_path/2`).
  """

  require Logger

  alias SymphonyElixir.Paths
  alias SymphonyElixir.RemoteRuns.RunSpec

  # The bound of the store, by age.
  @kept_days 2
  @key ~r/\A[0-9a-f]{64}\z/

  @type refusal :: :unknown_run | :not_a_qa_run | :invalid_key

  @doc "Where Symphony keeps the pictures."
  @spec root() :: Path.t()
  def root, do: Application.get_env(:symphony_elixir, :gallery_base_pictures_root) || Path.join(Paths.state_root(), "gallery-bases")

  @doc "A new file to receive the pictures into."
  @spec receiving_file() :: Path.t()
  def receiving_file do
    folder = Path.join(root(), ".receiving")
    File.mkdir_p!(folder)
    Path.join(folder, Integer.to_string(System.unique_integer([:positive])))
  end

  @doc "Keeps the file `received` as the pictures of `key` for run `run_id`'s repository, when its SHA-256 is `sha256`; the file is moved, or removed when it is refused."
  @spec keep(String.t(), String.t(), Path.t(), String.t()) :: :ok | {:error, refusal() | :sha256_differs | {:unwritten, File.posix()}}
  def keep(run_id, key, received, sha256) do
    :ok = remove_old()

    with {:ok, folder} <- repository_folder(run_id, key),
         :ok <- same_digest(received, sha256),
         :ok <- move(received, folder, "#{key}.#{sha256}.tar") do
      :ok
    else
      {:error, _reason} = error ->
        _removed = File.rm(received)
        error
    end
  end

  @doc "The file of the pictures of `key` for run `run_id`'s repository. One whose bytes changed since it was kept is removed, and answered `:damaged`."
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

  @doc "Removes what was kept, or was being received, `@kept_days` before `now` (a Unix time) or earlier."
  @spec remove_old(integer()) :: :ok
  def remove_old(now \\ System.os_time(:second)) do
    cutoff = now - @kept_days * 86_400

    for folder <- list_files(root()),
        name <- list_files(Path.join(root(), folder)),
        path = Path.join([root(), folder, name]),
        match?({:ok, %File.Stat{mtime: mtime}} when mtime <= cutoff, File.stat(path, time: :posix)),
        do: remove(path)

    :ok
  end

  defp intact(path) do
    [_key, sha256, "tar"] = path |> Path.basename() |> String.split(".")

    case same_digest(path, sha256) do
      :ok ->
        {:ok, path}

      {:error, :sha256_differs} ->
        remove(path)
        {:error, :damaged}
    end
  end

  defp remove(path) do
    with {:error, reason} <- File.rm(path) do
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

  defp move(received, folder, name) do
    with :ok <- File.mkdir_p(folder), :ok <- File.rename(received, Path.join(folder, name)) do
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
