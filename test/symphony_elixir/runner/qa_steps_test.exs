defmodule SymphonyElixir.Runner.QaStepsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Product, Toolchain}
  alias SymphonyElixir.RepoManifest.Product.{Catalog, Ui}
  alias SymphonyElixir.Runner.{QaSteps, UiSessions}

  test "the driver takes the playbook's QA target, and the base's catalog is drawn by a pass of sessions of its own" do
    checkout = Path.join(System.tmp_dir!(), "qa-steps-base-#{System.unique_integer([:positive])}")
    File.mkdir_p!(checkout)
    on_exit(fn -> File.rm_rf(checkout) end)

    web = %{"name" => "Web", "kind" => "frontend", "platform" => "web", "path" => ".", "source" => "package.json", "ui" => %{"target" => %{"base_url" => "http://web.test"}}}
    document = %{"version" => 6, "status" => "empty", "facts_hash" => "0000000000000000", "products" => [web], "toolchain" => %{"host" => "linux"}}
    {:ok, manifest} = RepoManifest.from_document(document)
    spec = %{"run_id" => "run-base", "manifest" => document}
    context = %{ui_sessions: self(), workspace: "/w", base_branch: "dev", manifest: manifest, spec: spec}
    context = Map.merge(context, %{run_id: "run-base", agent_socket: nil})

    options = QaSteps.driver_options(context, %{playbooks: [%{kind: "cli"}, %{kind: "macos_app", appearance: "light"}]})
    assert options[:appearance] == "light"
    assert options[:base_branch] == "dev"

    assert {:ok, sessions} = options[:open_base].(checkout)
    assert UiSessions.pass_result(sessions).evidence == []
    # One UI product: the driver names none, as before.
    assert options[:product] == nil
    GenServer.stop(sessions)
  end

  describe "the pass's product" do
    defp product(name, extra \\ []) do
      ui = %Ui{target: %{bundle_id: "dev.symphony.#{name}"}, launch_settings: Keyword.get(extra, :settings, %{})}
      %Product{name: name, kind: :frontend, path: ".", platform: :macos, ui: ui, catalog: extra[:catalog]}
    end

    defp gallery_of(name), do: %Catalog{kind: :gallery, product: name}
    defp manifest(products), do: %RepoManifest{version: 6, toolchains: [%Toolchain{host: :macos}], products: products}

    test "on Symphony's manifest it is the main app, whose catalog names the Gallery, in either order" do
      app = product("Symphony.app", catalog: gallery_of("SymphonyGallery"))
      gallery = product("SymphonyGallery")

      assert QaSteps.pass_product(manifest([app, gallery])) == "Symphony.app"
      assert QaSteps.pass_product(manifest([gallery, app])) == "Symphony.app"
    end

    test "one UI product, or none, names none; several root ones give the first; products with no UI are left out" do
      server = %Product{name: "Server", kind: :backend, path: ".", platform: :linux, catalog: gallery_of("Two")}

      assert QaSteps.pass_product(manifest([product("Only"), server])) == nil
      assert QaSteps.pass_product(manifest([server])) == nil
      assert QaSteps.pass_product(manifest([product("One"), product("Two"), server])) == "One"
      assert QaSteps.pass_product(manifest([server, product("Two"), product("One"), product("Three")])) == "One"
      # A catalog that names no other product leaves its own product a root.
      assert QaSteps.pass_product(manifest([product("Web", catalog: %Catalog{kind: :storybook}), product("Admin")])) == "Web"
    end

    test "the driver drives the picked product and its pages are the picked product's" do
      pages = %{"page" => %{values: %{"home" => %{}, "inbox" => %{}}}}
      app = product("Symphony.app", catalog: gallery_of("SymphonyGallery"), settings: pages)
      gallery = product("SymphonyGallery", settings: %{"page" => %{values: %{"story" => %{}}}})
      two = manifest([gallery, app])

      context = %{ui_sessions: self(), workspace: "/w", base_branch: "main", manifest: two, spec: %{}}
      context = Map.merge(context, %{run_id: "run", agent_socket: nil})
      assert QaSteps.driver_options(context, %{playbooks: []})[:product] == "Symphony.app"
      assert QaSteps.pages(two) == ["home", "inbox"]
      assert QaSteps.pages(manifest([gallery])) == ["story"]
      assert QaSteps.pages(manifest([])) == []
    end
  end
end
