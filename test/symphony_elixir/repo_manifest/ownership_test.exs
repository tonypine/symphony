defmodule SymphonyElixir.RepoManifest.OwnershipTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.Ownership

  @claims [
    {{:part, "mac-app"}, "macos"},
    {{:part, "gallery"}, "macos/Gallery"},
    {{:part, "ui-library"}, "macos/Sources/SymphonyBarUI/"},
    {{:scenario, "mac-home"}, "macos/UITests/**"},
    {{:shared, 0}, "**/*.md"},
    {{:part, "server"}, "."}
  ]

  test "the longest matching path owns a file, so the gallery and the app no longer both own macos/" do
    assert Ownership.find_owners(@claims, "macos/Gallery/RowStories.swift") == [{:part, "gallery"}]
    assert Ownership.find_owners(@claims, "macos/Sources/SymphonyBar/App.swift") == [{:part, "mac-app"}]
    assert Ownership.find_owners(@claims, "macos/Sources/SymphonyBarUI/Row.swift") == [{:part, "ui-library"}]
    assert Ownership.find_owners(@claims, "macos") == [{:part, "mac-app"}]
    refute Ownership.find_owners(@claims, "macosx/a") == [{:part, "mac-app"}]
  end

  test "a glob is as long as its characters before the first wildcard, a plain path beating a glob as long; the root is the shortest" do
    assert Ownership.find_owners(@claims, "macos/UITests/SymphonyE2ETests/HomeTests.swift") == [{:scenario, "mac-home"}]
    assert Ownership.find_owners(@claims, "macos/README.md") == [{:part, "mac-app"}]
    assert Ownership.find_owners(@claims, "README.md") == [{:shared, 0}]
    assert Ownership.find_owners(@claims, "lib/a.ex") == [{:part, "server"}]
    assert Ownership.find_owners([{{:part, "a"}, "src"}, {{:part, "b"}, "src*"}], "src/x") == [{:part, "a"}]
    assert Ownership.find_owners([{{:part, "a"}, "a?c"}], "abc") == [{:part, "a"}]
  end

  test "two claims as long tie, each owner kept once; no claim, no owner" do
    tied = [{{:part, "a"}, "src"}, {{:part, "b"}, "src/"}, {{:part, "a"}, "src"}]
    assert Ownership.find_owners(tied, "src/x") == [{:part, "a"}, {:part, "b"}]
    assert Ownership.find_owners([{{:part, "a"}, "src"}], "docs/x") == []
  end
end
