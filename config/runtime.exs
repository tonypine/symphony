import Config

if config_env() == :prod do
  System.put_env("ERL_CRASH_DUMP_BYTES", "0")
  SymphonyElixir.Paths.set_state_root_from_env()
  SymphonyElixir.Paths.set_logs_root_from_env()
  # Where the infrastructure secret store's key is kept: the Keychain on a Mac, a file elsewhere;
  # SYMPHONY_SECRETS_KEY_SOURCE=file|keychain overrides it.
  with {:error, message} <- SymphonyElixir.Infrastructure.Secrets.Store.set_key_source_from_env() do
    raise ArgumentError, message
  end

  # The address hosts reach Symphony at, for a Symphony with no Tailscale to name it
  # (SymphonyElixir.Infrastructure.AgentUrl).
  with {:error, message} <- SymphonyElixir.Infrastructure.AgentUrl.set_url_from_env() do
    raise ArgumentError, message
  end

  # The port of the HTTPS listener hosts reach Symphony at with no Tailscale, or off
  # (SymphonyElixir.Infrastructure.HostsListener).
  with {:error, message} <- SymphonyElixir.Infrastructure.HostsListener.set_port_from_env() do
    raise ArgumentError, message
  end

  # The release launcher (bin/symphony-app) boots the BEAM directly, without
  # distribution, and never sources rel/env.sh. Resolve the secure cookie here (state root must be
  # resolved first) so a bad cookie fails the boot; SymphonyElixir.ReleaseNode
  # applies it once the service starts distribution. Under bin/symphony, env.sh
  # already set it.
  _cookie = SymphonyElixir.ReleaseCookie.resolve!()
end
