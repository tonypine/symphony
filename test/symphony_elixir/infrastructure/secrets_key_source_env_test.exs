defmodule SymphonyElixir.Infrastructure.SecretsKeySourceEnvTest do
  # Sets the app's key source config, so it runs alone: a store started meanwhile must keep the
  # test config's memory key, never reach a Keychain.
  use ExUnit.Case, async: false

  alias SymphonyElixir.Infrastructure.Secrets.{Keychain, KeyFile, Store}

  test "SYMPHONY_SECRETS_KEY_SOURCE picks the key source at boot, and refuses any other value" do
    previous = Application.get_env(:symphony_elixir, :infrastructure_secrets)
    on_exit(fn -> Application.put_env(:symphony_elixir, :infrastructure_secrets, previous) end)

    assert :ok = Store.set_key_source_from_env(nil)
    assert :ok = Store.set_key_source_from_env(" ")
    assert Application.get_env(:symphony_elixir, :infrastructure_secrets) == previous

    assert :ok = Store.set_key_source_from_env("file")
    assert Application.get_env(:symphony_elixir, :infrastructure_secrets)[:key_source] == KeyFile
    assert :ok = Store.set_key_source_from_env(" keychain ")
    assert Application.get_env(:symphony_elixir, :infrastructure_secrets)[:key_source] == Keychain

    assert {:error, message} = Store.set_key_source_from_env("vault")
    assert message =~ "keychain or file"
    assert Application.get_env(:symphony_elixir, :infrastructure_secrets)[:key_source] == Keychain
    # With no argument it reads the variable, unset in tests.
    if System.get_env("SYMPHONY_SECRETS_KEY_SOURCE") == nil, do: assert(Store.set_key_source_from_env() == :ok)
  end
end
