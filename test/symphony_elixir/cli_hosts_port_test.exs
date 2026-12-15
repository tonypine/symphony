defmodule SymphonyElixir.CLIHostsPortTest do
  # Sets SYMPHONY_HOSTS_PORT and the hosts listener's port in the shared environment: it cannot run
  # beside other tests.
  use ExUnit.Case, async: false

  alias SymphonyElixir.CLI
  alias SymphonyElixir.Infrastructure.HostsListener

  defp deps(overrides \\ %{}) do
    Map.merge(
      %{
        file_regular?: fn _path -> true end,
        set_symphony_file_path: fn _path -> :ok end,
        set_state_root: fn _path -> :ok end,
        set_state_root_from_env: fn -> :ok end,
        set_logs_root: fn _path -> :ok end,
        set_qa_seed_dir: fn _path -> :ok end,
        set_logs_root_from_env: fn -> :ok end,
        set_secrets_key_source_from_env: fn -> :ok end,
        set_server_host_override: fn _host -> :ok end,
        set_server_port_override: fn _port -> :ok end
      },
      overrides
    )
  end

  setup do
    saved_env = System.get_env("SYMPHONY_HOSTS_PORT")
    saved_config = Application.get_env(:symphony_elixir, :host_agent)
    Application.put_env(:symphony_elixir, :host_agent, Keyword.put(saved_config, :tls_port, 4443))

    on_exit(fn ->
      if saved_env, do: System.put_env("SYMPHONY_HOSTS_PORT", saved_env), else: System.delete_env("SYMPHONY_HOSTS_PORT")
      Application.put_env(:symphony_elixir, :host_agent, saved_config)
    end)
  end

  test "the server's configure honours SYMPHONY_HOSTS_PORT=off, as the QA server's escript runs it: no hosts listener" do
    System.put_env("SYMPHONY_HOSTS_PORT", "off")
    assert :ok = CLI.configure([], deps())
    assert Application.get_env(:symphony_elixir, :host_agent)[:tls_port] == false
  end

  test "a SYMPHONY_HOSTS_PORT that is not a port stops the start, naming the variable" do
    refusing = deps(%{set_hosts_port_from_env: fn -> HostsListener.set_port_from_env("nope") end})
    assert {:error, message} = CLI.configure([], refusing)
    assert message =~ "SYMPHONY_HOSTS_PORT"
    assert Application.get_env(:symphony_elixir, :host_agent)[:tls_port] == 4443
  end
end
