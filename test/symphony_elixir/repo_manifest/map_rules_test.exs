defmodule SymphonyElixir.RepoManifest.MapRulesTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.{MapRules, Part, Reach, Scenario}

  # A small map that keeps every rule: a web client and its API, a catalog of the UI library they
  # both show, the database the API writes, and an external payments system with its stand-in.
  @map %{
    "version" => 7,
    "status" => "empty",
    "parts" => [
      %{"id" => "ui-kit", "kind" => "library", "platforms" => ["web"], "paths" => ["packages/ui"]},
      %{
        "id" => "web",
        "kind" => "client",
        "platforms" => ["web"],
        "paths" => ["apps/web"],
        "uses" => ["ui-kit"],
        "delivery" => "deploy",
        "ui" => %{"web" => %{"adapter" => "web-playwright", "app_id" => "http://127.0.0.1:3000"}}
      },
      %{"id" => "api", "kind" => "service", "platforms" => ["linux"], "paths" => ["apps/api"], "delivery" => "deploy"},
      %{"id" => "postgres", "kind" => "database", "paths" => ["apps/api/migrations"], "service" => %{"image" => "postgres:17", "port" => 5432}, "ships_with" => "api"},
      %{
        "id" => "storybook",
        "kind" => "catalog",
        "platforms" => ["web"],
        "paths" => ["catalog"],
        "catalogs" => ["ui-kit"],
        "delivery" => "none",
        "catalog" => %{"kind" => "storybook", "url_template" => "http://s/{component}/{state}"}
      },
      %{"id" => "payments", "kind" => "external", "stand_in" => "payments-mock"},
      %{"id" => "payments-mock", "kind" => "service", "paths" => ["tools/payments-mock"], "delivery" => "none"}
    ],
    "connections" => [
      %{"from" => "web", "to" => "api", "protocol" => "http"},
      %{"from" => "api", "to" => "postgres", "protocol" => "sql"},
      %{"from" => "api", "to" => "payments", "protocol" => "http"}
    ],
    "scenarios" => [
      %{"id" => "web-e2e", "covers" => ["web", "web>api"], "tool" => "playwright", "run" => "pnpm e2e", "test_files" => ["e2e/**"], "source" => "package.json"},
      %{"id" => "api-smoke", "covers" => ["api>postgres"], "workflow" => ".github/workflows/smoke.yml", "source" => ".github/workflows/smoke.yml"}
    ],
    "shared" => [%{"paths" => ["docs", "**/*.md", ".github"], "reaches" => []}, %{"paths" => ["package.json"], "reaches" => ["web", "api"]}],
    "ci" => [%{"name" => "ci", "boxes" => ["tests"], "source" => ".github/workflows/ci.yml ci", "workflow" => ".github/workflows/ci.yml", "job" => "ci", "parts" => ["web"]}],
    "unmapped" => [%{"what" => "a release script", "source" => "scripts/release.sh", "reason" => "needs the store", "paths" => ["scripts", ".github/workflows/release.yml"]}]
  }

  @tree ~w(README.md package.json docs/a.md packages/ui/button.tsx apps/web/page.tsx apps/web/README.md apps/api/server.ts
           apps/api/migrations/001.sql catalog/main.ts tools/payments-mock/index.ts e2e/home.spec.ts scripts/release.sh
           .github/workflows/ci.yml .github/workflows/smoke.yml .github/workflows/release.yml .github/pull_request_template.md)

  defp load(map), do: RepoManifest.from_document(map)

  defp parts(map, fun), do: Map.update!(map, "parts", fun)
  defp put_part(map, id, fun), do: parts(map, fn parts -> Enum.map(parts, &if(&1["id"] == id, do: fun.(&1), else: &1)) end)

  # The one problem `map` is refused for.
  defp refused(map) do
    assert {:error, {:invalid, [problem]}} = load(map)
    problem
  end

  test "a map that keeps every rule loads, its parts, connections, scenarios and shared paths read" do
    assert {:ok, %RepoManifest{} = manifest} = load(@map)
    assert %Part{id: "web", kind: :client, platforms: [:web], uses: ["ui-kit"], delivery: :deploy} = Enum.find(manifest.parts, &(&1.id == "web"))
    assert %{from: "api", to: "postgres", protocol: "sql"} in manifest.connections
    assert [%Scenario{id: "web-e2e", dir: ".", needs: []}, %Scenario{id: "api-smoke", run: nil, workflow: ".github/workflows/smoke.yml"}] = manifest.scenarios
    assert [%{paths: ["docs", "**/*.md", ".github"], reaches: []}, _lockfile] = manifest.shared
    assert :ok = RepoManifest.check_tree(manifest, @tree)
  end

  test "the schema closes the enums and the id form" do
    assert {:error, {:invalid, [problem]}} = load(put_part(@map, "web", &Map.put(&1, "kind", "frontend")))
    assert problem =~ "#/parts/1/kind: must be one of client, service"
    assert {:error, {:invalid, [_problem]}} = load(put_part(@map, "web", &Map.put(&1, "platforms", ["mobile"])))
    assert {:error, {:invalid, [_problem]}} = load(put_part(@map, "web", &Map.put(&1, "id", "Web App")))
    assert {:error, {:invalid, [_problem]}} = load(Map.update!(@map, "connections", &[%{"from" => "web", "to" => "api", "protocol" => "rest"} | tl(&1)]))
    assert {:error, {:invalid, [_ | _]}} = load(Map.update!(@map, "scenarios", &[%{"id" => "x", "covers" => ["web"], "source" => "nothing runs it"} | &1]))
  end

  describe "check/1 refuses, naming the place and the part" do
    test "an id used twice, across parts and scenarios" do
      assert refused(Map.update!(@map, "scenarios", &[%{hd(&1) | "id" => "web"} | tl(&1)])) =~ "#/scenarios/0/id: web is already the id of 1 other part or scenario"
    end

    test "a reference to no part, in each field that names parts" do
      assert refused(put_part(@map, "web", &Map.put(&1, "uses", ["ui-kitt"]))) == "#/parts/1/uses: web names ui-kitt, which is no part's id"
      assert refused(put_part(@map, "postgres", &Map.put(&1, "runs_in", ["nowhere"]))) =~ "#/parts/3/runs_in: postgres names nowhere"
      assert refused(put_part(@map, "payments", &Map.put(&1, "stand_in", "mock"))) =~ "#/parts/5/stand_in: payments names mock"
      assert refused(Map.update!(@map, "connections", &[%{"from" => "web", "to" => "cdn", "protocol" => "http"} | &1])) == "#/connections/0/to: cdn is no part's id"
      assert refused(Map.update!(@map, "shared", &[%{"paths" => ["x"], "reaches" => ["gone"]} | &1])) == "#/shared/0/reaches: gone is no part's id"
      assert refused(Map.update!(@map, "ci", fn [check] -> [%{check | "parts" => ["gone"]}] end)) == "#/ci/0/parts: gone is no part's id"

      service = %{"name" => "redis", "required_by" => [%{"stage" => "qa", "parts" => ["gone"]}], "source" => "compose.yaml"}
      assert refused(Map.put(@map, "services", [service])) == "#/services/0/required_by/0/parts: gone is no part's id"
    end

    test "a test runner's service that services does not declare" do
      runner = %{"name" => "site e2e", "test_files" => ["e2e/*.ts"], "run" => "playwright test", "tool" => "playwright", "services" => ["postgres"], "source" => "package.json"}
      map = Map.put(@map, "toolchain", %{"host" => "linux", "tests" => [runner]})
      redis = %{"name" => "redis", "required_by" => [%{"stage" => "tests"}], "source" => "compose.yaml"}

      assert refused(Map.delete(map, "services")) =~ "#/toolchain/tests/0/services: the test runner site e2e needs postgres, which `services` does not declare (none is declared)"
      assert refused(Map.put(map, "services", [redis])) =~ "(the ones declared: redis)"
    end

    test "a check's test runner that toolchain.tests does not name" do
      runner = %{"name" => "gallery", "test_files" => ["e2e/*.ts"], "run" => "playwright test", "tool" => "playwright", "source" => "package.json"}
      naming = fn names -> Map.update!(@map, "ci", fn [check] -> [Map.merge(check, %{"name" => "gallery", "test_runners" => names})] end) end
      map = &Map.put(naming.(&1), "toolchain", %{"host" => "linux", "tests" => &2})

      assert refused(map.(["galery"], [runner])) ==
               "#/ci/0/test_runners: the check gallery names galery, which is no test runner's name in toolchain.tests (the ones declared: gallery); name one of them or take it out"

      assert refused(map.(["playwright"], [Map.delete(runner, "name")])) =~ "(none is declared with a name)"
      assert {:ok, _manifest} = RepoManifest.from_document(map.(["gallery"], [runner]))
    end

    test "a scenario covering no part, or a connection the map does not have" do
      assert refused(Map.update!(@map, "scenarios", fn [web | rest] -> [%{web | "covers" => ["web>postgres"]} | rest] end)) ==
               "#/scenarios/0/covers: web-e2e covers web>postgres, which is no connection"

      assert refused(Map.update!(@map, "scenarios", fn [web | rest] -> [%{web | "covers" => ["mobile"]} | rest] end)) ==
               "#/scenarios/0/covers: web-e2e covers mobile, which is no part's id"
    end

    test "a ui key, a build or an adapter off the part's platforms" do
      assert refused(put_part(@map, "web", &put_in(&1, ["ui", "macos"], %{"app_id" => "dev.web"}))) == "#/parts/1/ui/macos: web runs on web, not macos"
      assert refused(put_part(@map, "web", &Map.put(&1, "build", [%{"platform" => "ios", "run" => "make"}]))) == "#/parts/1/build/0/platform: web runs on web, not ios"
      assert refused(put_part(@map, "web", &put_in(&1, ["ui", "web", "adapter"], "macos-appium"))) == "#/parts/1/ui/web/adapter: macos-appium drives macos, not web"
    end

    # With a bundle id alone, a Mac that never opened the app answers that it could not be found.
    test "a macos-appium part that names no build to start, or a target.build that is none of its builds or leaves nothing" do
      app = fn target, builds ->
        mac = %{"id" => "mac", "kind" => "client", "platforms" => ["macos"], "paths" => ["apps/mac"], "delivery" => "release"}
        mac = Map.merge(mac, %{"app" => %{"builds" => builds}, "ui" => %{"macos" => %{"adapter" => "macos-appium", "app_id" => "dev.mac", "target" => target}}})
        parts(@map, &(&1 ++ [mac]))
      end

      build = %{"name" => "qa app", "run" => "make app", "artifact" => "build/App.app"}
      at = "#/parts/7/ui/macos/target/build: mac "

      assert {:ok, _manifest} = load(app.(%{"build" => "qa app"}, [build]))
      assert refused(app.(%{}, [build])) == at <> "names no build for macos-appium to start; name one of its app.builds"
      # Left out, a macOS part's adapter is macos-appium.
      unnamed = put_part(app.(%{}, [build]), "mac", &Map.put(&1, "ui", %{"macos" => %{"app_id" => "dev.mac"}}))
      assert refused(unnamed) == at <> "names no build for macos-appium to start; name one of its app.builds"
      assert refused(app.(%{"build" => "debug"}, [build])) == at <> ~s(starts "debug", which is none of its app.builds)
      assert refused(app.(%{"build" => "qa app"}, [Map.delete(build, "artifact")])) == at <> ~s(starts "qa app", a build that names no artifact: the session has no app to start)
    end

    test "a cycle through uses, runs_in or ships_with, and a ships_with chain that ends at no delivery" do
      looped = @map |> put_part("ui-kit", &Map.put(&1, "uses", ["web"]))
      assert refused(looped) =~ "comes back round"

      undelivered = @map |> put_part("api", &(&1 |> Map.delete("delivery") |> Map.put("ships_with", "postgres"))) |> put_part("postgres", &Map.delete(&1, "ships_with"))
      assert {:error, {:invalid, problems}} = load(undelivered)
      assert "#/parts/2/ships_with: api ships with postgres, and nothing up that chain has a delivery" in problems
    end

    test "a client, service, worker or catalog with neither or both of ships_with and delivery" do
      assert refused(put_part(@map, "web", &Map.delete(&1, "delivery"))) =~ "#/parts/1: web is a client with neither ships_with nor delivery"
      assert refused(put_part(@map, "web", &Map.put(&1, "ships_with", "api"))) =~ "#/parts/1: web has both ships_with and delivery"
    end

    test "a field on a kind it does not belong to" do
      assert refused(put_part(@map, "web", &Map.put(&1, "catalogs", ["ui-kit"]))) =~ "#/parts/1/catalogs: only a catalog shows other parts, and web is a client"
      assert refused(put_part(@map, "api", &Map.put(&1, "stand_in", "payments-mock"))) =~ "#/parts/2/stand_in: only an external part has a stand-in, and api is a service"
      assert refused(put_part(@map, "api", &Map.put(&1, "service", %{"image" => "x"}))) =~ "#/parts/2/service: only a database, cache or queue runs a stock image"
      assert refused(put_part(@map, "api", &Map.put(&1, "catalog", %{"kind" => "url"}))) =~ "#/parts/2/catalog: only a catalog, or a client that draws its own"
      assert refused(put_part(@map, "storybook", &Map.delete(&1, "catalogs"))) =~ "#/parts/4/catalogs: storybook is a catalog and shows nothing"
    end

    test "a catalog sharing no platform with a part it shows" do
      assert refused(put_part(@map, "storybook", &Map.put(&1, "platforms", ["ios"]))) ==
               "#/parts/4/catalogs: storybook runs on ios and ui-kit on web: a catalog shares a platform with each part it shows"

      assert {:ok, _manifest} = load(put_part(@map, "ui-kit", &Map.delete(&1, "platforms")))
    end

    test "two parts with one app id on a platform, unless one names the program it runs inside the other's bundle" do
      admin = %{"id" => "admin", "kind" => "client", "platforms" => ["web"], "paths" => ["apps/admin"], "delivery" => "deploy", "ui" => %{"web" => %{"app_id" => "http://127.0.0.1:3000"}}}

      assert refused(parts(@map, &(&1 ++ [admin]))) ==
               "#/parts/7/ui/web/app_id: admin and web are both http://127.0.0.1:3000 on web; each part's app is its own (one launched through the other's bundle names the program it runs, target.executable)"

      shared = &Map.put(&1, "ui", %{"web" => %{"app_id" => "http://127.0.0.1:3000"}})
      assert refused(put_part(@map, "storybook", shared)) =~ "#/parts/4/ui/web/app_id: storybook and web are both http://127.0.0.1:3000 on web"

      helper = &Map.put(&1, "ui", %{"web" => %{"app_id" => "http://127.0.0.1:3000", "target" => %{"executable" => "storybook"}}})
      assert {:ok, _manifest} = load(put_part(@map, "storybook", helper))
    end

    test "a from>to listed twice, and a connection with no protocol" do
      assert refused(Map.update!(@map, "connections", &(&1 ++ [%{"from" => "web", "to" => "api", "protocol" => "websocket"}]))) =~ "#/connections/3: web>api is listed again"
      assert refused(Map.update!(@map, "connections", fn [first | rest] -> [Map.delete(first, "protocol") | rest] end)) == "#/connections/0/protocol: web>api names no protocol"
    end

    test "two parts claiming the same path" do
      assert refused(put_part(@map, "api", &Map.put(&1, "paths", ["apps/web/"]))) == "#/parts/2/paths: api and web both claim apps/web; a path has one owner"
    end
  end

  describe "check_tree/2 refuses" do
    test "a gallery that draws one entry a run, which a load still takes" do
      drawing = fn draw_args -> put_part(@map, "storybook", &Map.put(&1, "catalog", %{"kind" => "gallery", "launch_args" => [], "draw_args" => draw_args})) end
      {:ok, older} = load(drawing.(["--shot", "{component}"]))
      assert {:error, {:invalid, [problem]}} = RepoManifest.check_tree(older, @tree)
      assert problem =~ "the gallery storybook's catalog.draw_args hold no {list}"
      assert problem =~ ~s(as ["--shot-list", "{list}"])

      for takes <- [["--shot-list", "{list}"], ["--list={list}"], []] do
        {:ok, manifest} = load(drawing.(takes))
        assert :ok = RepoManifest.check_tree(manifest, @tree)
      end
    end

    test "an appearance that pins the app to one, which a load still takes" do
      pinned = fn setting ->
        put_part(@map, "web", &Map.put(&1, "ui", %{"web" => %{"app_id" => "http://127.0.0.1:3000", "launch_settings" => %{"appearance" => setting}}}))
      end

      follows = %{"values" => %{"light" => %{}, "dark" => %{}}}
      {:ok, manifest} = load(pinned.(Map.put(follows, "description", "The app follows the system")))
      assert :ok = RepoManifest.check_tree(manifest, @tree)

      stores = fn light, dark -> %{"values" => %{"light" => light, "dark" => dark}} end
      in_dark = %{"local_storage" => %{"theme" => "dark"}}

      for setting <- [stores.(%{}, in_dark), stores.(%{"local_storage" => %{"theme" => "light"}}, in_dark)] do
        {:ok, manifest} = load(pinned.(Map.put(setting, "description", "The reader's choice")))
        assert :ok = RepoManifest.check_tree(manifest, @tree)
      end

      one_route = %{"values" => %{"light" => %{}, "dark" => %{"route" => "/?theme=dark"}}}

      # Stored the same in both it switches nothing, and beside a route or a third value it is no light and dark.
      storing = [stores.(in_dark, in_dark), stores.(%{}, Map.put(in_dark, "route", "/dark")), put_in(stores.(%{}, in_dark), ["values", "sepia"], %{})]

      for setting <- storing ++ [one_route, %{"pattern" => "light|dark", "effect" => %{"route" => "/?theme={value}"}}, %{"values" => %{"dark" => %{}}}] do
        {:ok, older} = load(pinned.(Map.put(setting, "description", "The theme")))
        assert {:error, {:invalid, [problem]}} = RepoManifest.check_tree(older, @tree)
        assert problem =~ "web's ui.web.launch_settings.appearance must be `values: {light: {}, dark: {}}`"
        assert problem =~ "`values: {light: {}, dark: {local_storage: {theme: dark}}}`"
      end
    end

    setup do
      {:ok, manifest} = load(@map)
      %{manifest: manifest}
    end

    defp tree_problems(manifest, files) do
      assert {:error, {:invalid, problems}} = RepoManifest.check_tree(manifest, files)
      problems
    end

    test "a file no entry owns, naming the first ones", %{manifest: manifest} do
      assert [problem] = tree_problems(manifest, ["infra/main.tf" | @tree])

      assert problem ==
               "#/parts: no part, shared entry, scenario or unmapped entry owns infra/main.tf; give each an owner: " <>
                 "add it to the `paths` of the part it belongs to, or, when it is part of no product (docs, ignore files, agent instructions, this manifest), " <>
                 "to a `shared` entry that names the parts a change to it reaches, with `reaches: []` for none"

      many = for n <- 1..25, do: "infra/#{n}.tf"
      assert [problem] = tree_problems(manifest, many ++ @tree)
      assert problem =~ "and 5 more"
    end

    test "a file two claims as long as each other hold", %{manifest: manifest} do
      {:ok, tied} = load(Map.update!(@map, "shared", &(&1 ++ [%{"paths" => ["apps/web/page.tsx"], "reaches" => []}, %{"paths" => ["apps/web/page.tsx"], "reaches" => ["web"]}])))
      assert [problem] = tree_problems(tied, @tree)
      assert problem == "#/parts: shared[2] and shared[3] claim apps/web/page.tsx as long as each other; make one claim longer"
      assert :ok = RepoManifest.check_tree(manifest, @tree)
    end

    test "a workflow no ci entry, scenario or unmapped path lists" do
      {:ok, manifest} = load(Map.put(@map, "unmapped", [%{"what" => "a release script", "source" => "scripts/release.sh", "reason" => "r", "paths" => ["scripts"]}]))
      assert tree_problems(manifest, @tree) == ["#/ci: the workflow .github/workflows/release.yml is no ci entry's workflow, no scenario's and not unmapped; list the checks it runs"]
    end

    test "a job of a workflow pull requests run that no ci entry names, when its entries name jobs", %{manifest: manifest} do
      workflow = """
      on: {pull_request: {}, push: {branches: [main]}}
      jobs:
        ci: {runs-on: ubuntu-latest}
        windows: {runs-on: windows-latest}
        reused: {uses: ./.github/workflows/smoke.yml}
        elsewhere: {uses: ./.github/workflows/other.yml}
      """

      read = fn ".github/workflows/ci.yml" -> {:ok, workflow} end
      assert {:error, {:invalid, problems}} = RepoManifest.check_tree(manifest, @tree, read)

      assert problems == [
               "#/ci: the job elsewhere of .github/workflows/ci.yml runs on pull requests and is no ci entry's job; list the check it runs",
               "#/ci: the job windows of .github/workflows/ci.yml runs on pull requests and is no ci entry's job; list the check it runs"
             ]

      # A job a ci entry names, a called workflow the map lists (a scenario's here), and a workflow
      # pushes alone run are each fine.
      for on <- ["push", "[push, workflow_dispatch]", "{push: {branches: [main]}}"],
          do: assert(:ok = RepoManifest.check_tree(manifest, @tree, fn _file -> {:ok, "on: #{on}\njobs: {ci: {}, windows: {}}"} end))

      assert :ok = RepoManifest.check_tree(manifest, @tree, fn _file -> {:ok, "on: pull_request\njobs: {ci: {}}"} end)
      assert :ok = RepoManifest.check_tree(manifest, @tree, fn _file -> {:ok, ": not yaml"} end)
      assert :ok = RepoManifest.check_tree(manifest, @tree, fn _file -> {:error, :enoent} end)
      assert :ok = RepoManifest.check_tree(manifest, @tree, fn _file -> {:ok, "jobs: {ci: {}, windows: {}}"} end)
      # With nothing to read the workflows with, their jobs are not checked.
      assert :ok = MapRules.check_tree(@map, @tree)
      assert {:error, {:invalid, [_windows]}} = RepoManifest.check_tree(manifest, @tree, fn _file -> {:ok, "on: [pull_request_target]\njobs: {ci: {}, windows: {}}"} end)
    end

    test "a design document the repository does not have", %{manifest: manifest} do
      document = &%{"path" => &1, "covers" => "How it looks."}
      declaring = &%{manifest | raw: Map.put(manifest.raw, "design_documents", Enum.map(&1, document))}

      assert tree_problems(declaring.([hd(@tree), "docs/gone.md"]), @tree) ==
               ["#/design_documents/1/path: the design document docs/gone.md is no file of the repository"]

      assert :ok = RepoManifest.check_tree(declaring.([hd(@tree)]), @tree)
    end

    test "a path, test glob or workflow that matches no file", %{manifest: manifest} do
      files = @tree -- ["e2e/home.spec.ts", "catalog/main.ts", ".github/workflows/smoke.yml"]
      problems = tree_problems(manifest, ["e2e.md" | files])

      assert "#/parts/4/paths: storybook claims catalog, which matches no file of the repository" in problems
      assert "#/scenarios/0/test_files: web-e2e claims e2e/**, which matches no file of the repository" in problems
      assert "#/scenarios/1/workflow: api-smoke runs in .github/workflows/smoke.yml, which the repository does not have" in problems
    end

    test "a package.json with no runtime that runs it, unless the map leaves the package out" do
      with_runtimes = fn runtimes -> Map.put(@map, "toolchain", %{"runtimes" => runtimes}) end
      {:ok, manifest} = load(with_runtimes.(%{"go" => "1.26"}))

      assert tree_problems(manifest, @tree) == [
               "#/toolchain/runtimes: the repository has package.json and names no Node runtime; add `node` with the version it runs on (or `bun` or `deno`)"
             ]

      {:ok, manifest} = load(Map.put(@map, "toolchain", %{}))
      assert [_no_runtime] = tree_problems(manifest, @tree)

      for runtime <- ~w(node bun deno) do
        {:ok, manifest} = load(with_runtimes.(%{runtime => "22"}))
        assert :ok = RepoManifest.check_tree(manifest, @tree)
      end

      left_out = Map.update!(with_runtimes.(%{"go" => "1.26"}), "unmapped", &(&1 ++ [%{"what" => "a tool", "source" => "package.json", "reason" => "r", "paths" => ["package.json"]}]))
      {:ok, manifest} = left_out |> Map.update!("shared", &Enum.reject(&1, fn entry -> entry["paths"] == ["package.json"] end)) |> load()
      assert :ok = RepoManifest.check_tree(manifest, @tree)
    end

    test "a part and a scenario as long as each other, over several files, named by what each is" do
      {:ok, manifest} = load(Map.update!(@map, "scenarios", fn [web | rest] -> [%{web | "test_files" => ["e2e/**", "apps/web/"]} | rest] end))
      assert [problem] = tree_problems(manifest, ["apps/web/b.tsx" | @tree])
      assert problem =~ "web and scenario web-e2e claim apps/web/"
      assert problem =~ "(and 2 more files)"
    end

    test "scenarios that share a test file as long as each other hold it together, and a change to it reaches each" do
      sharing = fn scenario -> Map.update(scenario, "test_files", ["e2e/pick.sh"], &(&1 ++ ["e2e/pick.sh"])) end
      {:ok, manifest} = load(Map.update!(@map, "scenarios", &Enum.map(&1, sharing)))
      assert :ok = RepoManifest.check_tree(manifest, ["e2e/pick.sh" | @tree])
      reached = Reach.trace(manifest, ["e2e/pick.sh"]).scenarios
      assert Enum.sort(reached) == Enum.sort(Enum.map(manifest.scenarios, & &1.id))
    end

    test "with an unmapped entry named in a tie by what it is" do
      {:ok, manifest} = load(Map.update!(@map, "shared", &(&1 ++ [%{"paths" => ["scripts"], "reaches" => []}])))
      assert [problem] = tree_problems(manifest, @tree)
      assert problem =~ "unmapped[0] (a release script)"
    end
  end

  test "neither applies to a manifest upgraded from an older version, which never said what they read" do
    upgraded = @map |> Map.put("upgraded_from", 6) |> put_part("web", &Map.delete(&1, "delivery"))
    assert {:ok, manifest} = load(upgraded)
    assert :ok = RepoManifest.check_tree(manifest, ["anything/at/all"])
    assert MapRules.claims(@map) |> Enum.any?(&match?({{:unmapped, 0}, "scripts"}, &1))
  end

  test "a map with no parts loads; a test id attribute off the web is refused, naming the platform" do
    assert {:ok, %RepoManifest{parts: [], products: []}} = load(%{"version" => 7, "status" => "empty"})

    refused = put_part(@map, "storybook", &Map.put(&1, "ui", %{"web" => %{"app_id" => "http://s", "target" => %{"test_id_attribute" => "data-qa"}}}))
    assert {:ok, _manifest} = load(refused)

    macos =
      parts(
        @map,
        &(&1 ++ [%{"id" => "mac", "kind" => "client", "platforms" => ["macos"], "paths" => ["mac"], "delivery" => "release", "ui" => %{"macos" => %{"target" => %{"test_id_attribute" => "x"}}}}])
      )

    assert refused(macos) =~ "#/parts/7/ui/macos/target/test_id_attribute: only a web product names its test id attribute"
  end

  test "parse/2 checks the tree it is given, and only then" do
    yaml = Jason.encode!(@map)
    assert {:ok, _manifest} = RepoManifest.parse(yaml)
    assert {:ok, _manifest} = RepoManifest.parse(yaml, tree: @tree)
    assert {:error, {:invalid, [problem]}} = RepoManifest.parse(yaml, tree: ["stray.txt" | @tree])
    assert problem =~ "owns stray.txt"
  end
end
