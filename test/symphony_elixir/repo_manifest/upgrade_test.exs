defmodule SymphonyElixir.RepoManifest.UpgradeTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.Upgrade

  @run "xcodebuild test -project UITests/W.xcodeproj -scheme W"

  defp v5_e2e_test(class, extra \\ %{}), do: Map.merge(%{"script" => "#{class}.swift", "title" => class, "run" => "#{@run} -only-testing:W/#{class}", "covers" => ["macos/**"]}, extra)

  defp v5(products, extra \\ %{}), do: Map.merge(%{"version" => 5, "status" => "mapped", "products" => products}, extra)

  @server %{"name" => "Server", "kind" => "backend", "path" => "server"}
  @web %{"name" => "Web", "kind" => "frontend", "platform" => "web", "path" => "web"}
  @mac %{"name" => "Mac", "kind" => "frontend", "platform" => "macos", "path" => "macos"}
  @qa %{"host" => "macos", "start" => %{"run" => "start.sh", "source" => "s"}, "ready" => "http://127.0.0.1:1/"}

  describe "the qa block" do
    test "moves to the first backend product as its app, keeping its host" do
      assert {:ok, document} = Upgrade.v5_to_v6(v5([@web, @server, %{@server | "name" => "Other"}], %{"qa" => @qa}), nil)

      assert document["version"] == 6
      refute Map.has_key?(document, "qa")
      assert [web, %{"app" => @qa}, other] = document["products"]
      refute Map.has_key?(web, "app")
      refute Map.has_key?(other, "app")
    end

    test "moves to the first frontend product when there is no backend one" do
      assert {:ok, %{"products" => [%{"name" => "Web", "app" => @qa}, mac]}} = Upgrade.v5_to_v6(v5([@web, @mac], %{"qa" => @qa}), nil)
      refute Map.has_key?(mac, "app")
    end

    test "with no backend or frontend product, the manifest is invalid, naming products[].app" do
      assert {:error, {:invalid, [problem]}} = Upgrade.v5_to_v6(v5([], %{"qa" => @qa}), nil)
      assert problem =~ "#/qa: "
      assert problem =~ "products[].app"

      library = %{"name" => "Lib", "kind" => "library", "path" => "lib"}
      assert {:error, {:invalid, [_problem]}} = Upgrade.v5_to_v6(v5([library], %{"qa" => @qa}), nil)
    end

    test "a manifest with no qa and no end-to-end tests changes only its version" do
      assert Upgrade.v5_to_v6(v5([@web]), nil) == {:ok, %{"version" => 6, "status" => "mapped", "products" => [@web]}}
      assert {:ok, %{"version" => 6}} = Upgrade.v5_to_v6(%{"version" => 5, "status" => "empty"}, nil)
    end
  end

  describe "the v5 end-to-end tests" do
    test "become one xcuitest suite on the first macOS frontend product, running every test that is on" do
      tests = [v5_e2e_test("HomeDragTests"), v5_e2e_test("QaKeyTests", %{"off" => "fails on main"}), v5_e2e_test("QaDragTests"), v5_e2e_test("HomeDragTests")]

      assert {:ok, %{"products" => [web, mac, other]}} = Upgrade.v5_to_v6(v5([@web, @mac, %{@mac | "name" => "Other"}]), %{"tests" => tests})

      assert mac["e2e"] == %{
               "tool" => "xcuitest",
               "run" => "#{@run} -only-testing:W/HomeDragTests -only-testing:W/QaDragTests",
               "needs" => ["desktop"],
               "source" => "macos/Tests/window-tests.json"
             }

      refute Map.has_key?(web, "e2e")
      refute Map.has_key?(other, "e2e")
    end

    test "reads -only-testing given as its own word too, and every test off gives no suite" do
      spaced = %{"run" => "xcodebuild test -scheme W -only-testing W/A -quiet"}
      joined = %{"run" => "xcodebuild test -scheme X -only-testing:W/B"}

      assert {:ok, %{"products" => [%{"e2e" => %{"run" => "xcodebuild test -scheme W -quiet -only-testing:W/A -only-testing:W/B"}}]}} =
               Upgrade.v5_to_v6(v5([@mac]), %{"tests" => [spaced, joined]})

      assert {:ok, %{"products" => [mac]}} = Upgrade.v5_to_v6(v5([@mac]), %{"tests" => [v5_e2e_test("A", %{"off" => "why"})]})
      refute Map.has_key?(mac, "e2e")
      assert {:ok, %{"products" => [_mac]}} = Upgrade.v5_to_v6(v5([@mac]), %{"tests" => []})
    end

    test "with no macOS frontend product, or a file that is not a list of tests, the manifest is invalid" do
      assert {:error, {:invalid, [problem]}} = Upgrade.v5_to_v6(v5([@web]), %{"tests" => [v5_e2e_test("A")]})
      assert problem =~ "products[].e2e"

      assert Upgrade.v5_to_v6(v5([@mac]), %{"scripts" => []}) == {:error, {:invalid, ["macos/Tests/window-tests.json has no `tests` list"]}}
      assert Upgrade.v5_to_v6(v5([@mac]), %{"tests" => [%{"script" => "a"}]}) == {:error, {:invalid, ["macos/Tests/window-tests.json: every test needs a `run` line"]}}
    end
  end
end
