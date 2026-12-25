defmodule SymphonyElixir.GitHub.CiRefusal do
  @moduledoc """
  Why a read of GitHub Actions failed, in GitHub's own words: an agent told only a status or that a
  command failed cannot tell an expired log from a missing permission.
  """

  @max_chars 500

  @doc "What GitHub (or `gh`) said when it refused the read that failed with `reason`."
  @spec sentence(term()) :: String.t()
  def sentence({:gh_failed, _args, status, output}) when is_binary(output) do
    case output |> String.replace_invalid("?") |> String.replace(~r/\s+/, " ") |> String.trim() do
      "" -> "gh ended with status #{status} and printed nothing."
      said -> "GitHub answered: #{String.slice(said, 0, @max_chars)}"
    end
  end

  def sentence({:gh_unavailable, said}), do: "Symphony could not run gh: #{said}"
  def sentence(reason), do: "GitHub's answer could not be read: #{inspect(reason, limit: 5, printable_limit: @max_chars)}"
end
