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
      """)

    section = QaProducts.prompt_section(manifest)

    assert section =~ "## The products this pass drives"
    assert section =~ "- **Symphony.app**, driven by `macos-appium`:"
    assert section =~ "  - Gap: `ui_device` unsupported: a Mac has no rotation or font scale"
    assert section =~ "  - Gap: `ui_find` limited: answers within 200000 ms: WebDriverAgentMac snapshots the whole app for every attribute read"
    assert section =~ "  - Gap: `ui_logs` unsupported: a desktop app's logs are not collected yet"
    assert section =~ "  - Gap: `ui_requests` limited: only the requests the app itself logs"
    assert section =~ "  - Gap: `ui_look.app_report` limited: only for an app that writes its own element report"
    assert section =~ "  - Catalog: a gallery, drawn by SymphonyGallery. List its components and states with `ui_catalog_list`"

    assert Enum.map(QaProducts.gaps("macos-appium"), & &1.tool) ==
             ~w(ui_appearance.reduced_motion ui_device ui_dialog ui_find ui_logs ui_look.app_report ui_open.back ui_put_file ui_requests ui_select ui_tabs ui_upload)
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

    refute mac =~ "`ui_look.app_report`"
    refute mac =~ "`ui_requests`"
    assert mac =~ "  - Gap: `ui_find` limited:"
    assert reportless =~ "  - Gap: `ui_look.app_report` limited:"
    refute reportless =~ "`ui_requests`"
    assert web =~ "  - Gap: `ui_look.app_report` unsupported:", "a tool the adapter does not offer stays a gap"
  end

  test "a product with no adapter, a catalog of its own and a product with no app environment" do
    manifest =
      manifest!("""
        - {name: Api, kind: backend, roles: [api], path: api, source: package.json, app: {foreground: true}}
        - {name: Web, kind: frontend, platform: web, path: web, source: package.json, app: {foreground: true}, catalog: {kind: storybook, url_template: "http://localhost:6006/iframe.html?id={component}--{state}"}}
        - {name: Cli, kind: cli, path: cli, source: mix.exs}
      """)

    section = QaProducts.prompt_section(manifest)

    assert section =~ "- **Api**: no UI adapter drives it"
    assert section =~ "- **Web**, driven by `web-playwright`:"
    assert section =~ "  - Catalog: a storybook. List"
    refute section =~ "Cli"
    assert QaProducts.prompt_section(manifest!("  - {name: Cli, kind: cli, path: cli, source: mix.exs}\n")) == ""
    assert QaProducts.gaps("nowhere-adapter") == []

    [web | _rest] = Enum.filter(manifest.products, & &1.app)
    unknown = %{manifest | products: [%{web | name: "Kiosk", ui: %RepoManifest.Product.Ui{adapter: "kiosk-unknown"}, catalog: nil}]}
    assert QaProducts.prompt_section(unknown) =~ "- **Kiosk**, driven by `kiosk-unknown`:\n  - Gaps: none.\n  - Catalog: none.\n"
  end

  test "a product's own adapter wins over its platform's default; a platform with no default has none" do
    product = %RepoManifest.Product{name: "App", kind: :frontend, path: "."}
    assert QaProducts.adapter_name(%{product | ui: %RepoManifest.Product.Ui{adapter: "web-playwright"}, platform: :macos}) == "web-playwright"
    assert QaProducts.adapter_name(%{product | platform: :ios}) == nil
    assert QaProducts.adapter_name(product) == nil
  end
end
