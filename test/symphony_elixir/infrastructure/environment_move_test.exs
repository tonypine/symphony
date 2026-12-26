defmodule SymphonyElixir.Infrastructure.EnvironmentMoveTest do
  # A site going from one host to another through stand-ins of everything outside (`SymphonyElixir.DeployWorld`).
  # The two hosts' agents are played here: each does what its manifest says and reports it, and what each side's data
  # may do is looked at after every pass.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}

  alias SymphonyElixir.Infrastructure.{
    AddressKeeper,
    CommandStream,
    Compose,
    DataCopy,
    Deploy,
    Deploys,
    Entity,
    Environment,
    EnvironmentDraft,
    EnvironmentMove,
    EnvironmentRemoval,
    Host,
    HostReading,
    Move,
    Payload,
    Store
  }

  alias SymphonyElixir.Infrastructure.HostCommand.Carriers
  alias SymphonyElixir.RemoteRuns.RepoClone

  @hostname DeployWorld.hostname()
  @stages ~w(start_beside stop_writes copy check switch check_public)

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  setup world do
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    to = DeployWorld.host!("sites-1")
    {:ok, data} = Agent.start_link(fn -> %{world.host.id => :writable, to.id => :empty} end)
    world = Map.merge(world, %{live: live, to: to, data: data})
    for host <- [world.host, to], do: pass!(world, host)
    world
  end

  # The agents

  # One pass of the agent of `host`: what its manifest says is done, but for what `broken` says of it (`maintenance`:
  # how its maintenance page is, `app`: how the site's services it runs are).
  defp pass!(world, host, broken \\ %{}) do
    {:ok, manifest} = Infrastructure.manifest_for_host(host.id)
    site_data = Map.get(manifest, :site_data) || []
    services = services(manifest, broken)
    visited!(world, host, manifest, services)

    for %{"state" => state} <- site_data, not is_map_key(broken, :site_data), state in ["read_only", "writable"] do
      Agent.update(world.data, &Map.put(&1, host.id, String.to_existing_atom(state)))
    end

    one_side_writes!(world)

    deploys =
      for %{"id" => id} = deploy <- manifest.deploys, do: DeployWorld.said(%{id: id}, Map.get(broken, :deploy, if(deploy["hold"], do: "running", else: "started")), held(deploy))

    said = for data <- site_data, do: data |> Map.take(["id", "state", "enforced"]) |> Map.merge(Map.get(broken, :site_data, %{}))
    DeployWorld.report!(host, %{"moves_sites" => true, "deploys" => deploys, "site_data" => said, "services" => services, "services_age_ms" => 0} |> Map.merge(Map.get(broken, :report, %{})))
    manifest
  end

  # As the agent reads its services: each maintenance page, each service of a deploy (`paused` when it is to be idle).
  defp services(manifest, broken) do
    pages =
      for %{"name" => name} <- manifest.projects,
          String.ends_with?(name, "-maintenance"),
          broken[:maintenance] != :missing,
          into: %{},
          do: {"#{name}/maintenance", Map.get(broken, :maintenance, "healthy")}

    apps =
      for %{"project" => %{"name" => project, "services" => services}} = deploy <- manifest.deploys, service <- services, into: %{} do
        {"#{project}/#{service}", if(service in (deploy["idle"] || []) and !broken[:runs_idle], do: "paused", else: Map.get(broken, :app, "healthy"))}
      end

    %{Compose.connector() => "healthy"} |> Map.merge(pages) |> Map.merge(apps)
  end

  # What a visitor of the old host gets while the address is there, as its connector reaches the public service's name:
  # the site, the maintenance page that answers by that name, or nothing.
  defp visited!(world, host, manifest, services) do
    if host.id == world.host.id and DeployWorld.records(world) == %{@hostname => tunnel(world.host)} do
      answer = answer(manifest, services)
      Agent.update(world.data, &Map.update(&1, :answers, [answer], fn answers -> [answer | answers] end))
    end
  end

  defp answer(manifest, services) do
    site? = Enum.any?(manifest.deploys, &(services["#{&1["project"]["name"]}/#{Compose.app_service("site", &1["id"])}"] == "healthy"))
    page? = Enum.any?(services, fn {name, state} -> String.ends_with?(name, "-maintenance/maintenance") and state == "healthy" end)

    cond do
      site? -> :site
      page? -> :maintenance
      true -> :nothing
    end
  end

  defp answers(world), do: world.data |> Agent.get(&Map.get(&1, :answers, [])) |> Enum.reverse()
  defp pages(host), do: for(%{"name" => name} <- manifest(host).projects, String.ends_with?(name, "-maintenance"), do: name)

  defp held(%{"hold" => true}), do: %{"steps" => for(name <- ["pull", "data"], do: %{"name" => name, "state" => "done", "seconds" => 2})}
  defp held(_deploy), do: %{}

  defp one_side_writes!(world) do
    sides = Agent.get(world.data, &Map.delete(&1, :answers))
    assert Enum.count(sides, fn {_host, state} -> state == :writable end) <= 1, inspect(sides)
    # Once the new side took writes, the old one never does again.
    moved? = Agent.get(world.data, &Map.get(&1, :moved, false))
    if moved?, do: assert(sides[world.host.id] != :writable)
    if sides[world.to.id] == :writable, do: Agent.update(world.data, &Map.put(&1, :moved, true))
  end

  # As the runner does: the deploys, then the moves; but for a move that comes to `stage`, which stays there.
  defp advance(now \\ DateTime.utc_now(), stage \\ :none) do
    for deploy <- Deploys.unfinished(), do: DeployWorld.advance(deploy, now)
    for move <- EnvironmentMove.unfinished(), do: advance_move(move.id, now, stage)
  end

  defp advance_move(id, now, stage) do
    with :again <- EnvironmentMove.advance(id, now), do: if(move(id).stage != stage, do: advance_move(id, now, stage))
  end

  @counts %{"postgres" => %{"public.notes" => 3}, "redis" => %{"db0" => 1}}
  defp copied(counts \\ @counts), do: for({service, counts} <- counts, into: %{}, do: {service, %{"sha256" => "sum of #{service}", "bytes" => 9, "counts" => counts}})

  defp carry_copy(world, %{copy: %{"id" => id}} = move) do
    if move.stage == "copy" and match?({:going, _bytes}, DataCopy.standing(id)) do
      :ok = DataCopy.finish(id, world.host.id, {:ok, copied()})
      :ok = DataCopy.finish(id, world.to.id, {:ok, copied()})
    end
  end

  defp carry_copy(_world, _move), do: :ok

  defp move(id), do: Store.read(fn -> Store.get(Move, id) end)

  defp round!(world, id, stage \\ :none) do
    for host <- [world.host, world.to], do: pass!(world, host)
    advance(DateTime.utc_now(), stage)
    carry_copy(world, move(id))
    move(id)
  end

  # Passes and runs until the move is at `stage` (nil: until it ended).
  defp until!(world, id, stage, tries \\ 60) do
    case move(id) do
      %{stage: ^stage} = move -> move
      _another when tries == 0 -> flunk("the move is at #{inspect(Map.take(move(id), [:state, :stage, :cause]))}, not at #{inspect(stage)}")
      _another -> round!(world, id, stage) && until!(world, id, stage, tries - 1)
    end
  end

  defp start!(world) do
    {:ok, %{blocked: [], digest: digest}} = EnvironmentMove.plan(world.environment_id, world.to.id)
    {:ok, move} = EnvironmentMove.start(world.environment_id, world.to.id, %{confirmed: digest, by: "tony"})
    move
  end

  defp merge!(world, manifest, title) do
    DeployWorld.commit!(world.upstream, manifest, title)
    :ok = RepoClone.fetch_newest(Path.join(world.root, "clone"), "main")
  end

  defp view do
    [view] = Infrastructure.environments(:all)
    Payload.environment(view)
  end

  defp manifest(host), do: elem(Infrastructure.manifest_for_host(host.id), 1)
  defp later(seconds), do: DateTime.add(DateTime.utc_now(), seconds)
  defp tunnel(host), do: Store.read(fn -> Store.get(Host, host.id) end).tunnel["id"] <> ".cfargotunnel.com"
  defp events, do: for(%{type: "infrastructure.move_" <> type} = event <- Infrastructure.events(), do: {type, event.payload[:stage]})

  defp refused(result), do: assert({:error, {:cannot_move, [sentence | _more]}} = result) && sentence

  # The whole way

  test "a plan says what will happen and changes nothing", world do
    before = {manifest(world.host), manifest(world.to), DeployWorld.outside(world).records}
    {:ok, []} = CommandStream.connect(world.host.id, nil) |> then(fn {:ok, _waiting} -> {:ok, []} end)
    asked = Task.async(fn -> EnvironmentMove.plan(world.environment_id, world.to.id) end)
    assert_receive {CommandStream, :command, %{type: "host.read_projects", sizes: true, projects: ["shop-production"], request_id: request_id}}, 5_000
    containers = [%{"service" => "postgres", "data_bytes" => 80 * 1024 * 1024}, %{"service" => "redis"}]
    :ok = HostReading.answer(world.host.id, request_id, %{"projects" => [%{"name" => "shop-production", "containers" => containers}]})

    assert {:ok, %{from: "pc", to: "sites-1", blocked: [], saving_off_seconds: 100, data: data, steps: steps}} = Task.await(asked)
    assert data == [%{service: "postgres", bytes: 80 * 1024 * 1024}, %{service: "redis", bytes: nil}]

    assert steps == [
             "Get sites-1 ready",
             "Stop the site and show a maintenance page",
             "Copy the data from pc",
             "Check the copy and start the site on sites-1",
             "Send visitors to sites-1",
             "Check that the site answers",
             "Allow changes again"
           ]

    assert {manifest(world.host), manifest(world.to), DeployWorld.outside(world).records} == before
    assert EnvironmentMove.unfinished() == []
    CommandStream.disconnect(world.host.id)
  end

  test "a site moves with its data: beside, saving off, copied, checked, switched, saving on; the old data is stopped and kept", world do
    move = start!(world)
    assert %{state: "running", stage: "start_beside", started_by: "tony", data: %{"from" => "shop-production", "to" => "shop-production", "services" => ["postgres", "redis"]}} = move
    # Asked again, it is the same one.
    assert {:ok, %{id: same}} = EnvironmentMove.start(world.environment_id, world.to.id, %{confirmed: "whatever", by: nil})
    assert same == move.id

    # On the new host: the data, and the version held. The old one is as it was.
    advance()
    given = manifest(world.to)
    assert "shop-production" in Enum.map(given.projects, & &1["name"])
    assert [%{"hold" => true, "data" => "shop-production"} = version] = given.deploys
    refute is_map_key(version, "migration")
    assert [%{"state" => "read_only", "project" => "shop-production", "services" => ["postgres", "redis"]}] = given.site_data
    assert Map.get(manifest(world.host), :site_data) == nil
    assert %{"status" => "applying", "move" => %{"saving" => true, "can_stop" => true, "steps" => [%{"state" => "current"} | _rest]}} = view()

    # The maintenance page first, beside the site, which runs and saves as it did.
    until!(world, move.id, "stop_writes")
    assert pages(world.host) == ["shop-production-maintenance"]
    assert Map.get(manifest(world.host), :site_data) == nil
    assert [serving] = manifest(world.host).deploys
    refute is_map_key(serving, "idle")
    assert %{"saving" => true, "saving_off_at" => nil} = view()["move"]

    # Once the page answers, the site stops, every service of it, and only then is its data read.
    round!(world, move.id, "stop_writes")
    assert [%{"idle" => idle}] = manifest(world.host).deploys
    assert Enum.sort(idle) == Enum.sort(for(service <- ["site", "api"], do: Compose.app_service(service, world.live.id)))
    assert [%{"state" => "read_only"}] = manifest(world.host).site_data
    assert %{"saving" => false, "saving_off_at" => off} = view()["move"]
    assert is_binary(off)

    until!(world, move.id, "copy")
    round!(world, move.id, "copy")
    assert List.last(answers(world)) == :maintenance
    until!(world, move.id, "check")
    pass!(world, world.to)
    advance(DateTime.utc_now(), "check")
    assert [released] = manifest(world.to).deploys
    refute is_map_key(released, "hold")
    assert DeployWorld.records(world) == %{@hostname => tunnel(world.host)}

    until!(world, move.id, "switch")
    until!(world, move.id, "check_public")
    assert DeployWorld.records(world) == %{@hostname => tunnel(world.to)}
    # It answers from the new host, where nothing is saved yet, and still is not the live version.
    assert view()["live"]["id"] == world.live.id

    until!(world, move.id, "allow_writes")
    assert [%{"state" => "stopped"}] = manifest(world.host).site_data
    assert [%{"state" => "writable"}] = manifest(world.to).site_data
    assert manifest(world.host).deploys == []
    assert pages(world.host) == []
    # A visitor of the old host had the site, then the maintenance page, and never nothing.
    assert answers(world) |> Enum.dedup() == [:site, :maintenance]

    assert %{state: "done", old_copy: "kept"} = until!(world, move.id, nil)
    assert %{"host_id" => host_id, "status" => "live", "live" => %{"id" => live_id}, "move" => shown} = view()
    assert {host_id, live_id} == {world.to.id, move.deploy_id}
    assert %{"state" => "done", "saving" => true, "can_stop" => false, "old_copy" => "kept"} = shown
    assert Enum.all?(shown["steps"], &(&1["state"] == "done"))
    assert is_integer(shown["saving_off_seconds"])
    # Nothing is said to the new host any more; the old one keeps its data stopped.
    assert Map.get(manifest(world.to), :site_data) == nil
    assert [%{"state" => "stopped"}] = manifest(world.host).site_data

    assert events() |> Enum.map(&elem(&1, 0)) |> Enum.uniq() == ["started", "step", "finished"]
    # The next deploy is on the new host, and a save keeps it there.
    assert refused(EnvironmentMove.plan(world.environment_id, world.to.id)) == "The site is on that host already."
    next = DeployWorld.start!(world)
    assert next.host_id == world.to.id
  end

  test "the services no visitor waits for are idle on both hosts while the site can't save", world do
    manifest = DeployWorld.manifest() |> String.replace("    api: {", "    worker: {image: ghcr.io/acme/shop-worker, port: 3002, needs: [postgres, redis]}\n    api: {")
    merge!(world, manifest, "A worker")
    DeployWorld.save!(world, %{services: %{"site" => %{}, "api" => %{}, "worker" => %{}, "postgres" => %{}, "redis" => %{}}})
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    pass!(world, world.host)

    idle = fn host -> for(deploy <- manifest(host).deploys, do: deploy["idle"]) end
    move = start!(world)
    advance()
    assert idle.(world.host) == [nil]
    assert [["worker-" <> _]] = idle.(world.to)
    # As the agent's own tests decode it.
    contract = "../../support/fixtures/host_agent/move.json" |> Path.expand(__DIR__) |> File.read!() |> Jason.decode!()
    assert [%{"idle" => [idle_there]} = held] = manifest(world.to).deploys
    assert %{Map.take(held, ["hold", "idle"]) | "idle" => [String.replace(idle_there, ~r/[^-]+$/, "contract00")]} == contract["deploy"]
    assert Enum.map(manifest(world.to).site_data, &%{&1 | "id" => "mov_contract"}) == contract["site_data"]
    assert %{"moves_sites" => true, "site_data" => [%{"id" => "mov_contract", "state" => "read_only"}]} = DeployWorld.report!(world.to, contract["report"]).last_report
    assert manifest(world.host).pull_ahead == contract["pull_ahead"]

    until!(world, move.id, "stop_writes")
    worker = Compose.app_service("worker", live.id)
    assert idle.(world.host) == [[worker]]
    # The maintenance page, as the agent's own tests decode it.
    [page] = for %{"name" => "shop-production-maintenance"} = page <- manifest(world.host).projects, do: Map.take(page, ~w(name services files secrets))
    assert page |> Jason.encode!() |> String.replace(Compose.app_service("site", live.id), "site-contract00") |> Jason.decode!() == contract["maintenance"]
    # Once the maintenance page answers, every one is.
    round!(world, move.id, "stop_writes")
    assert [all] = idle.(world.host)
    assert Enum.sort(all) == Enum.sort(for(service <- ["site", "api", "worker"], do: Compose.app_service(service, live.id)))
    until!(world, move.id, "allow_writes")
    assert idle.(world.to) == [nil]
  end

  test "a site with no data moves without a moment its saving is off", world do
    # The data of a version that is live stays on, so the site is one that never had any.
    merge!(world, String.replace(DeployWorld.manifest(), "needs: [postgres, redis]", "needs: []"), "No data")
    world = DeployWorld.another_site!(world, "other")
    DeployWorld.finish!(world, DeployWorld.start!(world))
    pass!(world, world.host)

    assert {:ok, %{saving_off_seconds: 0, data: [], steps: [_ready, "Start the site on sites-1", _send, _answers, "Stop the old version"]}} = EnvironmentMove.plan(world.environment_id, world.to.id)
    move = start!(world)
    assert %{state: "done", saving_off_at: nil, old_copy: nil, copy: nil} = until!(world, move.id, nil)
    assert DeployWorld.environment(world).host_id == world.to.id
  end

  test "an app with data and no address moves with no maintenance page and nothing to switch", world do
    merge!(world, String.replace(DeployWorld.manifest(), ~r/^ *public: site\n/m, ""), "No web app")
    DeployWorld.save_unchecked!(world, %{services: ["site"], addresses: %{}})
    live = DeployWorld.start!(world)
    assert DeployWorld.advance(live) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(live, "started")]})
    DeployWorld.advance(live)
    assert %{state: "live", address: nil} = DeployWorld.deploy(live.id)
    pass!(world, world.host)

    move = start!(world)
    until!(world, move.id, "copy")
    # It is stopped while its data is copied, as any other.
    assert pages(world.host) == []
    assert [%{"idle" => [_one | _more]}] = manifest(world.host).deploys
    assert [%{"state" => "read_only"}] = manifest(world.host).site_data
    until!(world, move.id, "switch")
    assert %{stage: "ready", address: nil} = DeployWorld.deploy(move.deploy_id)

    assert %{state: "done", old_copy: "kept"} = until!(world, move.id, nil)
    assert DeployWorld.environment(world).host_id == world.to.id
    assert [%{"state" => "stopped"}] = manifest(world.host).site_data
  end

  test "data a person started by hand is left on its host, stopped, and the new host has Symphony's own", world do
    by_hand = %{"project" => "shop-by-hand", "folder" => "/opt/shop/data", "services" => ["postgres", "redis"], "memory_mb" => 100}

    {:ok, _environment, []} =
      Store.write(fn -> with({:ok, environment} <- Store.update(Environment, world.environment_id, %{adopted_data: by_hand}, DateTime.utc_now()), do: {:ok, environment, []}) end)

    move = start!(world)
    advance()
    assert manifest(world.to).adopted == []
    assert "shop-production" in Enum.map(manifest(world.to).projects, & &1["name"])
    until!(world, move.id, "allow_writes")
    assert [%{"project" => "shop-by-hand", "state" => "stopped"}] = manifest(world.host).site_data
    until!(world, move.id, nil)
    assert DeployWorld.environment(world).adopted_data == nil
  end

  # What goes wrong

  for stage <- @stages do
    test "a move that is stopped at #{stage} gives the old site its writes and its address back", world do
      move = start!(world)
      until!(world, move.id, unquote(stage))
      :ok = EnvironmentMove.undo(move.id, "Tony")
      assert %{state: "failed", cause: "Tony stopped the move."} = until!(world, move.id, nil)
      for _round <- 1..3, do: round!(world, move.id)

      assert Agent.get(world.data, & &1)[world.host.id] == :writable
      assert DeployWorld.records(world) == %{@hostname => tunnel(world.host)}
      assert %{"host_id" => host_id, "status" => "failed", "cause" => "Tony stopped the move." <> _, "live" => %{"id" => live_id}, "move" => %{"saving" => true}} = view()
      assert {host_id, live_id} == {world.host.id, world.live.id}
      # Nothing of it is left to run on the new host, and nothing is said of the data any more.
      assert manifest(world.to).deploys == []
      assert Map.get(manifest(world.host), :site_data) == nil
      assert [%{"project" => _app} = serving] = manifest(world.host).deploys
      refute is_map_key(serving, "idle")
      # The old site is as it was: its services run, the address reaches them, and the maintenance page is gone.
      assert pages(world.host) == []
      assert List.last(answers(world)) == :site
      refute :nothing in answers(world)
      # It can be tried again, and arrives.
      assert %{state: "done"} = until!(world, start!(world).id, nil)
    end

    test "Symphony killed at #{stage} goes on, and only one side ever takes writes", world do
      move = start!(world)
      at = until!(world, move.id, unquote(stage))
      held = manifest(world.host)
      # All that is in memory: the copy. What the hosts are given is made from the rows alone.
      if at.copy, do: kill_copy(at.copy["id"])
      assert manifest(world.host).id == held.id
      assert %{state: "done"} = until!(world, move.id, nil)
      assert view()["host_id"] == world.to.id
    end
  end

  defp kill_copy(id) do
    with [{pid, _value}] <- Registry.lookup(Carriers.Registry, id) do
      ref = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    end
  end

  test "once the site is on the new host there is no way back by itself", world do
    move = start!(world)
    until!(world, move.id, "allow_writes")
    assert refused(EnvironmentMove.undo(move.id, "Tony")) =~ "The site is on its new host already"
    DeployWorld.change(world, &%{&1 | down: true})
    assert %{state: "done"} = until!(world, move.id, nil)
    assert refused(EnvironmentMove.undo(move.id, nil)) == "The move has ended."
    assert EnvironmentMove.undo("mov_none", nil) == {:error, {:not_found, "mov_none"}}
  end

  test "a person who stops the move as it is settled is heard or refused, never half", world do
    move = start!(world)
    until!(world, move.id, "check_public")
    for _answer <- 1..4, do: for(deploy <- Deploys.unfinished(), do: DeployWorld.advance(deploy))
    # Its version is ready: the next thing the runner does is settle it.
    assert %{stage: "ready"} = DeployWorld.deploy(move.deploy_id)
    :ok = EnvironmentMove.undo(move.id, nil)
    until!(world, move.id, nil)
    assert %{state: "failed", cause: "A person stopped the move."} = move(move.id)
    assert view()["host_id"] == world.host.id
  end

  test "a copy that fails or differs ends the move, with why", world do
    move = start!(world)
    until!(world, move.id, "copy")
    advance()
    %{copy: %{"id" => id}} = move(move.id)
    :ok = DataCopy.finish(id, world.to.id, {:error, "postgres: the database here already holds 2 tables"})
    assert %{state: "failed", cause: "The data could not be copied: postgres: the database here already holds 2 tables"} = until!(world, move.id, nil)

    move = start!(world)
    until!(world, move.id, "copy")
    advance()
    %{copy: %{"id" => id}} = move(move.id)
    :ok = DataCopy.finish(id, world.host.id, {:ok, copied()})
    less = copied(%{@counts | "postgres" => %{"public.notes" => 2}}) |> put_in(["redis", "sha256"], "another")
    # An end the move's record can't take is read from the copy while it lasts, and the log says why it was not kept.
    {:atomic, :ok} = :mnesia.change_table_access_mode(Move.table(), :read_only)
    on_exit(fn -> :mnesia.change_table_access_mode(Move.table(), :read_write) end)
    log = capture_log(fn -> :ok = DataCopy.finish(id, world.to.id, {:ok, less}) end)
    {:atomic, :ok} = :mnesia.change_table_access_mode(Move.table(), :read_write)
    assert log =~ "The end of copy #{id} could not be kept on move #{move.id}"

    assert %{state: "failed", cause: "The copy is not the same as the data: postgres public.notes has 2 of 3, redis came with another SHA-256."} =
             until!(world, move.id, nil)
  end

  test "a copy goes on for as long as it takes, and a switch waits for the new host's connection to Cloudflare", world do
    move = start!(world)
    until!(world, move.id, "copy")
    advance()
    %{copy: copy} = move(move.id)
    advance(later(600))
    assert %{stage: "copy", copy: ^copy} = move(move.id)

    until!(world, move.id, "check")
    # The host keeps the copy from being written, then starts the version.
    pass!(world, world.to)
    advance(DateTime.utc_now(), "check")
    pass!(world, world.to)
    for deploy <- Deploys.unfinished(), do: Deploys.advance(deploy.id, DateTime.utc_now())
    for _try <- 1..2, do: EnvironmentMove.advance(move.id, DateTime.utc_now())
    assert %{stage: "switch"} = move(move.id)
    assert DeployWorld.records(world) == %{@hostname => tunnel(world.host)}
    until!(world, move.id, nil)
  end

  test "a site the release before deployed with no address is given one before it moves", world do
    revision = DeployWorld.save_unchecked!(world, %{services: ["site", "api", "postgres", "redis"], addresses: %{}})
    {:ok, _deploy, []} = Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, world.live.id, %{revision_id: revision.id, address: nil}, DateTime.utc_now()), do: {:ok, deploy, []}) end)
    assert {:ok, %{blocked: ["site has no address: set one."]}} = EnvironmentMove.plan(world.environment_id, world.to.id)
  end

  test "what changed while the move was being read refuses it", world do
    {:ok, %{digest: digest}} = EnvironmentMove.plan(world.environment_id, world.to.id)
    change = fn entity, id, fields -> {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(entity, id, fields, DateTime.utc_now()), do: {:ok, row, []}) end) end
    start = fn -> EnvironmentMove.start(world.environment_id, world.to.id, %{confirmed: digest, by: nil}) end
    meanwhile = fn change -> DeployWorld.change(world, &Map.put(&1, :before, {"/zones", change})) end

    meanwhile.(fn -> change.(Deploy, world.live.id, %{state: "replaced"}) end)
    assert refused(start.()) == "shop production is not live: deploy it first."

    change.(Deploy, world.live.id, %{state: "live"})
    again = world.live |> Map.drop([:id]) |> Map.put(:created_at, DateTime.to_iso8601(later(1)))

    meanwhile.(fn ->
      {:ok, _deploy, []} =
        Store.write(fn ->
          deploy = Entity.new(Deploy, again, later(1))
          with :ok <- Store.insert(Deploy, deploy), do: {:ok, deploy, []}
        end)
    end)

    assert refused(start.()) == "What is there changed since it was read: read it again."
    assert EnvironmentMove.unfinished() == []
  end

  test "a move whose old host is gone still shows", world do
    move = start!(world)
    until!(world, move.id, nil)
    {:atomic, :ok} = :mnesia.transaction(fn -> :mnesia.delete({Host.table(), world.host.id}) end)
    assert view()["move"]["from"] == "a host that is gone"
  end

  test "a copy's end is kept on the move: one read after its process is gone is not copied again", world do
    # The move is not moved on before the copy's process ends: it reads the copy's end all the same.
    move = start!(world)
    until!(world, move.id, "copy")
    advance()
    %{copy: %{"id" => id}} = move(move.id)
    :ok = DataCopy.finish(id, world.to.id, {:error, "postgres: the disk is full"})
    kill_copy(id)
    advance()
    assert %{state: "failed", cause: "The data could not be copied: postgres: the disk is full"} = move(move.id)
    until!(world, move.id, nil)

    move = start!(world)
    until!(world, move.id, "copy")
    advance()
    %{copy: %{"id" => id}} = move(move.id)
    :ok = DataCopy.finish(id, world.host.id, {:ok, copied()})
    :ok = DataCopy.finish(id, world.to.id, {:ok, copied()})
    kill_copy(id)
    advance()
    assert %{state: "running", copy: %{"id" => ^id, "tries" => 1, "sent" => %{"postgres" => _sent}}} = move = move(move.id)
    refute move.stage == "copy"

    # A copy the move no longer waits for changes nothing.
    assert EnvironmentMove.copy_ended(move.id, id, {:failed, "late"}) == :ok
    refute Map.has_key?(move(move.id).copy, "failed")
  end

  test "a copy that Symphony's restarts keep ending is given up", world do
    move = start!(world)
    until!(world, move.id, "copy")

    for _restart <- 1..5 do
      advance()
      kill_copy(move(move.id).copy["id"])
    end

    advance()
    assert %{state: "failed", cause: "The data could not be copied: Symphony restarted 5 times while it was."} = move(move.id)
  end

  test "a host that can't do its part for five minutes ends the move with its words", world do
    move = start!(world)
    advance()
    pass!(world, world.to, %{site_data: %{"state" => "failed", "error" => "postgres does not run"}})
    advance()
    assert %{stage: "start_beside"} = move(move.id)
    advance(later(301))
    assert %{state: "failed", cause: "sites-1 could not start the data: postgres does not run"} = move(move.id)
    # Its saving was never off.
    advance()
    assert %{stage: nil, saving_on_at: nil} = move(move.id)

    move = start!(world)
    until!(world, move.id, "stop_writes")
    round!(world, move.id, "stop_writes")
    pass!(world, world.host, %{site_data: %{"state" => "failed", "error" => "worker still runs"}})
    advance(later(301))
    assert %{state: "failed", stage: "undo", cause: "pc could not stop the site: worker still runs"} = move(move.id)
    # The old site is said to save again only once its host says so.
    advance()
    assert %{"saving" => false} = view()["move"]
    assert refused(EnvironmentMove.plan(world.environment_id, world.to.id)) == "shop production is moving to sites-1: wait for it to end."
    assert %{stage: nil} = until!(world, move.id, nil)
  end

  test "the site stops only once its maintenance page answers: a page that never does ends the move, the site untouched", world do
    move = start!(world)
    until!(world, move.id, "stop_writes")
    for _round <- 1..2, do: pass!(world, world.host, %{maintenance: "unhealthy"})
    advance()
    assert %{stage: "stop_writes", saving_off_at: nil} = move(move.id)
    assert [serving] = manifest(world.host).deploys
    refute is_map_key(serving, "idle")

    pass!(world, world.host, %{maintenance: "unhealthy"})
    advance(later(301))
    assert %{state: "failed", cause: "pc could not start the maintenance page: it is unhealthy", saving_off_at: nil} = move(move.id)
    assert %{stage: nil, saving_on_at: nil} = until!(world, move.id, nil)
    assert pages(world.host) == []
    assert answers(world) |> Enum.uniq() == [:site]

    move = start!(world)
    until!(world, move.id, "stop_writes")
    pass!(world, world.host, %{maintenance: :missing})
    advance(later(301))
    assert %{state: "failed", cause: "pc could not start the maintenance page: it did not start"} = move(move.id)
  end

  test "a move fails for lateness only on what a host said since Symphony started, not on a report from before its downtime", world do
    move = start!(world)
    until!(world, move.id, "stop_writes")
    pass!(world, world.host, %{maintenance: "unhealthy"})
    # Symphony was down longer than the time a host is given: the last report it has was read before it started.
    {:ok, _host, []} =
      Store.write(fn ->
        {:ok, host} = Store.update(Host, world.host.id, %{last_reported_at: "2000-01-01T00:00:00Z"}, DateTime.utc_now())
        {:ok, host, []}
      end)

    advance(later(301))
    assert %{state: "running", stage: "stop_writes"} = move(move.id)

    pass!(world, world.host, %{maintenance: "unhealthy"})
    advance(later(302))
    assert %{state: "failed", cause: "pc could not start the maintenance page: it is unhealthy"} = move(move.id)
  end

  test "the page's image is pulled ahead on the old host, and a page that can't start says the host's own words", world do
    move = start!(world)
    advance()
    assert %{stage: "start_beside"} = move(move.id)
    assert manifest(world.host).pull_ahead == [Compose.maintenance_image()]
    assert Map.get(manifest(world.to), :pull_ahead) == nil

    until!(world, move.id, "stop_writes")
    refused = "docker compose up: exit status 1: toomanyrequests: You have reached your pull rate limit"
    report = %{"status" => "failed", "error" => "symphony_edge: docker compose up: exit status 1\nshop-production-maintenance: " <> refused}
    pass!(world, world.host, %{maintenance: :missing, report: report})
    advance(later(301))
    assert %{state: "failed", cause: "pc could not start the maintenance page: " <> ^refused} = move(move.id)
    assert %{stage: nil} = until!(world, move.id, nil)
    assert Map.get(manifest(world.host), :pull_ahead) == nil
  end

  test "the maintenance page is watched while it stands in for the site: one unhealthy or gone is started again, and that is said", world do
    started = fn ->
      %{"files" => %{"compose.yml" => compose}} = Enum.find(manifest(world.host).projects, &(&1["name"] == "shop-production-maintenance"))
      Jason.decode!(compose)["services"]["maintenance"]["labels"]["symphony.started"]
    end

    said = fn -> for %{type: "infrastructure.move_step", payload: %{maintenance_restarted: sentence}} <- Infrastructure.events(), do: sentence end
    move = start!(world)
    until!(world, move.id, "copy")
    assert started.() == nil

    pass!(world, world.host, %{maintenance: "unhealthy"})
    advance()
    assert started.() == "1"
    assert said.() == ["The maintenance page on pc was unhealthy: Symphony started it again."]

    # One that is starting again is left to start; one still down is started again only a minute on.
    pass!(world, world.host, %{maintenance: "starting"})
    advance()
    pass!(world, world.host, %{maintenance: :missing})
    advance()
    assert started.() == "1"
    advance(later(61))
    assert started.() == "2"
    assert List.last(said.()) == "The maintenance page on pc was gone: Symphony started it again."
  end

  test "a move stopped while the site is held brings it back as it was: its services first, then the page goes", world do
    move = start!(world)
    until!(world, move.id, "copy")
    :ok = EnvironmentMove.undo(move.id, "Tony")
    advance()
    assert %{state: "failed", stage: "undo"} = move(move.id)

    # Its services start again; until they are healthy the page stays, and still answers.
    for _round <- 1..2 do
      pass!(world, world.host, %{app: "starting"})
      advance()
    end

    assert %{stage: "undo", saving_on_at: nil} = move(move.id)
    assert pages(world.host) == ["shop-production-maintenance"]
    assert [serving] = manifest(world.host).deploys
    refute is_map_key(serving, "idle")
    assert List.last(answers(world)) == :maintenance

    pass!(world, world.host)
    advance()
    assert %{stage: nil, saving_on_at: on} = move(move.id)
    assert is_binary(on)
    pass!(world, world.host)
    assert pages(world.host) == []
    assert List.last(answers(world)) == :site
    refute :nothing in answers(world)
  end

  test "a site that does not come back after a move keeps its maintenance page, and says so, until it runs or a version replaces it", world do
    move = start!(world)
    until!(world, move.id, "copy")
    :ok = EnvironmentMove.undo(move.id, "Tony")
    advance()
    pass!(world, world.host, %{app: "unhealthy"})
    advance()
    assert %{stage: "undo", not_back: nil} = move(move.id)

    # Five minutes on, the page stays, and the move says what of the site does not run.
    advance(later(301))
    site = Compose.app_service("site", world.live.id)
    api = Compose.app_service("api", world.live.id)
    sentence = "The site did not come back on pc within 5 minutes: #{api} is unhealthy, #{site} is unhealthy."
    assert %{stage: "undo", not_back: ^sentence} = move(move.id)
    assert pages(world.host) == ["shop-production-maintenance"]
    # It is not moved again meanwhile: it has a move that still holds its page.
    assert refused(EnvironmentMove.plan(world.environment_id, world.to.id)) == "shop production is moving to sites-1: wait for it to end."
    assert [%{payload: %{not_back: ^sentence}}] = for(%{type: "infrastructure.move_step", payload: %{not_back: _said}} = event <- Infrastructure.events(), do: event)
    advance(later(400))
    assert length(for(%{type: "infrastructure.move_step", payload: %{not_back: _said}} = event <- Infrastructure.events(), do: event)) == 1

    # Once it runs, the page goes, and that is said as ever.
    pass!(world, world.host)
    advance(later(401))
    assert %{stage: nil} = move(move.id)
    assert %{type: "infrastructure.move_step", payload: last} = List.last(Infrastructure.events())
    refute is_map_key(last, :not_back)
    pass!(world, world.host)
    assert pages(world.host) == []

    # And a version a person deploys meanwhile takes its place: the page goes once it is live.
    move = start!(world)
    until!(world, move.id, "copy")
    :ok = EnvironmentMove.undo(move.id, "Tony")
    advance()
    pass!(world, world.host, %{app: "unhealthy"})
    advance(later(301))
    assert %{stage: "undo", not_back: "The site did not come back" <> _rest} = move(move.id)
    DeployWorld.finish!(world, DeployWorld.start!(world))
    pass!(world, world.host, %{app: "unhealthy"})
    advance()
    assert %{stage: nil} = move(move.id)
  end

  test "a failed move stops the copied data on the new host, and keeps asking until that host says it stopped", world do
    move = start!(world)
    until!(world, move.id, "check")
    pass!(world, world.to, %{deploy: "failed"})
    advance()
    # The old site comes back without a word from the new host.
    for _round <- 1..3, do: {pass!(world, world.host), advance()}
    assert %{state: "failed", stage: nil, new_copy: "stopping"} = move(move.id)

    # The version is gone from the new host, its data's project too, and what is left of it is to stop.
    assert %{deploys: [], site_data: [%{"id" => id, "project" => "shop-production", "state" => "stopped"}]} = manifest(world.to)
    assert id == move.id
    refute "shop-production" in Enum.map(manifest(world.to).projects, & &1["name"])

    pass!(world, world.to, %{site_data: %{"state" => "failed", "error" => "postgres: docker stop: exit status 1"}})
    assert %{new_copy: "stopping"} = move(move.id)
    assert [%{"state" => "stopped"}] = manifest(world.to).site_data
    pass!(world, world.to)
    assert %{new_copy: "stopped"} = move(move.id)
    assert (Map.get(manifest(world.to), :site_data) || []) == []
  end

  test "the version starts on the new host only once that host keeps its data from being written", world do
    contract = "../../support/fixtures/host_agent/move.json" |> Path.expand(__DIR__) |> File.read!() |> Jason.decode!() |> Map.fetch!("enforced")
    move = start!(world)
    until!(world, move.id, "copy")
    refute Enum.any?(manifest(world.to).site_data, &is_map_key(&1, "enforced"))
    until!(world, move.id, "check")
    assert Enum.map(manifest(world.to).site_data, &%{&1 | "id" => "mov_contract"}) == contract["site_data"]
    assert [%{"hold" => true}] = manifest(world.to).deploys

    # Read-only as the copy needed it is not enough, nor is a host that could not do it.
    pass!(world, world.to, %{site_data: %{"enforced" => false}})
    advance()
    assert [%{"hold" => true}] = manifest(world.to).deploys
    pass!(world, world.to, %{site_data: %{"state" => "failed", "error" => "postgres: exit status 1", "enforced" => false}})
    advance(later(301))
    assert %{state: "failed", cause: "sites-1 could not keep its copy of the data read-only: postgres: exit status 1"} = move(move.id)
    until!(world, move.id, nil)

    move = start!(world)
    until!(world, move.id, "check")
    pass!(world, world.to)
    advance()
    assert [released] = manifest(world.to).deploys
    refute is_map_key(released, "hold")

    for stage <- ["switch", "check_public"] do
      until!(world, move.id, stage)
      assert [%{"state" => "read_only", "enforced" => true}] = manifest(world.to).site_data
    end

    until!(world, move.id, "allow_writes")
    assert [%{"state" => "writable"} = writable] = manifest(world.to).site_data
    refute is_map_key(writable, "enforced")
  end

  test "a site moved again to the host whose copy was still to stop has its data there", world do
    move = start!(world)
    until!(world, move.id, "check")
    :ok = EnvironmentMove.undo(move.id, "Tony")
    for _round <- 1..3, do: {pass!(world, world.host), advance()}
    assert %{stage: nil, new_copy: "stopping"} = move(move.id)

    again = start!(world)
    assert %{new_copy: nil} = move(move.id)
    assert [%{"id" => id, "state" => "read_only"}] = manifest(world.to).site_data
    assert id == again.id
    assert %{state: "done"} = until!(world, again.id, nil)
  end

  # A row the release before wrote has none of the fields this one added.
  for stage <- ["stop_writes", "copy", "check"] do
    test "a move the release before kept at #{stage} goes on, and one that fails gives the site back", world do
      forget = fn id ->
        {:ok, _move, []} =
          Store.write(fn ->
            row = Map.drop(Store.get(Move, id), [:not_back, :maintenance_restarts, :maintenance_restarted_at, :new_copy])
            :ok = Store.delete(Move, id)
            :ok = Store.insert(Move, row)
            {:ok, row, []}
          end)
      end

      failing = start!(world)
      until!(world, failing.id, unquote(stage))
      forget.(failing.id)
      :ok = EnvironmentMove.undo(failing.id, "Tony")
      advance()
      forget.(failing.id)
      pass!(world, world.host, %{app: "unhealthy"})
      advance(later(301))
      for host <- [world.host, world.to], do: pass!(world, host)
      advance(later(302))
      assert %{state: "failed", stage: nil} = move(failing.id)

      moving = start!(world)
      until!(world, moving.id, unquote(stage))
      forget.(moving.id)
      assert %{state: "done"} = until!(world, moving.id, nil)
      # What an ended row of before says of a host is as it was.
      forget.(failing.id)
      assert (Map.get(manifest(world.to), :site_data) || []) == []
    end
  end

  test "a move the release before kept with its saving already off is held at once, and arrives", world do
    move = start!(world)
    until!(world, move.id, "stop_writes")
    # The release before wrote the moment saving went off as the stage began.
    began = move(move.id).stage_at
    {:ok, _move, []} = Store.write(fn -> with({:ok, move} <- Store.update(Move, move.id, %{saving_off_at: began}, DateTime.utc_now()), do: {:ok, move, []}) end)
    assert pages(world.host) == ["shop-production-maintenance"]
    assert [%{"idle" => [_one | _more]}] = manifest(world.host).deploys
    assert [%{"state" => "read_only"}] = manifest(world.host).site_data

    # Its old agent says the data is read-only, as the release before asked from the start: the site moves on only once
    # the host has read its services stopped since saving went off.
    pass!(world, world.host, %{report: %{"services_age_ms" => 600_000}})
    advance()
    assert %{stage: "stop_writes"} = move(move.id)
    pass!(world, world.host, %{runs_idle: true})
    advance()
    assert %{stage: "stop_writes"} = move(move.id)
    pass!(world, world.host)
    advance()
    assert %{stage: "copy"} = move(move.id)
    assert %{state: "done"} = until!(world, move.id, nil)
  end

  test "a version that does not start on the new host ends the move with its words", world do
    move = start!(world)
    until!(world, move.id, "check")
    pass!(world, world.to, %{deploy: "failed"})
    advance()
    assert %{state: "failed", cause: "sites-1 gave no reason."} = move(move.id)
    until!(world, move.id, nil)
    assert Agent.get(world.data, & &1)[world.host.id] == :writable
  end

  test "a site that does not answer on the new host goes back to the old one", world do
    move = start!(world)
    until!(world, move.id, "check_public")
    DeployWorld.change(world, &%{&1 | health: 500})
    for host <- [world.host, world.to], do: pass!(world, host)
    advance(later(700))
    DeployWorld.change(world, &%{&1 | health: 200})
    assert %{state: "failed", cause: cause} = until!(world, move.id, nil)
    assert cause =~ "does not answer the new version"
    for _round <- 1..2, do: round!(world, move.id)
    assert DeployWorld.records(world) == %{@hostname => tunnel(world.host)}
  end

  test "a site held by its move is not said to be down from outside: its maintenance page answers 503 on purpose", world do
    unanswered = fn -> (Map.get(DeployWorld.deploy(world.live.id), :address_check) || %{})["unanswered"] end
    # Without a move, a 503 for a minute is said.
    DeployWorld.change(world, &%{&1 | health: 503})
    for seconds <- [0, 61], do: :ok = AddressKeeper.keep(world.host.id, later(seconds))
    assert %{"sentence" => "shop.example.com answers 503 from outside."} = unanswered.()
    DeployWorld.change(world, &%{&1 | health: 200})
    :ok = AddressKeeper.keep(world.host.id, later(62))
    assert unanswered.() == nil

    move = start!(world)
    until!(world, move.id, "copy")
    DeployWorld.change(world, &%{&1 | health: 503})
    for seconds <- [0, 61, 121], do: :ok = AddressKeeper.keep(world.host.id, later(seconds))
    assert unanswered.() == nil
  end

  test "the old host's check of its addresses leaves the one that is moving alone", world do
    move = start!(world)
    until!(world, move.id, "check_public")
    :ok = AddressKeeper.keep(world.host.id, DateTime.utc_now())
    assert DeployWorld.records(world) == %{@hostname => tunnel(world.to)}
    until!(world, move.id, nil)
    :ok = AddressKeeper.keep(world.host.id, DateTime.utc_now())
    assert DeployWorld.records(world) == %{@hostname => tunnel(world.to)}
  end

  test "a site's files move with its database: both hosts must be able to, and files that differ end the move", world do
    merge!(world, DeployWorld.file_storage_manifest(), "With files")
    DeployWorld.finish!(world, DeployWorld.start!(world))
    for host <- [world.host, world.to], do: pass!(world, host)

    blocked = fn host, file_storage ->
      pass!(world, host, %{report: %{"file_storage" => file_storage}})
      {:ok, %{blocked: blocked}} = EnvironmentMove.plan(world.environment_id, world.to.id)
      pass!(world, host)
      blocked
    end

    assert ["The agent on pc is too old to run file storage" <> _] = blocked.(world.host, nil)
    assert blocked.(world.host, %{"ready" => false}) == ["pc can't run file storage: its agent did not say why."]
    # The host it leaves needs no more disk.
    assert blocked.(world.host, %{"ready" => true, "room_gb" => 0}) == []
    assert ["The agent on sites-1 is too old to run file storage" <> _] = blocked.(world.to, nil)
    assert ["sites-1 has 4 GB of disk to give, and the file storage needs 5 GB" <> _] = blocked.(world.to, %{"ready" => true, "room_gb" => 4})

    {:ok, _waiting} = CommandStream.connect(world.host.id, nil)
    asked = Task.async(fn -> EnvironmentMove.plan(world.environment_id, world.to.id) end)
    assert_receive {CommandStream, :command, %{type: "host.read_projects", request_id: request_id}}, 5_000
    containers = [%{"service" => "file-storage", "data_bytes" => 800 * 1024 * 1024}]
    :ok = HostReading.answer(world.host.id, request_id, %{"projects" => [%{"name" => "shop-production", "containers" => containers}]})
    # 90 seconds, and 800 MB at 8 MB a second.
    assert {:ok, %{saving_off_seconds: 190, data: [%{service: "file-storage", bytes: 838_860_800} | _rest]}} = Task.await(asked)
    CommandStream.disconnect(world.host.id)

    move = start!(world)
    advance()
    contract = "../../support/fixtures/host_agent/move.json" |> Path.expand(__DIR__) |> File.read!() |> Jason.decode!()
    assert Enum.map(manifest(world.to).site_data, &%{&1 | "id" => "mov_contract"}) == contract["file_storage"]["site_data"]

    until!(world, move.id, "copy")
    advance()
    %{copy: %{"id" => id}} = move(move.id)
    files = Map.put(@counts, "file-storage", %{"files" => 3, "bytes" => 9})
    :ok = DataCopy.finish(id, world.host.id, {:ok, copied(files)})
    :ok = DataCopy.finish(id, world.to.id, {:ok, copied(put_in(files, ["file-storage", "files"], 2))})
    assert %{state: "failed", cause: "The copy is not the same as the data: file-storage files has 2 of 3."} = until!(world, move.id, nil)
  end

  # What is refused

  test "what can't be moved is refused with why, and nothing else is done to a site that moves", world do
    assert EnvironmentMove.plan("env_none", world.to.id) == {:error, {:not_found, "env_none"}}
    assert refused(EnvironmentMove.plan(world.environment_id, "hst_none")) =~ "The host to move to is gone"
    assert refused(EnvironmentMove.start(world.environment_id, world.to.id, %{confirmed: "another", by: nil})) == "What is there changed since it was read: read it again."

    old = DeployWorld.host!("old-agent")
    assert {:ok, %{blocked: ["The agent on old-agent is too old to move a site" <> _], digest: "", steps: []}} = EnvironmentMove.plan(world.environment_id, old.id)
    assert refused(EnvironmentMove.start(world.environment_id, old.id, %{confirmed: "", by: nil})) =~ "The agent on old-agent is too old"

    other = DeployWorld.another_site!(world, "other")
    assert refused(EnvironmentMove.plan(other.environment_id, world.to.id)) == "shop other is not live: deploy it first."

    silent = DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.to_iso8601()
    {:ok, _host, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, old.id, %{last_reported_at: silent}, DateTime.utc_now()), do: {:ok, host, []}) end)
    assert {:ok, %{blocked: ["old-agent is offline" <> _]}} = EnvironmentMove.plan(world.environment_id, old.id)

    # A deploy of another site runs on the old host.
    running = DeployWorld.start!(other)
    assert refused(EnvironmentMove.plan(world.environment_id, world.to.id)) =~ "shop other is being deployed on this host"
    DeployWorld.finish!(other, running)
    pass!(world, world.host)

    _move = start!(world)
    assert {:error, {:deploy_running, "shop production is moving to sites-1: wait for it to end."}} = Deploys.plan(world.environment_id)
    assert {:error, {:environment_deployed, "shop production is moving to sites-1: wait for it to end."}} = world |> DeployWorld.draft("production") |> EnvironmentDraft.save("tony")
    assert {:error, {:deploy_running, "shop production is moving to sites-1: wait for it to end."}} = EnvironmentRemoval.start(world.environment_id, %{name: "production", by: "tony"})
    assert DeployWorld.environment(world)[:removal] == nil
  end

  test "a site being removed, or whose migrations are being undone, is not moved", world do
    change = fn entity, id, changes -> {:ok, _row, []} = Store.write(fn -> with({:ok, row} <- Store.update(entity, id, changes, DateTime.utc_now()), do: {:ok, row, []}) end) end
    change.(Deploy, world.live.id, %{stage: "undo_migrations", plan: Map.put(world.live.plan, "undo", %{"command" => ["down"]})})
    assert refused(EnvironmentMove.plan(world.environment_id, world.to.id)) == "The migrations of production are being undone."
    change.(Deploy, world.live.id, %{stage: world.live.stage, plan: world.live.plan})

    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, %{name: "production", by: "tony"})
    assert refused(EnvironmentMove.plan(world.environment_id, world.to.id)) == "production is being removed."
  end

  test "a site that moved is removed with the old copy of its data, and its moves go with it", world do
    move = start!(world)
    until!(world, move.id, nil)
    for host <- [world.host, world.to], do: pass!(world, host)
    {:ok, _environment} = EnvironmentRemoval.start(world.environment_id, %{name: "production", by: "tony"})
    remove!(world)
    assert DeployWorld.environment(world) == nil
    assert move(move.id) == nil
    for host <- [world.host, world.to], do: assert(%{deploys: [], removals: []} = manifest(host))
  end

  # A removal goes as far as it can; then each host says what its manifest has it remove is gone.
  defp remove!(world) do
    if EnvironmentRemoval.advance(world.environment_id, DateTime.utc_now()) != :ended do
      hosts_remove!(world)
      remove!(world)
    end
  end

  defp hosts_remove!(world) do
    for host <- [world.host, world.to] do
      assert manifest(host).removals == [] or Map.get(manifest(host), :site_data) in [nil, []], "what is removed is not also kept stopped"
      done = for %{"id" => id, "attempt" => attempt} <- manifest(host).removals, do: %{"id" => id, "attempt" => attempt, "state" => "done"}
      DeployWorld.report!(host, %{"removals" => done})
    end
  end

  test "a deploy asked for while a move starts is refused: the move was first", world do
    test = self()
    DeployWorld.change(world, &Map.put(&1, :before, {"ghcr.io", fn -> send(test, {:move, start!(world)}) end}))

    assert {:error, {:deploy_running, "shop production is moving to sites-1: wait for it to end."}} = Deploys.start(world.environment_id, %{commit: nil, by: "tony"})
    assert_received {:move, %{id: move_id}}
    assert move(move_id).state == "running"
  end

  test "a machine, a site by hand and a host of another saved are refused in words", world do
    {:ok, _host, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, world.to.id, %{kind: "machine"}, DateTime.utc_now()), do: {:ok, host, []}) end)
    assert refused(EnvironmentMove.plan(world.environment_id, world.to.id)) == "sites-1 is a machine: choose a VM on it."

    other = DeployWorld.host!("other")

    assert {:error, {:environment_deployed, "production runs on pc."}} = world |> DeployWorld.draft("production") |> Map.put(:host_id, other.id) |> EnvironmentDraft.save("tony")

    {:ok, _deploy, []} =
      Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, world.live.id, %{commit: nil}, DateTime.utc_now()), do: {:ok, deploy, []}) end)

    assert refused(EnvironmentMove.plan(world.environment_id, other.id)) == "The site was started by hand: deploy it once, then move it."
  end

  test "the old copy of the data goes only when a person confirms the site's name, and the site can then move back", world do
    move = start!(world)
    assert refused(EnvironmentMove.remove_old_copy(move.id, "shop production")) == "There is no old copy of its data to remove."
    until!(world, move.id, nil)
    for host <- [world.host, world.to], do: pass!(world, host)
    assert refused(EnvironmentMove.plan(world.environment_id, world.host.id)) =~ "pc still holds the site's data from before it moved on 20"

    assert refused(EnvironmentMove.remove_old_copy(move.id, "shop")) == "To remove the old copy of shop production's data, confirm it by that name."
    assert EnvironmentMove.remove_old_copy("mov_none", "shop production") == {:error, {:not_found, "mov_none"}}
    :ok = EnvironmentMove.remove_old_copy(move.id, "shop production")
    assert [%{"state" => "removed", "project" => "shop-production"}] = manifest(world.host).site_data
    assert Map.get(manifest(world.to), :site_data) == nil
    assert refused(EnvironmentMove.plan(world.environment_id, world.host.id)) =~ "remove that copy first"

    pass!(world, world.host)
    assert view()["move"]["old_copy"] == "removed"
    assert Map.get(manifest(world.host), :site_data) == nil
    assert {:ok, %{blocked: []}} = EnvironmentMove.plan(world.environment_id, world.host.id)
  end

  test "a manifest of a host with no move is the one it was", world do
    assert %{id: id} = first = manifest(world.host)
    refute Map.get(first, :site_data)
    assert manifest(world.host).id == id
  end
end
