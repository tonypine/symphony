defmodule SymphonyElixir.GitHub.CiRefusal do
  @moduledoc """
  Why a read of GitHub Actions failed, in GitHub's own words: an agent told only a status or that a
  command failed cannot tell an expired log from a missing permission.
  """

  alias SymphonyElixir.ErrorSentence

  @max_chars 500

  @doc "How `gh` ended and what GitHub (or `gh`) said when it refused the read that failed with `reason`."
  @spec sentence(term()) :: String.t()
  def sentence({:gh_failed, _args, status, output}) when is_binary(output) do
    case output |> String.replace_invalid("?") |> String.replace(~r/\s+/, " ") |> String.trim() do
      "" -> "gh ended with status #{status} and printed nothing."
      said -> "gh ended with status #{status}. GitHub answered: #{String.slice(said, 0, @max_chars)}"
    end
  end

  def sentence({:gh_unavailable, said}), do: "Symphony could not run gh: #{said}"
  def sentence({:ci_log_unavailable, job_id, reason}), do: "The log of job #{job_id} could not be read. #{sentence(reason)}"
  def sentence({:no_failed_jobs, target}), do: "No failed GitHub Actions job to read in #{target}."
  def sentence(reason), do: "GitHub's answer could not be read: #{inspect(reason, limit: 5, printable_limit: @max_chars)}"

  @doc """
  What failed, `failure` (a sentence of its own), then why: GitHub's words when a read of it was refused,
  else `SymphonyElixir.ErrorSentence`'s.
  """
  @spec describe_failure(String.t(), term()) :: String.t()
  def describe_failure(failure, reason) when elem(reason, 0) in [:gh_failed, :gh_unavailable, :ci_log_unavailable, :no_failed_jobs],
    do: "#{failure} #{sentence(reason)}"

  def describe_failure(failure, reason), do: ErrorSentence.describe_failure(failure, reason)
end
