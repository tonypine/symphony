defmodule SymphonyElixir.StateSecretsTest do
  # What no agent run may read of Symphony's own state, kept whole: what the real writers write, and
  # every place in the code that closes a file to other users.
  use SymphonyElixir.TestSupport

  import Bitwise, only: [band: 2]

  alias SymphonyElixir.{ControlToken, ControlUrl, Paths, ReleaseCookie, StateSecrets}
  alias SymphonyElixir.GitHub.WebhookSecret
  alias SymphonyElixir.Infrastructure.{HostsTls, OperatorKey, ThisMac}
  alias SymphonyElixir.Infrastructure.Secrets.{KeyFile, Store}

  @moduletag :tmp_dir

  # How often each file closes a file to its owner (0600, or a umask of 077), and what it holds:
  # `:state_secret` is a credential in the state root, which must be in `StateSecrets.paths/0`.
  @owner_only %{
    "lib/symphony_elixir/claude_code/app_server.ex" => {7, "a session's settings and prompts, in the temp folder or a worker's"},
    "lib/symphony_elixir/codex/app_server.ex" => {3, "a session's settings, in the temp folder or a worker's"},
    "lib/symphony_elixir/codex/mcp_config.ex" => {3, "a session's CODEX_HOME, in the temp folder"},
    "lib/symphony_elixir/control_token.ex" => {1, :state_secret},
    "lib/symphony_elixir/control_url.ex" => {1, "in the state root: the control API's address, no credential"},
    "lib/symphony_elixir/github/webhook_secret.ex" => {1, :state_secret},
    "lib/symphony_elixir/github/webhook_setup.ex" => {1, "a request's body, in the temp folder while gh reads it"},
    "lib/symphony_elixir/http_server.ex" => {1, :state_secret},
    "lib/symphony_elixir/infrastructure.ex" => {2, "in a host VM, by the script it runs"},
    "lib/symphony_elixir/infrastructure/hosts_tls.ex" => {2, :state_secret},
    "lib/symphony_elixir/infrastructure/operator_key.ex" => {1, :state_secret},
    "lib/symphony_elixir/infrastructure/secrets/key_file.ex" => {1, :state_secret},
    "lib/symphony_elixir/infrastructure/secrets/store.ex" => {1, :state_secret},
    "lib/symphony_elixir/infrastructure/this_mac.ex" => {1, :state_secret},
    "lib/symphony_elixir/mcp_server.ex" => {1, "a session's socket, in the temp folder"},
    "lib/symphony_elixir/release_cookie.ex" => {1, :state_secret},
    "lib/symphony_elixir/runner/control_socket.ex" => {1, "a run's socket, on its host"},
    "lib/symphony_elixir/runner/test_command_wrappers.ex" => {1, "the startup files of a coding agent's shell, on the run's host"},
    "lib/symphony_elixir/shared_skills.ex" => {1, "a session's copy of a skill, in the temp folder"},
    "rel/env.sh.eex" => {2, :state_secret}
  }

  test "every owner-only file Symphony writes in its state root is on the list, but its address", %{tmp_dir: root} do
    before = Map.new(~w(SYMPHONY_GITHUB_WEBHOOK_SECRET SYMPHONY_COOKIE), &{&1, System.get_env(&1)})
    override = Application.get_env(:symphony_elixir, :state_root_override)
    Paths.set_state_root(root)
    System.delete_env("SYMPHONY_COOKIE")

    on_exit(fn ->
      if override,
        do: Paths.set_state_root(override),
        else: Application.delete_env(:symphony_elixir, :state_root_override)

      for {name, value} <- before, do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
    end)

    _token = ControlToken.current()
    _cookie = ReleaseCookie.resolve!()
    :ok = ControlUrl.persist("http://127.0.0.1:1")
    :ok = WebhookSecret.hand_off(WebhookSecret.generate())
    {:ok, _material} = HostsTls.ensure()
    {:ok, _public_key} = OperatorKey.ensure_public_key()
    {:ok, _key} = KeyFile.fetch_key([])

    files = root |> Path.join("**") |> Path.wildcard(match_dot: true) |> Enum.filter(&File.regular?/1)
    written = Enum.filter(files, &(band(File.stat!(&1).mode, 0o077) == 0))
    assert length(written) >= 8
    assert Enum.reject(written, &listed?/1) == [Paths.control_url_file()]

    # The writers that take more than a scratch folder to run, by where they write.
    for path <- [Store.default_file(), Paths.secret_key_base_file(), Path.join(ThisMac.state_directory(), "credential.json")], do: assert(listed?(path))
    assert ThisMac.surroundings()[:dir] == Path.dirname(ThisMac.state_directory())
  end

  test "a new owner-only file is put on the list, or said to be no secret of the state root" do
    found =
      for file <- Path.wildcard("lib/**/*.ex") ++ Path.wildcard("rel/*.eex"),
          count = length(Regex.scan(~r/0o600|chmod 0?600|umask 0?[01]77/, File.read!(file))),
          count > 0,
          into: %{},
          do: {file, count}

    assert found == Map.new(@owner_only, fn {file, {count, _what}} -> {file, count} end),
           "Code that closes a file to other users changed. If it writes a credential under the state root, " <>
             "add its path to SymphonyElixir.StateSecrets.paths/0, then update @owner_only with what it holds."
  end

  # The app's own file is Swift's to name.
  test "the app's secrets file is where the app keeps it" do
    swift = File.read!("macos/Sources/SymphonyBarCore/SecretStore.swift")
    assert swift =~ ~s(static let fileName = "#{Path.basename(Paths.app_secrets_file())}")
    assert swift =~ "`~/" <> Path.relative_to(Paths.app_secrets_file(), System.user_home!()) <> "`"
    assert Paths.app_secrets_file() in StateSecrets.paths()
  end

  defp listed?(path), do: Enum.any?(StateSecrets.paths(), &(path == &1 or String.starts_with?(path, &1 <> "/")))
end
