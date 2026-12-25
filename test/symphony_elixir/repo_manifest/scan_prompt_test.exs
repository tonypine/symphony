defmodule SymphonyElixir.RepoManifest.ScanPromptTest do
  # The mapping run's prompt writes the manifest Symphony loads: it must ask for the version the
  # schema is and for every piece of the map, in the schema's own words.
  use ExUnit.Case, async: true

  @prompt File.read!("docs/design/repo-manifest/scan-prompt.md")
  @schema "priv/manifest.schema.json" |> File.read!() |> Jason.decode!()

  test "the mapping prompt asks for the schema's version, the map's pieces and its rules" do
    version = @schema["properties"]["version"]["const"]
    assert @prompt =~ "is version #{version} and must validate"

    for key <- ~w(parts connections scenarios shared ci unmapped design_documents), do: assert(@prompt =~ "`#{key}`", key)

    for kind <- @schema["$defs"]["part"]["properties"]["kind"]["enum"], do: assert(@prompt =~ "`#{kind}`", kind)

    for field <- ~w(uses runs_in ships_with delivery catalogs stand_in covers test_files reaches executable), do: assert(@prompt =~ field, field)
    assert @prompt =~ "exactly one owner"
    refute @prompt =~ ~r/\bproducts?\b/
  end
end
