defmodule SymphonyElixir.RepoManifest.Part do
  @moduledoc """
  One part of a repo manifest's architecture map (`parts[]`, format v7): what the repository is made
  of, by id. `kind` says what it is, `platforms` where it runs (none: platform-independent),
  `paths` what it owns (the longest matching path wins, `SymphonyElixir.RepoManifest.Ownership`),
  `uses` and `runs_in` what it builds with and runs inside, `ships_with` or `delivery` how it reaches
  its users. A catalog names what it shows (`catalogs`); an external part may name its `stand_in`;
  a part whose `reach` is `direct_calls` is also reached by a change to a file its code calls
  directly (`SymphonyElixir.RepoManifest.DirectCalls`);
  a database, cache or queue not built from the repository its stock `service`.

  The operational blocks (`app`, `ui` by platform, `catalog`) stay the validated documents:
  `SymphonyElixir.RepoManifest.Product.from_part/3` reads them into the products the QA tools and
  app environments take.
  """

  @enforce_keys [:id, :kind]
  defstruct id: nil,
            kind: nil,
            platforms: [],
            framework: nil,
            paths: [],
            uses: [],
            runs_in: [],
            ships_with: nil,
            delivery: nil,
            catalogs: [],
            reach: nil,
            stand_in: nil,
            service: nil,
            build: [],
            app: nil,
            ui: %{},
            catalog: nil

  @typedoc "What a part is."
  @type kind :: :client | :service | :worker | :library | :catalog | :database | :queue | :cache | :runtime | :external

  @typedoc "Where a part runs."
  @type platform :: :web | :ios | :android | :macos | :windows | :linux

  @type t :: %__MODULE__{
          id: String.t(),
          kind: kind(),
          platforms: [platform()],
          framework: String.t() | nil,
          paths: [String.t()],
          uses: [String.t()],
          runs_in: [String.t()],
          ships_with: String.t() | nil,
          delivery: :release | :deploy | :store | :publish | :none | nil,
          catalogs: [String.t()],
          reach: :direct_calls | nil,
          stand_in: String.t() | nil,
          service: %{String.t() => term()} | nil,
          build: [%{String.t() => String.t()}],
          app: map() | nil,
          ui: %{optional(platform()) => map()},
          catalog: map() | nil
        }

  @kinds Map.new(~w(client service worker library catalog database queue cache runtime external)a, &{Atom.to_string(&1), &1})
  @platforms Map.new(~w(web ios android macos windows linux)a, &{Atom.to_string(&1), &1})
  @deliveries Map.new(~w(release deploy store publish none)a, &{Atom.to_string(&1), &1})

  @doc "The part a validated `parts[]` entry declares."
  @spec from_document(map()) :: t()
  def from_document(%{"id" => id, "kind" => kind} = document) do
    %__MODULE__{
      id: id,
      kind: Map.fetch!(@kinds, kind),
      platforms: Enum.map(document["platforms"] || [], &Map.fetch!(@platforms, &1)),
      framework: document["framework"],
      paths: document["paths"] || [],
      uses: document["uses"] || [],
      runs_in: document["runs_in"] || [],
      ships_with: document["ships_with"],
      delivery: Map.get(@deliveries, document["delivery"]),
      catalogs: document["catalogs"] || [],
      reach: if(document["reach"] == "direct_calls", do: :direct_calls),
      stand_in: document["stand_in"],
      service: document["service"],
      build: document["build"] || [],
      app: document["app"],
      ui: Map.new(document["ui"] || %{}, fn {platform, ui} -> {Map.fetch!(@platforms, platform), ui} end),
      catalog: document["catalog"]
    }
  end
end
