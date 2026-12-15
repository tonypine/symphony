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

  describe "v6 to v7" do
    defp v6(products, extra \\ %{}), do: Map.merge(%{"version" => 6, "status" => "mapped", "products" => products}, extra)

    test "each product becomes a part by its dash-case id; app.needs a connection; e2e a scenario; ci and services name parts" do
      server =
        Map.merge(@server, %{
          "name" => "Symphony server",
          "roles" => ["api"],
          "port" => 4000,
          "build" => "make release",
          "artifact" => "_build/rel",
          "source" => "Makefile",
          "app" => %{"ready" => "http://x/"}
        })

      mac =
        Map.merge(@mac, %{
          "name" => "Symphony.app",
          "app" => %{"needs" => ["Symphony server", "Gone"]},
          "e2e" => %{"tool" => "xcuitest", "run" => "xcodebuild test", "needs" => ["desktop"], "grants" => ["accessibility"]}
        })

      cli = %{"name" => "symphony CLI", "kind" => "cli", "path" => "."}
      ci = [%{"name" => "build", "boxes" => ["tests"], "source" => "ci.yml build", "products" => ["Symphony server", "Gone"]}, %{"name" => "lint", "boxes" => ["lint"], "source" => "ci.yml lint"}]
      services = [%{"name" => "postgres", "required_by" => [%{"stage" => "qa", "products" => ["Symphony server"]}, %{"stage" => "tests"}], "source" => "s"}]

      assert {:ok, v7} = Upgrade.v6_to_v7(v6([server, mac, cli], %{"ci" => ci, "services" => services}))

      assert v7["version"] == 7
      assert v7["upgraded_from"] == 6
      refute Map.has_key?(v7, "products")

      assert [
               %{"id" => "symphony-server", "kind" => "service", "paths" => ["server"], "build" => [%{"run" => "make release", "artifact" => "_build/rel"}], "app" => %{"ready" => "http://x/"}},
               %{"id" => "symphony-app", "kind" => "client", "platforms" => ["macos"], "paths" => ["macos"], "app" => %{}},
               %{"id" => "symphony-cli", "kind" => "client", "paths" => ["."]}
             ] = v7["parts"]

      refute Enum.any?(v7["parts"], &Map.has_key?(&1, "roles"))
      assert v7["connections"] == [%{"from" => "symphony-app", "to" => "symphony-server"}]
      assert v7["scenarios"] == [%{"id" => "symphony-app-e2e", "covers" => ["symphony-app"], "dir" => "macos", "tool" => "xcuitest", "run" => "xcodebuild test", "needs" => ["desktop"]}]
      assert [%{"parts" => ["symphony-server"]}, lint] = v7["ci"]
      refute Map.has_key?(lint, "parts")
      assert [%{"required_by" => [%{"stage" => "qa", "parts" => ["symphony-server"]}, %{"stage" => "tests"}]}] = v7["services"]
    end

    test "a product another names as its catalog's drawer becomes a catalog of it, taking the catalog's arguments" do
      catalog = %{"kind" => "gallery", "product" => "Gallery", "launch_args" => ["--open"], "draw_args" => ["--shot"]}
      mac = Map.merge(@mac, %{"ui" => %{"adapter" => "macos-appium", "target" => %{"bundle_id" => "dev.app"}}, "catalog" => catalog})
      gallery = %{"name" => "Gallery", "kind" => "frontend", "platform" => "macos", "path" => "macos", "ui" => %{"target" => %{"bundle_id" => "dev.app", "build" => "qa app"}}}
      web = Map.merge(@web, %{"catalog" => %{"kind" => "storybook", "url_template" => "http://s/{component}"}})

      assert {:ok, %{"parts" => [mac_part, gallery_part, web_part]}} = Upgrade.v6_to_v7(v6([mac, gallery, web]))

      refute Map.has_key?(mac_part, "catalog")
      assert mac_part["ui"] == %{"macos" => %{"adapter" => "macos-appium", "app_id" => "dev.app"}}
      assert %{"kind" => "catalog", "catalogs" => ["mac"], "catalog" => %{"kind" => "gallery", "launch_args" => ["--open"], "draw_args" => ["--shot"]}} = gallery_part
      assert gallery_part["ui"] == %{"macos" => %{"app_id" => "dev.app", "target" => %{"build" => "qa app"}}}
      assert web_part["catalog"] == %{"kind" => "storybook", "url_template" => "http://s/{component}"}
    end

    test "names that dash-case alike get -2; a UI with neither platform nor adapter has nowhere to go" do
      assert Upgrade.dash_case("SymphonyGallery") == "symphony-gallery"
      assert Upgrade.dash_case("@formbricks/web") == "formbricks-web"
      assert Upgrade.dash_case("!!") == "part"
      assert Upgrade.dash_case(nil) == "part"

      assert {:ok, %{"parts" => [%{"id" => "web"}, %{"id" => "web-2"}]}} = Upgrade.v6_to_v7(v6([@web, %{@web | "name" => "WEB"}]))

      backend_ui = Map.put(@server, "ui", %{"adapter" => "web-playwright", "target" => %{"base_url" => "http://a"}})
      assert {:ok, %{"parts" => [%{"ui" => %{"web" => %{"app_id" => "http://a"}}}]}} = Upgrade.v6_to_v7(v6([backend_ui]))

      assert {:error, {:invalid, [problem]}} = Upgrade.v6_to_v7(v6([Map.put(@server, "ui", %{})]))
      assert problem =~ "keys a part's ui by platform"

      assert {:ok, %{"version" => 7, "upgraded_from" => 5, "parts" => []}} = Upgrade.v6_to_v7(%{"version" => 6, "status" => "empty"}, 5)
    end
  end
end
