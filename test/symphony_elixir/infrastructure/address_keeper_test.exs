defmodule SymphonyElixir.Infrastructure.AddressKeeperTest do
  # What Symphony does with an address once its deploy ended: Cloudflare has something else than it set, or the
  # address does not answer.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{AddressKeeper, Deploy, Deploys, Host, Store}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault

  @hostname DeployWorld.hostname()
  @rules "/accounts/a1/cfd_tunnel/tun1/configurations"
  @records "/zones/z1/dns_records"
  @catch_all %{"service" => "http_status:404"}

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  defp later(seconds), do: DateTime.add(DateTime.utc_now(), seconds)
  defp check(world, seconds), do: AddressKeeper.keep(world.host.id, later(seconds))
  defp ingress(world), do: DeployWorld.outside(world).ingress["tun1"]
  defp cause(world), do: DeployWorld.environment(world).cause
  defp troubles, do: for(%{type: "infrastructure.deploy_trouble", payload: payload} <- Infrastructure.events(), do: payload.cause)
  defp writes(world), do: Enum.reject(DeployWorld.outside(world).calls, &(elem(&1, 0) == "GET"))
  defp live_check(world), do: hd(for(%{state: "live"} = deploy <- Store.read(fn -> Deploys.of_environment(world.environment_id) end), do: deploy)).address_check
  defp upstream(deploy), do: deploy.plan["public"]["upstream"]
  defp address_of(deploy), do: DeployWorld.deploy(deploy.id).address
  defp live!(world), do: DeployWorld.finish!(world, DeployWorld.start!(world))

  # The deploy started, its host up with it and the address about to be switched.
  defp at_the_address(world, title) do
    DeployWorld.commit!(world.upstream, title)
    deploy = DeployWorld.start!(world)
    :wait = DeployWorld.advance(deploy)
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    deploy
  end

  test "an address that is as it was set costs two reads, writes nothing and says nothing", world do
    live!(world)
    writes = writes(world)
    calls = length(DeployWorld.outside(world).calls)
    check(world, 30)
    assert writes(world) == writes
    assert length(DeployWorld.outside(world).calls) == calls + 2
    assert %{status: "live", cause: nil} = DeployWorld.environment(world)
    assert troubles() == []
    assert AddressKeeper.host_ids() == [world.host.id]
  end

  test "rules that came long after the failed deploy was over are put back, and said for a day", world do
    first = live!(world)
    set = ingress(world)
    second = at_the_address(world, "Second version")
    DeployWorld.lose(world, "PUT", @rules, :late)
    assert DeployWorld.advance(second, later(0)) == :wait
    DeployWorld.refuse(world, "PUT", @rules, 403)
    assert DeployWorld.advance(second, later(5)) == :wait
    DeployWorld.refuse(world, "PUT", @rules, nil)
    # The deploy puts the address back by itself meanwhile: a check leaves it alone.
    writes = writes(world)
    check(world, 6)
    assert writes(world) == writes
    assert DeployWorld.advance(second, later(130)) == :ended

    DeployWorld.land!(world)
    assert ingress(world) != set
    check(world, 140)
    assert ingress(world) == set

    sent = "the tunnel sent shop.example.com to #{second.plan["public"]["upstream"]}, which is not what Symphony set: Symphony put it back."
    assert cause(world) =~ sent
    assert Enum.count(troubles(), &(&1 =~ sent)) == 1
    assert %{state: "live", address_check: %{"corrected" => _said}} = DeployWorld.deploy(first.id)
    check(world, 170)
    assert cause(world) =~ sent
    assert Enum.count(troubles(), &(&1 =~ sent)) == 1
    check(world, 141 + 24 * 60 * 60)
    refute cause(world) =~ sent
  end

  test "rules that are gone, or only other ones for the same version, are put back as well", world do
    live!(world)
    set = [_marker, serving, _none] = ingress(world)

    for {found, seconds, said} <- [{[@catch_all], 0, "the tunnel sent shop.example.com nowhere"}, {[serving, @catch_all], 30, "the tunnel had other rules for shop.example.com"}] do
      DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], found))
      check(world, seconds)
      assert ingress(world) == set
      assert cause(world) =~ said
    end
  end

  test "a record that is gone or points elsewhere is set again, and one someone else made is said, not taken", world do
    live!(world)
    [{id, record}] = Map.to_list(DeployWorld.outside(world).records)
    DeployWorld.change(world, &%{&1 | records: %{}})
    check(world, 0)
    assert DeployWorld.records(world) == %{@hostname => "tun1.cfargotunnel.com"}
    assert cause(world) =~ "the DNS record of shop.example.com was gone, which is not what Symphony set: Symphony put it back."

    DeployWorld.change(world, &%{&1 | records: %{id => %{record | "content" => "old.cfargotunnel.com"}}})
    check(world, 30)
    assert DeployWorld.records(world) == %{@hostname => "tun1.cfargotunnel.com"}
    assert cause(world) =~ "the DNS record of shop.example.com pointed at old.cfargotunnel.com"

    DeployWorld.change(world, &%{&1 | records: %{"rec9" => %{"name" => @hostname, "type" => "A", "content" => "192.0.2.1"}}})
    for seconds <- [90, 151], do: check(world, seconds)
    assert DeployWorld.records(world) == %{@hostname => "192.0.2.1"}
    assert cause(world) =~ "Symphony can't check that the address is as it set it: shop.example.com already has an A record Symphony didn't make"
  end

  test "a record a failed first deploy's lost write makes in the end goes again", world do
    deploy = at_the_address(world, "First version")
    DeployWorld.lose(world, "POST", @records, :late)
    assert DeployWorld.advance(deploy, later(0)) == :wait
    DeployWorld.refuse(world, "POST", @records, 403)
    assert DeployWorld.advance(deploy, later(5)) == :wait
    assert DeployWorld.advance(deploy, later(130)) == :ended
    DeployWorld.land!(world)
    assert map_size(DeployWorld.records(world)) == 1
    check(world, 140)
    assert DeployWorld.records(world) == %{}
    assert ingress(world) == [@catch_all]
    assert %{status: "failed", cause: cause} = DeployWorld.environment(world)
    assert cause =~ "403"
    assert cause =~ "the DNS record of shop.example.com pointed at tun1.cfargotunnel.com, which is not what Symphony set"
  end

  test "an address that is being switched, or the old one that is being removed, is left to its deploy", world do
    live!(world)
    DeployWorld.save!(world, %{addresses: %{"site" => DeployWorld.address(world, "new")}})
    second = at_the_address(world, "Second version")
    DeployWorld.lose(world, "PUT", @rules, :applied)
    assert DeployWorld.advance(second, later(0)) == :wait
    DeployWorld.refuse(world, "DELETE", @records <> "/rec2", 403)

    # The deploy sees the new rules are set, the address answers twice, then the old record waits to be removed.
    for {seconds, next} <- [{1, :wait}, {5, :soon}, {10, :soon}, {15, :wait}, {121, :wait}] do
      {writes, set} = {writes(world), ingress(world)}
      check(world, seconds)
      assert {writes(world), ingress(world)} == {writes, set}
      assert DeployWorld.advance(second, later(seconds)) == next
    end

    # The new address is looked at again, while the old one's rules and record are its deploy's to remove.
    assert %{state: "live", cleanup: [_old]} = DeployWorld.deploy(second.id)
    set = ingress(world)
    DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], [%{"hostname" => @hostname, "service" => "http://old:3000"}, @catch_all]))
    check(world, 122)
    assert ingress(world) -- [%{"hostname" => @hostname, "service" => "http://old:3000"}] == Enum.filter(set, &(&1["hostname"] in [nil, "new.example.com"]))
    assert map_size(DeployWorld.records(world)) == 2
  end

  test "a site stuck on its way back leaves the others on the host checked, its own rules as they are", world do
    live!(world)
    other = DeployWorld.another_site!(world, "blog")
    DeployWorld.finish!(other, DeployWorld.start!(other))
    stuck = at_the_address(world, "Second version")
    DeployWorld.change(world, &%{&1 | down: true})
    assert DeployWorld.advance(stuck, later(0)) == :wait
    DeployWorld.refuse(world, "PUT", @rules, 403)
    assert DeployWorld.advance(stuck, later(601)) == :wait
    assert %{stage: "undo"} = DeployWorld.deploy(stuck.id)
    DeployWorld.refuse(world, "PUT", @rules, nil)
    DeployWorld.change(world, &%{&1 | down: false})

    set = ingress(world)
    DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], Enum.reject(set, fn rule -> rule["hostname"] == "blog.example.com" end)))
    check(world, 605)
    assert Enum.sort(ingress(world)) == Enum.sort(set)
    assert List.last(ingress(world)) == @catch_all
    assert cause(other) =~ "the tunnel sent blog.example.com nowhere"
    refute cause(world) =~ "which is not what Symphony set"
  end

  test "what a person added to the tunnel stays, and what Symphony sent an address of its own nobody has now goes", world do
    live!(world)
    [marker, serving, _none] = ingress(world)
    theirs = [%{"hostname" => "b.example.com", "path" => "^/x", "service" => "http://b:80"}, %{"hostname" => "a.example.com", "service" => "http://a:80", "originRequest" => %{"noTLSVerify" => true}}]
    last = %{"service" => "http_status:503"}
    settings = %{"warp-routing" => %{"enabled" => true}}
    found = fn rules -> DeployWorld.change(world, &(&1 |> put_in([:ingress, "tun1"], rules) |> Map.put(:settings, settings))) end

    found.([hd(theirs), marker, serving, List.last(theirs), last])
    writes = writes(world)
    check(world, 0)
    assert writes(world) == writes

    old = for rule <- [marker, serving], do: %{rule | "hostname" => "old.example.com"}
    found.([hd(theirs)] ++ old ++ [%{serving | "service" => "http://gone:3000"}, List.last(theirs), last])
    check(world, 30)
    assert ingress(world) == [marker, serving] ++ theirs ++ [last]
    assert DeployWorld.outside(world).settings == settings
    assert cause(world) =~ "the tunnel sent shop.example.com to http://gone:3000, which is not what Symphony set"

    # One of theirs that takes every name comes after the address, or it would take it.
    every = %{"hostname" => "*.example.com", "service" => "http://every:80"}
    found.([every, marker, serving, last])
    check(world, 3700)
    assert ingress(world) == [marker, serving, every, last]
    assert cause(world) =~ "the tunnel sent shop.example.com to http://every:80"
  end

  test "a last rule for every name, written with a star, stays the last and only one", world do
    live!(world)
    [marker, serving, _none] = ingress(world)
    last = %{"hostname" => "*", "service" => "http_status:503"}
    DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], [marker, %{serving | "service" => "http://gone:3000"}, last]))
    check(world, 0)
    assert ingress(world) == [marker, serving, last]
  end

  test "rules Cloudflare gives back with what was not set of them are the same rules", world do
    live!(world)
    given = for {rule, id} <- Enum.with_index(ingress(world)), do: Map.merge(%{"hostname" => "", "path" => "", "id" => "#{id}", "originRequest" => %{}}, rule)
    DeployWorld.change(world, &(&1 |> put_in([:ingress, "tun1"], given) |> Map.put(:settings, %{"warp-routing" => %{"enabled" => false}, "originRequest" => %{}})))
    writes = writes(world)
    for seconds <- [0, 30, 60], do: check(world, seconds)
    assert writes(world) == writes
    assert cause(world) == nil
  end

  test "an address something else keeps changing is put back less and less often, and that is said", world do
    live!(world)
    taken = [%{"hostname" => @hostname, "service" => "http://theirs:80"}, @catch_all]
    change = fn -> DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], taken)) end
    puts = fn -> Enum.count(writes(world), &(&1 == {"PUT", @rules})) end
    before = puts.()

    for seconds <- 0..60//30, do: change.() && check(world, seconds)
    assert puts.() == before + 2
    refute cause(world) =~ "Something else keeps changing"
    for seconds <- 90..1800//30, do: change.() && check(world, seconds)
    assert (puts.() - before) in 5..7
    assert cause(world) =~ ~r/Something else keeps changing shop\.example\.com: Symphony put it back \d+ times since \d\d:\d\d UTC, and looks again at \d\d:\d\d UTC\./
    assert Enum.count(troubles(), &(&1 =~ "Something else keeps changing")) == 1

    # Left alone for an hour after the last time, it is over.
    check(world, 3000)
    assert ingress(world) != taken
    check(world, 7000)
    refute cause(world) =~ "Something else keeps changing"
    change.()
    check(world, 7030)
    change.()
    check(world, 7100)
    assert ingress(world) != taken
  end

  test "a person's rule for a path of the address, set again and again, is taken away less and less often", world do
    live!(world)
    theirs = [%{"hostname" => @hostname, "path" => "^/old", "service" => "http://theirs:80"} | ingress(world)]
    puts = fn -> Enum.count(writes(world), &(&1 == {"PUT", @rules})) end
    before = puts.()

    for seconds <- 0..1800//30 do
      DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], theirs))
      check(world, seconds)
    end

    assert (puts.() - before) in 5..7
    assert cause(world) =~ "Something else keeps changing shop.example.com"
  end

  test "an address with no rule or no record, which reaches nobody, is put back within a minute, however often it was changed", world do
    live!(world)
    set = ingress(world)
    put = fn rules -> DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], rules)) end
    theirs = [%{"hostname" => @hostname, "service" => "http://theirs:80"}, @catch_all]
    for seconds <- 0..1860//30, do: put.(theirs) && check(world, seconds)
    assert live_check(world)["kept_changing"]["times"] == 7
    assert ingress(world) == theirs

    # Every name's last rule, written with a star, is no rule of the address's either.
    for {last, seconds} <- [{@catch_all, 1890}, {%{"hostname" => "*", "service" => "http_status:503"}, 1950}] do
      put.([last])
      check(world, seconds)
      assert ingress(world) == List.replace_at(set, -1, last)
      put.([last])
      check(world, seconds + 30)
      assert ingress(world) == [last]
    end

    put.(set)
    DeployWorld.change(world, &%{&1 | records: %{}})
    check(world, 2000)
    assert DeployWorld.records(world) == %{}
    check(world, 2010)
    assert DeployWorld.records(world) == %{@hostname => "tun1.cfargotunnel.com"}

    # What someone else has there instead still waits its time.
    put.(theirs)
    check(world, 2100)
    assert ingress(world) == theirs
  end

  test "an address deleted again and again is put back every minute, and said only at the pace of the back-off", world do
    live!(world)
    no_rule = &put_in(&1, [:ingress, "tun1"], [@catch_all])
    no_record = &%{&1 | records: %{}}

    for {remove, hour} <- [{no_rule, 0}, {no_record, 1}] do
      {before, said} = {length(writes(world)), length(troubles())}
      from = hour * 8000

      for seconds <- from..(from + 3600)//30 do
        DeployWorld.change(world, remove)
        check(world, seconds)
      end

      put_back = length(writes(world)) - before
      assert put_back in 59..62
      # Each time it is said, with one more for that something keeps changing it.
      assert (length(troubles()) - said) in 4..9
      # The times that were not said count in the next sentence.
      assert live_check(world)["kept_changing"]["times"] > 20
      assert live_check(world)["kept_changing"]["times"] + (live_check(world)["kept_changing"]["unsaid"] || 0) == put_back
      check(world, from + 3700)
    end
  end

  test "a person's last rule that serves every name is no address that reaches nobody: it waits as any other", world do
    live!(world)

    for {last, from} <- [{%{"service" => "http://every:80"}, 0}, {%{"hostname" => "*", "service" => "http://every:80"}, 8000}] do
      before = length(writes(world))

      for seconds <- from..(from + 1800)//30 do
        DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], [last]))
        check(world, seconds)
      end

      assert (length(writes(world)) - before) in 5..7
      assert cause(world) =~ "the tunnel sent shop.example.com to http://every:80, which is not what Symphony set"
    end
  end

  test "a record that is gone is no late write of Symphony's own, whatever deploys the address had", world do
    first = live!(world)

    # One that never came to have a target.
    {:ok, _deploy, []} =
      Store.write(fn ->
        :ok = Store.insert(Deploy, %{first | id: first.id <> "_before", state: "replaced", address: %{"hostname" => @hostname}})
        {:ok, nil, []}
      end)

    for seconds <- [0, 30, 60] do
      DeployWorld.change(world, &%{&1 | records: %{}})
      check(world, seconds)
    end

    assert live_check(world)["kept_changing"]["times"] == 2
    assert DeployWorld.records(world) == %{}
  end

  test "a late write of Symphony's own is put back at once, however often a person changed the address before", world do
    live!(world)
    first_rules = ingress(world)
    DeployWorld.commit!(world.upstream, "Second version")
    second = live!(world)
    set = ingress(world)
    assert set != first_rules
    put = fn rules -> DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], rules)) end

    # A person edits the service alone, and Symphony's other rule stays: that is theirs, and waits longer each time.
    edited = Enum.map(set, &if(&1["service"] == upstream(second), do: %{&1 | "service" => "http://theirs:80"}, else: &1))
    for seconds <- 60..900//30, do: put.(edited) && check(world, seconds)
    check(world, 930)
    assert ingress(world) == edited

    put.(first_rules)
    check(world, 960)
    assert ingress(world) == set
    put.(edited)
    check(world, 970)
    assert ingress(world) == edited
    put.(set)

    # So with the record: one at a tunnel of this address's own is Symphony's, any other waits.
    [{id, record}] = Map.to_list(DeployWorld.outside(world).records)
    point = fn content -> DeployWorld.change(world, &put_in(&1, [:records, id], %{record | "content" => content})) end
    point.("theirs.example")
    check(world, 980)
    assert DeployWorld.records(world) == %{@hostname => "theirs.example"}

    {:ok, _deploy, []} =
      Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, second.id, %{address: %{address_of(second) | "targets" => ["old.cfargotunnel.com"]}}, later(0)), do: {:ok, deploy, []}) end)

    point.("old.cfargotunnel.com")
    check(world, 990)
    assert DeployWorld.records(world) == %{@hostname => "tun1.cfargotunnel.com"}
  end

  test "many late writes of Symphony's own, a minute apart, are each put back at the next check", world do
    live!(world)
    old = ingress(world)
    DeployWorld.commit!(world.upstream, "Second version")
    live!(world)
    set = ingress(world)

    for minute <- 3..9 do
      DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], old))
      check(world, minute * 60)
      assert ingress(world) == set
    end

    refute cause(world) =~ "Something else keeps changing"
  end

  test "a deploy's own switch that something else keeps changing is put back less and less often too", world do
    live!(world)
    second = at_the_address(world, "Second version")
    assert DeployWorld.advance(second, later(0)) == :wait
    puts = fn -> Enum.count(writes(world), &(&1 == {"PUT", @rules})) end
    before = puts.()

    for seconds <- 5..300//5 do
      DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], [%{"hostname" => @hostname, "service" => "http://theirs:80"}, @catch_all]))
      assert DeployWorld.advance(second, later(seconds)) == :wait
    end

    assert (puts.() - before) in 2..4
  end

  defp outcomes, do: for(%{type: "infrastructure.deploy_trouble_over", payload: payload} <- Infrastructure.events(), do: payload.outcome)

  test "a deploy is said to be put right only when something was wrong, and nothing is any more", world do
    live!(world)
    # A correction that is a day old was right all day.
    DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], [@catch_all]))
    check(world, 0)
    assert cause(world) =~ "Symphony put it back."
    check(world, 1 + 24 * 60 * 60)
    assert cause(world) == nil
    assert outcomes() == ["changed"]

    # It answers again, and can't be checked yet.
    DeployWorld.change(world, &%{&1 | down: true})
    DeployWorld.refuse(world, "GET", @rules, 403)
    for seconds <- [100_000, 100_061], do: check(world, seconds)
    DeployWorld.change(world, &%{&1 | down: false})
    check(world, 100_070)
    assert cause(world) =~ "Symphony can't check that the address"
    assert outcomes() == ["changed", "changed"]

    DeployWorld.refuse(world, "GET", @rules, nil)
    check(world, 100_080)
    assert cause(world) == nil
    assert outcomes() == ["changed", "changed", "put_right"]
  end

  # As the read API says it to the page.
  defp unanswered? do
    [view] = Infrastructure.environments(:all)
    Infrastructure.Payload.environment(view)["address_unanswered"]
  end

  test "an address that answers errors from outside is said after a minute, until it answers again", world do
    live!(world)
    DeployWorld.change(world, &%{&1 | down: true})
    check(world, 0)
    check(world, 30)
    assert cause(world) == nil
    refute unanswered?()
    check(world, 61)
    assert cause(world) == "shop.example.com answers 502 from outside."
    assert unanswered?()
    check(world, 91)
    assert troubles() == ["shop.example.com answers 502 from outside."]
    DeployWorld.change(world, &%{&1 | down: false})
    check(world, 121)
    assert %{status: "live", cause: nil} = DeployWorld.environment(world)
    assert troubles() == ["shop.example.com answers 502 from outside."]
    refute unanswered?()
    # The page reads again on an event only.
    assert outcomes() == ["put_right"]

    Application.put_env(:symphony_elixir, :address, reachability: [resolve: fn _name -> [] end])
    for seconds <- [130, 200], do: check(world, seconds)
    assert cause(world) == "shop.example.com does not answer from outside: No DNS record yet."
  end

  test "an address a failed deploy gives back is asked at once, so that what was found before it does not stay", world do
    live!(world)
    DeployWorld.change(world, &%{&1 | down: true})
    for seconds <- [0, 61], do: check(world, seconds)
    assert unanswered?()

    # The old version still does not answer when the first one gives it back, and does when the second one does.
    for {title, began, down?} <- [{"Second version", 100, true}, {"Third version", 1000, false}] do
      deploy = at_the_address(world, title)
      DeployWorld.change(world, &%{&1 | down: true})
      assert DeployWorld.advance(deploy, later(began)) == :wait
      DeployWorld.refuse(world, "PUT", @rules, 400)
      assert DeployWorld.advance(deploy, later(began + 601)) == :wait
      assert unanswered?()
      DeployWorld.refuse(world, "PUT", @rules, nil)
      DeployWorld.change(world, &%{&1 | down: down?})
      assert DeployWorld.advance(deploy, later(began + 610)) == :ended
      assert unanswered?() == down?
    end

    refute cause(world) =~ "from outside"
  end

  test "a Cloudflare that does not let the address be checked is said after a minute", world do
    live!(world)

    for seconds <- [0, 61] do
      DeployWorld.lose(world, "GET", @rules, :never)
      check(world, seconds)
    end

    assert cause(world) == "Symphony can't check that the address is as it set it: Cloudflare gave no answer in 15 seconds when asked to read the tunnel's configuration."
    check(world, 90)
    assert cause(world) == nil

    # What Cloudflare took and does not have, or does not say it has, is no correction.
    emptied = fn -> DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], [@catch_all])) end
    unsaid = fn -> DeployWorld.lose(world, "GET", @rules, :never) end

    for {happens, seconds, why} <- [{emptied, 91, "Cloudflare took what Symphony set for the address, and has something else."}, {unsaid, 152, "Cloudflare gave no answer"}] do
      emptied.()
      # Three calls: read, write, read again. It happens at the last.
      at_the_next = fn event -> DeployWorld.change(world, &Map.put(&1, :before, {@rules, event})) end
      at_the_next.(fn -> at_the_next.(fn -> at_the_next.(happens) end) end)
      check(world, seconds)
      assert %{"sentence" => sentence} = live_check(world)["unkept"]
      assert sentence =~ why
      refute live_check(world)["corrected"]
    end

    Vault.delete(world.account.credential_secret_id)
    for seconds <- [160, 221], do: check(world, seconds)
    assert cause(world) =~ "Symphony can't check that the address is as it set it: "
  end

  test "a host that is gone, has no tunnel or serves nothing has nothing to check", world do
    calls = DeployWorld.outside(world).calls
    assert AddressKeeper.keep("hst_none", later(0)) == :ok
    check(world, 0)
    {:ok, _host, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, world.host.id, %{tunnel: %{"id" => "tun1"}}, later(0)), do: {:ok, host, []}) end)
    check(world, 0)
    assert DeployWorld.outside(world).calls == calls
    assert Deploys.unfinished() == []
  end
end
