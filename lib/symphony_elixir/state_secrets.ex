defmodule SymphonyElixir.StateSecrets do
  @moduledoc """
  Every file and folder of Symphony's own state that holds a credential: the one list of what no agent
  run may read there (`SymphonyElixir.AgentSandboxConfig.state_secret_paths/0` denies it on every
  harness). **A new secret in the state root is added here**, and nowhere else; a folder is listed
  whole when all it holds is a secret's, so the files a write goes through are covered too.

  | Path | What it opens |
  | --- | --- |
  | `control_token` | every control move a person makes |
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

  @doc "The paths, under the state root in use."
  @spec paths() :: [Path.t()]
  def paths do
    [
      Paths.control_token_file(),
      Paths.erlang_cookie_file(),
      Paths.secret_key_base_file(),
      Paths.github_webhook_secret_file(),
      OperatorKey.directory(),
      HostsTls.directory(),
      Path.dirname(Store.default_file()),
      ThisMac.state_directory(),
      Paths.app_secrets_file()
    ]
  end
end
