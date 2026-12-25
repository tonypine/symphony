defmodule SymphonyElixirWeb.EnvironmentStoryTest do
  # An environment's whole life as a person and the Mac app live it, through the API: set up from the repository's
  # manifest, deployed, taken to a newer version, rolled back with its migrations undone, kept up through a deploy that
  # fails, and removed. Cloudflare, the registry and the address are stand-ins (`SymphonyElixir.DeployWorld`), and
  # the test speaks for the host's agent. Another environment is live on the same host all along and must not notice.
  use SymphonyElixir.TestSupport
  import Phoenix.ConnTest
  import Plug.Conn

  alias SymphonyElixir.{ControlToken, DeployWorld, Infrastructure}
  alias SymphonyElixir.GitHub.Webhook
  alias SymphonyElixir.Infrastructure.{Deploys, EnvironmentRemoval, PublishedImages, Secret, Store}
  alias SymphonyElixir.PrWatch.Ingest
  alias SymphonyElixir.RemoteRuns.RepoClone

  @endpoint SymphonyElixirWeb.Endpoint
  @control "/api/v1/control/infrastructure/environments"

  @manifest """
  version: 7
  status: mapped
  facts_hash: 0123456789abcdef
  parts: []
  toolchain: {lint: [{name: x, check: "true", cost: fast, tool: other, source: a b}]}
  deploy:
    services:
      site: {image: ghcr.io/acme/shop-site, port: 3000, needs: [api], stack: [Next.js, React]}
      admin: {image: ghcr.io/acme/shop-admin, port: 3002, needs: [api]}
      api: {image: ghcr.io/acme/shop-api, port: 3001, needs: [postgres, redis], secrets: {MAIL_API_KEY: {}}}
    public: [site, admin]
    migrate: {service: api, command: [bin/migrate, up], files: "db/*.sql", undo: {command: [bin/undo], files: "db/undo/*.sql"}}
  """

  setup {Req.Test, :set_req_test_to_shared}

  setup do
    config = :symphony_elixir |> Application.get_env(@endpoint, []) |> Keyword.merge(server: false, secret_key_base: String.duplicate("s", 64))
    Application.put_env(:symphony_elixir, @endpoint, config)
    start_supervised!({@endpoint, []})
    DeployWorld.start()
  end

  defp token do
    with :unresolved <- :persistent_term.get(SymphonyElixirWeb.Plugs.BearerToken, :unresolved), do: ControlToken.current()
  end

  defp read(path), do: build_conn() |> get(path) |> json_response(200)
  defp asked(_world, path, params, status \\ 200), do: build_conn() |> put_req_header("authorization", "Bearer " <> token()) |> get(@control <> path, params) |> json_response(status)

  defp told(_world, path, body, status \\ 200) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token())
    |> put_req_header("content-type", "application/json")
    |> post(@control <> path, Jason.encode!(body))
    |> json_response(status)
  end

  defp page(id), do: read("/api/v1/infrastructure/environments/#{id}")

  # A push reaches Symphony's clone, as GitHub's webhook has it.
  defp merge!(world, files, title) do
    for {path, content} <- files do
      path = Path.join(world.upstream, path)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end

    commit = DeployWorld.commit!(world.upstream, @manifest, title)
    :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")
    commit
  end

  # The versions as the page lists them once the registry was asked.
  defp versions(id, tries \\ 100) do
    %{"versions" => %{"list" => list, "problem" => problem}} = page(id)

    if Enum.any?(list, &(&1["images"] == "unknown")) and tries > 0 do
      Process.sleep(20)
      versions(id, tries - 1)
    else
      assert problem == nil
      for version <- list, do: {version["title"], version["state"], version["action"]}
    end
  end

  defp manifest(world), do: elem(Infrastructure.manifest_for_host(world.host.id), 1)
  defp row(id), do: DeployWorld.deploy(id)

  # Everything a visitor or the host has of the environment that must stay as it is.
  defp neighbour(world) do
    manifest = manifest(world)
    ingress = DeployWorld.outside(world).ingress["tun1"]

    %{
      deploys: Enum.filter(manifest.deploys, &(&1["project"]["name"] =~ "shop-production")),
      data: Enum.filter(manifest.projects, &(&1["name"] == "shop-production")),
      record: DeployWorld.records(world)[DeployWorld.hostname()],
      rules: Enum.filter(ingress, &(&1["hostname"] == DeployWorld.hostname())),
      environment: DeployWorld.environment(world),
      secrets: secrets("shop/production/")
    }
  end

  defp secrets(scope), do: Store.read(fn -> Enum.filter(Store.all(Secret), &(is_binary(&1.name) and String.starts_with?(&1.name, scope))) end)

  # What the host runs of a deploy, by service.
  defp digests(id), do: Map.new(row(id).plan["images"], &{&1["service"], &1["digest"]})

  test "created, deployed, updated, rolled back, kept through a failure and removed, and another never notices", world do
    first = merge!(world, %{"db/0001_first.sql" => ""}, "Orders can be exported as a spreadsheet")
    assert %{"set" => "MAIL_API_KEY"} = told(world, "/#{world.environment_id}/variables", %{name: "MAIL_API_KEY", value: "production's"})
    DeployWorld.finish!(world, DeployWorld.start!(world))
    untouched = neighbour(world)
    production = world.environment_id

    # Set up from what the manifest says.
    %{"setup" => setup} = asked(world, "/setup", %{repository_id: "shop"})

    assert for(service <- setup["services"], do: {service["name"], service["kind"], service["memory_mb"], service["on"]}) == [
             {"site", "web", 512, true},
             {"admin", "web", 512, true},
             {"api", "service", 512, true},
             {"postgres", "database", 1024, true},
             {"redis", "cache", 384, true}
           ]

    assert %{"stack" => ["Next.js", "React"], "needs" => ["api"]} = hd(setup["services"])
    assert [%{"name" => "example.com", "account_id" => account_id}] = setup["domains"]

    address = &%{subdomain: &1, domain: "example.com", account_id: account_id}

    draft = %{
      repository_id: "shop",
      name: "preview",
      host_id: world.host.id,
      services: Map.new([site: 256, admin: 512, api: 512, postgres: 1024, redis: 384], fn {name, memory_mb} -> {name, %{memory_mb: memory_mb}} end),
      addresses: %{site: address.("preview"), admin: address.("shop")}
    }

    %{"check" => check} = told(world, "/check", draft)
    assert %{"can_save" => false, "fits" => true, "memory_mb" => 2688, "service_count" => 5, "addresses" => %{"admin" => "Used by production", "site" => nil}} = check
    assert [%{"environments" => [%{"label" => "shop, production", "memory_mb" => 2432}], "adds_mb" => 2688}] = check["hosts"]
    assert %{"error" => %{"code" => "cannot_save", "message" => "shop.example.com: Used by production."}} = told(world, "", draft, 422)

    draft = %{draft | addresses: %{site: address.("preview"), admin: address.("admin")}}
    assert %{"check" => %{"can_save" => true}} = told(world, "/check", draft)
    %{"environment" => %{"id" => preview, "status" => "draft", "live" => nil, "memory_mb" => 2688}} = told(world, "", draft)
    assert %{"error" => %{"message" => "preview: Already used.\n" <> _}} = told(world, "", draft, 422)

    # Creating starts nothing, and takes its memory.
    assert neighbour(world) == untouched
    assert length(manifest(world).deploys) == 1
    assert manifest(world).reserved_memory_mb == 256 + 2432 + 2688

    assert versions(preview) == [{"Orders can be exported as a spreadsheet", nil, "deploy"}, {"First version", nil, nil}] or
             versions(preview) |> hd() == {"Orders can be exported as a spreadsheet", nil, "deploy"}

    # Its variables first: each environment has its own.
    assert %{"error" => %{"problems" => [%{"message" => "MAIL_API_KEY is not set.", "fix" => "variables"}]}} = asked(world, "/#{preview}/plan", %{}, 422)
    told(world, "/#{preview}/variables", %{name: "MAIL_API_KEY", value: "preview's"})
    assert page(preview)["environment"]["missing_variables"] == []
    assert [_one] = secrets("shop/preview/variables/MAIL_API_KEY")

    # The first deploy.
    %{"plan" => plan} = asked(world, "/#{preview}/plan", %{})
    assert %{"kind" => "deploy", "commit" => ^first, "migrations" => ["0001_first.sql"], "live" => nil, "undo" => nil, "commits" => [], "address" => "preview.example.com and admin.example.com"} = plan
    %{"deploy" => %{"id" => one}} = told(world, "/#{preview}/deploy", %{commit: first, revision_id: plan["revision_id"], live_id: nil})
    DeployWorld.finish!(world, row(one))
    assert %{"environment" => %{"addresses" => ["preview.example.com", "admin.example.com"], "status" => "live", "behind" => 0, "changes_waiting" => false}} = page(preview)
    assert Map.keys(DeployWorld.records(world)) == ["admin.example.com", "preview.example.com", "shop.example.com"]
    limits = for {name, container} <- Jason.decode!(row(one).plan["app"]["project"]["files"]["compose.yml"])["services"], do: {name |> String.split("-") |> hd(), container["mem_limit"]}
    assert {"site", "256m"} in limits and {"admin", "512m"} in limits
    assert neighbour(world) == untouched

    # A newer version, which changes the database.
    second = merge!(world, %{"db/0002_reviews.sql" => "", "db/undo/0002_reviews.sql" => ""}, "Buyers can leave a review of a product")
    assert %{"behind" => 1, "latest_commit" => ^second} = page(preview)["environment"]
    assert {"Buyers can leave a review of a product", nil, "deploy"} = hd(versions(preview))
    %{"plan" => plan} = asked(world, "/#{preview}/plan", %{commit: second})
    assert %{"migrations" => ["0002_reviews.sql"], "commits" => [%{"title" => "Buyers can leave a review of a product"}], "live" => %{"commit" => ^first}} = plan
    %{"deploy" => %{"id" => two}} = told(world, "/#{preview}/deploy", %{commit: second})
    DeployWorld.finish!(world, row(two))
    assert [{"Buyers can leave a review of a product", "live", nil}, {"Orders can be exported as a spreadsheet", nil, "roll_back"} | _] = versions(preview)
    assert %{state: "replaced"} = row(one)

    # Back, with the images that version ran with, and the database as it was.
    %{"plan" => plan} = asked(world, "/#{preview}/plan", %{commit: first})
    assert %{"kind" => "rollback", "migrations" => ["0002_reviews.sql"], "undo" => %{"available" => true, "reason" => nil}, "commits" => [%{"commit" => ^second}]} = plan
    %{"deploy" => %{"id" => back, "undo_migrations" => true}} = told(world, "/#{preview}/deploy", %{commit: first, undo_migrations: true})
    assert digests(back) == digests(one)
    assert {"Orders can be exported as a spreadsheet", "rolling_back", nil} in versions(preview)
    DeployWorld.finish!(world, row(back))
    assert %{state: "live", stage: "undo_migrations"} = row(back)
    assert %{"undo" => "undo-" <> _} = Enum.find(manifest(world).deploys, &(&1["id"] == back))
    refute Enum.any?(manifest(world).deploys, &(&1["id"] == two))
    # While the database is being put back, nothing else is deployed to it.
    assert %{"error" => %{"code" => "deploy_running"}} = told(world, "/#{preview}/deploy", %{commit: second}, 409)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(row(back), "started", %{"undo" => %{"state" => "done", "seconds" => 1}})]})
    assert DeployWorld.advance(row(back)) == :ended
    assert %{"title" => "Undo the migrations", "state" => "done"} = List.last(page(preview)["environment"]["live"]["steps"])
    # The next deploy of that version runs its migration again.
    assert %{"plan" => %{"migrations" => ["0002_reviews.sql"]}} = asked(world, "/#{preview}/plan", %{commit: second})
    assert neighbour(world) == untouched

    # A version whose build fails: its row says so, the newest that can be deployed stays the one before, and it is
    # built again from the row.
    DeployWorld.on_github!(world)
    unbuilt = merge!(world, %{}, "Search looks at the titles of a product")
    DeployWorld.change(world, &%{&1 | images: Map.new(~w(shop-site shop-admin shop-api), fn image -> {{image, unbuilt}, 404} end)})
    run = fn action, changes -> deliver(DeployWorld.workflow_run(Map.merge(%{"head_sha" => unbuilt, "conclusion" => nil}, changes)), action) end
    run.("in_progress", %{})
    assert %{"status" => "building", "rerun" => false, "build" => %{"workflow" => "ci", "started_at" => "2026-12-25T18:41:00Z"}} = newest(preview, "building")
    DeployWorld.change(world, &%{&1 | jobs: %{"1" => [DeployWorld.failed_job("checks", nil, nil)]}, rerun: {"gh: Resource not accessible (HTTP 403)", 1}})
    run.("completed", %{"conclusion" => "failure"})
    assert %{"rerun" => true, "action" => nil} = newest(preview, "build_failed")
    assert %{"latest_commit" => ^unbuilt, "deployable_commit" => ^second} = page(preview)["environment"]
    assert %{"plan" => %{"commit" => ^second}} = asked(world, "/#{preview}/plan", %{})
    assert %{"error" => %{"message" => refusal}} = asked(world, "/#{preview}/plan", %{commit: unbuilt}, 422)
    assert refusal =~ "#{String.slice(unbuilt, 0, 7)} was not built: checks failed at 19:02 UTC"
    rerun = "/#{preview}/versions/#{unbuilt}/rerun"
    assert %{"error" => %{"code" => "rerun_refused", "message" => "GitHub refused: Resource not accessible (HTTP 403)." = said}} = told(world, rerun, %{by: "tony"}, 422)
    assert %{"build" => %{"checks" => ["checks"], "refusal" => ^said}} = newest(preview, "build_failed")
    DeployWorld.change(world, &%{&1 | rerun: {"", 0}})
    assert %{"ok" => true} = told(world, rerun, %{by: "tony"})
    assert %{"build" => %{"checks" => [], "refusal" => nil}} = newest(preview, "building")
    DeployWorld.change(world, &%{&1 | images: %{}})
    run.("completed", %{"conclusion" => "success", "run_attempt" => 2})
    assert %{"action" => "deploy", "build" => nil} = newest(preview, "published")
    assert %{"error" => %{"code" => "nothing_to_rerun"}} = told(world, rerun, %{}, 422)
    assert %{"error" => %{"code" => "not_found"}} = told(world, "/env_none/versions/#{unbuilt}/rerun", %{}, 404)
    assert %{"environment" => %{"deployable_commit" => ^unbuilt}} = page(preview)

    # A version that does not answer: visitors go back to the live one, and Try Again is a person's.
    third = merge!(world, %{}, "Search looks at the tags of a product too")
    %{"deploy" => %{"id" => broken}} = told(world, "/#{preview}/deploy", %{commit: third})
    DeployWorld.advance(row(broken))
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(row(broken), "started")]})
    DeployWorld.change(world, &%{&1 | down: true})
    DeployWorld.advance(row(broken))
    assert DeployWorld.advance(row(broken), DateTime.add(DateTime.utc_now(), 601)) == :ended
    DeployWorld.change(world, &%{&1 | down: false})
    assert %{"status" => "failed", "live" => %{"id" => ^back}, "cause" => "preview.example.com does not answer the new version: it answered 502."} = page(preview)["environment"]
    assert {"Search looks at the tags of a product too", "failed", "deploy"} = hd(versions(preview))
    assert Enum.map(manifest(world).deploys, & &1["id"]) |> Enum.sort() == Enum.sort([back, hd(untouched.deploys)["id"]])
    assert Deploys.unfinished() == []
    assert neighbour(world) == untouched

    # Removed by its name, and nothing of it is left.
    assert %{"error" => %{"message" => "To remove preview, type its name."}} = told(world, "/#{preview}/remove", %{name: "production"}, 422)
    %{"environment" => %{"removal" => %{"state" => "running", "steps" => steps}}} = told(world, "/#{preview}/remove", %{name: "preview", by: "tony"})
    assert Enum.map(steps, & &1["title"]) == ["Take the address down", "Remove it from pc", "Forget it"]
    assert %{"error" => %{"code" => "environment_removing"}} = told(world, "/#{preview}/deploy", %{commit: first}, 409)
    assert removed(preview) == :wait
    assert DeployWorld.records(world) == %{"shop.example.com" => "tun1.cfargotunnel.com"}
    assert [%{"id" => ^preview, "projects" => projects}] = manifest(world).removals
    assert Enum.sort(projects) == Enum.sort(["shop-preview" | for(id <- [one, two, back, broken], do: row(id).plan["app"]["project"]["name"])])
    assert neighbour(world) == untouched
    DeployWorld.report!(world.host, %{"removals" => [%{"id" => preview, "attempt" => 1, "state" => "done"}]})
    assert removed(preview) == :ended

    assert %{"error" => %{"code" => "not_found"}} = build_conn() |> get("/api/v1/infrastructure/environments/#{preview}") |> json_response(404)
    assert [%{"id" => ^production}] = read("/api/v1/infrastructure/environments")["environments"]
    assert manifest(world).removals == []
    assert manifest(world).reserved_memory_mb == 256 + 2432
    assert secrets("shop/preview/") == []
    assert neighbour(world) == untouched
    # The name is free again.
    assert %{"check" => %{"can_save" => true}} = told(world, "/check", draft)
    assert is_pid(Process.whereis(PublishedImages))
  end

  defp deliver(run, action) do
    repository = %{"full_name" => "acme/shop", "html_url" => "https://github.com/acme/shop"}
    payload = %{"action" => action, "workflow_run" => run, "repository" => repository}
    Ingest.deliver(Webhook.parse("workflow_run", payload, ["workflow_run"]), repository["html_url"], watchers: [], repos: {:ok, []})
  end

  # The newest version once it has `status`: what is asked for is answered in the background.
  defp newest(environment_id, status) do
    newest = fn -> hd(page(environment_id)["versions"]["list"]) end
    assert Enum.any?(1..200, fn _try -> newest.()["status"] == status or Process.sleep(10) == :never end), inspect(newest.())
    newest.()
  end

  defp removed(id) do
    case EnvironmentRemoval.advance(id, DateTime.utc_now()) do
      :again -> removed(id)
      moved -> moved
    end
  end
end
