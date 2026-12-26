defmodule SymphonyElixirWeb.EnvironmentFixturesTest do
  # The Mac app draws an environment's page from `macos/Tests/Fixtures/repo-infrastructure/`, in its Gallery and its
  # tests. Here each field of those files is held to what the API answers: at the same place, of the same type, so that
  # neither side changes alone. A field the app does not draw may be left out of them.
  # Symphony is taken through the states the files show (`SymphonyElixir.DeployWorld`).
  use SymphonyElixir.TestSupport

  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, json_response: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias SymphonyElixir.{ControlToken, DeployWorld}
  alias SymphonyElixir.Infrastructure.{Compose, Deploy, Entity, Environment, EnvironmentRevision}
  alias SymphonyElixir.Infrastructure.{Store, VersionBuilds, Versions}
  alias SymphonyElixir.RemoteRuns.RepoClone

  @endpoint SymphonyElixirWeb.Endpoint
  @fixtures Path.expand("../../macos/Tests/Fixtures/repo-infrastructure", __DIR__)
  # Maps by the name of something: their keys are data.
  @named ~w(addresses health services rollout)

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  setup do
    config = Application.get_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, [])
    on_exit(fn -> Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, config) end)
    Application.put_env(:symphony_elixir, SymphonyElixirWeb.Endpoint, Keyword.merge(config, server: false, secret_key_base: String.duplicate("s", 64)))
    start_supervised!({SymphonyElixirWeb.Endpoint, []})
    :ok
  end

  defp read!(path), do: build_conn() |> get("/api/v1/infrastructure/" <> path) |> json_response(200)

  defp control do
    token = with :unresolved <- :persistent_term.get(SymphonyElixirWeb.Plugs.BearerToken, :unresolved), do: ControlToken.current()
    put_req_header(build_conn(), "authorization", "Bearer " <> token)
  end

  defp asked!(path), do: control() |> get("/api/v1/control/infrastructure/" <> path) |> json_response(200)
  defp told!(path, body), do: control() |> put_req_header("content-type", "application/json") |> post("/api/v1/control/infrastructure/" <> path, Jason.encode!(body)) |> json_response(200)

  # Every place in `json`, with the types seen there; a null says nothing of its type.
  defp shape(json), do: json |> places([]) |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Map.new(fn {place, types} -> {place, types |> Enum.uniq() |> List.delete(:null) |> Enum.sort()} end)

  defp places(%{} = map, at) do
    place = if List.first(at) in @named, do: fn _name -> "*" end, else: & &1
    [{Enum.reverse(at), :object} | Enum.flat_map(map, fn {key, value} -> places(value, [place.(key) | at]) end)]
  end

  defp places(list, at) when is_list(list), do: [{Enum.reverse(at), :array} | Enum.flat_map(list, &places(&1, ["[]" | at]))]
  defp places(nil, at), do: [{Enum.reverse(at), :null}]
  defp places(value, at) when is_binary(value), do: [{Enum.reverse(at), :string}]
  defp places(value, at) when is_boolean(value), do: [{Enum.reverse(at), :boolean}]
  defp places(value, at) when is_number(value), do: [{Enum.reverse(at), :number}]

  defp fixtures(folder), do: for(file <- Path.wildcard(Path.join([@fixtures, folder, "*.json"])), do: file |> File.read!() |> Jason.decode!())

  # What the app's files of `folder` have that the API's answers do not, or have as another type.
  defp differences(api, folder) do
    api = shape(api)

    for {place, types} <- shape(fixtures(folder)), differs?(types, api[place]) do
      "#{folder}: #{Enum.join(place, ".")} is #{inspect(types)} in the app's files, and #{inspect(api[place])} in the API"
    end
  end

  # Nothing but nulls says nothing of a type; a place the API does not have is a difference.
  defp differs?(_types, nil), do: true
  defp differs?(types, seen), do: seen != [] and types != [] and seen != types

  test "each file is what the API answers", world do
    # As an environment saved before the page had no path for its health.
    environment = DeployWorld.environment(world)

    {:ok, _revision, _events} =
      Store.write(fn ->
        saved = Store.get(EnvironmentRevision, environment.current_revision_id)
        attrs = saved |> Map.take([:environment_id, :services, :addresses, :saved_by]) |> Map.merge(%{number: saved.number + 1, rollout: %{"health_path" => "/up"}})
        revision = Entity.new(EnvironmentRevision, attrs, DateTime.utc_now())
        :ok = Store.insert(EnvironmentRevision, revision)
        {:ok, _environment} = Store.update(Environment, environment.id, %{current_revision_id: revision.id}, DateTime.utc_now())
        {:ok, revision, []}
      end)

    manifest =
      DeployWorld.manifest()
      |> String.replace("command: [bin/migrate, up]", ~s(command: [bin/migrate, up], files: "db/*.sql"))
      |> String.replace("needs: [postgres, redis]}", "needs: [postgres, redis, file-storage], secrets: {SETUP_SECRET: {min_length: 16}}, address_env: {PUBLIC_ORIGIN: {service: site, value: origin}}}")

    File.mkdir_p!(Path.join(world.upstream, "db"))
    File.write!(Path.join(world.upstream, "db/0001_products.sql"), "")
    first = DeployWorld.commit!(world.upstream, manifest, "Products")
    :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")

    setup = fn query -> asked!("environments/setup?repository_id=shop" <> query) end
    draft = %{repository_id: "shop", name: "preview", host_id: world.host.id, services: %{site: %{}}, addresses: %{site: DeployWorld.address(world, "preview")}}
    checks = [told!("environments/check", draft), told!("environments/check", %{draft | name: "production", addresses: %{site: DeployWorld.address(world, "shop")}})]

    plan = fn query -> asked!("environments/#{world.environment_id}/plan" <> query) end
    page = fn -> {read!("environments"), read!("environments/" <> world.environment_id)} end
    drafted = page.()
    unset = control() |> get("/api/v1/control/infrastructure/environments/#{world.environment_id}/plan") |> json_response(422)
    told!("environments/#{world.environment_id}/variables", %{name: "SETUP_SECRET", value: String.duplicate("s", 16)})
    plans = [plan.("")]
    running = DeployWorld.start!(world)
    DeployWorld.advance(running)
    deploying = page.()
    live = DeployWorld.finish!(world, running)
    assert live.commit == first

    File.write!(Path.join(world.upstream, "db/0002_reviews.sql"), "")
    second = DeployWorld.commit!(world.upstream, manifest, "Reviews")
    :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")
    plans = [plan.("") | plans]
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    assert live.commit == second
    plans = [plan.("?commit=" <> first) | plans]

    File.rm_rf!(world.upstream <> "-away")
    File.rename!(world.upstream, world.upstream <> "-away")
    plans = [plan.("?commit=" <> first) | plans]
    unread = control() |> get("/api/v1/control/infrastructure/environments/#{world.environment_id}/plan") |> json_response(200)
    File.rename!(world.upstream <> "-away", world.upstream)

    refused = control() |> get("/api/v1/control/infrastructure/environments/#{world.environment_id}/plan?commit=nope") |> json_response(422)
    broken = DeployWorld.start!(world)
    DeployWorld.advance(broken)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(broken, "failed", %{"error" => "unhealthy", "output" => "Error"})]})
    DeployWorld.advance(broken)
    site = "#{live.plan["app"]["project"]["name"]}/#{Compose.app_service("site", live.id)}"
    used = %{"last" => 1, "highest" => 4, "highest_seconds_ago" => 30}

    usage = %{
      "now" => %{site => %{"cpu_percent" => 1, "memory_mb" => 53, "limit_mb" => 512}},
      "storage_mb" => %{"shop-production/postgres" => 48},
      "buckets" => [%{"seconds_ago" => 60, "services" => %{site => %{"cpu" => used, "memory_mb" => used}}}]
    }

    DeployWorld.report!(world.host, %{"usage" => usage, "services" => %{site => "healthy"}})
    listed!(world)
    failed = page.()
    unbuilt = unbuilt!(world, manifest, page)
    told!("environments/#{world.environment_id}/remove", %{name: "production"})
    removing = page.()
    {lists, pages} = Enum.unzip([drafted, deploying, failed, unbuilt, removing, adopting(world, live)])

    differences =
      [
        {lists, "environments"},
        {pages, "environment"},
        {[unset, refused, unread | plans], "plan"},
        {[setup.(""), setup.("&environment_id=" <> world.environment_id)], "setup"},
        {checks, "check"}
      ]
      |> Enum.flat_map(fn {api, folder} -> differences(api, folder) end)

    assert differences == []
  end

  # Until the registry was asked for every version.
  defp listed!(world) do
    deploys = Store.read(fn -> Store.where(Deploy, :environment_id, world.environment_id) end)
    assert Enum.any?(1..200, fn _try -> not Enum.any?(Versions.list("shop", deploys).list, &(&1.images == "unknown")) or Process.sleep(10) == :never end)
  end

  # A version that was not built, and that GitHub does not build again.
  defp unbuilt!(world, manifest, page) do
    DeployWorld.on_github!(world)
    commit = DeployWorld.commit!(world.upstream, manifest, "Unbuilt")
    :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")
    runs = %{commit => [DeployWorld.workflow_run(%{"conclusion" => "failure"})]}
    jobs = %{"1" => [DeployWorld.failed_job("checks", nil, nil)]}
    DeployWorld.change(world, &Map.merge(&1, %{images: %{{"shop-site", commit} => 404}, runs: runs, jobs: jobs, rerun: {"gh: Not Found (HTTP 404)", 1}}))
    {:error, {:rerun_refused, _why}} = VersionBuilds.rerun("shop", commit, "tony")
    listed!(world)
    page.()
  end

  # An app put up by hand that is being taken over.
  defp adopting(world, live) do
    by_hand = %{"adopted" => %{"project" => "by-hand"}, "adopts" => %{"data" => %{}}}

    {:ok, _row, []} =
      Store.write(fn -> with({:ok, row} <- Store.update(Deploy, live.id, %{kind: "adopted", state: "running", plan: Map.merge(live.plan, by_hand)}, DateTime.utc_now()), do: {:ok, row, []}) end)

    {read!("environments"), read!("environments/" <> world.environment_id)}
  end
end
