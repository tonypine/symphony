defmodule SymphonyElixir.RepoManifest.ReachTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Reach

  # A web client and a mobile client on two platforms over one API, a worker running inside the
  # API's runtime, a UI library both clients use, two catalogs of it (one for each platform, one
  # for both), docs that reach nothing and a lockfile shared by the API.
  @yaml """
  version: 7
  status: mapped
  facts_hash: "0000000000000000"
  toolchain:
    host: linux
    tests:
      - {name: unit, test_files: ["**/*.test.ts"], run: pnpm test, tool: vitest, source: package.json}
  parts:
    - {id: ui-kit, kind: library, paths: [packages/ui], source: package.json}
    - {id: web, kind: client, platforms: [web], paths: [apps/web], uses: [ui-kit], delivery: deploy, source: package.json}
    - {id: mobile, kind: client, platforms: [ios, android], paths: [apps/mobile], uses: [ui-kit], delivery: store, source: package.json}
    - {id: api, kind: service, paths: [apps/api], delivery: deploy, source: package.json}
    - {id: runtime, kind: runtime, paths: [images], delivery: publish, source: Dockerfile}
    - {id: jobs, kind: worker, paths: [apps/jobs], runs_in: [api], ships_with: api, source: package.json}
    - {id: storybook, kind: catalog, platforms: [web], paths: [catalog], catalogs: [ui-kit], delivery: none, source: package.json}
    - {id: screens, kind: catalog, paths: [screens], catalogs: [ui-kit, mobile], delivery: none, source: package.json}
  connections:
    - {from: web, to: api, protocol: http}
    - {from: mobile, to: api, protocol: http}
  scenarios:
    - {id: web-e2e, covers: [web], run: pnpm e2e, tool: playwright, test_files: ["e2e/**"], source: package.json}
  shared:
    - {paths: [docs, "**/*.md"], reaches: []}
    - {paths: [pnpm-lock.yaml], reaches: [api]}
  unmapped:
    - {what: a script, source: scripts/release.sh, reason: needs the store, paths: [scripts]}
  """

  setup_all do
    {:ok, manifest} = RepoManifest.parse(@yaml)
    %{manifest: manifest}
  end

  test "an API change reaches its clients through their connections, each on every platform it runs on, with the catalogs showing it", %{manifest: manifest} do
    reach = Reach.trace(manifest, ["apps/api/server.ts"])

    assert reach.code_parts == ["api", "jobs"]
    assert reach.parts == ["web", "mobile", "api", "jobs"]
    # The catalog of the mobile app draws nothing new, but it is the mobile passes' instrument.
    assert reach.catalogs == ["screens"]

    assert reach.qa_passes == [
             %{part: "web", platform: :web, catalogs: []},
             %{part: "mobile", platform: :ios, catalogs: ["screens"]},
             %{part: "mobile", platform: :android, catalogs: ["screens"]}
           ]
  end

  test "a library change reaches its users and every catalog showing it, as the instrument of the passes on its platforms", %{manifest: manifest} do
    reach = Reach.trace(manifest, ["packages/ui/button.tsx"])

    assert reach.parts == ["ui-kit", "web", "mobile", "storybook", "screens"]
    assert reach.catalogs == ["storybook", "screens"]
    assert [%{part: "web", platform: :web, catalogs: ["storybook", "screens"]}, ios, android] = reach.qa_passes
    assert [%{platform: :ios, catalogs: ["screens"]}, %{platform: :android, catalogs: ["screens"]}] = [ios, android]
  end

  test "a catalog alone, docs, tests and a scenario's own files reach no client", %{manifest: manifest} do
    assert %Reach{parts: ["storybook"], catalogs: ["storybook"], qa_passes: []} = Reach.trace(manifest, ["catalog/main.ts"])
    assert %Reach{parts: [], qa_passes: [], unowned_files: []} = Reach.trace(manifest, ["docs/a.md", "apps/web/page.test.ts"])
    assert %Reach{parts: [], scenarios: ["web-e2e"]} = Reach.trace(manifest, ["e2e/home.spec.ts"])
    assert %Reach{parts: [], unowned_files: []} = Reach.trace(manifest, ["scripts/release.sh"])
  end

  test "a shared path reaches the parts it names; a runtime reaches what runs in it; a file no entry owns is named", %{manifest: manifest} do
    assert %Reach{code_parts: ["api", "jobs"]} = Reach.trace(manifest, ["pnpm-lock.yaml"])
    assert %Reach{code_parts: ["runtime"], qa_passes: []} = Reach.trace(manifest, ["images/Dockerfile"])
    assert %Reach{unowned_files: ["Makefile"], manifest_changed?: false} = Reach.trace(manifest, ["Makefile"])
    assert %Reach{manifest_changed?: true} = Reach.trace(manifest, [".symphony/manifest.yml"])
  end

  test "a command line client gets one pass with no platform, and no catalog" do
    {:ok, manifest} =
      RepoManifest.parse("""
      version: 7
      status: empty
      parts:
        - {id: cli, kind: client, paths: [cli], delivery: release}
        - {id: stories, kind: catalog, paths: [stories], catalogs: [cli], delivery: none}
      """)

    assert [%{part: "cli", platform: nil, catalogs: []}] = Reach.trace(manifest, ["cli/main.go"]).qa_passes
  end
end
