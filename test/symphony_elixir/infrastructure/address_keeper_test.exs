defmodule SymphonyElixir.Infrastructure.AddressKeeperTest do
  # What Symphony does with an address once its deploy ended: Cloudflare has something else than it set, or the
  # address does not answer.
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.{DeployWorld, Infrastructure}
  alias SymphonyElixir.Infrastructure.{AddressKeeper, Deploys, Host, Store}
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: Vault

  @hostname DeployWorld.hostname()
  @rules "/accounts/a1/cfd_tunnel/tun1/configurations"
  @records "/zones/z1/dns_records"
  @catch_all %{"service" => "http_status:404"}

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  defp later(seconds), do: DateTime.add(DateTime.utc_now(), seconds)
  defp check(world, seconds), do: AddressKeeper.run(world.host.id, later(seconds))
  defp ingress(world), do: DeployWorld.outside(world).ingress["tun1"]
  defp cause(world), do: DeployWorld.environment(world).cause
  defp troubles, do: for(%{type: "infrastructure.deploy_trouble", payload: payload} <- Infrastructure.events(), do: payload.cause)
  defp writes(world), do: Enum.reject(DeployWorld.outside(world).calls, &(elem(&1, 0) == "GET"))
  defp live_check(world), do: hd(for(%{state: "live"} = deploy <- Store.read(fn -> Deploys.of_environment(world.environment_id) end), do: deploy)).address_check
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

    sent = "the tunnel sent shop.tp.dev.br to #{second.plan["public"]["upstream"]}, which is not what Symphony set: Symphony put it back."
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

    for {found, seconds, said} <- [{[@catch_all], 0, "the tunnel sent shop.tp.dev.br nowhere"}, {[serving, @catch_all], 30, "the tunnel had other rules for shop.tp.dev.br"}] do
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
    assert cause(world) =~ "the DNS record of shop.tp.dev.br was gone, which is not what Symphony set: Symphony put it back."

    DeployWorld.change(world, &%{&1 | records: %{id => %{record | "content" => "old.cfargotunnel.com"}}})
    check(world, 30)
    assert DeployWorld.records(world) == %{@hostname => "tun1.cfargotunnel.com"}
    assert cause(world) =~ "the DNS record of shop.tp.dev.br pointed at old.cfargotunnel.com"

    DeployWorld.change(world, &%{&1 | records: %{"rec9" => %{"name" => @hostname, "type" => "A", "content" => "192.0.2.1"}}})
    for seconds <- [60, 90, 130], do: check(world, seconds)
    assert DeployWorld.records(world) == %{@hostname => "192.0.2.1"}
    assert cause(world) =~ "Symphony can't check that the address is as it set it: shop.tp.dev.br already has an A record Symphony didn't make"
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
    assert cause =~ "the DNS record of shop.tp.dev.br pointed at tun1.cfargotunnel.com, which is not what Symphony set"
  end

  test "an address that is being switched, or whose old one is being removed, is left to its deploy", world do
    live!(world)
    DeployWorld.save!(world, %{domain: %{"name" => "new.tp.dev.br", "domain_provider_account_id" => world.account.id}})
    second = at_the_address(world, "Second version")
    DeployWorld.lose(world, "PUT", @rules, :applied)
    assert DeployWorld.advance(second, later(0)) == :wait
    DeployWorld.refuse(world, "DELETE", @records <> "/rec2", 500)

    for seconds <- [1, 5, 10, 15, 121] do
      calls = DeployWorld.outside(world).calls
      check(world, seconds)
      assert DeployWorld.outside(world).calls == calls
      assert DeployWorld.advance(second, later(seconds)) == :wait
    end

    assert %{state: "live", cleanup: [_old]} = DeployWorld.deploy(second.id)
    calls = DeployWorld.outside(world).calls
    check(world, 122)
    assert DeployWorld.outside(world).calls == calls
  end

  test "an address that answers errors from outside is said after a minute, until it answers again", world do
    live!(world)
    DeployWorld.change(world, &%{&1 | down: true})
    check(world, 0)
    check(world, 30)
    assert cause(world) == nil
    check(world, 61)
    assert cause(world) == "shop.tp.dev.br answers 502 from outside."
    check(world, 91)
    assert troubles() == ["shop.tp.dev.br answers 502 from outside."]
    DeployWorld.change(world, &%{&1 | down: false})
    check(world, 121)
    assert %{status: "live", cause: nil} = DeployWorld.environment(world)
    assert troubles() == ["shop.tp.dev.br answers 502 from outside."]

    Application.put_env(:symphony_elixir, :address, reachability: [resolve: fn _name -> [] end])
    for seconds <- [130, 200], do: check(world, seconds)
    assert cause(world) == "shop.tp.dev.br does not answer from outside: No DNS record yet."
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
    assert AddressKeeper.run("hst_none", later(0)) == :ok
    check(world, 0)
    {:ok, _host, []} = Store.write(fn -> with({:ok, host} <- Store.update(Host, world.host.id, %{tunnel: %{"id" => "tun1"}}, later(0)), do: {:ok, host, []}) end)
    check(world, 0)
    assert DeployWorld.outside(world).calls == calls
    assert Deploys.unfinished() == []
  end
end
