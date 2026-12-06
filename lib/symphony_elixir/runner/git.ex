defmodule SymphonyElixir.Runner.Git do
  @moduledoc """
  Git as the runner runs it against Symphony's smart-HTTP endpoint
  (`SymphonyElixir.RemoteRuns.GitEndpoint`): the run token goes in each command as
  `-c http.extraHeader=Authorization: Bearer <token>`, never in a URL and never in `.git/config`,
  and what a command printed is answered with the token hidden. A command that prints a diff gets
  `SymphonyElixir.GitConfigCommands.subcommand_args/1`, so the repo's diff drivers never run.
  """

  alias SymphonyElixir.GitConfigCommands

  @run_token_variable "SYMPHONY_RUN_TOKEN"

  @doc "The run token the host agent put in the runner's environment (`#{@run_token_variable}`), or nil."
  @spec run_token_from_environment() :: String.t() | nil
  def run_token_from_environment, do: System.get_env(@run_token_variable)

  @doc "Runs `git args` in `directory` with `run_token` (nil for none): `{:ok, output}` or `{:error, output}`."
  @spec run([String.t()], Path.t(), String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def run(args, directory, run_token) do
    header = if run_token, do: ["-c", "http.extraHeader=Authorization: Bearer #{run_token}"], else: []

    case System.cmd("git", GitConfigCommands.subcommand_args(header ++ args), cd: directory, stderr_to_stdout: true, env: [{"GIT_TERMINAL_PROMPT", "0"}]) do
      {output, 0} -> {:ok, hide(output, run_token)}
      {output, _status} -> {:error, hide(output, run_token)}
    end
  end

  defp hide(output, nil), do: output
  defp hide(output, run_token), do: String.replace(output, run_token, "[run token]")
end
