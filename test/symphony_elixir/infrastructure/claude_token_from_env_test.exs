defmodule SymphonyElixir.Infrastructure.ClaudeTokenFromEnvTest do
  use SymphonyElixir.TestSupport

  import ExUnit.CaptureLog

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.ClaudeTokenFromEnv
  alias SymphonyElixir.Infrastructure.{Secret, Store}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault

  @env "SYMPHONY_CLAUDE_TOKEN"

  setup do
    :ok = RunStore.clear()
    previous = System.get_env(@env)

    on_exit(fn ->
      if previous, do: System.put_env(@env, previous), else: System.delete_env(@env)
      RunStore.clear()
    end)

    :ok
  end

  test "names the variable it reads" do
    assert ClaudeTokenFromEnv.env_name() == @env
  end

  test "an unset or blank variable connects nothing" do
    System.delete_env(@env)
    assert ClaudeTokenFromEnv.connect() == :unset

    System.put_env(@env, "  ")
    assert ClaudeTokenFromEnv.connect() == :unset
    assert System.get_env(@env) == nil
    assert Infrastructure.claude_connection().connected == false
  end

  test "the token is stored as Connect Claude stores it, the variable removed, and never logged" do
    System.put_env(@env, " sk-ant-oat01-headless\n")

    log = capture_log(fn -> assert :ignore = ClaudeTokenFromEnv.start_link([]) end)

    assert log =~ "claude_token_from_env outcome=connected"
    refute log =~ "sk-ant-oat01"
    assert System.get_env(@env) == nil
    assert %{connected: true, expired: false} = Infrastructure.claude_connection()
    assert [%{name: "@symphony/CLAUDE_CODE_OAUTH_TOKEN", id: id}] = Store.read(fn -> Store.all(Secret) end)
    assert {:ok, "sk-ant-oat01-headless"} = Vault.fetch(id)
  end

  test "the same token at the next start is kept as it is: its expiry does not move" do
    {:ok, %{expires_at: expires_at}} = Infrastructure.put_claude_token("sk-ant-oat01-headless")
    System.put_env(@env, "sk-ant-oat01-headless")

    log = capture_log(fn -> assert :ignore = ClaudeTokenFromEnv.start_link([]) end)

    assert log =~ "claude_token_from_env outcome=kept"
    assert Infrastructure.claude_connection().expires_at == expires_at
  end

  test "a new token replaces the stored one" do
    {:ok, _connection} = Infrastructure.put_claude_token("sk-ant-oat01-old")
    System.put_env(@env, "sk-ant-oat01-new")

    assert ClaudeTokenFromEnv.connect() == :connected
    assert [%{id: id}] = Store.read(fn -> Store.all(Secret) end)
    assert {:ok, "sk-ant-oat01-new"} = Vault.fetch(id)
  end

  test "a put that fails is logged with its reason, not the token" do
    System.put_env(@env, "sk-ant-oat01-headless")

    failing_put = fn _token -> {:error, :store_down} end
    log = capture_log(fn -> assert :ignore = ClaudeTokenFromEnv.start_link(put: failing_put) end)

    assert log =~ "claude_token_from_env outcome=failed reason=:store_down"
    refute log =~ "sk-ant-oat01"
  end
end
