defmodule SymphonyElixir.Infrastructure.OperatorKey do
  @moduledoc """
  The one SSH key a person reaches Symphony's macOS host VMs with (`symphony host ssh`,
  `SymphonyElixir.Infrastructure.OperatorSession`): an ed25519 pair with no passphrase, made by
  `ssh-keygen` the first time a macOS host VM's provisioning script needs its public half, and kept.

  It lives in Symphony's state, `<state root>/operator-ssh/id_ed25519` (`private_key_file/1`), in a
  folder only Symphony's user enters (0700), itself 0600. The private key is read by `ssh` and
  `ssh-keygen` only: it is in no log line, event, API answer or provisioning script. What leaves is
  the public key, read from the private one each time, so the two can never disagree.
  """

  alias SymphonyElixir.Paths

  @ssh_keygen "/usr/bin/ssh-keygen"
  @comment "symphony-operator"

  @typedoc "Why the key could not be made or read: what failed, with the command's own output."
  @type error :: {:error, {:operator_key_failed, String.t()}}

  @doc "The folder the key is kept in: `<state root>/operator-ssh`."
  @spec directory(Path.t()) :: Path.t()
  def directory(root \\ Paths.state_root()), do: Path.join(root, "operator-ssh")

  @doc "The private key's file in `directory`."
  @spec private_key_file(Path.t()) :: Path.t()
  def private_key_file(directory \\ directory()), do: Path.join(directory, "id_ed25519")

  @doc """
  The public key (`ssh-ed25519 <key> symphony-operator`), after making the pair in `directory` when
  there is none. `opts`' `ssh_keygen` is the program that makes and reads it.
  """
  @spec ensure_public_key(Path.t(), keyword()) :: {:ok, String.t()} | error()
  def ensure_public_key(directory \\ directory(), opts \\ []) do
    file = private_key_file(directory)

    with :ok <- made("make the folder #{directory}", File.mkdir_p(directory)),
         :ok <- made("close the folder #{directory} to other users", File.chmod(directory, 0o700)),
         :ok <- make_unless_there(file, directory, opts),
         :ok <- made("close #{file} to other users", File.chmod(file, 0o600)) do
      ssh_keygen(["-y", "-f", file], opts)
    end
  end

  @doc "The public key of the pair kept in `directory`; `{:ok, nil}` before one was made."
  @spec public_key(Path.t(), keyword()) :: {:ok, String.t() | nil} | error()
  def public_key(directory \\ directory(), opts \\ []) do
    file = private_key_file(directory)
    if File.exists?(file), do: ssh_keygen(["-y", "-f", file], opts), else: {:ok, nil}
  end

  # Made aside, then linked to its name, which fails when the name is taken: of two provisionings at
  # once, both end with the first one's key, and a half-written key is never the key.
  defp make_unless_there(file, directory, opts) do
    if File.exists?(file), do: :ok, else: make(file, Path.join(directory, "new-#{System.unique_integer([:positive])}-#{System.pid()}"), opts)
  end

  defp make(file, aside, opts) do
    with {:ok, _output} <- ssh_keygen(["-q", "-t", "ed25519", "-N", "", "-C", @comment, "-f", aside], opts) do
      case File.ln(aside, file) do
        {:error, :eexist} -> :ok
        linked -> made("put the key at #{file}", linked)
      end
    end
  after
    Enum.each([aside, aside <> ".pub"], &File.rm/1)
  end

  # `ssh-keygen` asks on the terminal for what it misses, so it gets no input, and refuses a key file
  # others can read with a message that names the file, never the key.
  defp ssh_keygen(args, opts) do
    program = Keyword.get(opts, :ssh_keygen, @ssh_keygen)

    case System.cmd("/bin/sh", ["-c", ~s(exec "$@" < /dev/null), "sh", program | args], stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, status} -> {:error, {:operator_key_failed, "#{program} exited with status #{status}: #{String.trim(output)}"}}
    end
  end

  defp made(_what, :ok), do: :ok
  defp made(what, {:error, reason}), do: {:error, {:operator_key_failed, "could not #{what}: #{:file.format_error(reason)}"}}
end
