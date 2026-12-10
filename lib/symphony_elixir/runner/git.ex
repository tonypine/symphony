defmodule SymphonyElixir.Runner.Git do
  @moduledoc """
  Git as the runner runs it against Symphony's smart-HTTP endpoint
  (`SymphonyElixir.RemoteRuns.GitEndpoint`): the run token goes in each command as
  `-c http.extraHeader=Authorization: Bearer <token>`, never in a URL and never in `.git/config`,
  and what a command printed is answered with the token hidden. A command that prints a diff gets
  `SymphonyElixir.GitConfigCommands.subcommand_args/1`, so the repo's diff drivers never run.

  The token is held as a function that reads it (`t:run_token/0`) and called only here, so it is in
  no map, option list or exit reason a crash could print.
  """

  alias SymphonyElixir.GitConfigCommands

  @run_token_variable "SYMPHONY_RUN_TOKEN"

  @typedoc "Reads the run token when a git command needs it (nil for none), or nil for a command that takes none."
  @type run_token :: (-> String.t() | nil) | nil

  @doc "The run token the host agent put in the runner's environment (`#{@run_token_variable}`), or nil."
  @spec run_token_from_environment() :: String.t() | nil
  def run_token_from_environment, do: System.get_env(@run_token_variable)

  @doc "Runs `git args` in `directory` with the token `run_token` reads (nil for none): `{:ok, output}` or `{:error, output}`."
  @spec run([String.t()], Path.t(), run_token()) :: {:ok, String.t()} | {:error, String.t()}
  def run(args, directory, read_run_token) when is_function(read_run_token, 0) or is_nil(read_run_token) do
    run_token = if read_run_token, do: read_run_token.()
    header = if run_token, do: ["-c", "http.extraHeader=Authorization: Bearer #{run_token}"], else: []

    case System.cmd("git", GitConfigCommands.subcommand_args(header ++ args), cd: directory, stderr_to_stdout: true, env: [{"GIT_TERMINAL_PROMPT", "0"}]) do
      {output, 0} -> {:ok, hide(output, run_token)}
      {output, _status} -> {:error, hide(output, run_token)}
    end
  end

  defp hide(output, nil), do: output
  defp hide(output, run_token), do: String.replace(output, run_token, "[run token]")
end
