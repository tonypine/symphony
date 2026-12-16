defmodule SymphonyElixir.QaAgent.PlanFacts do
  @moduledoc """
  The facts of the app a stepped QA pass hands its plan session (TP-1687), each read from its
  one source when the prompt is built, so the plan never searches the code for them:

  - `fixtures/2`: the committed fixture directories under the folders the app declares for them
    (`SymphonyElixir.RepoManifest.LaunchSettings.directories/1`) in the pass's worktree and the files each holds, read from the directories themselves: a directory that holds
    only directories is a set of fixtures, one per child; any other is one fixture;
  - `fixture_settings/1`: the launch setting that starts the app on one;
  - `pages/0`: the pages `qa_launch_app` opens the app on, from `SymphonyElixir.QaPages`;
  - `gallery/1`: the Component Gallery's entries, as the built app's gallery lists them
    (`qa_gallery` with no entry).

  The element names are the `macos_app` playbook's "QA names" section, which the plan reads with its
  screen rules (`SymphonyElixir.QaAgent.StepPrompts.screen_rules/1`) and which a Swift test holds to
  the app's own scheme (`QAElementNames.scheme`, the `names` `qa_elements` reports).

  Each fact is cut to a bounded size.
  """

  alias SymphonyElixir.QaPages
  alias SymphonyElixir.RepoManifest.LaunchSettings

  @fixtures_bytes 24_000
  @gallery_bytes 8_000
  @files_per_fixture 40

  @doc "The fixture directories under `folders` in `worktree`, with the files each holds."
  @spec fixtures(Path.t(), [String.t()]) :: String.t()
  def fixtures(_worktree, []), do: "- Fixtures: the app declares no folder of fixtures."

  def fixtures(worktree, folders) when is_binary(worktree) do
    case Enum.flat_map(folders, &fixture_dirs(worktree, &1)) do
      [] ->
        "- Fixtures: this worktree holds no fixture directory under #{Enum.map_join(folders, ", ", &"`#{&1}`")}."

      dirs ->
        lines = Enum.map_join(dirs, "\n", &fixture_line(worktree, &1))

        cut(
          "- Fixtures (the directory by its path in the checkout, such as `#{hd(dirs)}`), each with the files it holds, read from this worktree:\n" <> lines,
          @fixtures_bytes
        )
    end
  end

  @doc "The launch setting that takes each folder of fixtures, by the name the app declares it by; empty for an app with none."
  @spec fixture_settings(LaunchSettings.declared()) :: String.t()
  def fixture_settings(settings) do
    case for {name, directory} <- LaunchSettings.directory_settings(settings), do: "`#{name}` (a folder of `#{directory}`)" do
      [] -> ""
      named -> "- The launch setting that starts the app on a fixture: #{Enum.join(named, ", ")}."
    end
  end

  @doc "The pages the app opens on at launch, and the ticket page."
  @spec pages() :: String.t()
  def pages do
    "- Pages the app opens on at launch (a brief's `page`): " <>
      QaPages.listing() <>
      "; and a ticket's page, by its identifier (`TP-12's page`), for a ticket the fixture holds."
  end

  @doc """
  The Component Gallery's entries, from what `qa_gallery` with no entry answered
  (`{:ok, listing}`), or why it could not list them; `:no_catalog` for an app with none.
  """
  @spec gallery({:ok, map()} | {:error, term()} | :no_catalog) :: String.t()
  def gallery(:no_catalog), do: "- The Component Gallery: the app has none."

  def gallery({:ok, %{"entries" => [_ | _] = entries}}) do
    cut(
      "- The Component Gallery's entries, as the built app's gallery lists them:\n" <>
        Enum.map_join(entries, "\n", &entry_line/1),
      @gallery_bytes
    )
  end

  def gallery({:ok, _listing}), do: "- The Component Gallery: the built app's gallery lists no entry."

  def gallery({:error, {:qa_tool, code, message}}), do: "- The Component Gallery: its entries could not be listed (#{code}: #{message})."
  def gallery({:error, reason}), do: "- The Component Gallery: its entries could not be listed (#{inspect(reason)})."

  defp entry_line(%{"id" => id} = entry) do
    kind = if is_binary(entry["kind"]), do: " (#{entry["kind"]})", else: ""

    case List.wrap(entry["variations"]) do
      [] -> "  - #{id}#{kind}"
      variations -> "  - #{id}#{kind}: #{Enum.join(variations, ", ")}"
    end
  end

  defp entry_line(entry), do: "  - #{inspect(entry)}"

  # A directory holding only directories is a set of fixtures, one per child; any other is one. A
  # child whose name starts with `_` (`_base`, the reads every fixture of the set falls back to) is
  # no fixture of its own.
  defp fixture_dirs(root, name) do
    case {subdirs(Path.join(root, name)), files_in(Path.join(root, name))} do
      {[_ | _] = children, []} -> for child <- children, not String.starts_with?(child, "_"), do: Path.join(name, child)
      {[], []} -> []
      _one -> [name]
    end
  end

  defp fixture_line(root, dir) do
    files = root |> Path.join(dir) |> all_files()
    {shown, rest} = Enum.split(files, @files_per_fixture)
    more = if rest == [], do: "", else: "; and #{length(rest)} more"
    "  - #{dir}: #{grouped(shown)}#{more}"
  end

  # The files by their folder: `api/v1/: home.json, state.json; config/: symphony.yml`.
  defp grouped([]), do: "no files"

  defp grouped(files) do
    files
    |> Enum.group_by(&Path.dirname/1, &Path.basename/1)
    |> Enum.sort()
    |> Enum.map_join("; ", fn
      {".", names} -> Enum.join(names, ", ")
      {folder, names} -> "#{folder}/: #{Enum.join(names, ", ")}"
    end)
  end

  defp all_files(dir) do
    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: false)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, dir))
    |> Enum.sort()
  end

  defp subdirs(dir), do: dir |> list() |> Enum.filter(&File.dir?(Path.join(dir, &1)))
  defp files_in(dir), do: dir |> list() |> Enum.reject(&File.dir?(Path.join(dir, &1)))

  defp list(dir) do
    case File.ls(dir) do
      {:ok, names} -> names |> Enum.reject(&String.starts_with?(&1, ".")) |> Enum.sort()
      {:error, _reason} -> []
    end
  end

  defp cut(text, bytes) when byte_size(text) > bytes, do: String.slice(text, 0, bytes) <> "\n  …"
  defp cut(text, _bytes), do: text
end
