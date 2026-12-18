defmodule SymphonyElixir.Infrastructure.AddressRandomOrderTest do
  # Deploys, checks, Cloudflare's lost, late and refused writes and Symphony's own ends in an order drawn from a seed:
  # at no moment is an address on a version its host was told to take down, and left alone it ends where it belongs.
  # SYMPHONY_RANDOM_ORDERS=<count> or =<first>..<last> runs more of them, or those.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{AddressKeeper, Deploys, Store}

  @rules "/accounts/a1/cfd_tunnel/tun1/configurations"
  @records "/zones/z1/dns_records"
  @steps 60
  @events ~w(lose lose lose lose refuse accept land land land down up up deploy deploy deploy move)a ++
            ~w(edit edit long_late long_late)a
  # How long a write without an answer may still be done: two minutes, less the moves between two looks at it.
  @late_seconds 100

  # 2 and 11 fail when a version is taken down without waiting for a late write.
  @seeds (case String.split(System.get_env("SYMPHONY_RANDOM_ORDERS", ""), "..") do
            [""] -> [1, 2, 3, 4, 5, 6, 11]
            [count] -> 1..String.to_integer(count)
            [first, last] -> String.to_integer(first)..String.to_integer(last)
          end)

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  for seed <- @seeds do
    @tag seed: seed
    test "in the order of seed #{seed}", %{seed: seed} = world do
      :rand.seed(:exsss, {seed, seed, seed})
      DeployWorld.finish!(world, DeployWorld.start!(world))
      state = Enum.reduce(1..@steps, %{world: world, second: 0, late_since: nil, sent: [], done: []}, &step/2)
      settle(state)
    end
  end

  defp step(_number, state) do
    state = %{state | second: state.second + Enum.random([5, 5, 5, 15, 30])} |> land_in_time()
    event = Enum.random(@events)
    state = %{state | done: ["#{state.second} s: #{event}" | state.done]}
    moved = happen(event, state)
    report(state.world)
    # Before anything puts it right: what a visitor meets. A write done long after the two minutes is the check's.
    if moved != :put_back_by_the_check, do: sees(state, "it")
    state = move_all(state)
    %{state | sent: Enum.uniq([DeployWorld.outside(state.world).ingress["tun1"] | state.sent])}
  end

  # What its late writes are done at the latest.
  defp land_in_time(state) do
    if state.late_since != nil and state.second - state.late_since > @late_seconds do
      DeployWorld.land!(state.world)
      sees(state, "the late writes' last moment")
      %{state | late_since: nil}
    else
      state
    end
  end

  defp happen(:lose, %{world: world}) do
    {method, path} = write(world)
    outcome = Enum.random([:applied, :never, :late])
    DeployWorld.lose(world, method, path, Enum.random([outcome, {503, outcome}, {:unreadable, outcome}, {:killed, outcome}]))
  end

  defp happen(:refuse, %{world: world}), do: with({method, path} <- write(world), do: DeployWorld.refuse(world, method, path, 403))
  defp happen(:accept, %{world: world}), do: DeployWorld.change(world, &%{&1 | refuse: %{}})
  defp happen(:land, %{world: world}), do: DeployWorld.land!(world)
  defp happen(:down, %{world: world}), do: DeployWorld.change(world, &%{&1 | down: true})
  defp happen(:up, %{world: world}), do: DeployWorld.change(world, &%{&1 | down: false})

  defp happen(:deploy, %{world: world}) do
    name = Enum.random(~w(shop new))
    DeployWorld.save!(world, %{domain: %{"name" => name <> ".example.com", "domain_provider_account_id" => world.account.id}})
    DeployWorld.commit!(world.upstream, "Another version")
    _started_or_refused = Deploys.start(world.environment_id, %{commit: nil, by: nil})
  end

  # A person has the address sent elsewhere.
  defp happen(:edit, %{world: world}) do
    theirs = fn rules -> Enum.map(rules, &if(String.starts_with?(&1["service"], "http://"), do: %{&1 | "service" => "http://theirs:80"}, else: &1)) end
    DeployWorld.change(world, &update_in(&1, [:ingress, "tun1"], theirs))
  end

  # Rules of any time before, once no deploy holds its version for them, and Cloudflare takes what is written.
  defp happen(:long_late, %{world: world, sent: [_one | _more] = sent}) do
    if Deploys.unfinished() == [] do
      DeployWorld.change(world, &%{put_in(&1, [:ingress, "tun1"], Enum.random(sent)) | refuse: %{}, lose: %{}})
      :put_back_by_the_check
    end
  end

  defp happen(:long_late, _nothing_sent), do: :ok
  defp happen(:move, _state), do: :ok

  # The host starts what it was given.
  defp report(world), do: for(%{stage: "host"} = deploy <- running(world), do: DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]}))

  defp write(world) do
    records = Map.keys(DeployWorld.outside(world).records)
    Enum.random(List.duplicate({"PUT", @rules}, 5) ++ [{"POST", @records}] ++ for(id <- records, method <- ~w(PATCH DELETE), do: {method, "#{@records}/#{id}"}))
  end

  # As the runner: each deploy that has something to do, then a check of the host.
  defp move_all(%{world: world} = state) do
    now = DateTime.add(DateTime.utc_now(), state.second)

    for deploy <- Store.read(fn -> Deploys.of_environment(world.environment_id) end), unfinished?(deploy.id) do
      moved = survive(fn -> DeployWorld.advance(deploy, now) end)
      sees(state, "moving #{deploy.id}: #{inspect(moved)}")
    end

    survive(fn -> AddressKeeper.keep(world.host.id, now) end)
    sees(state, "the check")

    case {DeployWorld.outside(world).late, state.late_since} do
      {[], _since} -> %{state | late_since: nil}
      {_some, nil} -> %{state | late_since: state.second}
      {_some, _since} -> state
    end
  end

  defp survive(move) do
    move.()
  catch
    :exit, :killed -> :killed
    :exit, reason -> flunk("#{Exception.format_exit(reason)}\n#{SymphonyElixir.AppFailures.said()}")
  end

  defp unfinished?(id), do: Enum.any?(Deploys.unfinished(), &(&1.id == id))
  defp running(world), do: Enum.filter(Store.read(fn -> Deploys.of_environment(world.environment_id) end), &(&1.state == "running"))

  # Every address that has a record is sent to a version that its host keeps up.
  defp sees(%{world: world} = state, what) do
    {:ok, %{deploys: deploys}} = Infrastructure.manifest_for_host(world.host.id)
    up = for %{"id" => id} <- deploys, do: DeployWorld.deploy(id).plan["public"]["upstream"]
    gone = for {hostname, service} <- sent(world), service not in ["http://theirs:80" | up], do: "#{hostname} to #{service}"
    assert gone == [], "after #{what}, sent to a version that is down: #{inspect(gone)}\n#{state.done |> Enum.reverse() |> Enum.join("\n")}"
  end

  defp sent(world) do
    records = DeployWorld.records(world)
    rules = DeployWorld.outside(world).ingress["tun1"]
    for %{"hostname" => name, "service" => "http://" <> _ = service} <- rules, is_map_key(records, name), do: {name, service}
  end

  # Cloudflare and the host are well again: everything ends, and the address is on the live version alone.
  defp settle(%{world: world} = state) do
    DeployWorld.land!(world)
    DeployWorld.change(world, &%{&1 | refuse: %{}, lose: %{}, down: false})

    for seconds <- 5..3600//60 do
      report(world)
      move_all(%{state | second: state.second + seconds, done: ["left alone" | state.done]})
    end

    assert Enum.map(Deploys.unfinished(), &Map.take(&1, [:id, :state, :stage, :trouble, :cause, :retry, :cleanup, :address])) == [], state.done |> Enum.reverse() |> Enum.join("\n")
    live = Enum.find(Store.read(fn -> Deploys.of_environment(world.environment_id) end), &(&1.state == "live"))
    assert sent(world) == [{live.address["hostname"], live.plan["public"]["upstream"]}]
    assert DeployWorld.records(world) == %{live.address["hostname"] => "tun1.cfargotunnel.com"}
    assert {:ok, %{deploys: [%{"id" => id}]}} = Infrastructure.manifest_for_host(world.host.id)
    assert id == live.id
  end
end
