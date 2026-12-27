defmodule SymphonyElixir.GitHub.CiRefusal do
  @moduledoc """
  Why a command Symphony ran against GitHub failed (`gh`, or git), in the words GitHub or the command
  answered: a read of GitHub Actions, or any command an agent's tool ran
  (`SymphonyElixir.AgentTools.FailureAnswer`). An agent told only a status or that a command failed
  cannot tell an expired log from a missing permission. The words never hold the command itself, whose
  arguments may carry a whole pull request body.
  """

  alias SymphonyElixir.ErrorSentence

  @max_chars 500
  # What gh and git print beside why they failed.
  @beside_the_reason ~r/\A(?:Warning: \d+ uncommitted change|Creating (?:draft )?pull request for |hint:|remote:\z)/

  @doc "How `gh` or git ended and what GitHub (or the command) said, for the command that failed with `reason`."
  @spec sentence(term()) :: String.t()
  def sentence({:gh_failed, _args, status, output}) when is_binary(output) do
    case said(output) do
      "" -> "gh ended with status #{status} and printed nothing."
      said -> "GitHub answered: #{said} (gh ended with status #{status})."
    end
  end

  def sentence({:git_failed, _args, status, output}) when is_binary(output) do
    case said(output) do
      "" -> "git ended with status #{status} and printed nothing."
      said -> "git answered: #{said} (it ended with status #{status})."
    end
  end

  def sentence({:gh_unavailable, said}), do: "Symphony could not run gh: #{said}"
  def sentence({:git_unavailable, said}), do: "Symphony could not run git: #{said}"
  def sentence({:ci_log_unavailable, job_id, reason}), do: "The log of job #{job_id} could not be read. #{sentence(reason)}"
  def sentence({:no_failed_jobs, target}), do: "No failed GitHub Actions job to read in #{target}."
  def sentence(:job_not_ended), do: "The job has not ended, and GitHub gives a job's log once it has."
  def sentence(reason), do: "GitHub's answer could not be read: #{ErrorSentence.name(reason)}."

  @doc """
  What failed, `failure` (a sentence of its own), then why: GitHub's words when a read of it was refused,
  else `SymphonyElixir.ErrorSentence`'s.
  """
  @spec describe_failure(String.t(), term()) :: String.t()
  def describe_failure(failure, reason) when elem(reason, 0) in [:gh_failed, :gh_unavailable, :ci_log_unavailable, :no_failed_jobs],
    do: "#{failure} #{sentence(reason)}"

  def describe_failure(failure, reason), do: ErrorSentence.describe_failure(failure, reason)

  @doc "Whether `reason` is `gh pr view` saying the branch has no pull request."
  @spec no_pull_request?(term()) :: boolean()
  def no_pull_request?({:gh_failed, _args, _status, output}) when is_binary(output), do: output =~ "no pull requests found"
  def no_pull_request?(_reason), do: false

  # The lines that say why, on one line, with no credential of a URL and no path of this Mac's user.
  defp said(output) do
    output
    |> String.replace_invalid("?")
    |> String.split(["\r\n", "\n"])
    |> Enum.map(&(&1 |> String.replace(~r/\s+/, " ") |> String.trim()))
    |> Enum.reject(&(&1 == "" or &1 =~ @beside_the_reason))
    |> Enum.join(" ")
    |> String.replace(~r{//[^/\s@]+@}, "//")
    |> String.replace(Path.expand("~"), "~")
    |> String.slice(0, @max_chars)
  end
end
