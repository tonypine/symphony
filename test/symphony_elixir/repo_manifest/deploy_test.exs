defmodule SymphonyElixir.RepoManifest.DeployTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Deploy

  @toolchain %{"lint" => [%{"name" => "x", "check" => "true", "cost" => "fast", "tool" => "other", "source" => "a b"}]}
  @web %{"image" => "ghcr.io/acme/shop-site", "port" => 3000, "env" => %{"API_URL" => "http://api:3001"}, "needs" => ["api"]}
  @api %{"image" => "ghcr.io/acme/shop-api", "port" => 3001, "needs" => ["postgres"]}
  @deploy %{"services" => %{"site" => @web, "api" => @api}, "public" => "site", "migrate" => %{"service" => "api", "command" => ["bin/migrate", "up"]}}

  defp document(deploy, version \\ 7) do
    list = if version == 7, do: "parts", else: "products"
    %{"version" => version, "status" => "mapped", "facts_hash" => "0123456789abcdef", list => [], "toolchain" => @toolchain, "deploy" => deploy}
  end

  defp problems(deploy) do
    assert {:error, {:invalid, problems}} = RepoManifest.from_document(document(deploy))
    problems
  end

  test "a v7 manifest and a v6 one as it stands both say what runs on a host" do
    for version <- [7, 6] do
      assert {:ok, %RepoManifest{deploy: %Deploy{} = deploy}} = RepoManifest.from_document(document(@deploy, version))
      assert deploy.public == "site"
      assert deploy.migrate == %{service: "api", command: ["bin/migrate", "up"], files: nil}
      assert %Deploy.Service{image: "ghcr.io/acme/shop-site", port: 3000, env: %{"API_URL" => "http://api:3001"}, needs: ["api"]} = deploy.services["site"]
      assert %Deploy.Service{env: %{}, needs: ["postgres"]} = deploy.services["api"]
    end
  end

  test "a manifest with no deploy block deploys nothing; public and migrate may be left out" do
    assert {:ok, %RepoManifest{deploy: nil}} = RepoManifest.from_document(Map.delete(document(@deploy), "deploy"))
    only_api = document(%{"services" => %{"api" => @api}})
    assert {:ok, %RepoManifest{deploy: %Deploy{public: nil, migrate: nil}}} = RepoManifest.from_document(only_api)
  end

  test "a service named and not declared is refused, at its place" do
    assert problems(%{@deploy | "services" => %{"site" => @web}}) == [
             "#/deploy/migrate/service: api is no service of this deploy",
             "#/deploy/services/site/needs: api is no service of this deploy"
           ]

    assert problems(%{"services" => %{"api" => @api}, "public" => "site"}) == ["#/deploy/public: site is no service of this deploy"]
  end

  test "needs that come back round are refused" do
    loop = %{"services" => %{"site" => @web, "api" => %{@api | "needs" => ["site"]}}}
    assert ["#/deploy/services/api/needs: api needs itself" <> _, "#/deploy/services/site/needs: site needs itself" <> _] = problems(loop)
  end

  test "an environment never sets what Symphony gives as a file" do
    secret = %{"services" => %{"api" => Map.put(@api, "env", %{"DATABASE_URL" => "postgres://x", "LOG" => "info"})}}
    assert ["#/deploy/services/api/env/DATABASE_URL: Symphony gives it, as a file" <> _] = problems(secret)
  end

  test "a site's own maintenance page is a file of the repository, with a folder of what it shows if it has one" do
    declared = Map.put(@deploy, "maintenance", %{"page" => "public/maintenance.html", "assets" => "public/maintenance"})
    assert {:ok, %RepoManifest{deploy: %Deploy{maintenance: %{page: "public/maintenance.html", assets: "public/maintenance"}}}} = RepoManifest.from_document(document(declared))
    page_only = Map.put(@deploy, "maintenance", %{"page" => "maintenance.html"})
    assert {:ok, %RepoManifest{deploy: %Deploy{maintenance: %{page: "maintenance.html", assets: nil}}}} = RepoManifest.from_document(document(page_only))
    assert {:ok, %RepoManifest{deploy: %Deploy{maintenance: nil}}} = RepoManifest.from_document(document(@deploy))
  end

  test "a maintenance page or its folder outside the repository is refused, at its place" do
    refused = fn maintenance -> problems(Map.put(@deploy, "maintenance", maintenance)) end

    assert refused.(%{"page" => "../site/maintenance.html"}) == ["#/deploy/maintenance/page: ../site/maintenance.html leaves the repository; name a file inside it"]
    assert refused.(%{"page" => "/etc/maintenance.html"}) == ["#/deploy/maintenance/page: /etc/maintenance.html leaves the repository; name a file inside it"]
    assert refused.(%{"page" => "public/maintenance.html", "assets" => "public/../../x"}) == ["#/deploy/maintenance/assets: public/../../x leaves the repository; name a folder inside it"]
    assert refused.(%{"page" => "public\\maintenance.html"}) == ["#/deploy/maintenance/page: public\\maintenance.html leaves the repository; name a file inside it"]
    assert refused.(%{"page" => ".git/maintenance.html"}) == ["#/deploy/maintenance/page: .git/maintenance.html leaves the repository; name a file inside it"]
    # The schema's own: a page is an HTML file, and nothing else is declared.
    assert Enum.any?(refused.(%{"page" => "public/maintenance.txt"}), &(&1 =~ "#/deploy/maintenance/page"))
    assert Enum.any?(refused.(%{"assets" => "public"}), &(&1 =~ "#/deploy/maintenance"))
    assert Enum.any?(refused.(%{"page" => "a.html", "theme" => "dark"}), &(&1 =~ "#/deploy/maintenance"))
  end

  test "the schema refuses a tagged image and a service outside the catalogue" do
    assert Enum.any?(problems(%{"services" => %{"api" => %{@api | "image" => "ghcr.io/acme/shop-api:latest"}}}), &(&1 =~ "#/deploy/services/api/image"))
    assert problems(%{"services" => %{"queue" => @api}}) != []
  end
end
