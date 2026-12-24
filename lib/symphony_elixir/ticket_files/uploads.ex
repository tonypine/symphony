defmodule SymphonyElixir.TicketFiles.Uploads do
  @moduledoc """
  The bytes of files sent to Symphony before the request that attaches them to a ticket
  (`SymphonyElixir.TicketFiles`): `PUT /api/v1/control/files/:sha256`, one file a request, kept under
  its SHA-256 in `ticket-file-uploads/` of Symphony's state folder. A file whose SHA-256 is not the one
  in its address is refused, so a request never attaches a file that arrived broken.

  Attaching copies a file into the artifact store and leaves it here, where the same file may be
  attached again; each is removed a day after it was last sent (`sweep/0`, at Symphony's start and as
  another arrives), attached or not.
  """

  alias SymphonyElixir.Artifacts.Store
  alias SymphonyElixir.{Config, Paths}

  @kept_seconds 86_400

  @doc "Where the files sent wait."
  @spec root() :: Path.t()
  def root, do: Application.get_env(:symphony_elixir, :ticket_file_uploads_root) || Path.join(Paths.state_root(), "ticket-file-uploads")

  @doc "The most bytes of one file: the largest artifact Symphony keeps (`ledger.artifact_max_bytes`)."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: Config.artifact_max_bytes()

  @doc "A new file to receive one into, once the old ones are swept."
  @spec receiving_file() :: Path.t()
  def receiving_file do
    :ok = sweep()
    File.mkdir_p!(root())
    Path.join(root(), ".receiving-" <> Base.url_encode64(:crypto.strong_rand_bytes(12)))
  end

  @doc "Keeps the file `received` as the file `sha256`; it is moved, or removed when it is refused."
  @spec keep(Path.t(), String.t()) :: {:ok, non_neg_integer()} | {:error, :invalid_sha256 | :sha256_differs}
  def keep(received, sha256) do
    cond do
      not Store.id?(sha256) ->
        File.rm(received)
        {:error, :invalid_sha256}

      digest(received) != sha256 ->
        File.rm(received)
        {:error, :sha256_differs}

      true ->
        size = File.stat!(received).size
        File.rename!(received, Path.join(root(), sha256))
        {:ok, size}
    end
  end

  @doc "Where the file `sha256` waits; `:error` when none was sent."
  @spec path(String.t()) :: {:ok, Path.t()} | :error
  def path(sha256) do
    path = Path.join(root(), sha256)
    if File.regular?(path), do: {:ok, path}, else: :error
  end

  @doc "Removes the files sent over a day ago, and those never received whole."
  @spec sweep() :: :ok
  def sweep do
    cutoff = System.os_time(:second) - @kept_seconds

    with {:ok, names} <- File.ls(root()) do
      for path <- Enum.map(names, &Path.join(root(), &1)), match?({:ok, %File.Stat{mtime: mtime}} when mtime < cutoff, File.stat(path, time: :posix)), do: File.rm(path)
    end

    :ok
  end

  defp digest(path) do
    path |> File.stream!(65_536) |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1)) |> :crypto.hash_final() |> Base.encode16(case: :lower)
  end
end
