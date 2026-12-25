defmodule SymphonyElixir.Runner.QaStepsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.QaAgent.PlanFacts
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{Product, Toolchain}
  alias SymphonyElixir.RepoManifest.Product.{App, Catalog, Ui}
  alias SymphonyElixir.Runner.{QaSteps, ReportBuffer, UiSessions, Walk}

  # A pass's job whose app declares no window size, and no check names one.
  defp unsized_job(appearance \\ nil), do: %{qa_target: %{window: nil, appearance: appearance}, gallery_windows: []}

  test "the driver takes the pass's target, and the base's catalog is drawn by a pass of sessions of its own" do
    checkout = Path.join(System.tmp_dir!(), "qa-steps-base-#{System.unique_integer([:positive])}")
    File.mkdir_p!(checkout)
    on_exit(fn -> File.rm_rf(checkout) end)

    web = %{"name" => "Web", "kind" => "frontend", "platform" => "web", "path" => ".", "source" => "package.json", "ui" => %{"target" => %{"base_url" => "http://web.test"}}}
    document = %{"version" => 6, "status" => "empty", "facts_hash" => "0000000000000000", "products" => [web], "toolchain" => %{"host" => "linux"}}
    {:ok, manifest} = RepoManifest.from_document(document)
    spec = %{"run_id" => "run-base", "manifest" => document}
    context = %{ui_sessions: self(), workspace: "/w", host: :linux, base_branch: "dev", manifest: manifest, spec: spec}
    {:ok, buffer} = ReportBuffer.start_link(directory: Path.join(checkout, "reports"), name: nil)
    context = Map.merge(context, %{run_id: "run-base", evidence_folder: checkout <> "-evidence", agent_socket: nil, report_buffer: buffer, walker: self()})

    assert {:ok, "web"} = QaSteps.pass_product(manifest, [])
    target = %{window: %{width: 1440, height: 900}, appearance: "light"}
    phone = %{name: "phone", width: 390, height: 844}
    options = QaSteps.driver_options(context, %{qa_target: target, gallery_windows: [phone]}, "web")
    assert options[:appearance] == "light"
    assert options[:target] == {1440, 900}
    assert options[:gallery_windows] == [phone]
    assert options[:base_branch] == "dev"

    assert {:ok, sessions} = options[:open_base].(checkout, manifest)
    assert UiSessions.pass_result(sessions).evidence == []
    # The base's pictures are in a folder of their own, which goes with its sessions.
    assert UiSessions.evidence_directory(sessions) == checkout <> "-evidence.qa-base"
    assert options[:product] == "web"
    assert options[:close_base].(sessions).faults == []
    refute File.exists?(checkout <> "-evidence.qa-base")

    # What it could not close, or check, is the ticket's: the base's app would hold the desktop the change's needs.
    assert options[:close_base].(sessions).faults == []
    context = Map.put(context, :ui_sessions_options, end_pass: fn -> {:not_closed, "App (pid 7)"} end)
    close_base = QaSteps.driver_options(context, unsized_job("light"), "web")[:close_base]
    assert [%{kind: "not_closed"}] = close_base.(sessions).faults

    assert ["QA pass: whether the app is closed was not checked: " <> _why, "QA environment fault: the pass: " <> _fault] =
             Enum.map(ReportBuffer.journal(buffer), & &1["payload"]["text"])
  end

  test "the base's checkout has its own dependencies before its sessions open, and none opens when they cannot be installed" do
    root = Path.join(System.tmp_dir!(), "qa-steps-prepared-#{System.unique_integer([:positive])}")
    checkout = Path.join(root, "base")
    File.mkdir_p!(checkout)
    on_exit(fn -> File.rm_rf(root) end)
    {:ok, buffer} = ReportBuffer.start_link(directory: Path.join(root, "reports"), name: nil)

    document = fn install -> %{"version" => 7, "status" => "empty", "facts_hash" => "0000000000000000", "parts" => [], "toolchain" => %{"host" => "linux", "install" => install}} end
    command = &%{"run" => &1, "source" => "test"}
    mac_only = Map.put(command.("echo mac > installed"), "platforms", ["macos"])
    {:ok, base} = RepoManifest.from_document(document.([command.("echo base > installed"), mac_only]))
    {:ok, broken} = RepoManifest.from_document(document.([command.("echo 'storybook: not found'; exit 127")]))
    spec = %{"manifest" => document.([command.("echo change > installed")])}

    context = %{ui_sessions: self(), workspace: "/w", host: :linux, base_branch: "main", manifest: base, spec: spec}
    context = Map.merge(context, %{run_id: "run", agent_socket: nil})
    context = Map.merge(context, %{walker: self(), evidence_folder: Path.join(root, "evidence"), report_buffer: buffer, prepare_options: [report_buffer: buffer]})
    options = QaSteps.driver_options(context, unsized_job(), nil)

    # By the base's own toolchain on the pass's platform; by the run's when the base has no manifest.
    for {manifest, installed} <- [{base, "base\n"}, {nil, "change\n"}] do
      assert {:ok, sessions} = options[:open_base].(checkout, manifest)
      assert File.read!(Path.join(checkout, "installed")) == installed
      options[:close_base].(sessions)
    end

    flush_sessions()
    assert {:error, {:not_prepared, "install", output}} = options[:open_base].(checkout, broken)
    assert output == "storybook: not found\n`echo 'storybook: not found'; exit 127` exited with status 127"
    refute_received {Walk, :base_sessions, _sessions}
  end

  defp flush_sessions do
    receive do
      {Walk, :base_sessions, _sessions} -> flush_sessions()
    after
      0 -> :ok
    end
  end

  describe "the pass's product" do
    defp product(name, extra \\ []) do
      ui = %Ui{target: %{bundle_id: "dev.symphony.#{name}"}, launch_settings: Keyword.get(extra, :settings, %{})}
      %Product{name: name, kind: Keyword.get(extra, :kind, :frontend), platform: :macos, ui: ui, catalogs: List.wrap(extra[:catalog])}
    end

    defp gallery_of(name), do: %Catalog{kind: :gallery, product: name}
    defp manifest(products), do: %RepoManifest{version: 7, toolchains: [%Toolchain{host: :macos}], products: products}

    test "on Symphony's manifest it is the main app, never the gallery that shows its components, in either order" do
      app = product("mac-app", catalog: gallery_of("gallery"))
      gallery = product("gallery", kind: :catalog)

      assert QaSteps.pass_product(manifest([app, gallery]), []) == {:ok, "mac-app"}
      assert QaSteps.pass_product(manifest([gallery, app]), []) == {:ok, "mac-app"}
    end

    test "a pass that names what the change reaches drives that client; several clients are refused, naming them" do
      one = manifest([product("one"), product("two")])
      mac = %{part: "two", platform: :macos, catalogs: ["gallery"]}

      assert QaSteps.pass_product(one, [mac]) == {:ok, "two"}
      assert QaSteps.pass_product(one, [mac, %{part: "cli", platform: nil, catalogs: []}]) == {:ok, "two"}

      assert {:error, why} = QaSteps.pass_product(one, [mac, %{part: "one", platform: :web, catalogs: []}])
      assert why == "The change reaches 2 clients a QA pass drives (two on macos, one on web), and one stepped pass drives one, so Symphony will not pick one by its order."
    end

    test "a run spec's passes are read back as the pass drives them, and the manifest drives each subject on its platform" do
      spec = %{"qa" => %{"passes" => [%{"part" => "app", "platform" => "android", "catalogs" => ["stories"]}, %{"part" => "cli"}]}}
      passes = QaSteps.passes(spec)
      assert passes == [%{part: "app", platform: :android, catalogs: ["stories"]}, %{part: "cli", platform: nil, catalogs: []}]
      assert QaSteps.passes(%{"qa" => %{}}) == []
      assert QaSteps.subjects(passes ++ passes) == ["app", "cli"]

      android = %Ui{target: %{app_package: "dev.app"}}
      app = %Product{name: "app", kind: :frontend, ui_by_platform: %{android: android}}
      other = product("other")
      driven = QaSteps.drive_on_pass_platforms(manifest([app, other]), passes)
      assert [%Product{platform: :android, ui: ^android}, ^other] = driven.products
    end

    test "the one app with a UI is the pass's; none names none; several, with nothing naming one, are refused" do
      server = %Product{name: "server", kind: :backend, platform: :linux, catalogs: [gallery_of("two")]}

      assert QaSteps.pass_product(manifest([product("only"), server]), []) == {:ok, "only"}
      assert QaSteps.pass_product(manifest([server]), []) == {:ok, nil}
      assert QaSteps.pass_product(manifest([product("gallery", kind: :catalog)]), []) == {:ok, nil}

      assert {:error, why} = QaSteps.pass_product(manifest([product("one"), product("two"), server]), [])
      assert why == "The repository's manifest has 2 apps a QA pass can drive (one, two), and nothing names the one this pass drives, so Symphony will not pick one by its order."
    end

    test "a catalog an app of its own serves is one the pass can open beside its product; one a program draws is not" do
      server = %App{start: %{"run" => "serve", "source" => "test"}, foreground: true, ready: "true"}
      site = product("site", catalog: %Catalog{kind: :storybook, product: "stories"}, settings: %{"appearance" => %{values: %{"dark" => %{}}}})
      stories = %{product("stories", kind: :catalog) | app: server}
      both = manifest([site, stories])
      assert [%{product: "stories", launch_settings: settings, places: places}] = QaSteps.catalog_apps(both, "site")
      assert {settings, places} == {%{}, %{}}
      drawn = manifest([product("mac-app", catalog: gallery_of("gallery")), product("gallery", kind: :catalog)])
      assert QaSteps.catalog_apps(drawn, "mac-app") == []

      context = %{ui_sessions: self(), workspace: "/w", host: :macos, base_branch: "main", manifest: both, spec: %{}}
      context = Map.merge(context, %{run_id: "run", agent_socket: nil, walker: self(), evidence_folder: "/w-evidence"})
      options = QaSteps.driver_options(context, unsized_job(), "site")
      assert options[:launch_settings] == ["appearance"]
      assert %{"stories" => %{launch_settings: [], left_to_app: left}} = options[:catalog_apps]
      refute :appearance in left
    end

    test "the driver drives the product it is given and the pages are that product's" do
      pages = %{"page" => %{values: %{"home" => %{}, "inbox" => %{}}}}
      app = product("mac-app", catalog: gallery_of("gallery"), settings: pages)
      gallery = product("gallery", kind: :catalog, settings: %{"page" => %{values: %{"story" => %{}}}})
      two = manifest([gallery, app])

      context = %{ui_sessions: self(), workspace: "/w", host: :linux, base_branch: "main", manifest: two, spec: %{}}
      context = Map.merge(context, %{run_id: "run", agent_socket: nil, walker: self()})
      context = Map.put(context, :evidence_folder, Path.join(System.tmp_dir!(), "qa-steps-evidence-#{System.unique_integer([:positive])}"))
      assert QaSteps.driver_options(context, unsized_job(), "mac-app")[:product] == "mac-app"

      # The catalog is drawn in the appearances the design is judged in: the target's, or those the playbook asks for.
      drawn = &QaSteps.driver_options(context, Map.put(unsized_job("dark"), :playbooks, [%{kind: &1}]), "mac-app")[:catalog_appearances]
      assert Enum.map(["macos_app", "web", "android_app"], drawn) == [["dark"], ["light", "dark"], ["light", "dark"]]
      assert QaSteps.pages(two, "mac-app") == ["home", "inbox"]

      assert {:ok, own} = RepoManifest.parse(File.read!(Path.expand("../../../.symphony/manifest.yml", __DIR__)))
      options = QaSteps.driver_options(%{context | manifest: own}, unsized_job(), "mac-app")
      assert options[:catalog_draw_args] == ["--shot-list", "{list}"]

      assert options[:catalog_needs_no_app?]

      # The places a change reaches, by the files it touches and the base's own places.
      assert options[:places_reached].(["macos/Sources/SymphonyBar/AuditView.swift"], own) == ["audit"]
      assert "home" in options[:places_reached].([], %{own | products: []})
      assert "home" in options[:places_reached].([], nil)
      of_no_app = QaSteps.driver_options(context, unsized_job(), nil)
      assert of_no_app[:places_reached].([], nil) == []

      mac = Enum.find(own.products, &(&1.name == "mac-app"))

      driven = QaSteps.driven_app(mac)
      assert %{product: "mac-app", platform: :macos, adapter: "macos-appium", places: %{"home" => _home}} = driven
      assert %{catalog?: true, launch_settings: %{"api_fixtures" => %{directory: "macos/Tests/Fixtures/director-app"}}} = driven

      assert driven.window_sizes ==
               "mac-app declares `minimum` (1440x900 px), `desktop` (2460x1360 px); or give {width, height} in px. " <>
                 "With no size named by a check, it opens at `minimum`."

      sizes = %{"phone" => {390, 844}, "desktop" => {1440, 900}}
      ui = %Ui{window_sizes: sizes, window_sizes_order: ["phone", "desktop"]}
      site = %Product{name: "site", kind: :frontend, platform: :web, ui: ui}

      assert PlanFacts.opening(QaSteps.driven_app(site)) =~
               "- Its window: site declares `phone` (390x844 px), `desktop` (1440x900 px); or give {width, height} in px. " <>
                 "With no size named by a check, it opens at `phone`."

      unsized = QaSteps.driven_app(%{site | ui: %Ui{}})
      assert unsized.window_sizes == "site declares no sizes (ui.window_sizes in .symphony/manifest.yml): give {width, height} in px."

      assert QaSteps.driven_app(nil) == nil

      # The base's sessions are its own manifest's; a catalog no program draws is asked on the change's.
      context = %{context | manifest: own, spec: %{"manifest" => %{}}}
      open_base = QaSteps.driver_options(context, unsized_job(), "mac-app")[:open_base]
      assert {:ok, sessions} = open_base.(System.tmp_dir!(), two)
      assert_received {Walk, :base_sessions, ^sessions}, "the walker knows them, to close them if the pass ends first"
      of_base = :sys.get_state(sessions).tools.manifest
      close_base = QaSteps.driver_options(context, unsized_job(), "mac-app")[:close_base]
      assert %{faults: []} = close_base.(sessions)
      refute Process.alive?(sessions)
      assert_received {Walk, :base_sessions, nil}, "and that they are closed"
      assert of_base == two
      assert {:ok, sessions} = open_base.(System.tmp_dir!(), nil)
      assert :sys.get_state(sessions).tools.manifest == own
      close_base.(sessions)
      assert QaSteps.pages(two, "gallery") == ["story"]
      assert QaSteps.pages(two, nil) == []
    end
  end
end
