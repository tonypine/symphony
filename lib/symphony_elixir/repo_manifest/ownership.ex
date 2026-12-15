defmodule SymphonyElixir.RepoManifest.Ownership do
  @moduledoc """
  Which entry of a repo manifest's map owns a repository path: the part, `shared` entry, scenario
  (its `test_files`) or `unmapped` entry whose matching path is the longest. A claim is a path
  (a directory or a file, `.` for the root) or a glob (`**` spans directories, `*` and `?` do not);
  a longer claim is one with more characters before its first wildcard, a plain path before a glob
  with as many, and `.` the shortest of all. Two claims as long that both match tie: the path has
  all of their owners, which a written map refuses (`SymphonyElixir.RepoManifest.MapRules`).
  """

  @typedoc "What may own a path: a part or a scenario by id, a `shared` or `unmapped` entry by its index."
  @type owner ::
          {:part, String.t()} | {:scenario, String.t()} | {:shared, non_neg_integer()} | {:unmapped, non_neg_integer()}

  @typedoc "One path an owner claims."
  @type claim :: {owner(), String.t()}

  @wildcards ["*", "?"]

  @doc "The owners of `file` among `claims`: those of its longest matching claims, none when no claim matches."
  @spec find_owners([claim()], String.t()) :: [owner()]
  def find_owners(claims, file) do
    matching = for {owner, claim} <- claims, matches?(claim, file), do: {owner, length_of(claim)}

    case matching do
      [] ->
        []

      _some ->
        longest = matching |> Enum.map(&elem(&1, 1)) |> Enum.max()
        for {owner, ^longest} <- matching, uniq: true, do: owner
    end
  end

  @doc "Whether `claim` (a path or a glob, see the moduledoc) holds `file`."
  @spec matches?(String.t(), String.t()) :: boolean()
  def matches?(claim, file) do
    claim = String.trim_trailing(claim, "/")

    cond do
      claim in [".", ""] -> true
      glob?(claim) -> Regex.match?(glob_regex(claim), file)
      true -> file == claim or String.starts_with?(file, claim <> "/")
    end
  end

  # How long a claim is: the characters before its first wildcard, a plain path before a glob.
  defp length_of(claim) do
    claim = String.trim_trailing(claim, "/")

    cond do
      claim in [".", ""] -> {-1, 0}
      glob?(claim) -> {claim |> String.split(@wildcards, parts: 2) |> hd() |> String.length(), 0}
      true -> {String.length(claim), 1}
    end
  end

  defp glob?(claim), do: String.contains?(claim, @wildcards)

  defp glob_regex(glob) do
    body =
      ~r/\*\*\/|\*\*|\*|\?|[^*?]+/
      |> Regex.scan(glob)
      |> Enum.map_join(fn
        ["**/"] -> "(?:.*/)?"
        ["**"] -> ".*"
        ["*"] -> "[^/]*"
        ["?"] -> "[^/]"
        [literal] -> Regex.escape(literal)
      end)

    Regex.compile!("\\A" <> body <> "(?:/.*)?\\z")
  end
end
