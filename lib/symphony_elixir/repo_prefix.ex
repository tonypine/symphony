defmodule SymphonyElixir.RepoPrefix do
  @moduledoc """
  A repo's identifier prefix: the letters before the number of a ticket Symphony numbers itself
  (`SY-12`), set as `repositories[].prefix` in `symphony.yml`.

  A prefix is 2 to 6 letters or digits starting with a letter, compared without regard to case and
  kept uppercase. It is never a key of the repo's Linear team, so a Symphony identifier never reads
  as a Linear one, and two repos never share one.

  A repo with no prefix set has a default one, from its key (the default rule, documented in
  `docs/configuration.md`):

    1. its key's letters and digits, uppercased, with any leading digits dropped (`my-app` gives
       `MYAPP`); a key that leaves fewer than two gets `REPO` after them (`x` gives `XREPO`);
    2. the first two of them, then the first three and so on up to six (`MY`, `MYA`, `MYAP`, …);
    3. then the first two followed by 2, 3, 4 and on (`MY2`, `MY3`, …);

  and the first of those that is no repo's set prefix, no earlier repo's default (in the order of
  `repositories:`) and no key of any repo's Linear team.
  """

  @form ~r/^[A-Z][A-Z0-9]{1,5}$/
  @max_length 6

  @typedoc "A repo as the rule reads it: its key (`name`) and its set prefix, if any."
  @type repo :: %{required(:name) => String.t(), optional(:prefix) => String.t() | nil, optional(atom()) => term()}

  @typedoc "The Linear team keys known for each repo, by repo key."
  @type team_keys :: %{optional(String.t()) => [String.t()]}

  @doc "`value` trimmed and uppercased, or nil when it is blank or not a string."
  @spec normalize(term()) :: String.t() | nil
  def normalize(value) when is_binary(value) do
    case value |> String.trim() |> String.upcase() do
      "" -> nil
      prefix -> prefix
    end
  end

  def normalize(_value), do: nil

  @doc "Whether `prefix` has a prefix's form: 2 to 6 uppercase letters or digits, starting with a letter."
  @spec valid_form?(String.t()) :: boolean()
  def valid_form?(prefix) when is_binary(prefix), do: Regex.match?(@form, prefix)

  @doc "Why `prefix` does not have a prefix's form."
  @spec form_reason() :: String.t()
  def form_reason, do: "must be 2 to 6 letters or digits, starting with a letter"

  @doc """
  Every repo's effective prefix, by repo key: its set prefix, else its default by the rule above.
  `team_keys` holds the Linear team keys known for each repo; a default is never one of them.
  """
  @spec effective([repo()], team_keys()) :: %{String.t() => String.t()}
  def effective(repos, team_keys \\ %{}) when is_list(repos) and is_map(team_keys) do
    set = for repo <- repos, prefix = normalize(Map.get(repo, :prefix)), into: %{}, do: {repo.name, prefix}
    reserved = MapSet.new(Map.values(set) ++ Enum.map(all_team_keys(team_keys), &String.upcase/1))

    {prefixes, _taken} =
      Enum.reduce(repos, {set, reserved}, fn repo, {prefixes, taken} ->
        if Map.has_key?(prefixes, repo.name) do
          {prefixes, taken}
        else
          prefix = default(repo.name, taken)
          {Map.put(prefixes, repo.name, prefix), MapSet.put(taken, prefix)}
        end
      end)

    prefixes
  end

  @doc """
  Why the repos' set prefixes cannot be used, one reason each: a prefix equal to a key of its repo's
  Linear team (in `team_keys`), and a prefix two repos share. Empty when every prefix can be used.
  """
  @spec refusals([repo()], team_keys()) :: [String.t()]
  def refusals(repos, team_keys \\ %{}) when is_list(repos) and is_map(team_keys) do
    set = for repo <- repos, prefix = normalize(Map.get(repo, :prefix)), do: {repo.name, prefix}
    team_refusals(set, team_keys) ++ shared_refusals(set)
  end

  @doc "Why `prefix` cannot be `repo_key`'s, given the repos and their team keys, or nil when it can."
  @spec refusal(String.t(), String.t() | nil, [repo()], team_keys()) :: String.t() | nil
  def refusal(repo_key, prefix, repos, team_keys \\ %{}) do
    repos = Enum.map(repos, fn repo -> if repo.name == repo_key, do: Map.put(repo, :prefix, prefix), else: repo end)

    repos
    |> refusals(team_keys)
    |> Enum.find(&String.contains?(&1, "`repositories[#{repo_key}].prefix`"))
  end

  defp team_refusals(set, team_keys) do
    for {name, prefix} <- set,
        team = Enum.find(Map.get(team_keys, name, []), &(String.upcase(&1) == prefix)) do
      "`repositories[#{name}].prefix` #{prefix} is the key of its Linear team #{team}: a Symphony identifier must never read as a Linear one, so pick another prefix"
    end
  end

  defp shared_refusals(set) do
    set
    |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
    |> Enum.filter(fn {_prefix, names} -> length(names) > 1 end)
    |> Enum.sort()
    |> Enum.flat_map(fn {prefix, names} ->
      for name <- names do
        others = names |> List.delete(name) |> Enum.join(", ")
        "`repositories[#{name}].prefix` #{prefix} is also the prefix of #{others}: repos #{Enum.join(names, " and ")} cannot share a prefix"
      end
    end)
  end

  defp all_team_keys(team_keys), do: team_keys |> Map.values() |> List.flatten()

  defp default(name, taken) do
    name
    |> candidates()
    |> Enum.find(&(not MapSet.member?(taken, &1)))
  end

  # The rule's candidates, in order: lengthened, then numbered. Numbering runs until the prefix is
  # longer than six characters, far beyond any count of repos.
  defp candidates(name) do
    base = base(name)
    stem = String.slice(base, 0, 2)
    lengthened = for length <- 2..min(@max_length, String.length(base)), do: String.slice(base, 0, length)
    numbered = Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{stem}#{&1}")
    Stream.concat(lengthened, Stream.take_while(numbered, &(String.length(&1) <= @max_length)))
  end

  defp base(name) do
    chars = name |> String.upcase() |> String.replace(~r/[^A-Z0-9]/, "") |> String.replace(~r/^[0-9]+/, "")
    if String.length(chars) < 2, do: chars <> "REPO", else: chars
  end
end
