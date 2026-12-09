defmodule SymphonyElixir.Infrastructure.Secrets.KeySource do
  @moduledoc """
  Where the secret store's key comes from (`SymphonyElixir.Infrastructure.Secrets.Store`): the
  macOS Keychain on a Mac (`SymphonyElixir.Infrastructure.Secrets.Keychain`), a file under the state
  root elsewhere (`SymphonyElixir.Infrastructure.Secrets.KeyFile`), memory in tests
  (`SymphonyElixir.Infrastructure.Secrets.MemoryKey`). Configured as
  `config :symphony_elixir, infrastructure_secrets: [key_source: module]`, or at boot by
  `SYMPHONY_SECRETS_KEY_SOURCE` (`Store.set_key_source_from_env/1`).

  `fetch_key/1` answers the 32-byte key. When the source holds none it makes one only when the
  `create:` option is true (the default): the store passes `create: false` while its file exists,
  since a new key could never read what the old one locked, and the source then answers
  `{:error, :key_missing}`. A reason it fails with never holds the key.
  """

  @doc "The store's 32-byte key, read (or made, the first time) from the source."
  @callback fetch_key(keyword()) :: {:ok, <<_::256>>} | {:error, term()}
end
