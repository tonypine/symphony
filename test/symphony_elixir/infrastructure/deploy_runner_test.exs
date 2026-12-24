defmodule SymphonyElixir.Infrastructure.DeployRunnerTest do
  use SymphonyElixir.TestSupport

  alias SymphonyElixir.DeployWorld
  alias SymphonyElixir.Infrastructure.{Deploy, DeployRunner, Store}

  setup {Req.Test, :set_req_test_to_shared}
  setup {DeployWorld, :start}

  test "Symphony's settings are read in this world, as its processes that read them again do" do
    assert {:ok, _settings} = SymphonyElixir.Config.settings()
  end

  test "a runner started over a running deploy, as after a restart, takes it to live as its host reports", world do
    deploy = DeployWorld.start!(world)
    runner = start_supervised!({DeployRunner, name: __MODULE__.Runner, interval_ms: 5})
    eventually(fn -> DeployWorld.deploy(deploy.id).stage == "host" end)
    stop_supervised!(DeployRunner)
    refute Process.alive?(runner)

    start_supervised!({DeployRunner, name: __MODULE__.Runner, interval_ms: 5})

    eventually(fn ->
      DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")], "services_age_ms" => 0})
      DeployWorld.deploy(deploy.id).state == "live"
    end)
  end

  test "an address that answers is asked again soon, not at the interval of a deploy that waits", world do
    deploy = DeployWorld.start!(world)
    assert DeployWorld.advance(deploy) == :wait
    DeployWorld.report!(world.host, %{"deploys" => [DeployWorld.said(deploy, "started")]})
    assert DeployWorld.advance(deploy) == :wait
    assert %{stage: "address"} = DeployWorld.deploy(deploy.id)
    DeployWorld.heard!(world.host.id, DateTime.utc_now())

    start_supervised!({DeployRunner, name: __MODULE__.Runner, interval_ms: 60_000, soon_ms: 5})
    eventually(fn -> DeployWorld.deploy(deploy.id).state == "live" end)
  end

  test "woken, it moves a deploy on; one whose defect raises is said in the log and tried again", world do
    runner = start_supervised!({DeployRunner, name: __MODULE__.Runner, interval_ms: 60_000})
    deploy = DeployWorld.start!(world)
    {:ok, _broken, []} = Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, deploy.id, %{plan: nil}, DateTime.utc_now()), do: {:ok, deploy, []}) end)

    log =
      capture_log(fn ->
        assert DeployRunner.wake(runner) == :ok
        assert %{timer: timer} = :sys.get_state(runner)
        assert is_reference(timer)
      end)

    assert log =~ "Deploys could not be moved on id=#{deploy.id} reason="
    {:ok, _mended, []} = Store.write(fn -> with({:ok, mended} <- Store.update(Deploy, deploy.id, %{plan: deploy.plan}, DateTime.utc_now()), do: {:ok, mended, []}) end)
    send(runner, :run)
    _state = :sys.get_state(runner)
    assert DeployWorld.deploy(deploy.id).stage == "host"
  end

  test "a host that says nothing has its addresses looked at all the same, so that a late write is put back", world do
    DeployWorld.finish!(world, DeployWorld.start!(world))
    set = DeployWorld.outside(world).ingress
    runner = start_supervised!({DeployRunner, name: __MODULE__.Runner, check_interval_ms: 1, silent_interval_ms: 5})
    _started = :sys.get_state(runner)
    DeployWorld.change(world, &put_in(&1, [:ingress, "tun1"], [%{"service" => "http_status:404"}]))
    eventually(fn -> DeployWorld.outside(world).ingress == set end)
  end

  test "an address that can't even be asked stops nothing: the runner goes on, with the cause in the log", world do
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    broken = &Map.merge(&1, %{"hostname" => "a..b"})

    {:ok, _broken, []} =
      Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, live.id, %{address: broken.(live.address)}, DateTime.utc_now()), do: {:ok, deploy, []}) end)

    Application.put_env(:symphony_elixir, :address, reachability: [nameserver: {{127, 0, 0, 1}, 9}])

    log =
      capture_log(fn ->
        runner = start_supervised!({DeployRunner, name: __MODULE__.Runner, check_interval_ms: 0})
        _started = :sys.get_state(runner)
        DeployRunner.keep_addresses(runner, world.host.id)
        _checked = :sys.get_state(runner)
        assert Process.whereis(__MODULE__.Runner) == runner
      end)

    assert log =~ "Address could not be asked from outside hostname=a..b reason="
    assert %{address_check: %{"unanswered" => %{"sentence" => "a..b does not answer from outside: Not reachable from outside."}}} = DeployWorld.deploy(live.id)
  end

  test "a host's report has its addresses looked at, once for all that came meanwhile; a defect of it stops nothing", world do
    live = DeployWorld.finish!(world, DeployWorld.start!(world))
    runner = start_supervised!({DeployRunner, name: __MODULE__.Runner, check_interval_ms: 60_000})
    _started = :sys.get_state(runner)
    asked = fn -> Enum.count(DeployWorld.outside(world).calls, &match?({"GET", "/accounts/a1/cfd_tunnel/tun1/configurations"}, &1)) end
    at_start = asked.()
    DeployRunner.keep_addresses(runner, world.host.id)
    _checked = :sys.get_state(runner)
    assert asked.() == at_start
    stop_supervised!(DeployRunner)

    runner = start_supervised!({DeployRunner, name: __MODULE__.Runner, check_interval_ms: 0})
    _started = :sys.get_state(runner)
    DeployRunner.keep_addresses(runner, world.host.id)
    _checked = :sys.get_state(runner)
    assert asked.() == at_start + 2

    {:ok, _broken, []} = Store.write(fn -> with({:ok, deploy} <- Store.update(Deploy, live.id, %{address_check: "broken"}, DateTime.utc_now()), do: {:ok, deploy, []}) end)

    log =
      capture_log(fn ->
        DeployRunner.keep_addresses(runner, world.host.id)
        _checked = :sys.get_state(runner)
      end)

    assert log =~ "Addresses could not be checked host_id=#{world.host.id} reason="
  end
end
