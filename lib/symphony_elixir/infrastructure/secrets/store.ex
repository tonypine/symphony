defmodule SymphonyElixir.Infrastructure.Secrets.Store do
  @moduledoc """
  The secret store: every secret's value, by its id (`sec_…`), in one encrypted file under
  Application Support (`<state root>/infrastructure/secrets.enc`, the state root being
  `~/Library/Application Support/symphony`). It keeps the four kinds of section 3.4 of the design
  (provider credentials, enrolment tokens, application secrets, OpenTofu state); the `secrets` table
  (`SymphonyElixir.Infrastructure.Secret`) is their index, and a record holds only a `*_secret_id`.

  The file is AES-256-GCM over the whole map of values, written whole to a temporary file (0600)
  and renamed over the old one. Its key comes from the configured key source
  (`SymphonyElixir.Infrastructure.Secrets.KeySource`: the macOS Keychain on a Mac, the key file
  `secrets.key` beside the store elsewhere or when `SYMPHONY_SECRETS_KEY_SOURCE=file`), read once
  when this process starts and held only in its memory: never in a record, an event, a log line or
  an environment variable, and left out of the process's status. A source that fails, or raises,
  leaves the store unavailable, and every call answers why; the engine runs on without it.

  A key is made only while no store file exists. A source that holds no key while the file exists
  (a Keychain item deleted, a key file lost) makes none, since a new key could never read what the
  old one locked and the next write would lose every secret: every call answers `:key_missing` and
  the file is left as it is.

  Options (`start_link/1`), else `config :symphony_elixir, infrastructure_secrets: [...]`:
  `key_source:` (default `default_key_source/1`), `key_source_opts:`, `file:` (default under the
  state root, resolved at each call) and `name:`.
  """

  use GenServer

  alias SymphonyElixir.Paths

  @magic "SYMSEC1"
  @aad "symphony-infrastructure-secrets-v1"
  @key_source_env "SYMPHONY_SECRETS_KEY_SOURCE"
  @key_sources %{
    "keychain" => SymphonyElixir.Infrastructure.Secrets.Keychain,
    "file" => SymphonyElixir.Infrastructure.Secrets.KeyFile
  }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  The key source when none is configured: the macOS Keychain on a Mac, the key file anywhere else
  (`os_type` as `:os.type/0` answers).
  """
  @spec default_key_source({atom(), atom()}) :: module()
  def default_key_source(os_type \\ :os.type()) do
    if os_type == {:unix, :darwin}, do: @key_sources["keychain"], else: @key_sources["file"]
  end

  @doc """
  Reads `SYMPHONY_SECRETS_KEY_SOURCE` at boot, before the application starts (`SymphonyElixir.CLI`
  in every environment but test, and `config/runtime.exs` in a release): `keychain` or `file` sets
  the key source, overriding the default (a Mac process with no Keychain it can reach uses `file`);
  unset or empty changes nothing. Any other value is an error naming the values it takes, which
  stops the boot.
  """
  @spec set_key_source_from_env(String.t() | nil) :: :ok | {:error, String.t()}
  def set_key_source_from_env(value \\ System.get_env(@key_source_env)) do
    case {String.trim(value || ""), Map.fetch(@key_sources, String.trim(value || ""))} do
      {"", _source} ->
        :ok

      {_value, {:ok, source}} ->
        config = Application.get_env(:symphony_elixir, :infrastructure_secrets, [])
        Application.put_env(:symphony_elixir, :infrastructure_secrets, Keyword.put(config, :key_source, source))

      {value, :error} ->
        {:error, "#{@key_source_env} is #{inspect(value)}; it takes keychain or file"}
    end
  end

  @doc "The file the store writes when no `file:` is configured."
  @spec default_file(Path.t()) :: Path.t()
  def default_file(root \\ Paths.state_root()), do: Path.join([root, "infrastructure", "secrets.enc"])

  @doc "Keeps `value` (any term) under `id`, replacing the value the id held."
  @spec put(String.t(), term(), GenServer.server()) :: :ok | {:error, term()}
  def put(id, value, server \\ __MODULE__) when is_binary(id), do: call(server, {:put, id, value})

  @doc "The value kept under `id`."
  @spec fetch(String.t(), GenServer.server()) :: {:ok, term()} | {:error, term()}
  def fetch(id, server \\ __MODULE__) when is_binary(id), do: call(server, {:fetch, id})

  @doc "Removes the value kept under `id`; an id the store does not hold is already gone."
  @spec delete(String.t(), GenServer.server()) :: :ok | {:error, term()}
  def delete(id, server \\ __MODULE__) when is_binary(id), do: call(server, {:delete, id})

  defp call(server, message) do
    GenServer.call(server, message)
  catch
    :exit, _reason -> {:error, :secret_store_not_started}
  end

  @impl true
  def init(opts) do
    config = Application.get_env(:symphony_elixir, :infrastructure_secrets, [])
    option = &Keyword.get(opts, &1, Keyword.get(config, &1))
    source = option.(:key_source) || default_key_source()
    file = option.(:file)
    # A key is made only while no store exists: one made over a store could never read it.
    source_opts = Keyword.put(option.(:key_source_opts) || [], :create, not File.exists?(file(%{file: file})))

    {:ok, %{key: fetch_key(source, source_opts), file: file}}
  end

  # A source that fails or crashes (the `security` command missing, say) leaves the engine running
  # with the store unavailable: the reason names the source's step or the exception's kind, never
  # its message, which could hold what the source read.
  defp fetch_key(source, opts) do
    case source.fetch_key(opts) do
      {:ok, <<_::256>> = key} -> {:ok, key}
      {:error, reason} -> {:error, reason}
      _other -> {:error, :invalid_key}
    end
  rescue
    exception -> {:error, {:key_source_crashed, exception.__struct__}}
  catch
    kind, _reason -> {:error, {:key_source_crashed, kind}}
  end

  @impl true
  def handle_call(_message, _from, %{key: {:error, :key_missing}} = state), do: {:reply, {:error, :key_missing}, state}
  def handle_call(_message, _from, %{key: {:error, reason}} = state), do: {:reply, {:error, {:secret_store_unavailable, reason}}, state}

  def handle_call({:fetch, id}, _from, state) do
    reply =
      with {:ok, values} <- read(state) do
        if Map.has_key?(values, id), do: {:ok, Map.fetch!(values, id)}, else: {:error, :not_found}
      end

    {:reply, reply, state}
  end

  def handle_call({:put, id, value}, _from, state), do: {:reply, change(state, &Map.put(&1, id, value)), state}
  def handle_call({:delete, id}, _from, state), do: {:reply, change(state, &Map.delete(&1, id)), state}

  # The key never shows in a crash report or `:sys.get_status/1`.
  @impl true
  def format_status(status), do: Map.update(status, :state, nil, &redact/1)

  defp redact(%{key: {:ok, _key}} = state), do: %{state | key: :redacted}
  defp redact(state), do: state

  defp change(state, fun) do
    with {:ok, values} <- read(state), do: write(state, fun.(values))
  end

  defp file(%{file: nil}), do: default_file()
  defp file(%{file: file}), do: file

  defp read(%{key: {:ok, key}} = state) do
    case File.read(file(state)) do
      {:ok, contents} -> decrypt(contents, key)
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} -> {:error, {:secret_store_unreadable, reason}}
    end
  end

  defp decrypt(<<@magic, iv::binary-size(12), tag::binary-size(16), ciphertext::binary>>, key) do
    case :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, ciphertext, @aad, tag, false) do
      plaintext when is_binary(plaintext) -> {:ok, :erlang.binary_to_term(plaintext, [:safe])}
      :error -> {:error, {:secret_store_unreadable, :decrypt_failed}}
    end
  end

  defp decrypt(_contents, _key), do: {:error, {:secret_store_unreadable, :not_a_store}}

  defp write(%{key: {:ok, key}} = state, values) do
    path = file(state)
    iv = :crypto.strong_rand_bytes(12)
    {ciphertext, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, iv, :erlang.term_to_binary(values), @aad, true)
    temp = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(temp, [@magic, iv, tag, ciphertext]),
         :ok <- File.chmod(temp, 0o600) do
      File.rename(temp, path)
    end
  end
end
