defmodule SymphonyElixir.ClaudeToken do
  @moduledoc """
  The Claude Code token Symphony hands to the runs it sends to hosts: Symphony's own secret
  `@symphony/CLAUDE_CODE_OAUTH_TOKEN` (`SymphonyElixir.Infrastructure.run_secret/3` answers it to a
  run's host), kept in the file `claude_token` of the state directory
  (`SymphonyElixir.Paths.claude_token_file/0`), beside `control_token`. A person saves the output of
  `claude setup-token` there. Interim, until the Providers page connects Claude.

  The file is read each time it is needed, never cached, so replacing it needs no restart. A missing
  or empty file is no token: runs on hosts are held (`SymphonyElixir.Dispatch.HostHold`,
  `:no_claude_token`) until there is one. The value is never logged or put in an event.
  """

  alias SymphonyElixir.Paths

  @credential_name "CLAUDE_CODE_OAUTH_TOKEN"

  @doc "The name of the credential a run on a host names for the token, the variable Claude Code reads it from."
  @spec credential_name() :: String.t()
  def credential_name, do: @credential_name

  @doc "The token in the file, trimmed of surrounding whitespace; nil when the file is missing, unreadable or empty."
  @spec read() :: String.t() | nil
  def read do
    with {:ok, contents} <- File.read(Paths.claude_token_file()),
         token when token != "" <- String.trim(contents) do
      token
    else
      _no_token -> nil
    end
  end

  @doc "Whether there is a token to hand to runs on hosts."
  @spec present?() :: boolean()
  def present?, do: read() != nil
end
