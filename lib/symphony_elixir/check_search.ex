defmodule SymphonyElixir.CheckSearch do
  @moduledoc """
  The search that proves a `removed` check of a ticket's plan (`SymphonyElixir.CheckType`): the
  check names a text (`search`) and optionally the path to look under (`path`), and Symphony
  searches the run's checkout for it at the plan's checks step. The check is proved while the
  search finds nothing.

  The text is searched as it is written, not as a pattern, case-sensitively, in every file git
  tracks and every untracked file it does not ignore (`git grep --untracked --fixed-strings`), so
  the answer is the same wherever it runs on the same tree. Binary files are left out.
  """

  alias SymphonyElixir.GitConfigCommands

  @shown 5

  # The files of the checkout at `workspace` that hold the `search` text of `check` (under its
  # `path`, when it names one), sorted; none when the text is gone. An error says why the search
  # could not run.
  defp found(workspace, %{search: search} = check) when is_binary(search) do
    under = for path <- [Map.get(check, :path)], is_binary(path), do: path
    args = ["grep", "--untracked", "--fixed-strings", "-I", "--files-with-matches", "-e", search, "--" | under]

    case System.cmd("git", GitConfigCommands.subcommand_args(args), cd: Path.expand(workspace), stderr_to_stdout: true) do
      {files, 0} -> {:ok, files |> String.split("\n", trim: true) |> Enum.sort()}
      {_none, 1} -> {:ok, []}
      {output, _status} -> {:error, "the search could not run: #{output |> String.trim() |> String.slice(0, 300)}"}
    end
  end

  defp found(_workspace, _check), do: {:error, "the check names no `search` text"}

  @doc """
  Why the `removed` check `check` is not proved on the checkout at `workspace`, in plain words:
  the files that still hold its text, or why the search could not run. Nil when the text is gone.
  """
  @spec fault(Path.t(), map()) :: String.t() | nil
  def fault(workspace, check) do
    case found(workspace, check) do
      {:ok, []} -> nil
      {:ok, files} -> found_text(check, files)
      {:error, why} -> why
    end
  end

  defp found_text(check, files) do
    more = if length(files) > @shown, do: " and #{length(files) - @shown} more", else: ""
    "the search for `#{Map.get(check, :search)}` still finds it in: #{files |> Enum.take(@shown) |> Enum.join(", ")}#{more}."
  end
end
