defmodule SymphonyElixir.RemoteRuns.QaProductsTest do
  # The products a QA run on a host drives, as its prompt names them (SymphonyElixir.RemoteRuns.QaProducts).
  use ExUnit.Case, async: true

  alias SymphonyElixir.RemoteRuns.QaProducts
  alias SymphonyElixir.RepoManifest

  defp manifest!(products) do
    {:ok, manifest} = RepoManifest.parse("version: 6\nstatus: empty\nproducts:\n" <> products)
    manifest
  end

  test "a macOS product's entry names the Mac2 adapter's gaps, each with its reason or limit, and its gallery" do
    manifest =
      manifest!("""
        - name: Symphony.app
          kind: frontend
          platform: macos
          path: macos
          source: Makefile
          app: {foreground: true}
          catalog: {kind: gallery, product: SymphonyGallery}
        - {name: SymphonyGallery, kind: frontend, platform: macos, path: macos/Gallery, source: Makefile}
      """)

    section = QaProducts.prompt_section(manifest)

    assert section =~ "## The products this pass drives"
    refute section =~ "**symphony-gallery**", "a catalog is never a pass's subject"
    assert section =~ "- **symphony-app**, driven by `macos-appium`:"
    assert section =~ "  - Gap: `{{tool:ui_device}}` unsupported: a Mac has no rotation or font scale"
    assert section =~ "  - Gap: `{{tool:ui_logs}}` unsupported: a desktop app's logs are not collected yet"
    assert section =~ "  - Gap: `{{tool:ui_requests}}` limited: only the requests the app itself logs"
    assert section =~ "  - Gap: `{{tool:ui_look}}.app_report` limited: only for an app that writes its own element report"
    assert section =~ "  - Catalog: a gallery, drawn by symphony-gallery. List its components and states with `{{tool:ui_catalog_list}}`"

    assert Enum.map(QaProducts.gaps("macos-appium"), & &1.tool) ==
             ~w(ui_appearance.reduced_motion ui_device ui_dialog ui_logs ui_look.app_report ui_open.back ui_open.request ui_requests ui_select ui_tabs ui_upload ui_upload.downloads)
  end

  test "a platform's QA tools are the runner's less those its adapter cannot run; one no adapter drives has none" do
    web = QaProducts.tools_on(:web)
    assert "ui_look" in web
    assert "ui_places" in web
    refute "ui_menu_bar" in web
    assert "ui_menu_bar" in QaProducts.tools_on(:macos)
    assert QaProducts.tools_on(:linux) == []
  end

  test "a product's QA root lifts the limited gaps of the parts it names, and only those" do
    manifest =
      manifest!("""
        - name: Mac
          kind: frontend
          platform: macos
          path: macos
          source: Makefile
          app: {foreground: true}
          ui: {target: {bundle_id: dev.app, qa_root: {env: APP_QA_FOLDER, element_report: "r/{pid}.json", request_logs: [moves.jsonl]}}}
        - name: Reportless
          kind: frontend
          platform: macos
          path: other
          source: Makefile
          app: {foreground: true}
          ui: {target: {bundle_id: dev.other, qa_root: {env: APP_QA_FOLDER, request_logs: [moves.jsonl]}}}
        - name: Web
          kind: frontend
          platform: web
          path: web
          source: package.json
          app: {foreground: true}
          ui: {target: {qa_root: {env: APP_QA_FOLDER, element_report: "r/{pid}.json"}}}
      """)

    [mac, reportless, web] = manifest |> QaProducts.prompt_section() |> String.split(~r/^- \*\*/m, trim: true) |> Enum.drop(1)

    refute mac =~ "`{{tool:ui_look}}.app_report`"
    refute mac =~ "`{{tool:ui_requests}}`"
    assert mac =~ "  - Gap: `{{tool:ui_logs}}` unsupported:", "the gaps of the parts it does not name stay"
    assert reportless =~ "  - Gap: `{{tool:ui_look}}.app_report` limited:"
    refute reportless =~ "`{{tool:ui_requests}}`"
    assert web =~ "  - Gap: `{{tool:ui_look}}.app_report` unsupported:", "a tool the adapter does not offer stays a gap"
  end

  test "the environment a verdict's step names is a fixture or the live server only for a product whose launch settings choose its data" do
    manifest =
      manifest!("""
        - {name: Plain, kind: frontend, platform: web, path: plain, source: package.json, app: {foreground: true}}
        - {name: Seeded, kind: frontend, platform: web, path: seeded, source: package.json, app: {foreground: true}}
      """)

    data = %{description: "The data it opens on", values: %{"fixture" => [], "live" => []}, pattern: nil, directory: nil, effect: nil}
    [plain, seeded] = manifest.products
    seeded = %{seeded | ui: %RepoManifest.Product.Ui{launch_settings: %{"environment" => data}}}

    [plain, seeded] = %{manifest | products: [plain, seeded]} |> QaProducts.prompt_section() |> String.split(~r/^- \*\*/m, trim: true) |> Enum.drop(1)

    assert plain =~ "  - `environment` of a verdict's step walked on it: `host`, the app this pass started in its sandbox.\n"
    refute plain =~ ~r/fixture|live server/

    assert seeded =~ "  - `environment` of a verdict's step walked on it: `fixture` when its app was started on a fixture, `live` when it ran on the live server.\n"
  end

  test "a coding run is told what each web product starts with, and an example call; a catalog and another platform's app are left out" do
    manifest =
      manifest!("""
        - {name: Plain, kind: frontend, platform: web, path: plain, source: package.json, app: {foreground: true}}
        - {name: Site, kind: frontend, platform: web, path: site, source: package.json, app: {foreground: true}}
        - {name: Stories, kind: frontend, platform: web, path: stories, source: package.json, app: {foreground: true}}
        - {name: Mac, kind: frontend, platform: macos, path: macos, source: Makefile, app: {foreground: true}}
      """)

    appearance = %{description: "Light or dark", values: %{"light" => %{}, "dark" => %{}}, pattern: nil, directory: nil, effect: nil}
    [plain, site, stories, mac] = manifest.products
    ui = %RepoManifest.Product.Ui{launch_settings: %{"appearance" => appearance}, window_sizes: %{"desktop" => {1440, 900}}}
    site = %{site | ui: ui}
    stories = %{stories | kind: :catalog}

    assert QaProducts.opening_section(%{manifest | products: [plain, site, stories, mac]}) == """
           What `{{tool:ui_start_app}}` takes for each product (`{{tool:ui_places}}` says it too, as your workspace's manifest has it now):

           - **plain**:
             - `window`, the size it opens at, always named: plain declares no sizes (ui.window_sizes in .symphony/manifest.yml): give {width, height} in px.
             - Launch settings: none. Start it without `settings`.
             - For example `{{tool:ui_start_app}}` `{"product":"plain","window":{"height":"<px>","width":"<px>"}}`.

           - **site**:
             - `window`, the size it opens at, always named: site declares `desktop` (1440x900 px); or give {width, height} in px.
             - Launch settings, the only ones `settings` takes, with `appearance` always named:
               - `appearance`: Light or dark (one of `dark`, `light`)
             - For example `{{tool:ui_start_app}}` `{"product":"site","settings":{"appearance":"light"},"window":"desktop"}`.

           """

    assert QaProducts.opening_section(%{manifest | products: [stories, mac]}) == ""
  end

  test "a product with no adapter, a catalog of its own and a product with no app environment" do
    manifest =
      manifest!("""
        - {name: Api, kind: backend, roles: [api], path: api, source: package.json, app: {foreground: true}}
        - {name: Web, kind: frontend, platform: web, path: web, source: package.json, app: {foreground: true}, catalog: {kind: storybook, url_template: "http://localhost:6006/iframe.html?id={component}--{state}"}}
        - {name: Cli, kind: cli, path: cli, source: mix.exs}
      """)

    section = QaProducts.prompt_section(manifest)

    assert section =~ "- **api**: no UI adapter drives it"
    assert section =~ "- **web**, driven by `web-playwright`:"
    assert section =~ "  - Catalog: a storybook. List"
    assert section =~ "always named: web declares no sizes"
    refute section =~ "**cli**"
    assert QaProducts.prompt_section(manifest!("  - {name: Cli, kind: cli, path: cli, source: mix.exs}\n")) == ""
    assert QaProducts.gaps("nowhere-adapter") == []

    [web | _rest] = Enum.filter(manifest.products, & &1.app)
    unknown = %{manifest | products: [%{web | name: "Kiosk", ui: %RepoManifest.Product.Ui{adapter: "kiosk-unknown"}, catalogs: []}]}

    assert QaProducts.prompt_section(unknown) =~
             "- **Kiosk**, driven by `kiosk-unknown`:\n  - Launch settings: none. Start it without `settings`.\n  - `environment` of a verdict's step walked on it: `host`, the app this pass started in its sandbox.\n  - Gaps: none.\n  - Catalog: none.\n"

    # A Storybook served by an app of its own is used with the site not started.
    refute section =~ "with no app started"
    stories = %{Enum.find(manifest.products, &(&1.name == "web")) | name: "stories", kind: :catalog}
    site = %{Enum.find(manifest.products, &(&1.name == "web")) | catalogs: [%RepoManifest.Product.Catalog{kind: :storybook, product: "stories"}]}
    assert QaProducts.prompt_section(%{manifest | products: [site, stories]}) =~ "list and draw it, or open an entry, with no app started"

    # An app several catalogs show names them all, and the agent names the one it opens.
    catalogs = for product <- ["stories", "screens"], do: %RepoManifest.Product.Catalog{kind: :storybook, product: product}
    shown = %{manifest | products: [%{Enum.find(manifest.products, &(&1.name == "web")) | catalogs: catalogs}]}
    assert QaProducts.prompt_section(shown) =~ "  - Catalogs: a storybook drawn by stories, a storybook drawn by screens. Name the one to use (`catalog`)"
  end

  test "a product's own adapter wins over its platform's default; a platform with no default has none" do
    product = %RepoManifest.Product{name: "App", kind: :frontend}
    assert QaProducts.adapter_name(%{product | ui: %RepoManifest.Product.Ui{adapter: "web-playwright"}, platform: :macos}) == "web-playwright"
    assert QaProducts.adapter_name(%{product | platform: :ios}) == nil
    assert QaProducts.adapter_name(product) == nil
  end
end
