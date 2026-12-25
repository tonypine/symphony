defmodule SymphonyElixir.Infrastructure.RepositoryHistory do
  @moduledoc """
  What the clone Symphony keeps of a repository says of its versions, read with git and never changed: the commits of the
  base branch as they were merged (first parents), and the files a glob names at a commit or that a commit added.

  Each function answers nil where git can't say, as of a commit the clone no longer holds: not known, which is not "none".
  """

  alias SymphonyElixir.Workspace

  @empty_tree "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
  @commit_format "--format=%H%x1f%cI%x1f%s"

  @typedoc "A commit as a page shows it, `committed_at` in ISO 8601 UTC (`…Z`), as Symphony's other times."
  @type commit :: %{String.t() => String.t()}

  @doc "The commits `arguments` of `git log` name, newest first, following first parents."
  @spec commits(Path.t(), [String.t()]) :: [commit()] | nil
  def commits(clone, arguments) do
    with lines when is_list(lines) <- lines(clone, ["log", "--first-parent", @commit_format | arguments] ++ ["--"]) do
      for line <- lines, [commit, committed_at, title] <- [String.split(line, "\x1f", parts: 3)], do: %{"commit" => commit, "committed_at" => utc(committed_at), "title" => title}
    end
  end

  # git gives strict ISO 8601 with the committer's own offset.
  defp utc(at) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    DateTime.to_iso8601(at)
  end

  @doc "The commit `revision` names, nil for none."
  @spec commit(Path.t(), String.t()) :: commit() | nil
  def commit(clone, revision), do: clone |> commits(["-1", revision]) |> List.wrap() |> List.first()

  @doc "The commits `shas` names that the clone holds, in no order."
  @spec commits_of(Path.t(), [String.t()]) :: [commit()]
  def commits_of(_clone, []), do: []

  def commits_of(clone, shas) do
    # With none of them there, git answers with the newest instead.
    clone |> commits(["--no-walk", "--ignore-missing" | shas]) |> List.wrap() |> Enum.filter(&(&1["commit"] in shas))
  end

  @doc "How many versions came after `from` up to `to`."
  @spec count_between(Path.t(), String.t(), String.t()) :: non_neg_integer() | nil
  def count_between(clone, from, to) do
    with [count] <- lines(clone, ["rev-list", "--first-parent", "--count", "#{from}..#{to}", "--"]), do: String.to_integer(count)
  end

  @doc "Whether `older` is a version `newer` came after. Two the clone can't compare are not."
  @spec before?(Path.t(), String.t(), String.t()) :: boolean()
  def before?(_clone, commit, commit), do: false
  def before?(clone, older, newer), do: match?({_said, 0}, Workspace.safe_git(["-C", clone, "merge-base", "--is-ancestor", older, newer]))

  @doc "The names, without their folders, of the files `glob` names at `commit`, sorted."
  @spec files(Path.t(), String.t(), String.t()) :: [String.t()] | nil
  def files(clone, commit, glob) do
    with files when is_list(files) <- lines(clone, ["diff", "--name-only", "--no-renames", "--diff-filter=A", @empty_tree, commit, "--", ":(glob)" <> glob]),
         do: files |> Enum.map(&Path.basename/1) |> Enum.sort()
  end

  @doc "The names of the files of `glob` each version up to `to` added, by commit: of the last `count` that added any."
  @spec added_files(Path.t(), String.t(), pos_integer(), String.t()) :: %{String.t() => [String.t()]}
  def added_files(clone, to, count, glob) do
    range = ["log", "--first-parent", "--diff-merges=first-parent", "--no-renames", "--diff-filter=A", "--name-only", "--format=%x1e%H", "-n", "#{count}", to, "--", ":(glob)" <> glob]

    case Workspace.safe_git(["-C", clone | range]) do
      {said, 0} ->
        for entry <- String.split(said, "\x1e", trim: true), [commit | [_one | _more] = files] <- [String.split(entry, "\n", trim: true)], into: %{} do
          {commit, files |> Enum.map(&Path.basename/1) |> Enum.sort()}
        end

      _unknown ->
        %{}
    end
  end

  defp lines(clone, arguments) do
    case Workspace.safe_git(["-C", clone | arguments]) do
      {said, 0} -> String.split(said, "\n", trim: true)
      _unknown -> nil
    end
  end
end
