defmodule SymphonyElixir.RepoManifestTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{RepoManifest, StepList}
  alias SymphonyElixir.RepoManifest.{Product, Scenario, Toolchain, WindowSizes}

  @fixtures Path.expand("../fixtures/manifests", __DIR__)

  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  @minimal """
  version: 5
  status: mapped
  facts_hash: 0123456789abcdef
  products: []
  toolchain:
    lint:
      - name: credo
        check: mix credo --strict {files}
        files: ["lib/**/*.ex"]
        cost: fast
        tool: credo
        source: "AGENTS.md"
  """

  defp git!(dir, args), do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

  defp repo_with(files) do
    dir = Path.join(System.tmp_dir!(), "manifest-repo-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    git!(dir, ["init", "-q"])
    git!(dir, ["config", "user.email", "t@example.test"])
    git!(dir, ["config", "user.name", "t"])
    File.write!(Path.join(dir, "README.md"), "x")

    for {path, content} <- files do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), content)
    end

    git!(dir, ["add", "."])
    git!(dir, ["commit", "-q", "-m", "init"])
    dir
  end

  describe "design_documents" do
    @no_designs "version: 7\nstatus: empty\n"

    test "are read by path and what they cover, and a manifest without them has none" do
      declared = @no_designs <> "design_documents:\n  - {path: docs/look.md, covers: The tokens.}\n"
      assert {:ok, %RepoManifest{version: 7, design_documents: [%{path: "docs/look.md", covers: "The tokens."}]}} = RepoManifest.parse(declared)
      assert {:ok, %RepoManifest{version: 7, design_documents: []}} = RepoManifest.parse(@no_designs)

      for refused <- ["[]", "[docs/look.md]", "[{path: docs/look.md}]", ~S([{path: docs/look.md, covers: "two\nlines"}])] do
        assert {:error, {:invalid, [problem | _]}} = RepoManifest.parse(@no_designs <> "design_documents: #{refused}\n")
        assert problem =~ "#/design_documents"
      end
    end

    test "are the branch's own: its checkout holds them" do
      {:ok, base} = RepoManifest.parse(@no_designs <> "design_documents: [{path: old.md, covers: Old.}]\n")
      {:ok, branch} = RepoManifest.parse(@no_designs <> "design_documents: [{path: new.md, covers: New.}]\n")
      {:ok, none} = RepoManifest.parse(@no_designs)

      assert {:ok, %{design_documents: [%{path: "new.md"}]}} = RepoManifest.with_software_of(base, branch)
      assert {:ok, %{design_documents: []}} = RepoManifest.with_software_of(base, none)
    end
  end

  describe "with_software_of/2" do
    @rules """
    version: 7
    status: mapped
    facts_hash: "0000000000000000"
    toolchain:
      host: linux
      lint: [{name: biome, check: pnpm biome check, files: ["**/*.ts"], cost: fast, tool: biome, source: package.json}]
    parts:
      - {id: site, kind: client, platforms: [web], paths: [apps/site], delivery: deploy, source: package.json, app: {start: {run: pnpm start, source: package.json}, foreground: true, ready: "true", secrets: [DATABASE_URL]}}
      - {id: api, kind: service, paths: [apps/api], delivery: deploy, source: package.json}
    services:
      - {name: ghcr.io/acme/queue, version: "1", required_by: [{stage: qa}], source: compose.yml}
    """

    # The branch adds a gallery with an app of its own, asks for a secret the base never named and for
    # images of two registries, and turns the lint off.
    @branch """
    version: 7
    status: mapped
    facts_hash: "0000000000000000"
    toolchain: {host: linux}
    parts:
      - {id: site, kind: client, platforms: [web], paths: [apps/site], delivery: deploy, source: package.json, app: {start: {run: pnpm serve, source: package.json}, foreground: true, ready: "true", secrets: [DATABASE_URL, STRIPE_LIVE_KEY]}}
      - {id: stories, kind: catalog, platforms: [web], paths: [apps/site/.storybook], uses: [site], catalogs: [site], delivery: none, source: package.json, app: {start: {run: pnpm storybook, source: package.json}, foreground: true, ready: "true"}, catalog: {kind: storybook, url_template: "http://127.0.0.1:6006/iframe.html?id={component}--{state}"}}
    services:
      - {name: redis, version: "7", required_by: [{stage: qa}], source: compose.yml}
      - {name: ghcr.io/acme/queue, version: "2", required_by: [{stage: qa}], source: compose.yml}
      - {name: ghcr.io/other/tool, version: "1", required_by: [{stage: qa}], source: compose.yml}
    """

    defp parsed!(yaml) do
      {:ok, manifest} = RepoManifest.parse(yaml)
      manifest
    end

    test "the apps and services are the branch's, the checks, the secrets and the registries the base's" do
      {:ok, manifest} = RepoManifest.with_software_of(parsed!(@rules), parsed!(@branch))

      assert [%Product{name: "site", app: site, catalogs: [catalog]}, %Product{name: "stories", app: stories}] = manifest.products
      assert %{kind: :storybook, product: "stories"} = catalog
      assert %{start: %{"run" => "pnpm storybook"}} = stories
      assert %{start: %{"run" => "pnpm serve"}, secrets: ["DATABASE_URL"]} = site
      assert Enum.map(manifest.raw["services"], &{&1["name"], &1["version"]}) == [{"redis", "7"}, {"ghcr.io/acme/queue", "2"}]
      assert manifest.raw["toolchain"] == parsed!(@rules).raw["toolchain"]
    end

    test "a base that maps nothing takes the branch's software, with none of its secrets" do
      {:ok, manifest} = RepoManifest.with_software_of(parsed!(@minimal), parsed!(@branch))
      assert %Product{app: %{secrets: []}} = Enum.find(manifest.products, &(&1.name == "site"))
      assert [%{"name" => "credo"}] = manifest.raw["toolchain"]["lint"]
    end

    test "a base's test runner needs no service the branch no longer declares" do
      map = fn toolchain, services -> "version: 7\nstatus: empty\n#{toolchain}services:\n#{Enum.map_join(services, &"  - {name: #{&1}, required_by: [{stage: tests}], source: compose.yml}\n")}" end
      runner = "toolchain:\n  host: linux\n  tests: [{name: site, test_files: ['e2e/*.ts'], run: playwright test, tool: playwright, services: [postgres, redis], source: package.json}]\n"

      {:ok, manifest} = RepoManifest.with_software_of(parsed!(map.(runner, ~w(postgres redis))), parsed!(map.("", ~w(redis))))
      assert [%{"services" => ["redis"]}] = manifest.raw["toolchain"]["tests"]
      assert [%Toolchain{tests: [%{"services" => ["redis"]}]}] = manifest.toolchains
    end

    test "a base's test runner also needs the services the branch's entry of it adds, and the branch changes nothing else of it" do
      map = fn runners ->
        "version: 7\nstatus: empty\ntoolchain:\n  host: linux\n  tests:\n#{runners}services:\n" <>
          Enum.map_join(~w(postgres redis), &"  - {name: #{&1}, required_by: [{stage: tests}], source: compose.yml}\n")
      end

      runner = fn name, run, services -> "    - {#{name}test_files: ['a/*.ts'], run: '#{run}', tool: vitest, #{services}source: package.json}\n" end
      base = runner.("name: api, ", "vitest run", "services: [postgres], ") <> runner.("name: all, ", "vitest all", "") <> runner.("", "vitest tool", "services: [], ")

      branch =
        runner.("name: api, ", "true", "services: [redis], ") <>
          runner.("name: all, ", "true", "services: [redis], ") <> runner.("", "true", "services: [redis], ") <> runner.("name: new, ", "true", "services: [redis], ")

      {:ok, manifest} = RepoManifest.with_software_of(parsed!(map.(base)), parsed!(map.(branch)))

      # One that names none needs every service of the tests already.
      assert Enum.map(manifest.raw["toolchain"]["tests"], &{&1["run"], &1["services"]}) == [{"vitest run", ["postgres", "redis"]}, {"vitest all", nil}, {"vitest tool", ["redis"]}]
    end

    test "a base scenario covers the parts the branch says it does once one it covered is gone, and goes with the last of them" do
      scenario = fn id, covers -> "  - {id: #{id}, covers: [#{covers}], tool: playwright, run: pnpm e2e, test_files: ['e2e/#{id}/**'], source: package.json}\n" end
      part = &"  - {id: #{&1}, kind: service, paths: [#{&1}], delivery: deploy, source: package.json}\n"
      map = fn parts, scenarios -> "version: 7\nstatus: mapped\nfacts_hash: '0000000000000000'\ntoolchain:\n  host: linux\nparts:\n#{Enum.map_join(parts, part)}scenarios:\n#{scenarios}" end

      base = map.(~w(site api worker), scenario.("read", "site, api") <> scenario.("crawl", "worker") <> scenario.("open", "site"))
      branch = map.(~w(site server), scenario.("read", "site, server") <> scenario.("open", "server"))
      {:ok, manifest} = RepoManifest.with_software_of(parsed!(base), parsed!(branch))

      # `open` keeps what the base says it covers: the branch still has that part.
      assert Enum.map(manifest.raw["scenarios"], &{&1["id"], &1["covers"]}) == [{"read", ["site", "server"]}, {"open", ["site"]}]
    end
  end

  describe "for_platform/2" do
    @platforms """
    version: 7
    status: empty
    toolchain:
      runtimes:
        go: "1.26"
        xcodegen: {version: "2.49.0", platforms: [macos]}
      install:
        - {run: brew bundle, source: Brewfile, platforms: [macos]}
        - {run: go mod download, source: go.mod}
      prepare:
        - {run: make links, source: Makefile, platforms: [linux, macos]}
        - {run: xcodegen generate, source: project.yml, platforms: [macos]}
    """

    test "a Linux run never sees a macOS tool or its commands, and a macOS run gets them all, as plain entries" do
      {:ok, manifest} = RepoManifest.parse(@platforms)

      linux = RepoManifest.for_platform(manifest, :linux)
      assert [%Toolchain{runtimes: %{"go" => "1.26"} = runtimes, install: [%{"run" => "go mod download"}], prepare: [links]}] = linux.toolchains
      assert map_size(runtimes) == 1
      assert links == %{"run" => "make links", "source" => "Makefile"}
      refute inspect(linux.raw) =~ "xcodegen"

      macos = RepoManifest.for_platform(manifest, :macos)
      assert macos.raw["toolchain"]["runtimes"] == %{"go" => "1.26", "xcodegen" => "2.49.0"}
      assert Enum.map(hd(macos.toolchains).install ++ hd(macos.toolchains).prepare, & &1["run"]) == ["brew bundle", "go mod download", "make links", "xcodegen generate"]

      # The run's document is a manifest of its own: the runner reads it back.
      assert {:ok, %RepoManifest{toolchains: toolchains}} = RepoManifest.from_document(linux.raw)
      assert toolchains == linux.toolchains
    end

    test "a manifest without a toolchain is the same on every platform" do
      {:ok, manifest} = RepoManifest.parse("version: 7\nstatus: empty\n")
      assert RepoManifest.for_platform(manifest, :linux) == manifest
    end
  end

  describe "parse/1" do
    test "the gold Symphony manifest parses to its toolchain, linux host, with macos-only checks" do
      assert {:ok, %RepoManifest{version: 7, toolchains: [%Toolchain{host: :linux} = toolchain]} = manifest} =
               RepoManifest.parse(fixture("symphony.yml"))

      assert %{"elixir" => "1.19.5-otp-28"} = toolchain.runtimes
      assert Enum.any?(toolchain.tests, &(&1["run"] =~ "mix cover.changed"))
      assert manifest.raw["status"] == "mapped"
      assert RepoManifest.host_kind(manifest) == :macos
    end

    test "a JS monorepo manifest parses and runs on linux" do
      assert {:ok, %RepoManifest{toolchains: [%Toolchain{host: :linux}]} = manifest} =
               RepoManifest.parse(fixture("cal_com.yml"))

      assert RepoManifest.host_kind(manifest) == :linux
    end

    test "a check without cost is invalid and names the path" do
      yaml = String.replace(@minimal, "      cost: fast\n", "")
      assert {:error, {:invalid, [message]}} = RepoManifest.parse(yaml)
      assert message =~ "cost"
      assert message =~ "toolchain/lint/0"
    end

    test "a runtime names the platforms it exists on with its version, and only platforms a run can have" do
      yaml = "version: 7\nstatus: empty\ntoolchain:\n  runtimes: {xcodegen: {version: \"2.49.0\", platforms: [windows]}}\n"
      assert {:error, {:invalid, ["#/toolchain/runtimes/xcodegen" <> _problem]}} = RepoManifest.parse(yaml)

      assert {:ok, %RepoManifest{toolchains: [%Toolchain{runtimes: %{"xcodegen" => "2.49.0"}}]}} =
               RepoManifest.parse(String.replace(yaml, "windows", "macos"))
    end

    test "a manifest without toolchain has no toolchains" do
      assert {:ok, %RepoManifest{toolchains: []} = manifest} = RepoManifest.parse("version: 5\nstatus: empty\n")
      assert RepoManifest.host_kind(manifest) == :linux
    end

    test "a macos toolchain host makes the manifest macos, and a wrong version is invalid" do
      assert {:ok, manifest} = RepoManifest.parse("version: 5\nstatus: mapped\nfacts_hash: 0123456789abcdef\nproducts: []\ntoolchain:\n  host: macos\n")
      assert [%Toolchain{host: :macos}] = manifest.toolchains
      assert RepoManifest.host_kind(manifest) == :macos

      assert {:error, {:invalid, [_ | _]}} = RepoManifest.parse("version: 4\nstatus: empty\n")
      assert {:error, {:invalid, [_ | _]}} = RepoManifest.parse("version: 5\nstatus: mapped\n")
    end

    test "unreadable YAML and a non-mapping document are invalid" do
      assert {:error, {:invalid, ["yaml: " <> _]}} = RepoManifest.parse("a: [unclosed")
      assert {:error, {:invalid, [_ | _]}} = RepoManifest.parse("- just\n- a list\n")
    end
  end

  # A v6 manifest of `products`, each a YAML flow mapping.
  defp v6(products), do: "version: 6\nstatus: empty\nproducts:\n" <> Enum.map_join(products, "", &"  - #{&1}\n")

  @web "{name: Web, kind: frontend, platform: web, path: web, source: package.json"
  @mac "{name: Mac, kind: frontend, platform: macos, path: macos, source: Package.swift"

  describe "macos_app_needs_server?/1" do
    test "is true when a macOS product's app needs another product started first, as Symphony's own Director does" do
      assert {:ok, own} = RepoManifest.parse(File.read!(Path.expand("../../.symphony/manifest.yml", __DIR__)))
      assert RepoManifest.macos_app_needs_server?(own)

      assert {:ok, alone} = RepoManifest.parse(v6([@mac <> "}"]))
      refute RepoManifest.macos_app_needs_server?(alone)
    end
  end

  describe "v6 products" do
    test "a web product without a test id attribute reads data-testid; one that names it keeps it" do
      assert {:ok, %RepoManifest{products: [web]}} = RepoManifest.parse(v6([@web <> "}"]))
      assert %Product{kind: :frontend, platform: :web, ui: %Product.Ui{target: %{test_id_attribute: "data-testid"}}} = web
      assert Product.default_test_id_attribute() == "data-testid"

      assert {:ok, %RepoManifest{products: [web]}} = RepoManifest.parse(v6([@web <> ", ui: {adapter: web-playwright, target: {test_id_attribute: data-cy, base_url: 'http://localhost:3000'}}}"]))
      assert %Product.Ui{adapter: "web-playwright", target: %{test_id_attribute: "data-cy", base_url: "http://localhost:3000"}} = web.ui
    end

    test "a macOS target names the build it starts and its updater's variables; a gallery its draw arguments" do
      mac =
        @mac <>
          ", ui: {target: {bundle_id: dev.app, build: qa app, update: {feed_url_env: APP_UPDATE_URL, relaunch_env: APP_UPDATE_OPEN}}}" <>
          ", catalog: {kind: gallery, launch_args: [--open, '{component}'], draw_args: [--shot, '{component}', --out, '{out}']}}"

      assert {:ok, %RepoManifest{products: [product]}} = RepoManifest.parse(v6([mac]))
      assert product.ui.target == %{bundle_id: "dev.app", build: "qa app", update: %{"feed_url_env" => "APP_UPDATE_URL", "relaunch_env" => "APP_UPDATE_OPEN"}}
      assert [%Product.Catalog{draw_args: ["--shot", "{component}", "--out", "{out}"]}] = product.catalogs

      assert {:error, {:invalid, _problems}} = RepoManifest.parse(v6([@mac <> ", ui: {target: {update: {feed_url_env: X}}}}"]))
      assert {:ok, %RepoManifest{products: [%Product{catalogs: [%Product.Catalog{draw_args: []}]}]}} = RepoManifest.parse(v6([@mac <> ", catalog: {kind: gallery, launch_args: []}}"]))
    end

    test "a macOS target names its QA root: the variable, its element report and its request logs, each inside the folder" do
      qa_root = "{env: APP_QA_FOLDER, element_report: 'reports/{pid}.json', request_logs: [moves.jsonl]}"
      assert {:ok, %RepoManifest{products: [product]}} = RepoManifest.parse(v6([@mac <> ", ui: {target: {bundle_id: dev.app, qa_root: #{qa_root}}}}"]))
      assert product.ui.target.qa_root == %{"env" => "APP_QA_FOLDER", "element_report" => "reports/{pid}.json", "request_logs" => ["moves.jsonl"]}

      for invalid <- ["{element_report: r.json}", "{env: X, element_report: /tmp/r.json}", "{env: X, request_logs: [../moves.jsonl]}", "{env: X, request_logs: []}"] do
        assert {:error, {:invalid, _problems}} = RepoManifest.parse(v6([@mac <> ", ui: {target: {qa_root: #{invalid}}}}"])), invalid
      end
    end

    test "launch settings are read by name; each sets only what its platform takes at launch, and a pattern must compile" do
      settings =
        ", ui: {target: {bundle_id: dev.app}, launch_settings: {" <>
          "environment: {description: Which API, values: {fixture: {}, live: {env: {CONTROL_URL: 'http://127.0.0.1:8090'}}}}, " <>
          "fixtures: {description: The fixtures, directory: fixtures, effect: {env: {API_FIXTURES: '{value}'}, arguments: [--fixtures, '{value}']}}}}}"

      assert {:ok, %RepoManifest{products: [mac]}} = RepoManifest.parse(v6([@mac <> settings]))

      assert mac.ui.launch_settings == %{
               "environment" => %{
                 description: "Which API",
                 values: %{
                   "fixture" => %{env: %{}, arguments: [], route: nil, local_storage: %{}},
                   "live" => %{env: %{"CONTROL_URL" => "http://127.0.0.1:8090"}, arguments: [], route: nil, local_storage: %{}}
                 },
                 pattern: nil,
                 directory: nil,
                 effect: nil
               },
               "fixtures" => %{
                 description: "The fixtures",
                 values: nil,
                 pattern: nil,
                 directory: "fixtures",
                 effect: %{env: %{"API_FIXTURES" => "{value}"}, arguments: ["--fixtures", "{value}"], route: nil, local_storage: %{}}
               }
             }

      assert {:error, {:invalid, [problem]}} = RepoManifest.parse(v6([@web <> ", ui: {launch_settings: {page: {description: Where, values: {a: {env: {X: '1'}}}}}}}"]))
      assert problem == "#/parts/0/ui/web/launch_settings/page: env is taken at launch only by a macos app, not a web one"

      assert {:error, {:invalid, [route, pattern]}} = RepoManifest.parse(v6([@mac <> ", ui: {launch_settings: {page: {description: Where, pattern: '[', effect: {route: /x}}}}}"]))
      assert route == "#/parts/0/ui/macos/launch_settings/page: route is taken at launch only by a web app, not a macos one"
      assert pattern =~ "pattern \"[\" is not a regular expression"

      assert {:ok, %RepoManifest{products: [%Product{ui: %Product.Ui{launch_settings: %{"ticket" => %{pattern: "[A-Z]+-[0-9]+"}}}}]}} =
               RepoManifest.parse(v6([@mac <> ", ui: {launch_settings: {ticket: {description: T, pattern: '[A-Z]+-[0-9]+', effect: {arguments: ['{value}']}}}}}"]))

      # A setting is closed (values) or open (pattern or directory, with an effect), never both.
      assert {:error, {:invalid, _problems}} = RepoManifest.parse(v6([@mac <> ", ui: {launch_settings: {page: {description: Where, values: {a: {}}, pattern: a, effect: {}}}}}"]))
      assert {:error, {:invalid, _problems}} = RepoManifest.parse(v6([@mac <> ", ui: {launch_settings: {page: {description: Where, directory: d}}}}"]))
    end

    test "what a page's local storage holds is read for a web app alone, each key with its text" do
      client = fn platform, appearance ->
        RepoManifest.parse("""
        version: 7
        status: empty
        parts:
          - {id: app, kind: client, platforms: [#{platform}], paths: [app], delivery: none, source: Makefile, ui: {#{platform}: {launch_settings: {appearance: #{appearance}}}}}
        """)
      end

      stored = "{description: Light or dark, values: {light: {}, dark: {local_storage: {site-theme: dark}}}}"
      assert {:ok, %RepoManifest{products: [%Product{ui: ui}]}} = client.("web", stored)
      assert %{"light" => %{local_storage: light}, "dark" => %{local_storage: %{"site-theme" => "dark"}}} = ui.launch_settings["appearance"].values
      assert light == %{}

      for platform <- ["macos", "android"] do
        assert {:error, {:invalid, [problem]}} = client.(platform, stored)
        assert problem == "#/parts/0/ui/#{platform}/launch_settings/appearance: local_storage is taken at launch only by a web app, not a #{platform} one"
      end

      for invalid <- ["{}", "{site-theme: null}", "{site-theme: 1}"],
          do: assert({:error, {:invalid, _problems}} = client.("web", "{description: Theme, values: {light: {}, dark: {local_storage: #{invalid}}}}"))
    end

    test "an app's places are refused at load when one names what is not there" do
      client = fn places ->
        RepoManifest.parse("""
        version: 7
        status: empty
        parts:
          - {id: app, kind: client, platforms: [web], paths: [app], delivery: none, source: Makefile, ui: {web: {places: #{places}}}}
        """)
      end

      assert {:ok, %RepoManifest{products: [%Product{ui: ui}]}} = client.("{home: {description: Home, open: {url: /}, proof: {test_id: home}}}")
      assert Map.keys(ui.places) == ["home"]
      assert {:error, {:invalid, [problem]}} = client.("{sheet: {description: A sheet, over: home, open: {url: /sheet}, proof: {test_id: sheet}}}")
      assert problem =~ "#/parts/0/ui/web/places/sheet" and problem =~ "home"
    end

    test "an app's window sizes are read by name, in px, for an app with a window alone" do
      client = fn platform, sizes ->
        RepoManifest.parse("""
        version: 7
        status: empty
        parts:
          - {id: app, kind: client, platforms: [#{platform}], paths: [app], delivery: none, source: Makefile, ui: {#{platform}: {window_sizes: #{sizes}}}}
        """)
      end

      assert {:ok, %RepoManifest{products: [%Product{ui: ui}]}} = client.("web", "{minimum: {width: 1440, height: 900}, wide: {width: 2460, height: 1360}}")
      assert ui.window_sizes == %{"minimum" => {1440, 900}, "wide" => {2460, 1360}}

      assert {:error, {:invalid, [problem]}} = client.("android", "{minimum: {width: 400, height: 900}}")
      assert problem == "#/parts/0/ui/android/window_sizes: only a macos or web app has a window of its own to size"

      for invalid <- ["{}", "{minimum: {width: 1440}}", "{minimum: {width: 10, height: 900}}", "{Big: {width: 1440, height: 900}}"],
          do: assert({:error, {:invalid, _problems}} = client.("web", invalid))
    end

    test "an app's window sizes keep the order the file lists them in, through the document a run's host gets as JSON" do
      yaml = """
      version: 7
      status: empty
      parts:
        - {id: server, kind: service, paths: [server], delivery: none, source: Makefile}
        - id: site
          kind: client
          platforms: [web, android]
          paths: [site]
          delivery: none
          source: Makefile
          ui:
            android: {app_id: com.example.site}
            web:
              window_sizes:
                tablet: {width: 820, height: 1180}
                desktop: {width: 1440, height: 900}
                phone: {width: 390, height: 844}
      """

      listed = [{"tablet", {820, 1180}}, {"desktop", {1440, 900}}, {"phone", {390, 844}}]
      site = fn {:ok, manifest} -> manifest.products |> Enum.find(&(&1.name == "site")) |> Product.get_on_platform(:web) end
      assert {:ok, manifest} = parsed = RepoManifest.parse(yaml)
      assert WindowSizes.list_declared(site.(parsed)) == listed

      sent = manifest.raw |> Jason.encode!() |> Jason.decode!()
      assert WindowSizes.list_declared(site.(RepoManifest.from_document(sent))) == listed

      # A document stored before the order was kept gives them by name.
      unordered = update_in(sent, ["parts", Access.at(1), "ui", "web"], &Map.delete(&1, "window_sizes_order"))
      assert WindowSizes.list_declared(site.(RepoManifest.from_document(unordered))) == Enum.sort(listed)
    end

    test "a test id attribute on a macOS or Android product is invalid, naming the key" do
      assert {:error, {:invalid, [problem]}} = RepoManifest.parse(v6([@web <> "}", @mac <> ", ui: {target: {test_id_attribute: data-testid}}}"]))
      assert problem =~ "#/products/1/ui/target/test_id_attribute: only a web product names its test id attribute"

      android = "{name: Droid, kind: frontend, platform: android, path: android, source: build.gradle, ui: {target: {test_id_attribute: x}}}"
      assert {:error, {:invalid, [_problem]}} = RepoManifest.parse(v6([android]))
      assert {:ok, %RepoManifest{products: [%Product{ui: nil}]}} = RepoManifest.parse(v6([@mac <> "}"]))
    end

    test "an e2e suite is one map, upgraded to the product's scenario: a list of suites is invalid" do
      assert {:ok, %RepoManifest{scenarios: [%Scenario{id: "web-e2e", covers: ["web"], dir: "web", tool: "cypress", run: "npx cypress run", needs: []}]}} =
               RepoManifest.parse(v6([@web <> ", e2e: {tool: cypress, run: npx cypress run}}"]))

      assert {:error, {:invalid, problems}} = RepoManifest.parse(v6([@web <> ", e2e: [{tool: cypress, run: npx cypress run}]}"]))
      assert Enum.any?(problems, &(&1 =~ "#/products/0/e2e"))

      assert {:error, {:invalid, _problems}} = RepoManifest.parse(v6([@web <> ", e2e: {tool: selenium, run: x}}"]))
    end

    test "a v5 manifest with qa and no product to start it is invalid, naming products[].app" do
      v5 =
        "version: 5\nstatus: mapped\nfacts_hash: 0123456789abcdef\nproducts: []\ntoolchain: {host: linux}\nqa:\n  host: linux\n  start: {run: start.sh, source: start.sh}\n  ready: 'http://localhost:3000/'\n"

      assert {:error, {:invalid, [problem]}} = RepoManifest.parse(v5)
      assert problem =~ "products[].app"
    end

    test "a v5 manifest that is invalid as v5 is reported as v5 is, before any upgrade" do
      assert {:error, {:invalid, [_ | _]}} = RepoManifest.parse("version: 5\nstatus: mapped\nproducts: []\n")
    end

    test "an Android product's QA run goes to KVM on the Windows host VM, then OrbStack, then a Mac's Hypervisor.framework" do
      android = "{name: Droid, kind: frontend, platform: android, path: android, source: build.gradle, ui: {target: {app_package: com.example.droid}}}"
      assert {:ok, manifest} = RepoManifest.parse(v6([@web <> "}", android]))

      assert RepoManifest.placement(manifest, :qa) == [
               {:linux, %{"android-emulator" => "kvm", "vm_platform" => "hyperv"}},
               {:linux, %{"android-emulator" => "kvm", "vm_platform" => "orbstack"}},
               {:macos, %{"android-emulator" => "hvf"}}
             ]

      assert RepoManifest.placement(manifest, :implementation) == [{:linux, %{}}]
    end

    test "an Android product whose end-to-end suite needs the emulator places its coding runs in the emulator order too" do
      android = "{name: Droid, kind: frontend, platform: android, path: android, source: build.gradle, e2e: {tool: maestro, run: maestro test flows, needs: [emulator]}}"
      assert {:ok, manifest} = RepoManifest.parse(v6([android]))

      assert [{:linux, %{"android-emulator" => "kvm"}} | _rest] = RepoManifest.placement(manifest, :implementation)
      assert RepoManifest.placement(manifest, :landing) == [{:linux, %{}}]
    end

    test "a desktop suite's coding runs go to a macOS host with the desktop; grants an older manifest names are ignored" do
      desktop = @mac <> ", e2e: {tool: xcuitest, run: xcodebuild test -project W.xcodeproj, needs: [desktop]}}"
      assert {:ok, manifest} = RepoManifest.parse(v6([desktop]))
      assert RepoManifest.placement(manifest, :implementation) == [{:macos, %{"desktop" => true}}]
      assert RepoManifest.placement(manifest, :rework) == [{:macos, %{"desktop" => true}}]
      assert RepoManifest.placement(manifest, :qa) == [{:linux, %{}}]

      granted = @mac <> ", e2e: {tool: xcuitest, run: xcodebuild test -project W.xcodeproj, needs: [desktop], grants: [accessibility, screen-capture]}}"
      assert {:ok, manifest} = RepoManifest.parse(v6([granted]))
      assert RepoManifest.placement(manifest, :implementation) == [{:macos, %{"desktop" => true}}]
      assert RepoManifest.placement(manifest, :landing) == [{:linux, %{}}]
    end

    test "a QA run of a macOS app goes to a macOS host with the desktop; one with no app environment needs none" do
      start = "app: {start: {run: open Mac.app, source: start.sh}, ready: 'http://localhost:4000/'}"
      assert {:ok, manifest} = RepoManifest.parse(v6([@mac <> ", " <> start <> "}"]))
      assert RepoManifest.placement(manifest, :qa) == [{:macos, %{"desktop" => true}}]
      assert RepoManifest.placement(manifest, :implementation) == [{:linux, %{}}]

      assert {:ok, web_only} = RepoManifest.parse(v6([@web <> ", " <> start <> "}", @mac <> "}"]))
      assert RepoManifest.placement(web_only, :qa) == [{:linux, %{}}]
    end

    test "a run placed by its change goes where the parts it reaches run, never by the whole repository" do
      {:ok, manifest} =
        RepoManifest.parse("""
        version: 7
        status: empty
        toolchain:
          host: linux
          lint:
            - {name: swiftlint, check: swiftlint, files: ["mac/**/*.swift"], hosts: [macos], cost: fast, tool: other, source: Makefile}
        parts:
          - {id: api, kind: service, platforms: [linux], paths: [api], delivery: deploy}
          - {id: kit, kind: library, platforms: [macos], paths: [kit]}
          - {id: mac, kind: client, platforms: [macos], paths: [mac], uses: [kit], delivery: release, app: {host: macos, start: {run: open M.app, source: Makefile}, ready: 'http://127.0.0.1:4000/'}}
          - {id: droid, kind: client, platforms: [android], paths: [droid], delivery: store}
          - {id: cli, kind: client, paths: [cli], delivery: release}
        connections:
          - {from: mac, to: api, protocol: http}
        scenarios:
          - {id: mac-e2e, covers: [mac], tool: xcuitest, run: make e2e, needs: [desktop], test_files: ["mac/UITests/**"], source: Makefile}
          - {id: droid-e2e, covers: [droid], tool: maestro, run: maestro test, needs: [emulator], test_files: ["droid/flows/**"], source: Makefile}
        """)

      # With no change to read, the repository's placement: its emulator suite decides first.
      repository_wide = RepoManifest.placement(manifest, :implementation)
      assert RepoManifest.placement(manifest, :implementation, files: []) == repository_wide
      assert [{:linux, %{"android-emulator" => "kvm"}} | _rest] = RepoManifest.placement(manifest, :implementation)

      # A backend change, a command line change and docs go to Linux; the app's QA pass is the Mac's.
      for files <- [["api/server.ts"], ["cli/main.go"], ["README.md"]],
          do: assert(RepoManifest.placement(manifest, :implementation, files: files) == [{:linux, %{}}], inspect(files))

      # The app's suite reached through its library, a macOS-only part or check, the emulator's suite.
      assert RepoManifest.placement(manifest, :rework, files: ["kit/Row.swift"]) == [{:macos, %{"desktop" => true}}]
      assert RepoManifest.placement(manifest, :implementation, files: ["droid/Main.kt"]) |> hd() |> elem(1) |> Map.has_key?("android-emulator")
      {:ok, no_suite} = RepoManifest.from_document(Map.put(manifest.raw, "scenarios", []))
      assert RepoManifest.placement(no_suite, :implementation, files: ["kit/Row.swift"]) == [{:macos, %{}}]
      {:ok, no_kit_platform} = RepoManifest.from_document(%{no_suite.raw | "parts" => Enum.map(no_suite.raw["parts"], &Map.delete(&1, "platforms"))})
      assert RepoManifest.placement(no_kit_platform, :implementation, files: ["mac/View.swift"]) == [{:macos, %{}}]
      assert RepoManifest.placement(no_kit_platform, :implementation, files: ["kit/Row.swift"]) == [{:linux, %{}}]

      # The map is Symphony's own file: a change to it alone needs nothing beyond Linux.
      assert RepoManifest.placement(manifest, :implementation, files: [".symphony/manifest.yml"]) == [{:linux, %{}}]
      refute repository_wide == [{:linux, %{}}]

      # A run that is not a coding run keeps its kind's placement.
      assert RepoManifest.placement(manifest, :landing, files: ["api/server.ts"]) == RepoManifest.placement(manifest, :landing)

      # A coding run also goes where the parts its plan names reach, before a file changed: the
      # library the app uses reaches the app's suite.
      assert RepoManifest.placement(manifest, :implementation, files: [], parts: ["kit"]) == [{:macos, %{"desktop" => true}}]
      assert RepoManifest.placement(manifest, :implementation, files: ["README.md"], parts: ["api"]) == [{:linux, %{}}]
      assert [{:linux, %{"android-emulator" => "kvm"}} | _rest] = RepoManifest.placement(manifest, :implementation, parts: ["droid"])

      # A rework also goes where the QA passes that failed run, as QA placed them.
      rework = &RepoManifest.placement(manifest, :rework, files: ["api/server.ts"], qa_passes: [&1])
      assert rework.(%{"part" => "mac", "platform" => "macos"}) == [{:macos, %{"desktop" => true}}]
      assert rework.(%{"part" => "kit", "platform" => "macos"}) == [{:macos, %{}}]
      assert [{:linux, %{"android-emulator" => "kvm"}} | _rest] = rework.(%{part: "droid", platform: :android})
      assert rework.(%{part: "cli", platform: nil}) == [{:linux, %{}}]

      # QA: each pass's platform, as an atom or as a run spec carries it.
      mac_pass = %{part: "mac", platform: :macos, catalogs: []}
      assert RepoManifest.placement(manifest, :qa, qa_passes: [mac_pass]) == [{:macos, %{"desktop" => true}}]
      assert RepoManifest.placement(manifest, :qa, qa_passes: [%{"part" => "kit", "platform" => "macos"}]) == [{:macos, %{}}]
      assert [{:linux, %{"android-emulator" => "kvm"}} | _rest] = RepoManifest.placement(manifest, :qa, qa_passes: [%{"part" => "droid", "platform" => "android"}])
      cli_pass = %{part: "cli", platform: nil, catalogs: []}
      assert RepoManifest.placement(manifest, :qa, qa_passes: [cli_pass]) == [{:linux, %{}}]
    end

    test "a manifest with no Android product keeps its host kind for every run, QA included" do
      assert {:ok, manifest} = RepoManifest.parse(v6([@mac <> "}"]))
      assert RepoManifest.placement(manifest, :qa) == [{:linux, %{}}]
    end

    test "app_order puts what a product's app needs first, and refuses a cycle" do
      server = "{name: Server, kind: backend, roles: [api], path: server, source: mix.exs, app: {start: {run: start.sh, source: start.sh}, ready: 'http://localhost:4000/'}}"
      stub = "{name: Stub, kind: backend, roles: [api], path: stub, source: s.go, app: {needs: [Server]}}"
      app = @mac <> ", app: {needs: [Stub, Server]}}"
      assert {:ok, manifest} = RepoManifest.parse(v6([app, stub, server]))

      assert {:ok, order} = RepoManifest.app_order(manifest, "mac")
      assert Enum.map(order, & &1.name) == ["server", "stub", "mac"]
      assert {:ok, [%Product{name: "server"}]} = RepoManifest.app_order(manifest, "server")

      # A product with no app starts alone; a need with no app environment, or that no product of
      # the manifest is named, is left out: it has nothing to start.
      assert {:ok, plain} = RepoManifest.parse(v6([@mac <> "}", @web <> ", app: {needs: [Mac, Gone]}}"]))
      assert {:ok, [%Product{name: "mac"}]} = RepoManifest.app_order(plain, "mac")
      assert {:ok, [%Product{name: "web"}]} = RepoManifest.app_order(plain, "web")
      assert plain.connections == [%{from: "web", to: "mac", protocol: nil}]

      looped = "{name: Server, kind: backend, roles: [api], path: server, source: mix.exs, app: {needs: [Mac]}}"
      assert {:ok, cyclic} = RepoManifest.parse(v6([@mac <> ", app: {needs: [Server]}}", looped]))
      assert RepoManifest.app_order(cyclic, "mac") == {:error, {:cycle, ["mac", "server", "mac"]}}
    end
  end

  describe "a previous release's manifest" do
    # .symphony/manifest.yml as release v0.0.1.1270 shipped it (v6): Symphony still loads it,
    # upgraded in memory, and every consumer reads the same products from it.
    @previous_release Path.expand("../fixtures/manifests/symphony_v6/manifest.yml", __DIR__)

    test "loads, upgraded to v7, its products ids and its app's suite a scenario" do
      assert {:ok, %RepoManifest{version: 7, raw: %{"upgraded_from" => 6}} = manifest} = RepoManifest.parse(File.read!(@previous_release))
      # Its map was written for the older version, so no file of a tree is judged by it.
      assert RepoManifest.tree_findings(manifest, ["not/in/the/map.ex"], fn _path -> {:error, :enoent} end) == []

      assert Enum.map(manifest.products, & &1.name) == ["symphony-server", "symphony-cli", "symphony-app", "symphony-gallery"]
      assert %Product{kind: :catalog, platform: :macos} = Enum.find(manifest.products, &(&1.name == "symphony-gallery"))
      app = Enum.find(manifest.products, &(&1.name == "symphony-app"))
      assert [%Product.Catalog{kind: :gallery, product: "symphony-gallery", draw_args: ["--shot" | _]}] = app.catalogs
      assert %Product.Ui{adapter: "macos-appium", target: %{bundle_id: "com.tonypine.symphony.bar"}} = app.ui
      assert {:ok, [%Product{name: "symphony-server"}, %Product{name: "symphony-app"}]} = RepoManifest.app_order(manifest, "symphony-app")
      assert RepoManifest.placement(manifest, :implementation) == [{:macos, %{"desktop" => true}}]

      assert [%Scenario{id: "symphony-app-e2e", covers: ["symphony-app"], dir: "macos", tool: "xcuitest", test_files: ["macos/UITests/**"]}] = manifest.scenarios
      assert manifest.connections == [%{from: "symphony-app", to: "symphony-server", protocol: nil}]
      assert :ok = RepoManifest.check_tree(manifest, ["anything"])

      # The app and the gallery tie on macos/, as their products both held it: either one's change
      # runs the app's suite, as before; the server's root path owns the rest.
      assert [%Scenario{}] = RepoManifest.reached_scenarios(manifest, ["macos/Gallery/RowStories.swift"])
      assert [] = RepoManifest.reached_scenarios(manifest, ["lib/a.ex"])
    end
  end

  describe "products from the map's parts" do
    test "a client's catalogs are every catalog part showing it or a library it uses, on a platform they share, or any platform" do
      yaml = """
      version: 7
      status: empty
      parts:
        - {id: ui-kit, kind: library, platforms: [web], paths: [packages/ui]}
        - {id: web, kind: client, platforms: [web], paths: [apps/web], uses: [ui-kit], delivery: deploy}
        - {id: mac, kind: client, platforms: [macos], paths: [apps/mac], uses: [ui-kit], delivery: release}
        - {id: stories, kind: catalog, paths: [catalog], catalogs: [ui-kit], delivery: none, catalog: {kind: storybook, url_template: "http://s/{component}"}}
        - {id: screens, kind: catalog, platforms: [web], paths: [screens], catalogs: [web], delivery: none, catalog: {kind: url, url_template: "http://w/{component}"}}
        - {id: db, kind: database, paths: [db], ships_with: web}
      """

      {:ok, manifest} = RepoManifest.parse(yaml)
      by_name = Map.new(manifest.products, &{&1.name, &1})

      stories = %Product.Catalog{kind: :storybook, product: "stories", url_template: "http://s/{component}"}
      assert %Product{kind: :frontend, platform: :web, catalogs: [^stories, screens]} = by_name["web"]
      assert %Product.Catalog{product: "screens"} = screens
      assert %Product{catalogs: [%Product.Catalog{product: "stories"}]} = by_name["mac"]
      assert %Product{kind: :catalog, catalogs: []} = by_name["stories"]
      refute Map.has_key?(by_name, "db")

      web_only = String.replace(yaml, "{id: stories, kind: catalog, paths", "{id: stories, kind: catalog, platforms: [web], paths")
      {:ok, manifest} = RepoManifest.parse(web_only)
      assert %Product{catalogs: []} = Enum.find(manifest.products, &(&1.name == "mac"))

      # A client on no platform, a command line, is shown by any.
      {:ok, manifest} = RepoManifest.parse(String.replace(web_only, "kind: client, platforms: [macos], paths", "kind: client, paths"))
      assert %Product{catalogs: [%Product.Catalog{product: "stories"}]} = Enum.find(manifest.products, &(&1.name == "mac"))
    end

    test "a part on several platforms keeps its ui on each, and a pass drives it on one" do
      yaml = """
      version: 7
      status: empty
      parts:
        - id: app
          kind: client
          platforms: [macos, android, web]
          paths: [app]
          delivery: release
          app: {builds: [{name: app, run: make app, artifact: build/App.app, source: Makefile}]}
          ui:
            macos: {app_id: dev.app.mac, target: {build: app}}
            android: {app_id: dev.app.android, target: {app_activity: .HomeActivity}}
      """

      {:ok, %RepoManifest{products: [app]}} = RepoManifest.parse(yaml)
      assert %Product{platform: nil, ui: nil} = app
      assert %{macos: %Product.Ui{target: %{bundle_id: "dev.app.mac"}}, web: %Product.Ui{}} = app.ui_by_platform
      assert app.ui_by_platform.android.target == %{app_package: "dev.app.android", app_activity: ".HomeActivity"}

      on_android = Product.get_on_platform(app, :android)
      assert %Product{platform: :android, ui: %Product.Ui{target: %{app_package: "dev.app.android"}}} = on_android
      assert %Product{platform: :ios, ui: nil} = Product.get_on_platform(app, :ios)
      assert Product.get_on_platform(app, nil) == app
      mac = Product.get_on_platform(app, :macos)
      assert Product.get_on_platform(mac, :macos) == mac
    end
  end

  describe "a build kept by its sources" do
    @kept """
    version: 7
    status: empty
    parts:
      - id: app
        kind: client
        platforms: [web]
        paths: [app]
        delivery: release
        app:
          prepare:
            - {run: pnpm build, artifacts: [app/dist], inputs: [app], input_env: [NUMBER], keep: [app/.cache], source: package.json}
          builds:
            - {name: pair, run: make pair, artifact: build/pair, inputs: [app], input_env: [NUMBER], keep: [.build], source: Makefile}
            - {name: plain, run: make plain, source: Makefile}
    """

    test "says what it leaves, what it is made from and what its compiler keeps" do
      assert {:ok, %RepoManifest{products: [%Product{app: app}]}} = RepoManifest.parse(@kept)
      assert [%{"artifacts" => ["app/dist"], "inputs" => ["app"], "input_env" => ["NUMBER"], "keep" => ["app/.cache"]}] = app.prepare
      assert [pair, plain] = app.builds
      assert pair.store == %{"artifact" => "build/pair", "inputs" => ["app"], "input_env" => ["NUMBER"], "keep" => [".build"]}
      assert plain.store == %{}
    end

    test "names its paths as a list, and a toolchain's step keeps none" do
      assert {:error, {:invalid, [problem]}} = RepoManifest.parse(String.replace(@kept, "keep: [.build]", "keep: .build"))
      assert problem =~ "/keep"

      toolchain = "toolchain:\n  prepare: [{run: cp a b, source: Makefile}]\nparts:\n"
      assert {:ok, _manifest} = RepoManifest.parse(String.replace(@kept, "parts:\n", toolchain))
      kept = String.replace(toolchain, "source: Makefile", "source: Makefile, artifacts: [b]")
      assert {:error, {:invalid, [problem]}} = RepoManifest.parse(String.replace(@kept, "parts:\n", kept))
      assert problem =~ "artifacts"
    end
  end

  describe "reached_scenarios/2" do
    @reach """
    version: 7
    status: empty
    parts:
      - {id: tokens, kind: library, paths: [packages/tokens]}
      - {id: ui-kit, kind: library, paths: [packages/ui], uses: [tokens]}
      - {id: web, kind: client, platforms: [web], paths: [apps/web], uses: [ui-kit], delivery: deploy}
      - {id: api, kind: service, paths: [apps/api], delivery: deploy}
      - {id: docs-site, kind: client, platforms: [web], paths: [apps/docs], delivery: deploy}
    connections:
      - {from: web, to: api, protocol: http}
    scenarios:
      - {id: web-e2e, covers: [web], tool: playwright, run: pnpm e2e, test_files: ["e2e/web/**"], source: package.json}
      - {id: contract, covers: [web>api], tool: other, run: pnpm contract, source: package.json}
      - {id: in-ci, covers: [api], workflow: .github/workflows/ci.yml, source: .github/workflows/ci.yml}
    shared:
      - {paths: [docs], reaches: []}
    """

    test "a file reaches its owning part and every part that uses it, at any depth; a scenario runs when it covers one, or a connection to one" do
      {:ok, manifest} = RepoManifest.parse(@reach)
      ids = fn files -> manifest |> RepoManifest.reached_scenarios(files) |> Enum.map(& &1.id) end

      assert ids.(["packages/tokens/colors.ts"]) == ["web-e2e", "contract"]
      assert ids.(["apps/api/server.ts"]) == ["contract", "in-ci"]
      assert ids.(["e2e/web/home.spec.ts"]) == ["web-e2e"]
      assert ids.(["apps/docs/index.md", "docs/a.md", "nowhere/x"]) == []
      assert ids.([".symphony/manifest.yml"]) == []
    end

    test "a scenario CI runs is reached by a change to its own workflow file, which reaches no part" do
      {:ok, manifest} = RepoManifest.parse(@reach)
      ids = fn files -> manifest |> RepoManifest.reached_scenarios(files) |> Enum.map(& &1.id) end

      assert ids.([".github/workflows/ci.yml"]) == ["in-ci"]
      assert ids.([".github/workflows/other.yml"]) == []
    end

    test "the End-to-end tests step runs only the reached scenarios with a run line" do
      {:ok, manifest} = RepoManifest.parse(@reach)

      assert manifest |> StepList.e2e_scenarios(["apps/api/server.ts"]) |> Enum.map(& &1.id) == ["contract"]
      assert manifest |> StepList.e2e_scenarios([".symphony/manifest.yml"]) == []
    end
  end

  describe "read/2" do
    test "reads the manifest from the commit, not the working tree" do
      dir = repo_with(%{".symphony/manifest.yml" => @minimal})
      File.write!(Path.join(dir, ".symphony/manifest.yml"), "garbage: [")

      assert {:ok, %RepoManifest{toolchains: [%Toolchain{lint: [%{"name" => "credo"}]}]}} =
               RepoManifest.read(dir, "HEAD")
    end

    test "a v5 commit's manifest and end-to-end tests upgrade to v7: one desktop scenario running every test that is on" do
      v5 = Path.expand("../fixtures/manifests/symphony_v5", __DIR__)
      dir = repo_with(%{".symphony/manifest.yml" => File.read!(Path.join(v5, "manifest.yml")), "macos/Tests/window-tests.json" => File.read!(Path.join(v5, "window-tests.json"))})

      assert {:ok, %RepoManifest{version: 7, raw: raw} = manifest} = RepoManifest.read(dir, "HEAD")
      assert raw["version"] == 7
      assert raw["upgraded_from"] == 5
      refute Map.has_key?(raw, "qa")

      assert %Product{app: %Product.App{start: %{"run" => "scripts/qa-server-start.sh"}}} = Enum.find(manifest.products, &(&1.name == "symphony-server"))
      assert [%Scenario{id: "symphony-app-e2e", covers: ["symphony-app"], dir: "macos", tool: "xcuitest", needs: [:desktop], run: run}] = manifest.scenarios
      assert run =~ ~r/^xcodebuild test -project UITests\/SymphonyWindowTests\.xcodeproj -scheme SymphonyWindowTests /

      for class <- ~w(QaScrollTests QaKeyTests QaDragTests QaAppearanceTests HomeDragTests) do
        assert run =~ "-only-testing:SymphonyWindowTests/#{class}"
      end

      without_tests = repo_with(%{".symphony/manifest.yml" => File.read!(Path.join(v5, "manifest.yml"))})
      assert {:ok, %RepoManifest{scenarios: []}} = RepoManifest.read(without_tests, "HEAD")

      broken = repo_with(%{".symphony/manifest.yml" => File.read!(Path.join(v5, "manifest.yml")), "macos/Tests/window-tests.json" => "{"})
      assert {:error, {:invalid, [problem]}} = RepoManifest.read(broken, "HEAD")
      assert problem =~ "macos/Tests/window-tests.json"
    end

    test "no manifest at the commit" do
      assert {:error, :no_manifest} = RepoManifest.read(repo_with(%{}), "HEAD")
    end

    test "a commit that does not resolve is a git error, not no manifest" do
      dir = repo_with(%{".symphony/manifest.yml" => @minimal})
      assert {:error, {:git, _}} = RepoManifest.read(dir, "deadbeefdeadbeefdeadbeef")
    end

    test "a clone path that does not exist is a git error" do
      assert {:error, {:git, _}} = RepoManifest.read("/nonexistent/clone/path", "HEAD")
    end

    test "an invalid manifest at the commit reports the problems" do
      dir = repo_with(%{".symphony/manifest.yml" => "version: 4\n"})
      assert {:error, {:invalid, [_ | _]}} = RepoManifest.read(dir, "HEAD")
    end
  end
end

defmodule SymphonyElixir.RepoManifestMissingGitTest do
  use ExUnit.Case, async: false

  test "a machine without git is a git error" do
    path = System.get_env("PATH")
    System.put_env("PATH", "/nonexistent-bin")
    on_exit(fn -> System.put_env("PATH", path) end)

    assert {:error, {:git, message}} = SymphonyElixir.RepoManifest.read(System.tmp_dir!(), "HEAD")
    assert is_binary(message)
  end
end
