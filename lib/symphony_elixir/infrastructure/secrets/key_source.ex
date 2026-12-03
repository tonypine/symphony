defmodule SymphonyElixir.Infrastructure.Secrets.KeySource do
  @moduledoc """
  Where the secret store's key comes from (`SymphonyElixir.Infrastructure.Secrets.Store`): the
  macOS Keychain in the app (`SymphonyElixir.Infrastructure.Secrets.Keychain`), memory in tests
  (`SymphonyElixir.Infrastructure.Secrets.MemoryKey`). Configured as
  `config :symphony_elixir, infrastructure_secrets: [key_source: module]`.

  `fetch_key/1` answers the 32-byte key, making it first when the source holds none. A reason it
  fails with never holds the key.
  """

  @doc "The store's 32-byte key, read (or made, the first time) from the source."
  @callback fetch_key(keyword()) :: {:ok, <<_::256>>} | {:error, term()}
end
