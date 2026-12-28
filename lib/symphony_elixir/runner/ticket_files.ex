defmodule SymphonyElixir.Runner.TicketFiles do
  @moduledoc """
  The files attached to a run's ticket (`SymphonyElixir.TicketFiles`) in its sandbox: the spec's
  `ticket_files`, fetched from Symphony (`GET /run-api/:run_id/ticket_files/:sha256`) and put in one
  folder beside the clone, never in it, so no run commits one by accident
  (`SymphonyElixir.Runner.Prepare.beside_workspace/2`). Each attachment is a folder there, its files at
  their paths, all read-only, a page that embeds its pictures or fonts with its readable copy
  (`SymphonyElixir.TicketFiles.ReadableCopy`).

  A sandbox is kept across the ticket's runs, so `sync/3` makes the folder what this run's spec says:
  a file the sandbox already holds is taken from there, a newer version takes the old one's place, and
  an attachment no longer named is gone. The new folder is made beside the old one and takes its place
  once it is whole. A file that cannot be fetched after #{3} tries, or that is not the one the spec names,
  fails the run's setup: an agent told of files it does not have would guess at them.
  """

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.Runner.Prepare
  alias SymphonyElixir.TicketFiles.ReadableCopy

  @tries 3
  @retry_ms 1_000

  @typedoc "Fetches a file into a path: its SHA-256 and the path."
  @type download :: (String.t(), Path.t() -> :ok | {:error, term()})

  @doc "The folder of the ticket `issue_id`'s files, beside the clone `workspace`."
  @spec folder(Path.t(), String.t() | nil) :: Path.t()
  def folder(workspace, issue_id), do: Prepare.beside_workspace(workspace, "ticket-files-#{issue_id}")

  @doc "Makes `folder` hold the spec's `ticket_files`, `attachments`, and nothing else."
  @spec sync([map()], Path.t(), download()) :: :ok | {:error, String.t()}
  def sync(attachments, folder, download), do: sync(attachments, folder, download, @retry_ms)

  @doc "As `sync/3`, waiting `retry_ms` before a fetch is tried again."
  @spec sync([map()], Path.t(), download(), non_neg_integer()) :: :ok | {:error, String.t()}
  def sync([], folder, _download, _retry_ms), do: remove(folder)

  def sync(attachments, folder, download, retry_ms) do
    new = folder <> ".new"

    with :ok <- remove(new),
         :ok <- put_all(attachments, new, held(folder), {download, retry_ms}),
         # Once every attached file is there, so none of them loses its name to a copy.
         :ok <- Enum.each(files(new), &ReadableCopy.write_beside/1),
         :ok <- lock(new),
         :ok <- remove(folder),
         :ok <- renamed(File.rename(new, folder), folder) do
      :ok
    else
      {:error, _why} = error ->
        _left = remove(new)
        error
    end
  end

  # What the sandbox holds of an earlier run, by SHA-256.
  defp held(folder), do: for(path <- files(folder), into: %{}, do: {sha256(path), path})

  defp put_all(attachments, new, held, fetch) do
    files = for %{"name" => name, "files" => files} <- attachments, %{"path" => path, "sha256" => sha256} <- files, do: {Path.join(name, path), sha256}

    files
    |> Enum.reduce_while({:ok, held}, fn {path, sha256}, {:ok, held} ->
      target = Path.join(new, path)

      with :ok <- made(File.mkdir_p(Path.dirname(target)), path),
           :ok <- put(held[sha256], sha256, target, path, fetch) do
        {:cont, {:ok, Map.put_new(held, sha256, target)}}
      else
        error -> {:halt, error}
      end
    end)
    |> then(&with({:ok, _held} <- &1, do: :ok))
  end

  defp put(nil, sha256, target, path, {download, retry_ms}), do: fetch(sha256, target, path, download, retry_ms, @tries)
  defp put(source, _sha256, target, path, _fetch), do: made(File.cp(source, target), path)

  defp fetch(sha256, target, path, download, retry_ms, tries) do
    case fetched(download.(sha256, target), sha256, target) do
      :ok ->
        :ok

      {:error, _why} when tries > 1 ->
        Process.sleep(retry_ms)
        fetch(sha256, target, path, download, retry_ms, tries - 1)

      {:error, why} ->
        {:error, "#{path} could not be fetched: #{why}"}
    end
  end

  defp fetched(:ok, sha256, target), do: if(sha256(target) == sha256, do: :ok, else: {:error, "what arrived is not the file that was attached (its SHA-256 differs)"})
  defp fetched({:error, reason}, _sha256, _target), do: {:error, FailureCause.describe(reason)}

  defp made(:ok, _path), do: :ok
  defp made({:error, reason}, path), do: {:error, "#{path} could not be written: #{:file.format_error(reason)}"}

  defp renamed(:ok, _folder), do: :ok
  defp renamed({:error, reason}, folder), do: {:error, "#{folder} could not be put in place: #{:file.format_error(reason)}"}

  # The folder itself stays writable, so it can be renamed; what is in it does not.
  defp lock(folder) do
    for path <- files(folder), do: File.chmod!(path, 0o444)
    for path <- folders(folder), do: File.chmod!(path, 0o555)
    :ok
  end

  defp remove(folder) do
    for path <- folders(folder), do: File.chmod(path, 0o755)

    case File.rm_rf(folder) do
      {:ok, _removed} -> :ok
      {:error, reason, path} -> {:error, "#{path} could not be removed: #{:file.format_error(reason)}"}
    end
  end

  defp files(folder), do: folder |> entries() |> Enum.filter(&File.regular?/1)
  defp folders(folder), do: folder |> entries() |> Enum.filter(&File.dir?/1)
  defp entries(folder), do: folder |> Path.join("**") |> Path.wildcard(match_dot: true)

  defp sha256(path), do: path |> File.stream!(65_536) |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1)) |> :crypto.hash_final() |> Base.encode16(case: :lower)
end
