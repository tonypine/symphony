defmodule SymphonyElixir.QaAgent.PlanFacts do
  @moduledoc """
  The facts of the app a QA pass hands its sessions (TP-1687), each read from its
  one source when the prompt is built, so the plan never searches the code for them:

  - `fixtures/2`: the committed fixture directories under the folders the app's launch settings take
    (`SymphonyElixir.RepoManifest.LaunchSettings.directory_settings/1`) in the pass's worktree and the files each holds, read from the directories themselves: a directory that holds
    only directories is a set of fixtures, one per child; any other is one fixture;
  - `opening/1`: the launch settings the app declares, each with what it chooses and the values it
    takes, and the sizes its window is made for;
  - `needs/1`: the shapes of a brief's `needs` that are about the app's data, for an app that has a choice of it;
  - `environment/1`: the word a verdict's step names for where it was proved;
  - `pages/0`: the pages `qa_launch_app` opens the app on, from `SymphonyElixir.QaPages`;
  - `gallery/1`: the Component Gallery's entries, as the built app's gallery lists them
    (`qa_gallery` with no entry).

  The element names are the `macos_app` playbook's "QA names" section, which the plan reads with its
  screen rules (`SymphonyElixir.QaAgent.StepPrompts.screen_rules/1`) and which a Swift test holds to
  the app's own scheme (`QAElementNames.scheme`, the `names` `qa_elements` reports).

  Each fact is cut to a bounded size.
  """

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.QaPages
  alias SymphonyElixir.RepoManifest.LaunchSettings

  @fixtures_bytes 24_000
  @gallery_bytes 8_000
  @files_per_fixture 40

  @doc "The fixture directories in `worktree` under the folder each of `settings` takes (`{name, folder}`), with the files each holds."
  @spec fixtures(Path.t(), [{String.t(), String.t()}]) :: String.t()
  def fixtures(worktree, settings) when is_binary(worktree) and is_list(settings),
    do: settings |> Enum.map_join("\n", &fixtures_of(worktree, &1)) |> cut(@fixtures_bytes)

  defp fixtures_of(worktree, {name, folder}) do
    case fixture_dirs(worktree, folder) do
      [] ->
        "- Fixtures (`#{name}`): this worktree holds no fixture directory under `#{folder}`."

      [first | _others] = dirs ->
        "- Fixtures (`#{name}`: the directory by its path in the checkout, such as `#{first}`; " <>
          "a state fixture by its name alone), each with the files it holds, read from this worktree:\n" <> Enum.map_join(dirs, "\n", &fixture_line(worktree, &1))
    end
  end

  @doc """
  What the app a pass drives can be opened in, as its manifest declares it: its launch settings, each
  with its values, or that it has none, and the sizes its window is made for.
  """
  @spec opening(%{
          :launch_settings => LaunchSettings.declared(),
          :window_sizes => String.t() | nil,
          optional(atom()) => term()
        }) :: String.t()
  def opening(%{launch_settings: settings, window_sizes: window_sizes}) do
    window_lines = if window_sizes, do: ["- Its window: #{window_sizes}"], else: []
    Enum.join([launch_settings(LaunchSettings.describe(settings)) | window_lines], "\n")
  end

  defp launch_settings([]), do: "- Launch settings: the app declares none. Start it without `settings`; a brief's `launch` names none."

  defp launch_settings(lines),
    do: "- Launch settings the app declares, the only ones `{{tool:ui_start_app}}` takes in its `settings` and a brief's `launch` names:\n" <> Enum.map_join(lines, "\n", &"  - #{&1}")

  @doc """
  The shapes a brief's `needs` may take beside a tool's, for an app started on data the pass picks: a
  page of a fixture, and the live server. Empty for an app that has no such choice.
  """
  @spec needs(LaunchSettings.declared()) :: String.t()
  def needs(settings) do
    if LaunchSettings.chooses_data?(settings),
      do:
        ~S|- A brief's `needs` may also name data: `{"kind": "fixture_page", "fixture": "<directory>", "page": "<page>"}` for a page of a committed fixture | <>
          ~S|(the directory by its path in the checkout or by its name), and `{"kind": "server"}` for the live server.|,
      else: ""
  end

  @doc """
  The word a verdict's step names as its `environment`, for an app that declares `settings`: the data its app was started on
  when the pass picks it, else the host.
  """
  @spec environment(LaunchSettings.declared()) :: String.t()
  def environment(settings) do
    if LaunchSettings.chooses_data?(settings),
      do: "`fixture` when its app was started on a fixture, `live` when it ran on the live server",
      else: "`host`, the app this pass started in its sandbox"
  end

  @doc "The pages the app opens on at launch, and the ticket page."
  @spec pages() :: String.t()
  def pages do
    "- Pages the app opens on at launch (a brief's `page`): " <>
      QaPages.listing() <>
      "; and a ticket's page, by its identifier (`TP-12's page`), for a ticket the app's data holds."
  end

  @doc """
  The Component Gallery's entries, from what `qa_gallery` with no entry answered
  (`{:ok, listing}`), or why it could not list them; `:no_catalog` for an app with none.
  """
  @spec gallery({:ok, map()} | {:error, term()} | :no_catalog) :: String.t()
  def gallery(:no_catalog), do: ""

  def gallery({:ok, %{"entries" => [_ | _] = entries}}) do
    cut(
      "- The Component Gallery's entries, as the built app's gallery lists them:\n" <>
        Enum.map_join(entries, "\n", &entry_line/1),
      @gallery_bytes
    )
  end

  def gallery({:ok, _listing}), do: "- The Component Gallery: the built app's gallery lists no entry."

  def gallery({:error, {:qa_tool, code, message}}), do: "- The Component Gallery: its entries could not be listed (#{code}: #{message})."
  def gallery({:error, reason}), do: "- The Component Gallery: its entries could not be listed (#{FailureCause.describe(reason)})."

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
