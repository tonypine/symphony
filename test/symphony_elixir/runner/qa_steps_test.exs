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

    assert {:ok, "web"} = QaSteps.pass_product(manifest)
    options = QaSteps.driver_options(context, %{playbooks: [%{kind: "cli"}, %{kind: "macos_app", appearance: "light"}]}, "web")
    assert options[:appearance] == "light"
    assert options[:base_branch] == "dev"

    assert {:ok, sessions} = options[:open_base].(checkout)
    assert UiSessions.pass_result(sessions).evidence == []
    assert options[:product] == "web"
    GenServer.stop(sessions)
  end

  describe "the pass's product" do
    defp product(name, extra \\ []) do
      ui = %Ui{target: %{bundle_id: "dev.symphony.#{name}"}, launch_settings: Keyword.get(extra, :settings, %{})}
      %Product{name: name, kind: Keyword.get(extra, :kind, :frontend), platform: :macos, ui: ui, catalog: extra[:catalog]}
    end

    defp gallery_of(name), do: %Catalog{kind: :gallery, product: name}
    defp manifest(products), do: %RepoManifest{version: 7, toolchains: [%Toolchain{host: :macos}], products: products}

    test "on Symphony's manifest it is the main app, never the gallery that shows its components, in either order" do
      app = product("mac-app", catalog: gallery_of("gallery"))
      gallery = product("gallery", kind: :catalog)

      assert QaSteps.pass_product(manifest([app, gallery])) == {:ok, "mac-app"}
      assert QaSteps.pass_product(manifest([gallery, app])) == {:ok, "mac-app"}
    end

    test "the one app with a UI is the pass's; none names none; several, with nothing naming one, are refused" do
      server = %Product{name: "server", kind: :backend, platform: :linux, catalog: gallery_of("two")}

      assert QaSteps.pass_product(manifest([product("only"), server])) == {:ok, "only"}
      assert QaSteps.pass_product(manifest([server])) == {:ok, nil}
      assert QaSteps.pass_product(manifest([product("gallery", kind: :catalog)])) == {:ok, nil}

      assert {:error, why} = QaSteps.pass_product(manifest([product("one"), product("two"), server]))
      assert why == "The repository's manifest has 2 apps a QA pass can drive (one, two), and nothing names the one this pass drives, so Symphony will not pick one by its order."
    end

    test "the driver drives the product it is given and the pages are that product's" do
      pages = %{"page" => %{values: %{"home" => %{}, "inbox" => %{}}}}
      app = product("mac-app", catalog: gallery_of("gallery"), settings: pages)
      gallery = product("gallery", kind: :catalog, settings: %{"page" => %{values: %{"story" => %{}}}})
      two = manifest([gallery, app])

      context = %{ui_sessions: self(), workspace: "/w", base_branch: "main", manifest: two, spec: %{}}
      context = Map.merge(context, %{run_id: "run", agent_socket: nil})
      assert QaSteps.driver_options(context, %{playbooks: []}, "mac-app")[:product] == "mac-app"
      assert QaSteps.pages(two, "mac-app") == ["home", "inbox"]
      assert QaSteps.pages(two, "gallery") == ["story"]
      assert QaSteps.pages(two, nil) == []
    end
  end
end
