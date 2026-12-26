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
      assert deploy.public == ["site"]
      assert deploy.migrate == %{service: "api", command: ["bin/migrate", "up"], files: nil, undo: nil}
      assert %Deploy.Service{image: "ghcr.io/acme/shop-site", port: 3000, env: %{"API_URL" => "http://api:3001"}, needs: ["api"]} = deploy.services["site"]
      assert %Deploy.Service{env: %{}, needs: ["postgres"]} = deploy.services["api"]
    end
  end

  test "a manifest with no deploy block deploys nothing; public and migrate may be left out" do
    assert {:ok, %RepoManifest{deploy: nil}} = RepoManifest.from_document(Map.delete(document(@deploy), "deploy"))
    only_api = document(%{"services" => %{"api" => @api}})
    assert {:ok, %RepoManifest{deploy: %Deploy{public: [], migrate: nil}}} = RepoManifest.from_document(only_api)
  end

  test "the workflow that builds the images may be named, by its file" do
    assert {:ok, %RepoManifest{deploy: %Deploy{workflow: nil}}} = RepoManifest.from_document(document(@deploy))

    for version <- [7, 6] do
      assert {:ok, %RepoManifest{deploy: %Deploy{workflow: ".github/workflows/images.yml"}}} =
               @deploy |> Map.put("workflow", ".github/workflows/images.yml") |> document(version) |> RepoManifest.from_document()
    end

    assert [problem] = problems(Map.put(@deploy, "workflow", "images"))
    assert problem =~ "#/deploy/workflow"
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
    assert ["#/deploy/services/api/env/DATABASE_URL: Symphony gives it to a service that needs postgres; leave it out"] = problems(secret)
  end

  test "file storage is needed by its name, and each variable it gives is Symphony's own" do
    needs = %{@api | "needs" => ["postgres", "file-storage"]}
    assert {:ok, %RepoManifest{deploy: deploy}} = RepoManifest.from_document(document(put_in(@deploy, ["services", "api"], needs)))
    assert deploy.services["api"].needs == ["postgres", "file-storage"]

    for variable <-
          ~w(FILE_STORAGE_ENDPOINT FILE_STORAGE_REGION FILE_STORAGE_BUCKET FILE_STORAGE_ACCESS_KEY_ID FILE_STORAGE_ACCESS_KEY_ID_FILE FILE_STORAGE_SECRET_ACCESS_KEY FILE_STORAGE_SECRET_ACCESS_KEY_FILE) do
      assert problems(put_in(@deploy, ["services", "api"], Map.put(needs, "env", %{variable => "x"}))) ==
               ["#/deploy/services/api/env/#{variable}: Symphony gives it to a service that needs file-storage; leave it out"]
    end
  end

  test "a v6 manifest that needs file storage is told to upgrade" do
    needs = put_in(@deploy, ["services", "api", "needs"], ["postgres", "file-storage"])

    assert RepoManifest.from_document(document(needs, 6)) ==
             {:error, {:invalid, ["#/deploy/services/api/needs: file-storage needs a version 7 manifest: upgrade it"]}}
  end

  test "a service names the secrets a person sets and what it is told of a web app's address" do
    api = Map.merge(@api, %{"secrets" => %{"SETUP_SECRET" => %{"min_length" => 16}, "MAIL_KEY" => %{}}, "address_env" => %{"PUBLIC_ORIGIN" => %{"service" => "site", "value" => "origin"}}})
    assert {:ok, %RepoManifest{deploy: deploy}} = RepoManifest.from_document(document(put_in(@deploy, ["services", "api"], api)))
    assert deploy.services["api"].secrets == %{"SETUP_SECRET" => %{min_length: 16}, "MAIL_KEY" => %{min_length: 1}}
    assert deploy.services["api"].address_env == %{"PUBLIC_ORIGIN" => %{service: "site", value: "origin"}}
    assert %{secrets: none, address_env: none} = deploy.services["site"]
    assert none == %{}
  end

  test "a variable has one source, is not Symphony's own, and an address is a web app's" do
    api = &problems(put_in(@deploy, ["services", "api"], Map.merge(@api, &1)))
    from = %{"service" => "site", "value" => "hostname"}

    assert api.(%{"env" => %{"HOST" => "x"}, "address_env" => %{"HOST" => from}}) == ["#/deploy/services/api/address_env/HOST: api is given HOST twice; name it in one place"]
    assert api.(%{"env" => %{"KEY_FILE" => "x"}, "secrets" => %{"KEY" => %{}}}) == ["#/deploy/services/api/secrets/KEY: api is given KEY twice; name it in one place"]
    assert api.(%{"address_env" => %{"KEY" => from}, "secrets" => %{"KEY" => %{}}}) == ["#/deploy/services/api/secrets/KEY: api is given KEY twice; name it in one place"]
    assert ["#/deploy/services/api/secrets/REDIS_URL: Symphony gives it to a service that needs redis" <> _] = api.(%{"secrets" => %{"REDIS_URL" => %{}}})
    assert api.(%{"address_env" => %{"HOST" => %{from | "service" => "api"}}}) == ["#/deploy/services/api/address_env/HOST: api is no web app of this deploy, so it has no address"]

    assert api.(%{"secrets" => %{"key" => %{}}}) != []
    assert api.(%{"secrets" => %{"KEY" => %{"min_length" => 0}}}) != []
    assert api.(%{"address_env" => %{"HOST" => %{from | "value" => "port"}}}) != []
  end

  test "several web apps, names of its own, a stack and undo scripts are read" do
    admin = %{@web | "image" => "ghcr.io/acme/shop-admin"} |> Map.put("stack", ["Next.js", "React"])
    migrate = Map.merge(@deploy["migrate"], %{"files" => "db/*.sql", "undo" => %{"command" => ["bin/undo"], "files" => "db/undo/*.sql"}})
    deploy = %{"services" => %{"site" => @web, "back-office" => admin, "api" => @api}, "public" => ["site", "back-office"], "migrate" => migrate}

    assert {:ok, %RepoManifest{deploy: read}} = RepoManifest.from_document(document(deploy))
    assert read.public == ["site", "back-office"]
    assert read.services["back-office"].stack == ["Next.js", "React"]
    assert read.services["api"].stack == []
    assert read.migrate.undo == %{command: ["bin/undo"], files: "db/undo/*.sql"}

    assert problems(%{deploy | "public" => ["site", "shop"]}) == ["#/deploy/public: shop is no service of this deploy"]
    assert problems(%{deploy | "public" => []}) != []
  end

  test "a service has neither a name Symphony gives its own nor one that is no host name" do
    for name <- ~w(file-storage postgres redis migrate undo) do
      assert ["#/deploy/services/#{name}: Symphony runs its own #{name}; name the service something else"] == problems(%{"services" => %{name => %{@api | "needs" => []}}})
    end

    for name <- ["Back", "back_office", "-back", "back-", String.duplicate("a", 41)], do: assert(problems(%{"services" => %{name => @api}}) != [])
    assert Deploy.data_services() == ~w(file-storage postgres redis)
  end

  test "the schema refuses a tagged image and a service with no image" do
    assert Enum.any?(problems(%{"services" => %{"api" => %{@api | "image" => "ghcr.io/acme/shop-api:latest"}}}), &(&1 =~ "#/deploy/services/api/image"))
    assert problems(%{"services" => %{"queue" => Map.delete(@api, "image")}}) != []
  end
end
