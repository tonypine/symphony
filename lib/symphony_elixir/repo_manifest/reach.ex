defmodule SymphonyElixir.RepoManifest.Reach do
  @moduledoc """
  What a change reaches on a repository's architecture map (`SymphonyElixir.RepoManifest`, v7),
  computed by Symphony from the changed files alone; no agent computes it.

  Each changed file goes to its owner, the longest matching path of the map
  (`SymphonyElixir.RepoManifest.Ownership`): a part, or a `shared` entry, which reaches the parts it
  names (`reaches: []`: none, machine checks only). A test file (one a toolchain test runner's or a
  scenario's `test_files` names) reaches no part: it changes no behaviour; a scenario whose own test
  files changed is named in `scenarios`. A file no entry owns and no test runner names (only an
  upgraded manifest has one) is named in `unowned_files`, never guessed at.

  - `code_parts`: the parts that own the changed files, and every part that `uses` one, `runs_in`
    one or `catalogs` one, at any depth: what is built or run differently (a catalog draws what it
    shows, so it is built again and its stories render again). The coding runs' end-to-end scenarios and
    host placement read it.
  - `parts`: those, and every part with a `connection` to a reached one (or using or running in
    one), at any depth: an API change reaches its clients. A catalog of a client reached only
    through a connection draws nothing new, so it is not reached.
  - `catalogs`: the catalogs among `parts` and those the passes take as their instrument.
  - `qa_passes`: one per reached client and platform it runs on (a client on no platform, a command
    line, gets one with no platform), each with every catalog that shows a reached part on that
    platform (`catalogs`), the pass's instrument: one that shows the client itself or a reached part
    the client uses. A catalog is never a pass's subject, so a change
    reaching only a catalog gets machine checks only.
  """

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Ownership, Part}

  @manifest_path ".symphony/manifest.yml"

  defstruct code_parts: [],
            parts: [],
            catalogs: [],
            qa_passes: [],
            scenarios: [],
            unowned_files: [],
            manifest_changed?: false

  @typedoc "A QA pass a change reaches: the client, the platform it is driven on, and the catalogs that are its instrument."
  @type qa_pass :: %{part: String.t(), platform: Part.platform() | nil, catalogs: [String.t()]}

  @type t :: %__MODULE__{
          code_parts: [String.t()],
          parts: [String.t()],
          catalogs: [String.t()],
          qa_passes: [qa_pass()],
          scenarios: [String.t()],
          unowned_files: [String.t()],
          manifest_changed?: boolean()
        }

  @doc """
  What changing `files` (paths from the repository's root) reaches on `manifest`'s map.
  `opts[:called_by]` maps a file to the parts whose `reach: direct_calls` code calls it directly
  (`SymphonyElixir.RepoManifest.DirectCalls.called_by/2`): a changed file there reaches them too, as
  their own files do. Without it, a part is reached by its own files alone.
  """
  @spec trace(RepoManifest.t(), [String.t()], keyword()) :: t()
  def trace(%RepoManifest{} = manifest, files, opts \\ []) do
    called_by = Keyword.get(opts, :called_by, %{})
    claims = claims(manifest)
    test_globs = test_globs(manifest)
    owned = Enum.map(files, &{&1, Ownership.find_owners(claims, &1)})

    owning_parts =
      for {file, owners} <- owned,
          not test_file?(file, test_globs),
          owner <- owners,
          id <- parts_of(owner, manifest),
          uniq: true,
          do: id

    calling_parts = for file <- files, not test_file?(file, test_globs), id <- Map.get(called_by, file, []), uniq: true, do: id

    %__MODULE__{
      trace_parts(manifest, Enum.uniq(owning_parts ++ calling_parts))
      | scenarios: for({_file, owners} <- owned, {:scenario, id} <- owners, uniq: true, do: id),
        unowned_files: for({file, []} <- owned, not test_file?(file, test_globs), do: file),
        manifest_changed?: @manifest_path in files
    }
  end

  @doc """
  What changing the parts `ids` reaches on `manifest`'s map, as `trace/2` reaches from the parts
  that own the changed files: a plan names the parts it touches before any file changed. An id the
  map does not hold reaches nothing.
  """
  @spec trace_parts(RepoManifest.t(), [String.t()]) :: t()
  def trace_parts(%RepoManifest{} = manifest, ids) do
    known = MapSet.new(manifest.parts, & &1.id)
    code_parts = closure(Enum.filter(ids, &MapSet.member?(known, &1)), code_edges(manifest.parts, [:uses, :runs_in, :catalogs]))
    # A catalog draws from fixtures, never through a connection: a change reaching it only
    # through one is none of its own.
    non_catalog_parts = Enum.reject(manifest.parts, &(&1.kind == :catalog))
    called_edges = Map.merge(code_edges(non_catalog_parts, [:uses, :runs_in]), connection_edges(manifest.connections), fn _id, a, b -> a ++ b end)
    parts = Enum.uniq(code_parts ++ closure(code_parts, called_edges))
    qa_passes = qa_passes(manifest, MapSet.new(parts))
    catalogs = for(%Part{kind: :catalog, id: id} <- manifest.parts, id in parts, do: id) ++ Enum.flat_map(qa_passes, & &1.catalogs)

    %__MODULE__{
      code_parts: in_map_order(manifest, code_parts),
      parts: in_map_order(manifest, parts),
      catalogs: in_map_order(manifest, catalogs),
      qa_passes: qa_passes
    }
  end

  defp claims(%RepoManifest{} = manifest) do
    for(part <- manifest.parts, path <- part.paths, do: {{:part, part.id}, path}) ++
      for({entry, index} <- Enum.with_index(manifest.shared), path <- entry.paths, do: {{:shared, index}, path}) ++
      for(scenario <- manifest.scenarios, path <- scenario.test_files, do: {{:scenario, scenario.id}, path}) ++
      for {%{} = entry, index} <- Enum.with_index(List.wrap(manifest.raw["unmapped"])), path <- entry["paths"] || [], do: {{:unmapped, index}, path}
  end

  # The test files of the toolchain's test runners and of the scenarios.
  defp test_globs(%RepoManifest{toolchains: toolchains, scenarios: scenarios}) do
    for(toolchain <- toolchains, %{"test_files" => globs} <- toolchain.tests, glob <- globs, do: glob) ++
      Enum.flat_map(scenarios, & &1.test_files)
  end

  defp test_file?(file, globs), do: Enum.any?(globs, &Ownership.matches?(&1, file))

  defp parts_of({:part, id}, _manifest), do: [id]
  defp parts_of({:shared, index}, manifest), do: Enum.at(manifest.shared, index).reaches
  defp parts_of(_scenario_or_unmapped, _manifest), do: []

  # Who a part's change reaches through code: the parts that use it, run in it or catalog it.
  defp code_edges(parts, fields) do
    for part <- parts, field <- fields, used <- Map.fetch!(part, field), reduce: %{} do
      edges -> Map.update(edges, used, [part.id], &[part.id | &1])
    end
  end

  # Who a part's change reaches through the map's connections: the parts that call it.
  defp connection_edges(connections) do
    for %{from: from, to: to} <- connections, reduce: %{} do
      edges -> Map.update(edges, to, [from], &[from | &1])
    end
  end

  defp closure(ids, edges), do: closure(ids, edges, MapSet.new())

  defp closure([], _edges, reached), do: MapSet.to_list(reached)

  defp closure([id | rest], edges, reached) do
    if MapSet.member?(reached, id),
      do: closure(rest, edges, reached),
      else: closure(Map.get(edges, id, []) ++ rest, edges, MapSet.put(reached, id))
  end

  defp in_map_order(%RepoManifest{parts: parts}, ids) do
    ids = MapSet.new(ids)
    for part <- parts, MapSet.member?(ids, part.id), do: part.id
  end

  defp qa_passes(%RepoManifest{parts: parts}, reached) do
    uses = Map.new(parts, &{&1.id, &1.uses})

    for %Part{kind: :client, id: id} = client <- parts, MapSet.member?(reached, id), platform <- platforms(client) do
      shown = MapSet.intersection(reached, MapSet.new(closure([id], uses)))
      catalogs = for %Part{kind: :catalog} = catalog <- parts, Enum.any?(catalog.catalogs, &MapSet.member?(shown, &1)), shows_on?(catalog, platform), do: catalog.id
      %{part: id, platform: platform, catalogs: catalogs}
    end
  end

  defp platforms(%Part{platforms: []}), do: [nil]
  defp platforms(%Part{platforms: platforms}), do: platforms

  # A catalog is drawn on the platforms it shares with the pass; a pass on no platform has no UI to show it in.
  defp shows_on?(_catalog, nil), do: false
  defp shows_on?(%Part{platforms: []}, _platform), do: true
  defp shows_on?(%Part{platforms: platforms}, platform), do: platform in platforms
end
