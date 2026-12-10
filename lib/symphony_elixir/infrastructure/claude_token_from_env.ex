defmodule SymphonyElixir.Infrastructure.ClaudeTokenFromEnv do
  @moduledoc """
  Connects Claude at boot from `SYMPHONY_CLAUDE_TOKEN`, for a Symphony started without the Mac app
  (a Linux server, CI), where no one can run Connect Claude's sign-in. The value is a long-lived
  token as `claude setup-token` prints it, and it is stored exactly as Connect Claude stores one
  (`SymphonyElixir.Infrastructure.put_claude_token/1`): the application secret
  `@symphony/CLAUDE_CODE_OAUTH_TOKEN`, expiring a year after it is put. A token equal to the one
  already stored is not put again, so a restart does not move its expiry.

  The variable is removed from Symphony's environment once read, so no process Symphony starts
  (an agent run on this machine, a check) inherits it; its value is in no log. It is not named
  `CLAUDE_CODE_OAUTH_TOKEN`: Claude Code reads that one itself, and a run on this machine would
  then sign in with it.

  It runs once, in the supervision tree after the run store and before the orchestrator, so the
  first dispatch already sees Claude connected.
  """

  require Logger

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Secret, Store}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault

  @env "SYMPHONY_CLAUDE_TOKEN"

  @doc "The variable a headless Symphony takes Claude's token from."
  @spec env_name() :: String.t()
  def env_name, do: @env

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, restart: :temporary}
  end

  @doc "Connects Claude from the environment (`connect/1`), then answers `:ignore`: nothing stays running."
  @spec start_link(keyword()) :: :ignore
  def start_link(opts) do
    log(connect(opts))
    :ignore
  end

  @doc """
  Stores `SYMPHONY_CLAUDE_TOKEN`'s value as Claude's token, as the moduledoc says, and removes the
  variable: `:unset` when it is unset or blank, `:kept` when the stored token is the same,
  `:connected` when it was put, or why the put failed. Option `put`, for tests: the put,
  `Infrastructure.put_claude_token/1` by default.
  """
  @spec connect(keyword()) :: :unset | :kept | :connected | {:error, term()}
  def connect(opts \\ []) do
    value = System.get_env(@env)
    System.delete_env(@env)

    case String.trim(value || "") do
      "" -> :unset
      token -> if stored_token() == {:ok, token}, do: :kept, else: put(token, Keyword.get(opts, :put, &Infrastructure.put_claude_token/1))
    end
  end

  defp put(token, put) do
    case put.(token) do
      {:ok, _connection} -> :connected
      {:error, _reason} = error -> error
    end
  end

  defp stored_token do
    name = "@symphony/" <> Infrastructure.claude_credential_name()

    case Store.read(fn -> Enum.find(Store.where(Secret, :kind, "application_secret"), &(&1.name == name)) end) do
      %{id: secret_id} -> Vault.fetch(secret_id)
      _none -> :error
    end
  end

  defp log(:unset), do: :ok
  defp log(:kept), do: Logger.info("claude_token_from_env outcome=kept")
  defp log(:connected), do: Logger.info("claude_token_from_env outcome=connected")
  defp log({:error, reason}), do: Logger.error("claude_token_from_env outcome=failed reason=#{inspect(reason)}")
end
