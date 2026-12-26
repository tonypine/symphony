defmodule SymphonyElixir.Infrastructure.ComposeTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.Infrastructure.{Compose, Entity, EnvironmentServices, HostProjects}
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.AppServices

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
    assert Compose.rendered_services() == ["file-storage", "postgres", "redis"]
  end

  test "file storage renders beside the database, its keys in files and its data on a volume the host's agent makes" do
    project = Compose.project("Shop", "Preview", %{"postgres" => %{}, "file-storage" => %{"storage_limit_mb" => 10_240}})
    assert %{services: ["file-storage", "postgres"], memory_mb: 1280} = project
    assert project.volumes == [%{name: "shop-preview_file-storage_data", service: "file-storage", size_limit_mb: 10_240}]

    assert project.secrets == [
             %{name: "Shop/Preview/FILE_STORAGE_ACCESS_KEY_ID", file: "secrets/file_storage_access_key_id"},
             %{name: "Shop/Preview/FILE_STORAGE_SECRET_ACCESS_KEY", file: "secrets/file_storage_secret_access_key"},
             %{name: "Shop/Preview/POSTGRES_PASSWORD", file: "secrets/postgres_password"}
           ]

    compose = Jason.decode!(project.files["compose.yml"])
    assert compose["volumes"] == %{"file-storage_data" => %{"name" => "shop-preview_file-storage_data", "external" => true}, "postgres_data" => %{}}
    storage = compose["services"]["file-storage"]
    assert storage["image"] =~ ~r/^versity\/versitygw:v\d+\.\d+\.\d+@sha256:[0-9a-f]{64}$/
    # A run starts the same server a deploy runs.
    assert storage["image"] == AppServices.file_storage_image()
    assert %{"mem_limit" => "256m", "restart" => "unless-stopped", "volumes" => ["file-storage_data:/data"]} = storage
    assert storage["secrets"] == ["file_storage_access_key_id", "file_storage_secret_access_key"]
    # No port on the host, and no key in the environment the compose file gives.
    refute Map.has_key?(storage, "ports")
    assert Map.keys(storage["environment"]) == ~w(VGW_BACKEND VGW_BACKEND_ARG VGW_FSYNC VGW_HEALTH VGW_MP_MAX_PARTS)
    assert %{"VGW_BACKEND_ARG" => "/data/buckets", "VGW_FSYNC" => "true"} = storage["environment"]
    assert ["/bin/sh", "-ec", start] = storage["entrypoint"]
    assert start =~ ~S{ROOT_SECRET_ACCESS_KEY="$$(cat /run/secrets/file_storage_secret_access_key)"}
    assert start =~ "if [ -e /data/read-only ]; then export VGW_READ_ONLY=true; fi"
    assert storage["healthcheck"]["test"] == ["CMD", "wget", "-q", "-O", "/dev/null", "http://127.0.0.1:7070/_/health"]
  end

  test "only file storage has a size limit, 5 GB unless the environment says another" do
    assert Compose.storage_limit_mb("file-storage") == 5120
    assert Compose.storage_limit_mb("file-storage", %{"file-storage" => %{"memory_mb" => 256}}) == 5120
    assert Compose.storage_limit_mb("file-storage", %{"file-storage" => %{"storage_limit_mb" => 1024}}) == 1024
    assert Compose.storage_limit_mb("postgres", %{"postgres" => %{"storage_limit_mb" => 1024}}) == nil
    refute Map.has_key?(Compose.project("shop", "preview", %{"postgres" => %{}, "redis" => %{}}), :volumes)
  end

  test "every data service a manifest may need is rendered, and has a kind, a stack and a variable for the app" do
    assert Enum.sort(RepoManifest.Deploy.data_services()) == Enum.sort(Compose.rendered_services())
    api = %RepoManifest.Deploy.Service{name: "api", image: "ghcr.io/acme/shop-api", port: 3001, needs: Compose.rendered_services()}
    manifest = %RepoManifest{version: 7, deploy: %RepoManifest.Deploy{services: %{"api" => api}}}

    for %{name: name} = service <- EnvironmentServices.list(manifest), name != "api" do
      assert service.kind != "service" and service.stack != []
      assert [_one | _more] = Compose.given_variables(name)
    end

    assert length(EnvironmentServices.list(manifest)) == length(Compose.rendered_services()) + 1
  end

  test "a project with file storage is told to its host's agent as the contract has it" do
    contract = "../../support/fixtures/host_agent/manifest.json" |> Path.expand(__DIR__) |> File.read!() |> Jason.decode!()
    project = "storefront" |> Compose.project("preview", %{"postgres" => %{}, "file-storage" => %{}}) |> Entity.data() |> HostProjects.manifest_project()
    assert project == contract["file_storage_project"]
  end

  test "a project name keeps only what Compose accepts" do
    assert Compose.project_name("my.repo", "pr 12/x") == "my-repo-pr-12-x"
  end

  describe "a deploy of the app" do
    @web %RepoManifest.Deploy.Service{name: "site", image: "ghcr.io/acme/shop-site", port: 3000, env: %{"PRICE" => "$5"}, needs: ["api"]}
    @api %RepoManifest.Deploy.Service{name: "api", image: "ghcr.io/acme/shop-api", port: 3001, env: %{}, needs: ["postgres", "redis"]}
    @migrate %{service: "api", command: ["bin/migrate", "$UP"]}
    @deploy %RepoManifest.Deploy{services: %{"site" => @web, "api" => @api}, public: ["site"], migrate: @migrate}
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

    test "a secret a person sets is a file of each container that reads it, and an address a plain variable" do
      api = %{
        @api
        | needs: [],
          secrets: %{"SETUP_SECRET" => %{min_length: 16}},
          address_env: %{"PUBLIC_ORIGIN" => %{service: "site", value: "origin"}, "PUBLIC_HOST" => %{service: "site", value: "hostname"}}
      }

      undone = %{api | name: "api", secrets: %{"OLD_KEY" => %{min_length: 1}}}
      undo = %{service: undone, image: "ghcr.io/acme/shop-api@sha256:c", command: ["bin/undo"]}
      deploy = %{@deploy | services: %{"site" => @web, "api" => api}}
      app = app(%{deploy: deploy, data: [], hostnames: %{"site" => "shop.example.com"}, undo: undo})
      compose = compose(app)

      given = %{"PUBLIC_ORIGIN" => "https://shop.example.com", "PUBLIC_HOST" => "shop.example.com", "SETUP_SECRET_FILE" => "/run/secrets/setup_secret"}
      for name <- ["api-abcdefghjk", "migrate-abcdefghjk"], do: assert(%{"environment" => ^given, "secrets" => ["setup_secret"]} = compose["services"][name])
      assert compose["services"]["site-abcdefghjk"]["secrets"] == []
      assert compose["secrets"] == %{"setup_secret" => %{"file" => "./secrets/setup_secret"}, "old_key" => %{"file" => "./secrets/old_key"}}

      assert app.project.secrets == [
               %{name: "shop/production/variables/OLD_KEY", file: "secrets/old_key"},
               %{name: "shop/production/variables/SETUP_SECRET", file: "secrets/setup_secret"}
             ]
    end

    test "an app that needs file storage has its address, region and bucket in plain variables, and its keys in files" do
      deploy = %{@deploy | services: %{"site" => @web, "api" => %{@api | needs: ["file-storage", "postgres"]}}}
      app = app(%{deploy: deploy, data: ["postgres", "file-storage"]})
      compose = compose(app)

      given = %{
        "DATABASE_URL_FILE" => "/run/secrets/database_url",
        "FILE_STORAGE_ENDPOINT" => "http://file-storage:7070",
        "FILE_STORAGE_REGION" => "us-east-1",
        "FILE_STORAGE_BUCKET" => "files",
        "FILE_STORAGE_ACCESS_KEY_ID_FILE" => "/run/secrets/file_storage_access_key_id",
        "FILE_STORAGE_SECRET_ACCESS_KEY_FILE" => "/run/secrets/file_storage_secret_access_key"
      }

      files = ["file_storage_access_key_id", "file_storage_secret_access_key", "database_url"]
      for name <- ["api-abcdefghjk", "migrate-abcdefghjk"], do: assert(%{"environment" => ^given, "secrets" => ^files} = compose["services"][name])
      assert %{"environment" => %{"PRICE" => "$$5"}, "secrets" => []} = compose["services"]["site-abcdefghjk"]

      assert Enum.map(app.project.secrets, & &1.name) ==
               ["shop/production/FILE_STORAGE_ACCESS_KEY_ID", "shop/production/FILE_STORAGE_SECRET_ACCESS_KEY", "shop/production/DATABASE_URL"]
    end

    test "with no data, no public service and no migration it joins no other network" do
      deploy = %{@deploy | public: [], migrate: nil, services: %{"api" => %{@api | needs: []}}}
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
    project = Compose.maintenance("Shop", "Production", ["http://site-abcdefghjk:3000"])

    assert %{name: "shop-production-maintenance", services: ["maintenance"], secrets: [], images: [image], memory_mb: 32} = project
    assert image =~ ~r/^nginx:\d+\.\d+\.\d+-alpine$/
    compose = Jason.decode!(project.files["compose.yml"])
    assert compose["networks"] == %{"edge" => %{"name" => Compose.edge_network(), "external" => true}}
    page = compose["services"]["maintenance"]
    # Only the edge network, under the name the connector reaches the site by: no data network, no secret, no port.
    assert page["networks"] == %{"edge" => %{"aliases" => ["site-abcdefghjk"]}}
    refute Map.has_key?(page, "secrets") or Map.has_key?(page, "ports") or Map.has_key?(page, "environment")
    assert page["volumes"] == ["./maintenance.conf:/etc/nginx/conf.d/default.conf:ro"]
    assert ["CMD-SHELL", check] = page["healthcheck"]["test"]
    assert check =~ "http://127.0.0.1:3000/" and check =~ "503"

    config = project.files["maintenance.conf"]
    assert config =~ "listen 3000 default_server;"
    assert config =~ "add_header Retry-After 120 always;"
    assert config =~ "return 503 '<!DOCTYPE html>"
    # Whatever is asked, the page is the answer.
    assert config =~ "types { }"
    refute config =~ "proxy_pass"
  end

  test "the maintenance page answers for every web app, on each one's port" do
    project = Compose.maintenance("shop", "production", ["http://web-a:3000", "http://admin-a:8080", "http://docs-a:3000"])
    page = Jason.decode!(project.files["compose.yml"])["services"]["maintenance"]
    assert page["networks"] == %{"edge" => %{"aliases" => ["web-a", "admin-a", "docs-a"]}}
    assert Regex.scan(~r/listen (\d+) default_server;/, project.files["maintenance.conf"], capture: :all_but_first) == [["3000"], ["8080"]]
  end

  test "the connection addresses are made from the passwords, escaped" do
    assert {"shop/production/POSTGRES_PASSWORD", url} = Compose.derived_secret("shop/production/DATABASE_URL")
    assert url.("a/b@c") == "postgres://app:a%2Fb%40c@postgres:5432/app"
    assert {"shop/production/REDIS_PASSWORD", url} = Compose.derived_secret("shop/production/REDIS_URL")
    assert url.("x") == "redis://:x@redis:6379"
    assert Compose.derived_secret("shop/production/POSTGRES_PASSWORD") == nil
    assert Compose.derived_secret("shop/production/FILE_STORAGE_ACCESS_KEY_ID") == nil
  end
end
