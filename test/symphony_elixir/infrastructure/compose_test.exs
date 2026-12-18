defmodule SymphonyElixir.Infrastructure.ComposeTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.Compose
  alias SymphonyElixir.RepoManifest

  test "postgres and redis render into one project of the environment, reading their passwords from files" do
    project = Compose.project("Mayor_Profile", "Staging", %{"postgres" => %{}, redis: %{}, site: %{}})

    assert %{name: "mayor_profile-staging", services: ["postgres", "redis"], images: ["postgres:17-alpine", "redis:7-alpine"]} = project

    assert project.secrets == [
             %{name: "Mayor_Profile/Staging/POSTGRES_PASSWORD", file: "secrets/postgres_password"},
             %{name: "Mayor_Profile/Staging/REDIS_PASSWORD", file: "secrets/redis_password"}
           ]

    compose = Jason.decode!(project.files["compose.yml"])
    assert compose["name"] == "mayor_profile-staging"
    assert compose["secrets"] == %{"postgres_password" => %{"file" => "./secrets/postgres_password"}, "redis_password" => %{"file" => "./secrets/redis_password"}}
    assert compose["volumes"] == %{"postgres_data" => %{}, "redis_data" => %{}}

    postgres = compose["services"]["postgres"]
    assert postgres["environment"]["POSTGRES_PASSWORD_FILE"] == "/run/secrets/postgres_password"
    assert postgres["volumes"] == ["postgres_data:/var/lib/postgresql/data"]
    assert ["CMD-SHELL", "pg_isready" <> _rest] = postgres["healthcheck"]["test"]

    redis = compose["services"]["redis"]
    # The password is written to the server's standard input, on no command line.
    assert ["sh", "-c", "exec docker-entrypoint.sh redis-server - <<CONFIG\n" <> config] = redis["entrypoint"]
    assert config =~ ~S{requirepass "$$(cat /run/secrets/redis_password)"}
    refute inspect(redis["healthcheck"]) =~ "redis-cli -a"
    assert redis["volumes"] == ["redis_data:/data"]
  end

  test "an environment with no service the renderer knows has no project" do
    assert Compose.project("cycle", "dev", %{"site" => %{}, "api" => %{}}) == nil
    assert Compose.project("cycle", "dev", %{}) == nil
    assert Compose.rendered_services() == ["postgres", "redis"]
  end

  test "a project name keeps only what Compose accepts" do
    assert Compose.project_name("my.repo", "pr 12/x") == "my-repo-pr-12-x"
  end

  describe "a deploy of the app" do
    @web %RepoManifest.Deploy.Service{name: "site", image: "ghcr.io/acme/shop-site", port: 3000, env: %{"PRICE" => "$5"}, needs: ["api"]}
    @api %RepoManifest.Deploy.Service{name: "api", image: "ghcr.io/acme/shop-api", port: 3001, env: %{}, needs: ["postgres", "redis"]}
    @migrate %{service: "api", command: ["bin/migrate", "$UP"]}
    @deploy %RepoManifest.Deploy{services: %{"site" => @web, "api" => @api}, public: "site", migrate: @migrate}
    @id "dep_01HZZZZZZZABCDEFGHJK"

    defp app(attrs \\ %{}) do
      images = %{"site" => "ghcr.io/acme/shop-site@sha256:b", "api" => "ghcr.io/acme/shop-api@sha256:a"}
      environment = %{id: @id, repository_id: "shop", name: "production", data_project: "shop-production"}
      usual = Map.merge(environment, %{deploy: @deploy, services: ["api", "site"], images: images, data: ["postgres", "redis"]})
      Compose.app(Map.merge(usual, attrs))
    end

    defp compose(%{project: project}), do: Jason.decode!(project.files["compose.yml"])

    test "is a project of its own beside the data's, its services named for the deploy and its passwords in files" do
      app = app()
      assert %{name: "shop-production-abcdefghjk", services: ["api-abcdefghjk", "site-abcdefghjk"]} = app.project
      assert app.migration == "migrate-abcdefghjk" and app.data == "shop-production"
      compose = compose(app)

      api = compose["services"]["api-abcdefghjk"]
      assert api["environment"] == %{"DATABASE_URL_FILE" => "/run/secrets/database_url", "REDIS_URL_FILE" => "/run/secrets/redis_url"}
      assert Map.keys(api["networks"]) == ["data", "default"]
      assert api["networks"]["default"] == %{"aliases" => ["api"]}
      site = compose["services"]["site-abcdefghjk"]
      assert Map.keys(site["networks"]) == ["default", "edge"]
      assert site["depends_on"] == %{"api-abcdefghjk" => %{"condition" => "service_healthy"}}
      assert site["environment"] == %{"PRICE" => "$$5"}
      assert site["secrets"] == []

      migrate = compose["services"]["migrate-abcdefghjk"]
      assert %{"command" => ["bin/migrate", "$$UP"], "profiles" => ["migrate"], "restart" => "no", "image" => "ghcr.io/acme/shop-api@sha256:a"} = migrate
      refute Map.has_key?(migrate["networks"], "edge")

      assert compose["networks"] == %{
               "default" => %{},
               "data" => %{"name" => "shop-production_default", "external" => true},
               "edge" => %{"name" => "symphony_edge", "external" => true}
             }

      # Nothing of a deploy is reachable but through the connector.
      for {_name, service} <- compose["services"], do: refute(Map.has_key?(service, "ports"))
    end

    test "with no data, no public service and no migration it joins no other network" do
      deploy = %{@deploy | public: nil, migrate: nil, services: %{"api" => %{@api | needs: []}}}
      app = app(%{deploy: deploy, services: ["api"], data: []})
      assert app.migration == nil and app.data == nil and app.project.secrets == []
      assert compose(app)["networks"] == %{"default" => %{}}
    end
  end

  test "the connector reads its token from a file and publishes nothing" do
    project = Compose.edge("@symphony/tunnel:hst_1")
    assert project.secrets == [%{name: "@symphony/tunnel:hst_1", file: "secrets/tunnel_token"}]
    assert [service] = project.services
    assert Compose.connector() == "symphony_edge/" <> service
    connector = compose(%{project: project})["services"][service]
    assert connector["environment"] == %{"TUNNEL_TOKEN_FILE" => "/run/secrets/tunnel_token"}
    refute Map.has_key?(connector, "ports")
  end

  test "another version of the connector is another service, which the host runs beside the old one until it is connected" do
    old = Compose.edge("@symphony/tunnel:hst_1")
    Application.put_env(:symphony_elixir, :connector_image, "cloudflare/cloudflared:later")
    on_exit(fn -> Application.delete_env(:symphony_elixir, :connector_image) end)
    new = Compose.edge("@symphony/tunnel:hst_1")

    assert {old.name, old.keep_until_healthy} == {new.name, new.keep_until_healthy}
    assert new.services != old.services
    assert Map.keys(compose(%{project: new})["services"]) == new.services
    assert new.images == ["cloudflare/cloudflared:later"]
  end

  test "the maintenance page answers by the public service's name and port with a 503, and reaches nothing of the site's" do
    project = Compose.maintenance("Shop", "Production", "http://site-abcdefghjk:3000")

    assert %{name: "shop-production-maintenance", services: ["maintenance"], secrets: [], images: [image], memory_mb: 32} = project
    assert image =~ ~r/^nginx:\d+\.\d+\.\d+-alpine$/
    compose = Jason.decode!(project.files["compose.yml"])
    assert compose["networks"] == %{"edge" => %{"name" => Compose.edge_network(), "external" => true}}
    page = compose["services"]["maintenance"]
    # Only the edge network, under the name the connector reaches the site by: no data network, no secret, no port.
    assert page["networks"] == %{"edge" => %{"aliases" => ["site-abcdefghjk"]}}
    refute Map.has_key?(page, "secrets") or Map.has_key?(page, "ports") or Map.has_key?(page, "environment")
    assert page["volumes"] == [
             "./nginx.conf:/etc/nginx/nginx.conf:ro",
             "./page.html:/srv/maintenance/page/symphony-maintenance-page.html:ro"
           ]

    assert ["CMD-SHELL", check] = page["healthcheck"]["test"]
    assert check =~ "http://127.0.0.1:3000/" and check =~ "503"

    config = project.files["nginx.conf"]
    assert config =~ "listen 3000 default_server;"
    assert config =~ "add_header Retry-After 120 always;"
    # Whatever else is asked, the page is the answer, with its 503.
    assert config =~ "try_files $uri @maintenance;"
    assert config =~ "location @maintenance {\n            return 503;"
    assert config =~ "error_page 503 /symphony-maintenance-page.html;"
    refute config =~ "proxy_pass"
    assert project.files["page.html"] =~ "<h1>Down for maintenance</h1><p>This site will be back in a few minutes.</p>"
    assert project.base64_files == %{}
  end

  test "the site's own maintenance page is served in place of Symphony's, its folder's files beside it" do
    own = %{"source" => "repository", "page" => "public/maintenance.html", "html" => "<h1>Shop is moving</h1>", "assets" => %{"style.css" => "cD1y", "img/logo.png" => "iVBO"}}
    project = Compose.maintenance("shop", "production", "http://site-abcdefghjk:3000", own)

    assert project.files["page.html"] == "<h1>Shop is moving</h1>"
    assert project.base64_files == %{"assets/style.css" => "cD1y", "assets/img/logo.png" => "iVBO"}
    page = Jason.decode!(project.files["compose.yml"])["services"]["maintenance"]
    assert "./assets:/srv/maintenance/assets:ro" in page["volumes"]

    # A generic page read for a reason shows Symphony's own.
    generic = Compose.maintenance("shop", "production", "http://site-abcdefghjk:3000", %{"source" => "generic", "why" => "none declared"})
    assert generic.files["page.html"] =~ "Down for maintenance"
  end

  test "the connection addresses are made from the passwords, escaped" do
    assert {"shop/production/POSTGRES_PASSWORD", url} = Compose.derived_secret("shop/production/DATABASE_URL")
    assert url.("a/b@c") == "postgres://app:a%2Fb%40c@postgres:5432/app"
    assert {"shop/production/REDIS_PASSWORD", url} = Compose.derived_secret("shop/production/REDIS_URL")
    assert url.("x") == "redis://:x@redis:6379"
    assert Compose.derived_secret("shop/production/POSTGRES_PASSWORD") == nil
  end
end
