defmodule SymphonyElixir.StateSecrets do
  @moduledoc """
  Every file and folder of Symphony's own state that holds a credential: the one list of what no agent
  run may read there (`SymphonyElixir.AgentSandboxConfig.state_secret_paths/0` denies it on every
  harness), in every state root a Symphony on this machine may use (`SymphonyElixir.Paths.state_roots/0`):
  a run of the release must not read the secrets of one started from source, nor the other way round. **A new secret in the state root is added here**, and nowhere else; a folder is listed
  whole when all it holds is a secret's, so the files a write goes through are covered too.

  | Path | What it opens |
  | --- | --- |
  | `control_token` | every control move a person makes, and root on every Linux host (`symphony host ssh <host> -- <command>`) |
  | `erlang_cookie` | code execution in the engine, so every other secret |
  | `secret_key_base` | the web endpoint's signed sessions |
  | `github_webhook_secret` | webhook deliveries made to look like GitHub's |
  | `operator-ssh/` | root on every macOS host VM |
  | `hosts-tls/` | the private keys of the authority the hosts trust, and of the listener |
  | `infrastructure/` | the secret store (`secrets.enc`) and, off the Keychain, its key (`secrets.key`) |
  | `machine-agent/state/` | this Mac's agent credential (`credential.json`) |
  | `secrets.json` | the macOS app's own secrets, at one fixed place whatever the state root |

  Not here, since none of it is a credential: `control_url` (an address), `tunnels/` (an empty
  configuration and process ids; a tunnel's token is in its process's environment only) and
  `run_store/` (the SHA-256 of a run's token and of an agent's credential, never either).
  """

  alias SymphonyElixir.Infrastructure.{HostsTls, OperatorKey, ThisMac}
  alias SymphonyElixir.Infrastructure.Secrets.Store
  alias SymphonyElixir.Paths

  @doc "The paths, under each state root (the one in use first), each once."
  @spec paths() :: [Path.t()]
  def paths, do: Enum.uniq(Enum.flat_map(Paths.state_roots(), &paths_under/1) ++ [Paths.app_secrets_file()])

  defp paths_under(root) do
    [
      Paths.control_token_file(root),
      Paths.erlang_cookie_file(root),
      Paths.secret_key_base_file(root),
      Paths.github_webhook_secret_file(root),
      OperatorKey.directory(root),
      HostsTls.directory(root),
      Path.dirname(Store.default_file(root)),
      ThisMac.state_directory(root)
    ]
  end
end
