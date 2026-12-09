defmodule SymphonyElixir.Infrastructure.ClaudeLoginTest do
  # Connect Claude's login, run through script(1) against a stand-in CLI
  # (test/support/fixtures/claude_setup_token/fake_claude) that prints what Claude Code 2.1.335
  # printed. No real login runs, and the token is fake.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SymphonyElixir.Infrastructure.ClaudeLogin

  @fake_claude Path.expand("../../support/fixtures/claude_setup_token/fake_claude", __DIR__)
  @fake_token "sk-ant-oat01-FAKE_fake-FAKE_fake-0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_fake-FAKE"

  setup do
    previous = Application.get_env(:symphony_elixir, :claude_login)
    Application.put_env(:symphony_elixir, :claude_login, command: @fake_claude)
    System.delete_env("FAKE_CLAUDE_MODE")

    on_exit(fn ->
      System.delete_env("FAKE_CLAUDE_MODE")
      restore_login_env(previous)
    end)

    test_pid = self()

    store = fn token ->
      send(test_pid, {:stored, token})
      {:ok, %{connected: true}}
    end

    %{store: store}
  end

  defp start_server(store, options \\ []) do
    name = :"claude_login_#{System.unique_integer([:positive])}"
    start_supervised!({ClaudeLogin, [name: name, store: store] ++ options})
    name
  end

  test "the address, then the code: the token printed goes to the store, and to nothing else", %{store: store} do
    server = start_server(store)

    log =
      capture_log(fn ->
        assert {:ok, %{login_id: "cll_" <> _ = login_id, url: url}} = ClaudeLogin.start(server: server)
        assert url == "https://claude.ai/oauth/authorize?FAKEopaqueLoginId0123456789abcdefFAKEopaque"

        assert ClaudeLogin.submit_code(login_id, "  good-code#state\n", server: server) == {:ok, %{connected: true}}
        assert_received {:stored, @fake_token}

        # The login is over: its id is known no more.
        assert ClaudeLogin.submit_code(login_id, "good-code#state", server: server) == {:error, {:unknown_login, login_id}}
      end)

    refute log =~ "sk-ant"
    refute inspect(:sys.get_state(server)) =~ "sk-ant"
  end

  test "a token the CLI prints last, with nothing after it, is kept once the CLI exits", %{store: store} do
    System.put_env("FAKE_CLAUDE_MODE", "bare")
    server = start_server(store)
    {:ok, %{login_id: login_id}} = ClaudeLogin.start(server: server)

    assert ClaudeLogin.submit_code(login_id, "good-code#state", server: server) == {:ok, %{connected: true}}
    assert_received {:stored, "sk-ant-oat01-FAKE_bare-0123456789"}
  end

  test "a CLI that prints more than Symphony keeps still gives its address", %{store: store} do
    System.put_env("FAKE_CLAUDE_MODE", "flood")
    server = start_server(store)

    assert {:ok, %{login_id: login_id, url: "https://claude.ai/oauth/authorize?" <> _query}} = ClaudeLogin.start(server: server)
    assert ClaudeLogin.submit_code(login_id, "good-code#state", server: server) == {:ok, %{connected: true}}
  end

  test "a wrong code ends the login with the CLI's reason, nothing stored", %{store: store} do
    server = start_server(store)
    {:ok, %{login_id: login_id}} = ClaudeLogin.start(server: server)

    answer = ClaudeLogin.submit_code(login_id, "wrong-code#state", server: server)
    assert {:error, {:claude_login_failed, "That code wasn't accepted." <> _rest} = reason} = answer
    assert ClaudeLogin.reason_message(reason) =~ "That code wasn't accepted"
    refute_received {:stored, _token}

    # A late code for it hears why it ended.
    assert ClaudeLogin.submit_code(login_id, "good-code#state", server: server) == {:error, reason}
  end

  test "an empty code, or one with keys in it, is refused before it reaches the CLI", %{store: store} do
    server = start_server(store)
    {:ok, %{login_id: login_id}} = ClaudeLogin.start(server: server)

    assert ClaudeLogin.submit_code(login_id, "  ", server: server) == {:error, {:missing_field, "code"}}
    assert ClaudeLogin.submit_code(login_id, "good-code\r\nmore", server: server) == {:error, {:missing_field, "code"}}
    assert ClaudeLogin.submit_code(login_id, "good\e[A", server: server) == {:error, {:missing_field, "code"}}
    assert ClaudeLogin.submit_code(login_id, "good-code#state", server: server) == {:ok, %{connected: true}}
  end

  test "a second start ends the first; a code sent twice is refused while the first finishes", %{store: store} do
    System.put_env("FAKE_CLAUDE_MODE", "hang")
    server = start_server(store, finish_wait_ms: 1_000)
    {:ok, %{login_id: first}} = ClaudeLogin.start(server: server)
    {:ok, %{login_id: second}} = ClaudeLogin.start(server: server)
    assert first != second

    assert ClaudeLogin.submit_code(first, "good-code#state", server: server) == {:error, :replaced}

    task = Task.async(fn -> ClaudeLogin.submit_code(second, "good-code#state", server: server) end)
    # The task's code reached the CLI first: the login is finishing.
    assert Enum.any?(1..200, fn _poll -> match?(%{login: %{phase: :finishing}}, :sys.get_state(server)) or (Process.sleep(10) && false) end)
    assert ClaudeLogin.submit_code(second, "good-code#state", server: server) == {:error, :code_already_sent}

    # The CLI never finishes: the login ends on its own.
    assert Task.await(task) == {:error, :finish_timeout}
    refute_received {:stored, _token}
  end

  test "no code within the wait ends the login", %{store: store} do
    server = start_server(store, code_wait_ms: 100)
    {:ok, %{login_id: login_id}} = ClaudeLogin.start(server: server)
    Process.sleep(300)

    assert ClaudeLogin.submit_code(login_id, "good-code#state", server: server) == {:error, :no_code}
    assert ClaudeLogin.reason_message(:no_code) =~ "10 minutes"
  end

  test "a CLI that exits, or never shows an address, ends the login with why", %{store: store} do
    server = start_server(store, start_wait_ms: 300)

    System.put_env("FAKE_CLAUDE_MODE", "silent")
    assert ClaudeLogin.start(server: server) == {:error, :no_authorization_url}

    System.put_env("FAKE_CLAUDE_MODE", "quit")
    assert {:error, {:claude_code_exited, status}} = ClaudeLogin.start(server: server)
    assert status != 0

    System.put_env("FAKE_CLAUDE_MODE", "exit")
    {:ok, %{login_id: login_id}} = ClaudeLogin.start(server: server)
    Process.sleep(300)
    assert {:error, {:claude_code_exited, _status}} = ClaudeLogin.submit_code(login_id, "good-code#state", server: server)
  end

  test "the CLI runs 400 columns wide, with a browser that does nothing and no token of Symphony's", %{store: store} do
    System.put_env("FAKE_CLAUDE_MODE", "env")
    System.put_env("CLAUDE_CODE_OAUTH_TOKEN", "sk-ant-oat01-symphonys-own")
    on_exit(fn -> System.delete_env("CLAUDE_CODE_OAUTH_TOKEN") end)
    server = start_server(store)
    {:ok, %{login_id: login_id}} = ClaudeLogin.start(server: server)

    assert {:error, {:claude_login_failed, "BROWSER=" <> said}} = ClaudeLogin.submit_code(login_id, "any-code", server: server)
    assert said == "#{System.find_executable("true")} TOKEN=none COLUMNS=400"
  end

  test "Claude Code missing, or no script, is said" do
    Application.put_env(:symphony_elixir, :claude_login, command: nil)
    previous_path = System.get_env("PATH")
    System.put_env("PATH", "/nonexistent")
    on_exit(fn -> System.put_env("PATH", previous_path) end)

    server = start_server(fn _token -> flunk("nothing to store") end)
    assert ClaudeLogin.start(server: server) == {:error, :claude_code_not_found}

    Application.put_env(:symphony_elixir, :claude_login, command: @fake_claude)
    assert ClaudeLogin.start(server: server) == {:error, :no_pseudo_terminal}
    assert ClaudeLogin.reason_message(:no_pseudo_terminal) =~ "script"
    assert ClaudeLogin.reason_message(:claude_code_not_found) =~ "not installed"
  end

  test "script's arguments on macOS and on Linux, the path quoted" do
    assert ClaudeLogin.command("/opt/it's/claude", {:unix, :darwin}, "/usr/bin/script") ==
             {"/usr/bin/script", ["-q", "/dev/null", "/bin/sh", "-c", "stty cols 400 rows 50 2>/dev/null; exec '/opt/it'\\''s/claude' setup-token"]}

    assert ClaudeLogin.command("/usr/bin/claude", {:unix, :linux}, "/usr/bin/script") ==
             {"/usr/bin/script", ["-q", "-e", "-c", "stty cols 400 rows 50 2>/dev/null; exec '/usr/bin/claude' setup-token", "/dev/null"]}

    assert ClaudeLogin.command("/usr/bin/claude", {:unix, :linux}, nil) == nil
  end

  test "every reason reads as a sentence" do
    reasons = [:replaced, :code_already_sent, :finish_timeout, :no_authorization_url]
    reasons = reasons ++ [{:missing_field, "code"}, {:unknown_login, "cll_1"}, {:claude_code_exited, 1}]

    for reason <- reasons do
      assert is_binary(ClaudeLogin.reason_message(reason))
    end

    assert ClaudeLogin.reason_message(:something_else) == "Claude Code's sign-in failed. Connect again."
  end

  test "the state and the messages are redacted from a status read", %{store: store} do
    server = start_server(store)
    {:ok, _login} = ClaudeLogin.start(server: server)
    {:status, _pid, _module, items} = :sys.get_status(server)

    refute inspect(items) =~ "Paste"
    assert inspect(items) =~ ":redacted"

    status = %{state: %{login: nil}, message: {:submit_code, "cll_1", "secret-code"}}
    assert ClaudeLogin.format_status(status).message == {:submit_code, "cll_1", :redacted}
    port = Port.open({:spawn, "true"}, [])
    assert ClaudeLogin.format_status(%{message: {port, {:data, "x"}}}).message == {port, {:data, :redacted}}
    assert ClaudeLogin.format_status(%{message: :tick}).message == :tick
  end

  defp restore_login_env(nil), do: Application.delete_env(:symphony_elixir, :claude_login)
  defp restore_login_env(previous), do: Application.put_env(:symphony_elixir, :claude_login, previous)
end
