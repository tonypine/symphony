defmodule SymphonyElixir.Infrastructure.Secrets.MemoryKey do
  @moduledoc """
  The secret store's key held in memory, for tests: the `key:` option when given, else one random
  key made once per VM. It never touches the Keychain.
  """

  @behaviour SymphonyElixir.Infrastructure.Secrets.KeySource

  @impl true
  def fetch_key(opts) do
    case Keyword.get(opts, :key) do
      <<_::256>> = key -> {:ok, key}
      nil -> {:ok, vm_key()}
      _other -> {:error, :invalid_key}
    end
  end

  defp vm_key do
    case :persistent_term.get({__MODULE__, :key}, nil) do
      nil ->
        key = :crypto.strong_rand_bytes(32)
        :persistent_term.put({__MODULE__, :key}, key)
        key

      key ->
        key
    end
  end
end
