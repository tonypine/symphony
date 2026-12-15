defmodule SymphonyElixir.RepoManifest.SliceTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Part, Slice}

  setup_all do
    # Symphony's own map, as the repository holds it.
    {:ok, symphony} = RepoManifest.parse(File.read!(".symphony/manifest.yml"))
    %{symphony: symphony}
  end

  test "a runner change on Symphony's map: what calls it, what it calls, the host end-to-end workflows covering them, and the release it ships in", %{symphony: map} do
    slice = Slice.build_from_parts(map, ["runner"])

    assert for(part <- slice.parts, do: {part.id, part.role}) == [
             {"host-agent", "reached"},
             {"infrastructure", "beside"},
             {"runner", "touched"},
             {"remote-runs", "beside"},
             {"ui-adapters", "beside"},
             {"model-apis", "beside"}
           ]

    assert for(connection <- slice.connections, do: connection.id) ==
             ["host-agent>infrastructure", "host-agent>runner", "runner>remote-runs", "runner>ui-adapters", "runner>model-apis"]

    assert %{protocol: "file", scenarios: ["linux-host-e2e", "mac-host-e2e"]} = Enum.find(slice.connections, &(&1.id == "host-agent>runner"))
    # The model APIs are reached for real: no scenario covers the runner's calls to them.
    assert %{scenarios: []} = Enum.find(slice.connections, &(&1.id == "runner>model-apis"))
    assert %{workflow: ".github/workflows/macos-host-e2e.yml", run: nil} = Enum.find(slice.scenarios, &(&1.id == "mac-host-e2e"))
    refute Enum.any?(slice.scenarios, &(&1.id == "mac-home"))

    assert %{chain: ["runner", "server", "mac-app"], delivery: "release", only_after_delivery: after_release} = Enum.find(slice.delivery, &(&1.part == "runner"))
    assert after_release =~ "released build"
    assert slice.unknown == []
  end

  test "the slice of a diff is the slice of the parts owning its files", %{symphony: map} do
    assert Slice.build_from_files(map, ["lib/symphony_elixir/runner/qa_steps.ex"]) == Slice.build_from_parts(map, ["runner"])
  end

  test "a ticket with no repository has no map to cut a slice from" do
    assert RepoManifest.read_at_base(nil) == nil
  end

  test "ids the map does not hold are named, and reach nothing", %{symphony: map} do
    slice = Slice.build_from_parts(map, ["nope", "nope"])
    assert %{parts: [], connections: [], scenarios: [], delivery: [], unknown: ["nope"]} = slice
  end

  test "a cycle of calls comes last, broken in the map's order, and each delivery says what only it proves" do
    map = %RepoManifest{
      version: 7,
      parts: [
        %Part{id: "api", kind: :service, delivery: :deploy},
        %Part{id: "hub", kind: :external},
        %Part{id: "lib", kind: :library, ships_with: "api"},
        %Part{id: "tool", kind: :client, delivery: :none},
        %Part{id: "pkg", kind: :library, delivery: :publish},
        %Part{id: "app", kind: :client, delivery: :store},
        %Part{id: "loop", kind: :worker, ships_with: "loop"}
      ],
      connections: [
        %{from: "hub", to: "api", protocol: "http"},
        %{from: "api", to: "hub", protocol: "http"},
        %{from: "tool", to: "pkg", protocol: nil}
      ]
    }

    slice = Slice.build_from_parts(map, ["api", "lib", "tool", "pkg", "app", "loop"])
    assert Enum.map(slice.parts, & &1.id) == ["lib", "tool", "pkg", "app", "loop", "api", "hub"]
    assert Enum.map(slice.connections, & &1.id) == ["tool>pkg", "api>hub", "hub>api"]

    delivered = Map.new(slice.delivery, &{&1.part, &1})
    assert %{chain: ["lib", "api"], delivery: "deploy", only_after_delivery: "The deployed service" <> _rest} = delivered["lib"]
    assert %{delivery: "none", only_after_delivery: nil} = delivered["tool"]
    assert delivered["pkg"].only_after_delivery =~ "Symphony cannot observe it"
    assert delivered["app"].only_after_delivery =~ "the store ships"
    assert %{chain: ["loop"], delivery: nil, only_after_delivery: "The map does not say how it reaches its users."} = delivered["loop"]
    # An external part is never delivered by the repository.
    refute Map.has_key?(delivered, "hub")
  end
end
