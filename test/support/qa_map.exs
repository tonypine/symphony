defmodule SymphonyElixir.TestSupport.QaMap do
  @moduledoc """
  An architecture map (`.symphony/manifest.yml`, v7) of a repository with a client of each kind QA
  drives, for the tests of QA's selection by the change's reach (`SymphonyElixir.QaAgent.Selection`):
  a server nothing connects to (`lib`, `config`, `priv`), a command line (`bin`, `cli.ex`, Mix
  tasks), a macOS app (`macos`), an Android app (`app`, `lib/src`), a web app (`*_web`, `assets`,
  `priv/static`, `src`), a service of the repository's own QA kind (`api`, `server`), a catalog of
  the macOS app (`macos/Gallery`) and docs that reach nothing. Tests are the toolchain's
  `test_files`. `connected/0` is the same map with the web and macOS apps connected to the server.
  """

  alias SymphonyElixir.RepoManifest

  @yaml """
  version: 7
  status: mapped
  facts_hash: "0000000000000000"
  toolchain:
    host: linux
    tests:
      - name: exunit
        test_files: ["test/**/*_test.exs"]
        run: mix test {files}
        tool: exunit
        source: mix.exs
      - name: swift
        test_files: ["macos/Tests/**"]
        run: swift test
        tool: xctest
        source: Package.swift
      - name: gradle
        test_files: ["app/src/test/**", "app/src/androidTest/**"]
        run: ./gradlew test
        tool: junit
        source: build.gradle
  parts:
    - {id: server, kind: service, paths: [lib, config, priv, mix.exs], delivery: deploy, source: mix.exs}
    - {id: cli, kind: client, paths: [bin, lib/symphony_elixir/cli.ex, lib/mix/tasks], delivery: release, source: mix.exs}
    - id: mac
      kind: client
      platforms: [macos]
      paths: [macos]
      delivery: release
      source: macos/Package.swift
      app: {builds: [{name: qa app, run: make -C macos qa-app, artifact: macos/build/App.app, source: macos/Makefile}]}
      ui: {macos: {app_id: dev.app, target: {build: qa app}}}
    - {id: gallery, kind: catalog, platforms: [macos], paths: [macos/Gallery], uses: [mac], catalogs: [mac], delivery: none, source: macos/Makefile, catalog: {kind: gallery, launch_args: [--open]}}
    - {id: android, kind: client, platforms: [android], paths: [app, lib/src, build.gradle], delivery: store, source: build.gradle, app: {builds: [{name: apk, run: ./gradlew assembleDebug, artifact: app.apk, source: build.gradle}]}, ui: {android: {app_id: com.example.app, target: {build: apk}}}}
    - {id: web, kind: client, platforms: [web], paths: [lib/symphony_elixir_web, lib/my_app_web.ex, assets, priv/static, src], delivery: deploy, source: package.json, app: {start: {run: npm start, source: package.json}, foreground: true, ready: "http://127.0.0.1:3000"}}
    - {id: api, kind: service, paths: [api, server], delivery: deploy, source: api/package.json}
  shared:
    - {paths: [docs, "**/*.md", README.md], reaches: []}
  """

  @doc "The map, loaded."
  @spec manifest() :: RepoManifest.t()
  def manifest do
    {:ok, manifest} = RepoManifest.parse(@yaml)
    manifest
  end

  @doc "The map with the web and macOS apps connected to the server: a server change reaches them."
  @spec connected() :: RepoManifest.t()
  def connected do
    {:ok, manifest} =
      RepoManifest.parse(@yaml <> "connections:\n  - {from: web, to: server, protocol: http}\n  - {from: mac, to: server, protocol: http}\n")

    manifest
  end
end
