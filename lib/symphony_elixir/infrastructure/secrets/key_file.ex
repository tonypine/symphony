defmodule SymphonyElixir.Infrastructure.Secrets.KeyFile do
  @moduledoc """
  The secret store's key in a file, for a machine with no macOS Keychain (a Linux server, or a Mac
  process told to use it): `<state root>/infrastructure/secrets.key`, the key in hex, readable by its
  owner only (0600). The first read finds none and makes a new random key, unless told not to make
  one (`create: false`), when it answers `:key_missing`.

  The file is written empty, made 0600, then filled, and renamed into place, so the key is never in
  a file another user can read. A failure names the step and the file system's reason, never the
  file's contents. Options: `file:` (default `default_file/0`, resolved at each read) and `create:`.
  """

  @behaviour SymphonyElixir.Infrastructure.Secrets.KeySource

  alias SymphonyElixir.Paths

  @doc "The key file when no `file:` is given."
  @spec default_file() :: Path.t()
  def default_file, do: Path.join([Paths.state_root(), "infrastructure", "secrets.key"])

  @impl true
  def fetch_key(opts) do
    path = Keyword.get(opts, :file) || default_file()

    case File.read(path) do
      {:ok, contents} -> decode(contents)
      {:error, :enoent} -> if Keyword.get(opts, :create, true), do: create(path), else: {:error, :key_missing}
      {:error, reason} -> {:error, {:key_file_unreadable, reason}}
    end
  end

  defp create(path) do
    key = :crypto.strong_rand_bytes(32)
    temp = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(temp, ""),
         :ok <- File.chmod(temp, 0o600),
         :ok <- File.write(temp, Base.encode16(key, case: :lower)),
         :ok <- File.rename(temp, path) do
      {:ok, key}
    else
      {:error, reason} -> {:error, {:key_file_write_failed, reason}}
    end
  end

  defp decode(contents) do
    case contents |> String.trim() |> Base.decode16(case: :mixed) do
      {:ok, <<_::256>> = key} -> {:ok, key}
      _other -> {:error, :key_file_invalid}
    end
  end
end
