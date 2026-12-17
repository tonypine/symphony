defmodule SymphonyElixir.GitHubRunners.Api do
  @moduledoc "GitHub's API as `SymphonyElixir.GitHubRunners` calls it: a path under one repository, with the person's `gh` login."

  alias SymphonyElixir.GitHub.PullRequest

  @doc """
  GitHub's answer to `path` of the repository `github` (`owner/name`, or `host/owner/name` on another GitHub), decoded; nil
  for an empty one. `args` are more of `gh api`'s, such as a method. `opts` are `SymphonyElixir.GitHub.PullRequest.run_gh/2`'s.
  """
  @spec call(String.t(), String.t(), [String.t()], keyword()) :: {:ok, term()} | {:error, term()}
  def call(github, path, args \\ [], opts \\ []) do
    suffix = if path == "", do: "", else: "/" <> path

    api =
      case String.split(github, "/") do
        [host, owner, name] -> ["api", "--hostname", host, "repos/#{owner}/#{name}#{suffix}"]
        _owner_and_name -> ["api", "repos/#{github}#{suffix}"]
      end

    case PullRequest.run_gh(api ++ args, opts) do
      {:ok, output} -> if String.trim(output) == "", do: {:ok, nil}, else: decode(output)
      error -> error
    end
  end

  # The decoder's error holds the answer, which may hold a runner's configuration.
  defp decode(output) do
    with {:error, _holds_the_answer} <- Jason.decode(output), do: {:error, :unreadable_answer}
  end

  @doc "The HTTP status GitHub refused a call with, when `gh` said one."
  @spec status(term()) :: pos_integer() | nil
  def status({:gh_failed, _args, _status, output}) do
    case Regex.run(~r/HTTP (\d{3})/, output) do
      [_said, status] -> String.to_integer(status)
      nil -> nil
    end
  end

  def status(_reason), do: nil

  @doc "Why a call failed, in a sentence with no argument of it: a call's arguments may name a secret's file."
  @spec sentence(term()) :: String.t()
  def sentence({:gh_failed, _args, _status, output} = reason) do
    said = output |> String.split("\n", trim: true) |> List.last("") |> String.slice(0, 300)
    if status(reason) in [401, 403, 404], do: "GitHub refused it: #{said}. The GitHub login needs admin access to the repository.", else: "GitHub answered: #{said}"
  end

  def sentence({:gh_unavailable, _message}), do: "The GitHub CLI (gh) isn't installed."
  def sentence(_unread), do: "GitHub's answer could not be read."
end
